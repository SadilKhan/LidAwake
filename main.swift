// LidAwake — keeps the Mac (and its network) running with the lid closed, so
// remote-connected sessions keep working. Lives in the menu bar; its window lets
// you search for and choose which apps keep the Mac awake in auto mode.
//
// Closing the lid forces sleep regardless of IOPM assertions (caffeinate can't
// stop it), so this toggles the system-wide `pmset -a disablesleep` flag, which
// needs root. While enabled it also holds system-sleep and network-client
// assertions so Wi-Fi stays up. The flag is persistent: it is cleared on Quit,
// on low battery, and (in auto mode) once no chosen app or process is left.

import Cocoa
import IOKit.ps
import IOKit.pwr_mgt
import Network
import ServiceManagement
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let store = WatchStore.shared
    private let catalog = AppCatalog()
    private let status = StatusModel()
    private var window: NSWindow?

    private var assertionIDs: [IOPMAssertionID] = []
    private var timer: Timer?
    private let pathMonitor = NWPathMonitor()
    private var online = true
    private var watchedGoneSince: Date?
    private var runningWatched: [(item: WatchItem, count: Int)] = []

    private let batteryThreshold = 15
    /// Auto mode waits this long after the last chosen app exits, so a restart doesn't flap the setting.
    private let autoOffGrace: TimeInterval = 120
    private let sudoersPath = "/etc/sudoers.d/lidawake"

    private var batteryGuard: Bool {
        get { UserDefaults.standard.object(forKey: "batteryGuard") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "batteryGuard") }
    }
    private var autoMode: Bool {
        get { UserDefaults.standard.bool(forKey: "autoMode") }
        set { UserDefaults.standard.set(newValue, forKey: "autoMode") }
    }

    private var openedAsLoginItem = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Login items are launched with a "launched as login item" property on the open event.
        let event = NSAppleEventManager.shared().currentAppleEvent
        openedAsLoginItem = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        status.onToggleAwake = { [weak self] in self?.toggle() }
        status.onSetAutoMode = { [weak self] on in if on != self?.autoMode { self?.toggleAuto() } }
        status.onSetBatteryGuard = { [weak self] on in self?.batteryGuard = on; self?.refresh() }
        status.onSetOpenAtLogin = { [weak self] on in self?.setOpenAtLogin(on) }

        pathMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                self?.online = path.status == .satisfied
                self?.refresh()
            }
        }
        pathMonitor.start(queue: .global(qos: .utility))

        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.tick() }
        }
        NotificationCenter.default.addObserver(forName: .watchListChanged, object: nil, queue: .main) { [weak self] _ in
            self?.watchedGoneSince = nil
            self?.tick()
        }

        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.tick() }
        tick()

        // Login launches stay in the menu bar; opening the app yourself shows the window.
        if !openedAsLoginItem { showWindow() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if isSleepDisabled() { setSleepDisabled(false) }
        releaseAssertions()
    }

    // MARK: - Window

    @objc func showWindow() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(status: status, catalog: catalog)))
            w.title = "LidAwake"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.setContentSize(NSSize(width: 560, height: 660))
            w.setFrameAutosaveName("LidAwakeMain")
            w.isReleasedWhenClosed = false
            w.delegate = self
            if w.frame.origin == .zero { w.center() }
            window = w
        }
        catalog.load()
        // Show a Dock icon and app menu while the window is open.
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About LidAwake", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settings = appMenu.addItem(withTitle: "Settings…", action: #selector(showWindow), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide LidAwake", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit LidAwake", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let win = NSMenu(title: "Window")
        win.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        win.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = win
        main.addItem(windowItem)
        NSApp.windowsMenu = win
        return main
    }

    // MARK: - Menu bar menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let on = isSleepDisabled()
        add(to: menu, on ? "Allow Sleep (Lid Close Sleeps)" : "Stay Awake with Lid Closed", #selector(toggle))
        menu.addItem(.separator())

        if store.items.isEmpty {
            menu.addItem(info("No apps chosen"))
        } else {
            let counts = Dictionary(runningWatched.map { ($0.item.id, $0.count) }, uniquingKeysWith: +)
            for item in store.items.prefix(10) {
                let n = counts[item.id] ?? 0
                let state: String
                switch item.kind {
                case .app: state = n == 0 ? "not running" : "running"
                case .process: state = n == 0 ? "not running" : "\(n) process\(n == 1 ? "" : "es") running"
                }
                menu.addItem(info("\(item.name): \(state)"))
            }
            if store.items.count > 10 { menu.addItem(info("and \(store.items.count - 10) more")) }
        }
        menu.addItem(info(online ? "Network: online" : "Network: offline"))
        menu.addItem(.separator())

        add(to: menu, "Auto: Stay Awake While Chosen Apps Run", #selector(toggleAuto)).state = autoMode ? .on : .off
        add(to: menu, "Choose Apps…", #selector(showWindow), key: ",")
        add(to: menu, "Turn Off Below \(batteryThreshold)% Battery", #selector(toggleBatteryGuard)).state = batteryGuard ? .on : .off
        if !hasPasswordless() {
            add(to: menu, "Allow Toggling Without Password…", #selector(installPasswordless))
        }
        menu.addItem(.separator())
        add(to: menu, "Quit LidAwake (Restores Normal Sleep)", #selector(quit), key: "q")
    }

    @discardableResult
    private func add(to menu: NSMenu, _ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        menu.addItem(item)
        return item
    }

    private func info(_ title: String) -> NSMenuItem {
        NSMenuItem(title: title, action: nil, keyEquivalent: "")
    }

    // MARK: - State

    /// Reads the live flag so the UI is right even if pmset was changed elsewhere.
    private func isSleepDisabled() -> Bool {
        let out = Shell.run("/usr/bin/pmset", ["-g"]).output
        return out.split(separator: "\n").contains { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            return parts.count >= 2 && parts[0] == "SleepDisabled" && parts[1] == "1"
        }
    }

    private func hasPasswordless() -> Bool {
        Shell.run("/usr/bin/sudo", ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "1"]).status == 0
    }

    private func updateRunning() {
        runningWatched = store.items.map { ($0, $0.runningCount()) }.filter { $0.1 > 0 }
        var processIDs = Set(runningWatched.filter { $0.item.kind == .process }.map(\.item.id))
        for known in WatchItem.knownProcesses where !store.contains(known) && known.runningCount() > 0 {
            processIDs.insert(known.id)
        }
        status.runningProcessIDs = processIDs
        status.runningWatched = runningWatched.map(\.item.name)
    }

    private func refresh() {
        let on = isSleepDisabled()
        if on { holdAssertions() } else { releaseAssertions() }

        status.awake = on
        status.autoMode = autoMode
        status.batteryGuard = batteryGuard
        status.openAtLogin = SMAppService.mainApp.status == .enabled

        let image = NSImage(systemSymbolName: on ? "cup.and.saucer.fill" : "laptopcomputer", accessibilityDescription: "LidAwake")
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.toolTip = on ? "LidAwake: awake with lid closed" : "LidAwake: normal sleep"
    }

    // MARK: - Actions

    @objc private func toggle() {
        let turnOn = !isSleepDisabled()
        // A manual change takes over from auto mode so the next tick doesn't undo it.
        if autoMode { autoMode = false }
        setSleepDisabled(turnOn)
        refresh()
    }

    @objc private func toggleAuto() {
        if !autoMode && !hasPasswordless() {
            let alert = NSAlert()
            alert.messageText = "Auto mode needs passwordless toggling"
            alert.informativeText = "Auto mode switches the setting while you're away, when no one can type a password. Allow LidAwake to run only `pmset -a disablesleep 0/1` without a password?"
            alert.addButton(withTitle: "Allow…")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn, installSudoersRule() else { refresh(); return }
        }
        autoMode.toggle()
        watchedGoneSince = nil
        tick()
    }

    @objc private func toggleBatteryGuard() {
        batteryGuard.toggle()
        refresh()
    }

    @objc private func installPasswordless() {
        installSudoersRule()
        refresh()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change Open at Login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        refresh()
    }

    private func tick() {
        updateRunning()
        let on = isSleepDisabled()
        if batteryGuard, on, let level = batteryLevelOnBattery(), level < batteryThreshold {
            setSleepDisabled(false)
            autoMode = false
            notify("Battery at \(level)% — normal sleep restored.")
        } else if autoMode {
            if !runningWatched.isEmpty {
                watchedGoneSince = nil
                if !on { setSleepDisabled(true) }
            } else if on {
                let since = watchedGoneSince ?? Date()
                watchedGoneSince = since
                if Date().timeIntervalSince(since) >= autoOffGrace {
                    setSleepDisabled(false)
                    watchedGoneSince = nil
                }
            }
        }
        refresh()
    }

    // MARK: - System

    /// Uses the narrow sudoers rule when installed, otherwise the macOS admin-password prompt.
    @discardableResult
    private func setSleepDisabled(_ disabled: Bool) -> Bool {
        let value = disabled ? "1" : "0"
        if hasPasswordless() {
            return Shell.run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", value]).status == 0
        }
        return runAsAdmin("/usr/bin/pmset -a disablesleep \(value)")
    }

    /// Installs a sudoers rule allowing only `pmset -a disablesleep 0|1` for this user, validated by visudo first.
    @discardableResult
    private func installSudoersRule() -> Bool {
        let user = NSUserName()
        let rule = "\(user) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n"
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("lidawake.sudoers")
        guard (try? rule.write(to: tmp, atomically: true, encoding: .utf8)) != nil else { return false }
        let cmd = "/usr/sbin/visudo -cf '\(tmp.path)' && /usr/bin/install -m 0440 -o root -g wheel '\(tmp.path)' \(sudoersPath)"
        let ok = runAsAdmin(cmd)
        try? FileManager.default.removeItem(at: tmp)
        return ok && hasPasswordless()
    }

    private func runAsAdmin(_ command: String) -> Bool {
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        var error: NSDictionary?
        NSAppleScript(source: "do shell script \"\(escaped)\" with administrator privileges")?.executeAndReturnError(&error)
        return error == nil
    }

    private func holdAssertions() {
        guard assertionIDs.isEmpty else { return }
        // PreventSystemSleep is honoured on AC power; PreventUserIdleSystemSleep covers battery;
        // NetworkClientActive keeps Wi-Fi up for the remote connection.
        let types = [kIOPMAssertionTypePreventSystemSleep,
                     kIOPMAssertionTypePreventUserIdleSystemSleep,
                     kIOPMAssertNetworkClientActive]
        for type in types {
            var id: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "LidAwake keeping the Mac and network awake" as CFString, &id) == kIOReturnSuccess {
                assertionIDs.append(id)
            }
        }
    }

    private func releaseAssertions() {
        assertionIDs.forEach { IOPMAssertionRelease($0) }
        assertionIDs.removeAll()
    }

    /// Battery percentage, or nil when on AC power or there is no battery.
    private func batteryLevelOnBattery() -> Int? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  d[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
                  let cur = d[kIOPSCurrentCapacityKey] as? Int,
                  let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            return cur * 100 / max
        }
        return nil
    }

    private func notify(_ text: String) {
        NSAppleScript(source: "display notification \"\(text)\" with title \"LidAwake\"")?.executeAndReturnError(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
