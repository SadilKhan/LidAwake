// LidAwake — menu bar utility that keeps the Mac (and its network) running with
// the lid closed, so remote-connected Claude Code and Codex sessions keep working.
//
// Closing the lid forces sleep regardless of IOPM assertions (caffeinate can't
// stop it), so this toggles the system-wide `pmset -a disablesleep` flag, which
// needs root. While enabled it also holds system-sleep and network-client
// assertions so Wi-Fi stays up. The flag is persistent: it is cleared on Quit,
// on low battery, and (in auto mode) once no watched agent process is left.

import Cocoa
import IOKit.ps
import IOKit.pwr_mgt
import Network

/// A coding agent auto mode can watch. Its CLI, desktop-app sessions and the
/// ChatGPT app's Codex host all run under the executable name `process`.
struct Agent {
    let name: String
    let process: String
    let defaultsKey: String
    let infoItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    let watchItem: NSMenuItem

    init(name: String, process: String) {
        self.name = name
        self.process = process
        defaultsKey = "watch-\(process)"
        watchItem = NSMenuItem(title: "Watch \(name)", action: #selector(AppDelegate.toggleWatch(_:)), keyEquivalent: "")
    }

    var watched: Bool {
        get { UserDefaults.standard.object(forKey: defaultsKey) as? Bool ?? true }
        nonmutating set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let toggleItem = NSMenuItem(title: "", action: #selector(toggle), keyEquivalent: "")
    private let agents = [Agent(name: "Claude Code", process: "claude"), Agent(name: "Codex", process: "codex")]
    private let networkInfoItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let autoItem = NSMenuItem(title: "Auto: Stay Awake While Watched Agents Run", action: #selector(toggleAuto), keyEquivalent: "")
    private let batteryGuardItem = NSMenuItem(title: "Turn Off Below 15% Battery", action: #selector(toggleBatteryGuard), keyEquivalent: "")
    private let passwordlessItem = NSMenuItem(title: "Allow Toggling Without Password…", action: #selector(installPasswordless), keyEquivalent: "")

    private var assertionIDs: [IOPMAssertionID] = []
    private var timer: Timer?
    private let pathMonitor = NWPathMonitor()
    private var online = true
    private var agentsGoneSince: Date?

    private let batteryThreshold = 15
    /// Auto mode waits this long after the last watched agent exits, so a restart doesn't flap the setting.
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        for item in [toggleItem, autoItem, batteryGuardItem, passwordlessItem] { item.target = self }
        menu.addItem(toggleItem)
        menu.addItem(.separator())
        agents.forEach { menu.addItem($0.infoItem) }
        menu.addItem(networkInfoItem)
        menu.addItem(.separator())
        menu.addItem(autoItem)
        for agent in agents {
            agent.watchItem.target = self
            agent.watchItem.indentationLevel = 1
            menu.addItem(agent.watchItem)
        }
        menu.addItem(batteryGuardItem)
        menu.addItem(passwordlessItem)
        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "Quit LidAwake (Restores Normal Sleep)", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        statusItem.menu = menu

        pathMonitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                self?.online = path.status == .satisfied
                self?.refresh()
            }
        }
        pathMonitor.start(queue: .global(qos: .utility))

        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    // MARK: - State

    /// Reads the live flag so the UI is right even if pmset was changed elsewhere.
    private func isSleepDisabled() -> Bool {
        let out = run("/usr/bin/pmset", ["-g"]).output
        return out.split(separator: "\n").contains { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            return parts.count >= 2 && parts[0] == "SleepDisabled" && parts[1] == "1"
        }
    }

    private func processCount(_ agent: Agent) -> Int {
        run("/usr/bin/pgrep", ["-x", agent.process]).output.split(separator: "\n").count
    }

    private func anyWatchedAgentRunning() -> Bool {
        agents.contains { $0.watched && processCount($0) > 0 }
    }

    private func hasPasswordless() -> Bool {
        run("/usr/bin/sudo", ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "1"]).status == 0
    }

    private func refresh() {
        let on = isSleepDisabled()
        if on { holdAssertions() } else { releaseAssertions() }

        toggleItem.title = on ? "Allow Sleep (Lid Close Sleeps)" : "Stay Awake with Lid Closed"
        for agent in agents {
            let n = processCount(agent)
            agent.infoItem.title = n == 0 ? "\(agent.name): not running" : "\(agent.name): \(n) process\(n == 1 ? "" : "es") running"
            agent.watchItem.state = agent.watched ? .on : .off
            agent.watchItem.isEnabled = autoMode
        }
        networkInfoItem.title = online ? "Network: online" : "Network: offline"
        autoItem.state = autoMode ? .on : .off
        batteryGuardItem.state = batteryGuard ? .on : .off
        passwordlessItem.isHidden = hasPasswordless()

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
            guard alert.runModal() == .alertFirstButtonReturn, installSudoersRule() else { return }
        }
        autoMode.toggle()
        agentsGoneSince = nil
        tick()
    }

    @objc func toggleWatch(_ sender: NSMenuItem) {
        guard let agent = agents.first(where: { $0.watchItem === sender }) else { return }
        agent.watched.toggle()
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
        if isSleepDisabled() { setSleepDisabled(false) }
        releaseAssertions()
        NSApp.terminate(nil)
    }

    private func tick() {
        let on = isSleepDisabled()
        if batteryGuard, on, let level = batteryLevelOnBattery(), level < batteryThreshold {
            setSleepDisabled(false)
            autoMode = false
            notify("Battery at \(level)% — normal sleep restored.")
        } else if autoMode {
            if anyWatchedAgentRunning() {
                agentsGoneSince = nil
                if !on { setSleepDisabled(true) }
            } else if on {
                let since = agentsGoneSince ?? Date()
                agentsGoneSince = since
                if Date().timeIntervalSince(since) >= autoOffGrace {
                    setSleepDisabled(false)
                    agentsGoneSince = nil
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
            return run("/usr/bin/sudo", ["-n", "/usr/bin/pmset", "-a", "disablesleep", value]).status == 0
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

    private func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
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
