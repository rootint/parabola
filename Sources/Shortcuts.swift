import AppKit

struct Shortcut: Equatable {
    static let mask: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
    var key: String, mods: NSEvent.ModifierFlags

    init(_ key: String, _ mods: NSEvent.ModifierFlags) { self.key = key; self.mods = mods }

    /// Asking for the key as if ⌘ were held gives the Latin letter on layouts such as Russian.
    init?(_ e: NSEvent) {
        guard let k = e.characters(byApplyingModifiers: .command)?.lowercased(), !k.isEmpty else { return nil }
        self.init(k, e.modifierFlags.intersection(Shortcut.mask))
    }

    init?(saved: String) {
        let p = saved.split(separator: " ", maxSplits: 1).map(String.init)
        guard p.count == 2, let m = UInt(p[0]), let code = UInt32(p[1]), let u = UnicodeScalar(code) else { return nil }
        self.init(String(u), NSEvent.ModifierFlags(rawValue: m))
    }
    var saved: String { "\(mods.rawValue) \(key.unicodeScalars.first!.value)" }

    private static let names: [Int: String] = [NSUpArrowFunctionKey: "↑", NSDownArrowFunctionKey: "↓", NSLeftArrowFunctionKey: "←", NSRightArrowFunctionKey: "→",
                                               9: "⇥", 13: "↩", 27: "⎋", 32: "Space", 127: "⌫", NSHomeFunctionKey: "↖", NSEndFunctionKey: "↘", NSPageUpFunctionKey: "⇞", NSPageDownFunctionKey: "⇟"]
    var isFunctionKey: Bool { (NSF1FunctionKey...NSF20FunctionKey).contains(Int(key.unicodeScalars.first!.value)) }
    var text: String {
        let code = Int(key.unicodeScalars.first!.value)
        let name = isFunctionKey ? "F\(code - NSF1FunctionKey + 1)" : Shortcut.names[code] ?? key.uppercased()
        return (mods.contains(.control) ? "⌃" : "") + (mods.contains(.option) ? "⌥" : "") + (mods.contains(.shift) ? "⇧" : "") + (mods.contains(.command) ? "⌘" : "") + name
    }
}

struct Command { let id: String, title: String, group: String, action: Selector, standard: Shortcut?; var tag = 0 }

extension Command {
    private static let left = String(UnicodeScalar(NSLeftArrowFunctionKey)!), right = String(UnicodeScalar(NSRightArrowFunctionKey)!)
    private static let up = String(UnicodeScalar(NSUpArrowFunctionKey)!), down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
    /// Every rebindable command. Menus, key handling and Settings are all built from this list.
    static let all: [Command] = [
        .init(id: "newTab", title: "New Tab…", group: "File", action: #selector(App.newTab), standard: .init("t", .command)),
        .init(id: "newWindow", title: "New Window", group: "File", action: #selector(App.newWindow), standard: .init("n", [.command, .option])),
        .init(id: "newPrivate", title: "New Private Window", group: "File", action: #selector(App.newPrivate), standard: .init("n", [.command, .shift])),
        .init(id: "newLittle", title: "New Little Window", group: "File", action: #selector(App.newLittle), standard: .init("n", .command)),
        .init(id: "openIn", title: "Open in Space", group: "File", action: #selector(App.openIn), standard: .init("o", .command)),
        .init(id: "openInMenu", title: "Open in…", group: "File", action: #selector(App.openInMenu), standard: .init("o", [.command, .shift])),
        .init(id: "address", title: "Open Command Bar", group: "File", action: #selector(App.editAddress), standard: .init("l", .command)),
        .init(id: "reopen", title: "Restore Last Closed Tab", group: "File", action: #selector(App.reopenTab), standard: .init("t", [.command, .shift])),
        .init(id: "duplicate", title: "Duplicate Tab", group: "File", action: #selector(App.duplicateTab), standard: nil),
        .init(id: "closeTab", title: "Close Tab", group: "File", action: #selector(App.closeTab), standard: .init("w", .command)),
        .init(id: "closeWindow", title: "Close Window", group: "File", action: #selector(NSWindow.performClose(_:)), standard: .init("w", [.command, .shift])),
        .init(id: "print", title: "Print…", group: "File", action: #selector(App.printPage), standard: .init("p", .command)),

        .init(id: "copyURL", title: "Copy URL", group: "Edit", action: #selector(App.copyURL), standard: .init("c", [.command, .shift])),
        .init(id: "copyMarkdown", title: "Copy URL as Markdown", group: "Edit", action: #selector(App.copyMarkdown), standard: .init("c", [.command, .shift, .option])),
        .init(id: "find", title: "Find…", group: "Edit", action: #selector(App.find), standard: .init("f", .command)),
        .init(id: "findNext", title: "Find Next", group: "Edit", action: #selector(App.findNext), standard: .init("g", .command)),
        .init(id: "findPrevious", title: "Find Previous", group: "Edit", action: #selector(App.findPrevious), standard: .init("g", [.command, .shift])),

        .init(id: "sidebar", title: "Show/Hide Sidebar", group: "View", action: #selector(App.toggleSidebar), standard: .init("l", [.command, .shift])),
        .init(id: "history", title: "View History", group: "View", action: #selector(App.showHistory), standard: .init("y", .command)),
        .init(id: "passwords", title: "View Passwords", group: "View", action: #selector(App.showPasswords), standard: nil),
        .init(id: "extensions", title: "Open Extensions", group: "View", action: #selector(App.showExtensions), standard: .init("e", .command)),
        .init(id: "reload", title: "Refresh the Page", group: "View", action: #selector(App.reloadPage), standard: .init("r", .command)),
        .init(id: "hardReload", title: "Force Refresh the Page", group: "View", action: #selector(App.hardReload), standard: .init("r", [.command, .shift])),
        .init(id: "stop", title: "Stop Loading", group: "View", action: #selector(App.stopLoading), standard: .init(".", .command)),
        .init(id: "zoomReset", title: "Zoom to Actual Size", group: "View", action: #selector(App.zoomReset), standard: .init("0", .command)),
        .init(id: "zoomIn", title: "Zoom In", group: "View", action: #selector(App.zoomIn), standard: .init("=", .command)),
        .init(id: "zoomOut", title: "Zoom Out", group: "View", action: #selector(App.zoomOut), standard: .init("-", .command)),
        .init(id: "fullScreen", title: "Enter/Exit Full Screen", group: "View", action: #selector(NSWindow.toggleFullScreen(_:)), standard: .init("f", [.command, .control])),
        .init(id: "devTools", title: "Developer Tools", group: "View", action: #selector(App.devTools), standard: .init("i", [.command, .option])),
        .init(id: "devTools2", title: "Developer Tools (Alternate)", group: "View", action: #selector(App.devTools), standard: .init(String(UnicodeScalar(NSF12FunctionKey)!), [])),
        .init(id: "console", title: "JavaScript Console", group: "View", action: #selector(App.devConsole), standard: .init("j", [.command, .option])),
        .init(id: "inspect", title: "Inspect Elements", group: "View", action: #selector(App.inspectElement), standard: .init("c", [.command, .option])),

        .init(id: "pin", title: "Pin/Unpin Tab", group: "Tabs", action: #selector(App.pinTab), standard: .init("d", .command)),
        .init(id: "favorite", title: "Add/Remove Favorite", group: "Tabs", action: #selector(App.favoriteTab), standard: nil),
        .init(id: "clear", title: "Clear Unpinned Tabs", group: "Tabs", action: #selector(App.clearTabs), standard: .init("k", [.command, .shift])),
        .init(id: "back", title: "Go Back", group: "Tabs", action: #selector(App.goBack), standard: .init("[", .command)),
        .init(id: "forward", title: "Go Forward", group: "Tabs", action: #selector(App.goForward), standard: .init("]", .command)),
        .init(id: "recentNext", title: "Tab Switcher (forward)", group: "Tabs", action: #selector(App.recentForward), standard: .init("\t", .control)),
        .init(id: "recentPrevious", title: "Tab Switcher (backward)", group: "Tabs", action: #selector(App.recentBackward), standard: .init("\t", [.control, .shift])),
        .init(id: "nextTab", title: "Next Tab", group: "Tabs", action: #selector(App.nextTab), standard: .init(down, [.command, .option])),
        .init(id: "previousTab", title: "Previous Tab", group: "Tabs", action: #selector(App.previousTab), standard: .init(up, [.command, .option])),
        .init(id: "nextTab2", title: "Next Tab (Alternate)", group: "Tabs", action: #selector(App.nextTab), standard: .init("]", [.command, .shift])),
        .init(id: "previousTab2", title: "Previous Tab (Alternate)", group: "Tabs", action: #selector(App.previousTab), standard: .init("[", [.command, .shift])),
    ] + (1...9).map { .init(id: "tab\($0)", title: $0 == 9 ? "Go to Last Sidebar Item" : "Go to Sidebar Item \($0)", group: "Tabs", action: #selector(App.jump(_:)), standard: .init("\($0)", .command), tag: $0) } + [
        .init(id: "newSpace", title: "New Space…", group: "Spaces", action: #selector(App.newSpace), standard: nil),
        .init(id: "nextSpace", title: "Next Space", group: "Spaces", action: #selector(App.nextSpace), standard: .init(right, [.command, .option])),
        .init(id: "previousSpace", title: "Previous Space", group: "Spaces", action: #selector(App.previousSpace), standard: .init(left, [.command, .option])),
    ] + (1...9).map { .init(id: "space\($0)", title: "Go to Space \($0)", group: "Spaces", action: #selector(App.jumpToSpace(_:)), standard: .init("\($0)", .control), tag: $0) } + [
        .init(id: "minimize", title: "Minimize Window", group: "Window", action: #selector(NSWindow.performMiniaturize(_:)), standard: .init("m", .command)),
        .init(id: "settings", title: "Settings…", group: "App", action: #selector(App.showSettings), standard: .init(",", .command)),
    ]
}

/// Current bindings. Only changes from the defaults are saved; an empty string means "no shortcut".
final class Shortcuts: ObservableObject {
    static let shared = Shortcuts()
    /// Standard Mac editing keys, which can't be reassigned.
    static let reserved: [Shortcut] = ["q", "h", "c", "v", "x", "a", "z"].map { Shortcut($0, .command) } + [Shortcut("z", [.command, .shift]), Shortcut("v", [.command, .shift])]
    private static var file: URL { Files.folder.appending(path: "shortcuts.json") }
    @Published private(set) var changes: [String: String]
    var changed: () -> Void = {}

    private init() { changes = (try? Data(contentsOf: Shortcuts.file)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:] }

    subscript(_ c: Command) -> Shortcut? {
        if let s = changes[c.id] { return Shortcut(saved: s) }
        return c.standard
    }
    func command(for s: Shortcut) -> Command? { Command.all.first { self[$0] == s } }

    /// Gives `c` the shortcut, taking it from any command that had it. Returns that command.
    @discardableResult func set(_ c: Command, to s: Shortcut?) -> Command? {
        let loser = s.flatMap(command(for:)).flatMap { $0.id == c.id ? nil : $0 }
        if let loser { changes[loser.id] = "" }
        changes[c.id] = s == c.standard ? nil : s?.saved ?? ""
        store(); return loser
    }
    @discardableResult func reset(_ c: Command) -> Command? { set(c, to: c.standard) }
    func resetAll() { changes = [:]; store() }
    private func store() { try? JSONEncoder().encode(changes).write(to: Shortcuts.file, options: .atomic); changed() }
}
