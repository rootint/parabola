import AppKit
import SwiftUI

final class SettingsPage: ObservableObject {
    enum Page { case general, shortcuts, passwords, extensions, health }
    static let shared = SettingsPage()
    @Published var page = Page.general
}

struct SettingsView: View {
    @ObservedObject private var state = SettingsPage.shared
    var body: some View {
        TabView(selection: $state.page) {
            GeneralSettings().tabItem { Text("General") }.tag(SettingsPage.Page.general)
            ShortcutSettings().tabItem { Text("Shortcuts") }.tag(SettingsPage.Page.shortcuts)
            PasswordSettings().tabItem { Text("Passwords") }.tag(SettingsPage.Page.passwords)
            ExtensionSettings().tabItem { Text("Extensions") }.tag(SettingsPage.Page.extensions)
            HealthSettings().tabItem { Text("Health") }.tag(SettingsPage.Page.health)
        }.padding(12).frame(minWidth: 520, minHeight: 440)
    }
}

struct GeneralSettings: View {
    @AppStorage(Little.linksInTab) private var inTab = false
    @State private var isDefault = false
    @State private var problem = ""
    @AppStorage(Tab.smoothPages) private var smooth = false
    @AppStorage(Memory.hours) private var hours = 2.0
    @AppStorage(Memory.limit) private var limit = 8.0
    @AppStorage(Memory.large) private var large = true
    @State private var used = ""
    var body: some View {
        Form {
            LabeledContent("Default browser") {
                if isDefault { Text("Parabola").foregroundStyle(.secondary) } else { Button("Make Parabola the Default…", action: makeDefault) }
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(.secondary) }
            Picker("Open links from other apps in", selection: $inTab) { Text("A little window").tag(false); Text("A new tab").tag(true) }
            Section {
                Toggle("Smoother page animations (120 fps)", isOn: $smooth)
            } footer: {
                Text("For screens faster than 60 Hz. Animated pages use more power. Pages that are already open change when you close and reopen them.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Picker("Unload tabs not opened for", selection: $hours) {
                    Text("30 minutes").tag(0.5); Text("1 hour").tag(1.0)
                    ForEach([2.0, 4, 8, 24], id: \.self) { Text("\(Int($0)) hours").tag($0) }
                    Text("Never").tag(0.0)
                }
                Picker("Memory limit for all pages", selection: $limit) {
                    ForEach([2.0, 4, 6, 8, 12, 16], id: \.self) { Text("\(Int($0)) GB").tag($0) }
                    Text("No limit").tag(0.0)
                }
                Toggle("Unload pages over 500 MB after 30 minutes", isOn: $large)
                LabeledContent("In use now", value: used)
            } header: { Text("Memory") } footer: {
                Text("Unloaded tabs stay in the sidebar and load again when you open them. Your last five tabs, and pages that play sound, use the camera or microphone, or hold text you haven’t sent, always stay. Right-click a tab for Keep Loaded.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped).onAppear { check(); measure() }
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in measure() }
        .onChange(of: limit) { Memory.shared.check(); measure() }.onChange(of: hours) { Memory.shared.check(); measure() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in check() }
    }
    private func handles(_ scheme: String) -> Bool {
        NSWorkspace.shared.urlForApplication(toOpen: URL(string: scheme + "://example.com")!).flatMap(Bundle.init(url:))?.bundleIdentifier == Bundle.main.bundleIdentifier
    }
    private func measure() { let u = Memory.shared.used; used = "\(Memory.text(u.bytes)) in \(u.pages) \(u.pages == 1 ? "page" : "pages")" }
    private func check() { isDefault = handles("http") && handles("https"); if isDefault { problem = "" } }
    /// macOS asks before it changes anything.
    private func makeDefault() {
        problem = ""
        Task { @MainActor in
            do { for s in ["http", "https"] where !handles(s) { try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: s) } }
            catch { problem = "The default browser wasn’t changed." }
            check()
        }
    }
}

struct ExtensionSettings: View {
    @ObservedObject private var extensions = Extensions.shared
    @ObservedObject private var scripts = Scripts.shared
    @State private var changed = false

    var body: some View {
        VStack(spacing: 0) {
            List {
                Section("Extensions") {
                    ForEach(extensions.items) { row($0) }
                    if extensions.items.isEmpty { Text("Safari extensions installed on this Mac appear here.").foregroundStyle(.secondary) }
                }
                Section("Scripts") {
                    ForEach(scripts.all) { s in
                        line(name: s.name, detail: s.summary, error: nil, on: scripts.isOn(s)) { scripts.set(s, on: $0); changed = true }
                    }
                    if scripts.all.isEmpty { Text("Add .user.js files to the Scripts folder.").foregroundStyle(.secondary) }
                }
            }
            HStack {
                Button("Open Scripts Folder") { NSWorkspace.shared.open(scripts.folder) }
                Button("Rescan") { scripts.reload(); changed = true; Task { await extensions.scan() } }
                Spacer()
                if changed {
                    Text("Changes apply when a page reloads.").foregroundStyle(.secondary)
                    Button("Reload Page") { extensions.browser?.selected?.webView?.reload(); changed = false }
                }
            }.padding(16)
        }
    }

    private func row(_ i: Extensions.Item) -> some View {
        HStack(spacing: 10) {
            if let icon = i.source?.icon(for: NSSize(width: 32, height: 32)) { Image(nsImage: icon).resizable().frame(width: 28, height: 28) }
            line(name: i.name + (i.source?.displayVersion.map { "  \($0)" } ?? ""), detail: access(i), error: i.error, on: i.context != nil, settings: i.context.flatMap { c in c.optionsPageURL.map { _ in { extensions.openOptions(c) } } }) {
                extensions.set(i.id, on: $0); changed = true
            }.disabled(i.source == nil)
        }
    }

    private func line(name: String, detail: String, error: String?, on: Bool, settings: (() -> Void)? = nil, set: @escaping (Bool) -> Void) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(error ?? detail).font(.callout).foregroundStyle(error == nil ? Color.secondary : .red).lineLimit(2)
            }
            Spacer()
            if let settings { Button("Settings…", action: settings) }
            Toggle(name, isOn: Binding(get: { on }, set: set)).toggleStyle(.switch).labelsHidden()
        }.padding(.vertical, 4)
    }

    /// Says in plain words which sites the extension can read and change.
    private func access(_ i: Extensions.Item) -> String {
        guard let p = i.source?.allRequestedMatchPatterns, !p.isEmpty else { return "No access to websites" }
        if p.contains(where: { $0.matchesAllHosts || $0.matchesAllURLs }) { return "Can read and change all websites" }
        let hosts = Set(p.compactMap { $0.host?.replacingOccurrences(of: "*.", with: "") }.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }).sorted()
        return "Can read and change " + hosts.prefix(3).joined(separator: ", ") + (hosts.count > 3 ? " and \(hosts.count - 3) more" : "")
    }
}

struct ShortcutSettings: View {
    @ObservedObject private var shortcuts = Shortcuts.shared
    @State private var search = ""
    @State private var recording: String?
    @State private var note = ""
    @State private var monitor: Any?

    private var groups: [(String, [Command])] {
        ["File", "Edit", "View", "Tabs", "Spaces", "Window", "App"].compactMap { g in
            let c = Command.all.filter { $0.group == g && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search) || (shortcuts[$0]?.text.localizedCaseInsensitiveContains(search) ?? false)) }
            return c.isEmpty ? nil : (g, c)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search shortcuts", text: $search).textFieldStyle(.roundedBorder)
                Button("Restore Defaults") { stop(); shortcuts.resetAll(); note = "All shortcuts are back to their defaults." }.disabled(shortcuts.changes.isEmpty)
            }.padding(16)
            List {
                ForEach(groups, id: \.0) { group in
                    Section(group.0) { ForEach(group.1, id: \.id) { row($0) } }
                }
            }
            Text(recording != nil ? "Press the new shortcut. Esc cancels, Delete removes it." : note.isEmpty ? "Click a shortcut to change it." : note)
                .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
        .onDisappear(perform: stop)
    }

    private func row(_ c: Command) -> some View {
        HStack {
            Text(c.title)
            Spacer()
            if shortcuts.changes[c.id] != nil {
                Button { stop(); report(shortcuts.reset(c), c) } label: { Image(systemName: "arrow.uturn.backward") }.buttonStyle(.borderless).help("Restore default")
            }
            Button { recording == c.id ? stop() : record(c) } label: {
                Text(recording == c.id ? "Type…" : shortcuts[c]?.text ?? "None")
                    .foregroundStyle(recording == c.id ? Color.accentColor : shortcuts[c] == nil ? .secondary : .primary).frame(width: 84)
            }.accessibilityLabel("\(c.title) shortcut, \(shortcuts[c]?.text ?? "none")")
        }.padding(.vertical, 3)
    }

    private func report(_ loser: Command?, _ c: Command) {
        note = loser.map { "\(shortcuts[c]?.text ?? "") now belongs to \(c.title). \($0.title) has no shortcut." } ?? ""
    }

    private func record(_ c: Command) {
        stop(); recording = c.id
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard let s = Shortcut(e) else { return nil }
            if e.keyCode == 53 && s.mods.isEmpty { stop(); return nil }
            if e.keyCode == 51 && s.mods.isEmpty { shortcuts.set(c, to: nil); note = ""; stop(); return nil }
            if Shortcuts.reserved.contains(s) { note = "\(s.text) is a standard Mac shortcut and can't be used."; stop(); return nil }
            guard s.isFunctionKey || !s.mods.intersection([.command, .control, .option]).isEmpty else { NSSound.beep(); return nil }
            report(shortcuts.set(c, to: s), c); stop()
            return nil
        }
    }
    private func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil; recording = nil }
}

struct HealthSettings: View {
    @ObservedObject private var health = Health.shared
    @AppStorage(Health.on) private var on = true
    @State private var copied = false
    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    Toggle("Record how Parabola is doing", isOn: $on)
                    if on { LabeledContent("Right now", value: health.now.map { "\(Int($0.cpu.rounded()))% CPU, \(Int($0.gpu.rounded()))% GPU, \(Memory.text($0.memory))" } ?? "Measuring…") }
                } footer: {
                    Text("Notes CPU, GPU and memory use, freezes and crashes. It keeps site names for seven days, only on this Mac, and leaves out private windows.")
                        .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                }
                Section("Problems in the last seven days") {
                    if health.problems.isEmpty { Text("Nothing unusual so far.").foregroundStyle(.secondary) }
                    ForEach(health.problems.prefix(100)) { e in
                        HStack(alignment: .firstTextBaseline) {
                            Text(e.who).fontWeight(.medium) + Text(" " + e.what + (e.seconds >= 10 && !e.detail.isEmpty ? " for \(length(e.seconds))" : ""))
                            Spacer()
                            Text(e.at.formatted(.dateTime.weekday(.abbreviated).hour().minute())).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }.formStyle(.grouped)
            HStack {
                Button(copied ? "Copied" : "Copy Report") {
                    health.report { NSPasteboard.general.clearContents(); NSPasteboard.general.setString($0, forType: .string); copied = true; DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copied = false } }
                }
                Spacer()
                Button("Clear") { health.clear() }
            }.padding(16)
        }.onChange(of: on) { health.apply() }
    }
    private func length(_ s: Double) -> String { s < 90 ? "\(Int(s)) seconds" : "\(Int((s / 60).rounded())) minutes" }
}
