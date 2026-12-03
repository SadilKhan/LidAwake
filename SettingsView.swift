// The LidAwake window: current state, auto mode, and the searchable app picker.

import SwiftUI

/// What the window shows about the system; the AppDelegate keeps it current and handles the actions.
final class StatusModel: ObservableObject {
    @Published var awake = false
    @Published var autoMode = false
    @Published var batteryGuard = true
    @Published var openAtLogin = false
    /// Names of chosen items that are running, for the header.
    @Published var runningWatched: [String] = []
    /// Ids of command-line processes seen running (chosen ones and the known tools).
    @Published var runningProcessIDs: Set<String> = []

    var onToggleAwake: () -> Void = {}
    var onSetAutoMode: (Bool) -> Void = { _ in }
    var onSetBatteryGuard: (Bool) -> Void = { _ in }
    var onSetOpenAtLogin: (Bool) -> Void = { _ in }
}

struct SettingsView: View {
    @ObservedObject var status: StatusModel
    @ObservedObject var catalog: AppCatalog
    @ObservedObject var store = WatchStore.shared

    @State private var query = ""
    @State private var showChosenOnly = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(16)
            Divider()
            options.padding(.horizontal, 16).padding(.vertical, 12)
            Divider()
            picker
        }
        .frame(minWidth: 520, idealWidth: 560, minHeight: 560, idealHeight: 660)
        .onAppear { catalog.load() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: status.awake ? "cup.and.saucer.fill" : "laptopcomputer")
                .font(.system(size: 28))
                .foregroundStyle(status.awake ? Color.orange : Color.secondary)
                .frame(width: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(status.awake ? "Staying awake with the lid closed" : "Normal sleep")
                    .font(.headline)
                Text(headerDetail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            Button(status.awake ? "Allow Sleep" : "Stay Awake") { status.onToggleAwake() }
                .controlSize(.large)
        }
    }

    private var headerDetail: String {
        if !status.runningWatched.isEmpty {
            return "Running now: " + status.runningWatched.joined(separator: ", ")
        }
        if status.autoMode {
            return store.items.isEmpty ? "Auto mode is on, but no apps are chosen yet." : "None of the chosen apps is running."
        }
        return status.awake ? "Turned on by hand. Closing the lid won't sleep the Mac." : "Closing the lid sleeps the Mac."
    }

    // MARK: - Options

    private var options: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Stay awake automatically while a chosen app is running", isOn: Binding(
                get: { status.autoMode }, set: { status.onSetAutoMode($0) }))
            Toggle("Turn off below 15% battery", isOn: Binding(
                get: { status.batteryGuard }, set: { status.onSetBatteryGuard($0) }))
            Toggle("Open LidAwake at login", isOn: Binding(
                get: { status.openAtLogin }, set: { status.onSetOpenAtLogin($0) }))
        }
    }

    // MARK: - Picker

    private var picker: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search apps", text: $query)
                        .textFieldStyle(.plain)
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(nsColor: .separatorColor)))

                Picker("", selection: $showChosenOnly) {
                    Text("All Apps").tag(false)
                    Text("Chosen (\(store.items.count))").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            .padding(.horizontal, 16).padding(.vertical, 10)

            List {
                if let custom = customProcess {
                    row(custom)
                }
                ForEach(rows) { row($0) }
                if rows.isEmpty && customProcess == nil {
                    Text(emptyText).foregroundStyle(.secondary).padding(.vertical, 8)
                }
            }
            .listStyle(.inset)
        }
    }

    private var emptyText: String {
        if catalog.loading { return "Looking for apps…" }
        if showChosenOnly { return query.isEmpty ? "No apps chosen yet. Switch to All Apps to pick some." : "No chosen app matches." }
        return "No app matches."
    }

    private func matches(_ item: WatchItem) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || item.name.localizedCaseInsensitiveContains(q) || item.key.localizedCaseInsensitiveContains(q)
    }

    /// Chosen items first, then everything else that matches the search.
    private var rows: [WatchItem] {
        let chosen = store.items.filter(matches)
        if showChosenOnly { return chosen }
        let chosenIDs = Set(store.items.map(\.id))
        let others = (WatchItem.knownProcesses + catalog.apps).filter { !chosenIDs.contains($0.id) && matches($0) }
        return chosen + others
    }

    /// Lets the search text be watched as a command-line process name when nothing else has that exact name.
    private var customProcess: WatchItem? {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !showChosenOnly, !q.isEmpty, !q.contains(" "), !q.contains("/") else { return nil }
        let item = WatchItem(kind: .process, key: q, name: q, path: nil)
        let all = WatchItem.knownProcesses + catalog.apps + store.items
        if all.contains(where: { $0.id == item.id }) { return nil }
        return item
    }

    private func isRunning(_ item: WatchItem) -> Bool {
        switch item.kind {
        case .app: return catalog.runningBundleIDs.contains(item.key)
        case .process: return status.runningProcessIDs.contains(item.id)
        }
    }

    @ViewBuilder
    private func row(_ item: WatchItem) -> some View {
        let watched = store.contains(item)
        HStack(spacing: 10) {
            Image(nsImage: item.icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name)
                Text(item.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if isRunning(item) {
                HStack(spacing: 4) {
                    Circle().fill(Color.green).frame(width: 7, height: 7)
                    Text("Running").font(.caption).foregroundStyle(.secondary)
                }
            }
            Toggle("", isOn: Binding(get: { watched }, set: { store.set(item, watched: $0) }))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { store.set(item, watched: !watched) }
    }
}
