// The list of apps and processes that keep the Mac awake in auto mode, and the
// catalog of installed apps the settings window searches through.

import Cocoa
import UniformTypeIdentifiers

enum WatchKind: String, Codable {
    /// A Mac app, matched by bundle identifier against running applications.
    case app
    /// A command-line or background process, matched by exact executable name (`pgrep -x`).
    case process
}

struct WatchItem: Codable, Hashable, Identifiable {
    var kind: WatchKind
    /// Bundle identifier for `.app`, executable name for `.process`.
    var key: String
    var name: String
    var path: String?

    var id: String { "\(kind.rawValue):\(key)" }

    var subtitle: String {
        switch kind {
        case .app: return key
        case .process: return "Command-line process “\(key)”"
        }
    }

    /// Number of running instances.
    func runningCount() -> Int {
        switch kind {
        case .app:
            return NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == key }.count
        case .process:
            return Shell.run("/usr/bin/pgrep", ["-x", key]).output.split(separator: "\n").count
        }
    }

    private static var iconCache: [String: NSImage] = [:]

    var icon: NSImage {
        if let cached = Self.iconCache[id] { return cached }
        let image: NSImage
        if kind == .app, let path, FileManager.default.fileExists(atPath: path) {
            image = NSWorkspace.shared.icon(forFile: path)
        } else if kind == .app, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: key) {
            image = NSWorkspace.shared.icon(forFile: url.path)
        } else if kind == .process, let app = Self.appForProcess(key) {
            image = NSWorkspace.shared.icon(forFile: app.path)
        } else {
            image = NSWorkspace.shared.icon(for: .unixExecutable)
        }
        Self.iconCache[id] = image
        return image
    }

    /// Apps whose icon stands for a command-line tool (first one installed wins).
    private static let processIconApps: [String: [String]] = [
        "claude": ["com.anthropic.claudefordesktop"],
        "codex": ["com.openai.codex", "com.openai.chat"],
    ]

    /// The app that best represents a process: a known pairing, else an installed app with the same name.
    private static func appForProcess(_ name: String) -> URL? {
        for id in processIconApps[name] ?? [] {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return url }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for dir in ["/Applications", "\(home)/Applications", "/System/Applications"] {
            guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            if let match = entries.first(where: { $0.lowercased() == name.lowercased() + ".app" }) {
                return URL(fileURLWithPath: dir).appendingPathComponent(match)
            }
        }
        return nil
    }

    /// Command-line tools offered in the picker even when they aren't running.
    static let knownProcesses = [
        WatchItem(kind: .process, key: "claude", name: "Claude Code", path: nil),
        WatchItem(kind: .process, key: "codex", name: "Codex", path: nil),
    ]
}

/// The chosen items, saved in UserDefaults.
final class WatchStore: ObservableObject {
    static let shared = WatchStore()
    private let defaultsKey = "watchedItems"

    @Published private(set) var items: [WatchItem] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([WatchItem].self, from: data) {
            items = decoded
        } else {
            // Carry over 1.0's per-agent "Watch Claude Code / Codex" switches (on by default).
            items = WatchItem.knownProcesses.filter {
                UserDefaults.standard.object(forKey: "watch-\($0.key)") as? Bool ?? true
            }
            save()
        }
    }

    func contains(_ item: WatchItem) -> Bool { items.contains { $0.id == item.id } }

    func set(_ item: WatchItem, watched: Bool) {
        items.removeAll { $0.id == item.id }
        if watched { items.append(item) }
        items.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
        NotificationCenter.default.post(name: .watchListChanged, object: nil)
    }
}

extension Notification.Name {
    static let watchListChanged = Notification.Name("LidAwakeWatchListChanged")
}

/// Installed apps (from the usual Applications folders) plus anything with a Dock icon that is running.
final class AppCatalog: ObservableObject {
    @Published private(set) var apps: [WatchItem] = []
    @Published private(set) var runningBundleIDs: Set<String> = []
    @Published private(set) var loading = false

    private var observers: [NSObjectProtocol] = []

    init() {
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshRunning()
            })
        }
        refreshRunning()
    }

    func refreshRunning() {
        runningBundleIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    }

    func load() {
        guard !loading else { return }
        loading = true
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap { $0.bundleURL }
        DispatchQueue.global(qos: .userInitiated).async {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let roots = ["/Applications", "/System/Applications", "\(home)/Applications"]
            var urls: [URL] = []
            for root in roots { urls += Self.appBundles(in: URL(fileURLWithPath: root), depth: 2) }
            urls += running

            var seen = Set<String>()
            var found: [WatchItem] = []
            for url in urls {
                guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
                      id != Bundle.main.bundleIdentifier, seen.insert(id).inserted else { continue }
                var name = FileManager.default.displayName(atPath: url.path)
                if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
                found.append(WatchItem(kind: .app, key: id, name: name, path: url.path))
            }
            found.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            DispatchQueue.main.async {
                self.apps = found
                self.loading = false
                self.refreshRunning()
            }
        }
    }

    private static func appBundles(in dir: URL, depth: Int) -> [URL] {
        guard depth > 0, let entries = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var result: [URL] = []
        for entry in entries {
            if entry.pathExtension == "app" {
                result.append(entry)
            } else if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                result += appBundles(in: entry, depth: depth - 1)
            }
        }
        return result
    }
}

enum Shell {
    static func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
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
}
