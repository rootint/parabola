import AppKit
import WebKit

/// Runs Safari web extensions from the apps installed on this Mac, using WebKit's own extension engine.
final class Extensions: NSObject, ObservableObject, WKWebExtensionControllerDelegate {
    static let shared = Extensions()

    struct Item: Identifiable {
        let id: String, app: String, source: WKWebExtension?
        var context: WKWebExtensionContext?, error: String?
        var name: String { source?.displayName ?? app }
    }

    @Published private(set) var items: [Item] = []
    let controller = WKWebExtensionController(configuration: .default())
    /// The window in front.
    private(set) weak var browser: Browser?
    private var windows: [Browser] = []
    func opened(_ b: Browser) { windows.append(b); controller.didOpenWindow(b) }
    func closed(_ b: Browser) { windows.removeAll { $0 === b }; controller.didCloseWindow(b); if browser === b || browser == nil { focused(Browser.main) } }
    func focused(_ b: Browser) { browser = b; if !windows.isEmpty { controller.didFocusWindow(b) } }
    var anchor: () -> NSView? = { nil }          // where popups point

    /// Extensions tell Safari from Chrome by this address. With WebKit's own "webkit-extension", uBlock took Parabola for Chrome,
    /// added rules that WebKit can't keep, and so had all its rules compiled again at every launch: 10 seconds and over 1 GB.
    static let scheme = "safari-web-extension"

    private static let startOn = ["net.raymondhill.uBlock-Origin-Lite.Extension", "app.jeurissen.auto-hd-fps-for-youtube.Extension"]
    private var on: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "extensionsOn") ?? Extensions.startOn) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: "extensionsOn") }
    }
    func isOn(_ i: Item) -> Bool { on.contains(i.id) }
    var running: [WKWebExtensionContext] { items.compactMap(\.context) }

    /// Finishes before the first page opens, so blocking applies from the start.
    func start(_ browser: Browser) async {
        self.browser = browser; windows.append(browser)
        controller.delegate = self
        WKWebExtension.MatchPattern.registerCustomURLScheme(Extensions.scheme)
        await scan()
    }

    /// Picks up extensions installed or removed since last time.
    func scan() async {
        var found: [Item] = []
        for (id, app, bundle) in Extensions.installed() {
            if let old = items.first(where: { $0.id == id }), old.source != nil { found.append(old); continue }
            do { found.append(Item(id: id, app: app, source: try await WKWebExtension(appExtensionBundle: bundle))) }
            catch { found.append(Item(id: id, app: app, source: nil, error: error.localizedDescription)) }
        }
        for gone in items where !found.contains(where: { $0.id == gone.id }) { if let c = gone.context { try? controller.unload(c) } }
        items = found
        for i in items where isOn(i) && i.context == nil { load(i.id) }
    }

    private static func installed() -> [(String, String, Bundle)] {
        let fm = FileManager.default
        let folders = [URL(filePath: "/Applications"), fm.homeDirectoryForCurrentUser.appending(path: "Applications")]
        let list = { (u: URL) in (try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? [] }
        return folders.flatMap(list).filter { $0.pathExtension == "app" }.flatMap { app in
            list(app.appending(path: "Contents/PlugIns")).filter { $0.pathExtension == "appex" }.compactMap { url in
                guard let b = Bundle(url: url), let id = b.bundleIdentifier, let e = b.infoDictionary?["NSExtension"] as? [String: Any],
                      e["NSExtensionPointIdentifier"] as? String == "com.apple.Safari.web-extension" else { return nil }
                return (id, app.deletingPathExtension().lastPathComponent, b)
            }
        }.sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    func set(_ id: String, on enable: Bool) {
        if enable { on.insert(id); load(id) } else {
            on.remove(id)
            guard let i = items.firstIndex(where: { $0.id == id }), let c = items[i].context else { return }
            do { try controller.unload(c); items[i].context = nil } catch { items[i].error = error.localizedDescription }
        }
    }

    private func load(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }), let source = items[i].source, items[i].context == nil else { return }
        let c = WKWebExtensionContext(for: source)
        // Fixed names, so an extension finds its saved settings again next time.
        c.uniqueIdentifier = id
        c.baseURL = URL(string: Extensions.scheme + "://" + id.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined() + "/")!
        c.isInspectable = true
        // In private windows only blockers run.
        c.hasAccessToPrivateData = source.requestedPermissions.contains(.declarativeNetRequest)
        // Turning an extension on accepts what it lists up front; Settings shows that. Anything extra is asked for.
        for p in source.requestedPermissions { c.setPermissionStatus(.grantedExplicitly, for: p) }
        for m in source.allRequestedMatchPatterns { c.setPermissionStatus(.grantedExplicitly, for: m) }
        do { try controller.load(c); items[i].context = c; items[i].error = nil } catch { items[i].error = error.localizedDescription }
    }

    /// An extension's own pages, such as its settings, need its own configuration.
    func configuration(for url: URL) -> WKWebViewConfiguration? {
        url.scheme == Extensions.scheme ? controller.extensionContext(for: url)?.webViewConfiguration : nil
    }

    func handles(_ e: NSEvent) -> Bool { running.contains { $0.webExtension.hasCommands && $0.performCommand(for: e) } }

    func menu(manage: Selector, target: AnyObject) -> NSMenu {
        let m = NSMenu()
        for c in running {
            let a = c.action(for: browser?.selected)
            let badge = a?.badgeText ?? ""
            let i = m.addItem(withTitle: (c.webExtension.displayName ?? "Extension") + (badge.isEmpty ? "" : "  (\(badge))"), action: #selector(pressed(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = c
            let icon = (a?.icon(for: NSSize(width: 16, height: 16)) ?? c.webExtension.icon(for: NSSize(width: 16, height: 16)))?.copy() as? NSImage
            icon?.size = NSSize(width: 16, height: 16); i.image = icon
        }
        if !running.isEmpty { m.addItem(.separator()) }
        m.addItem(withTitle: "Manage Extensions…", action: manage, keyEquivalent: "").target = target
        return m
    }
    @objc private func pressed(_ i: NSMenuItem) { (i.representedObject as? WKWebExtensionContext)?.performAction(for: browser?.selected) }

    // MARK: Requests from extensions

    private struct Refused: LocalizedError { let errorDescription: String? }

    func webExtensionController(_ c: WKWebExtensionController, openWindowsFor x: WKWebExtensionContext) -> [any WKWebExtensionWindow] {
        // The one in front comes first.
        let list = windows.filter { $0.kind != .secret || x.hasAccessToPrivateData }
        return list.filter { $0 === browser } + list.filter { $0 !== browser }
    }
    func webExtensionController(_ c: WKWebExtensionController, focusedWindowFor x: WKWebExtensionContext) -> (any WKWebExtensionWindow)? { browser?.kind != .secret || x.hasAccessToPrivateData ? browser : nil }

    func webExtensionController(_ c: WKWebExtensionController, openNewTabUsing n: WKWebExtension.TabConfiguration, for x: WKWebExtensionContext, completionHandler done: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void) {
        done(browser?.open(n.url ?? URL(string: "about:blank")!, background: !n.shouldBeActive), nil)
    }
    func webExtensionController(_ c: WKWebExtensionController, openNewWindowUsing n: WKWebExtension.WindowConfiguration, for x: WKWebExtensionContext, completionHandler done: @escaping ((any WKWebExtensionWindow)?, (any Error)?) -> Void) {
        n.tabURLs.forEach { browser?.open($0) }        // one window, so these become tabs
        done(browser, nil)
    }
    func webExtensionController(_ c: WKWebExtensionController, openOptionsPageFor x: WKWebExtensionContext, completionHandler done: @escaping ((any Error)?) -> Void) {
        openOptions(x); done(nil)
    }
    func openOptions(_ x: WKWebExtensionContext) { if let u = x.optionsPageURL { Browser.main.window?.makeKeyAndOrderFront(nil); Browser.main.open(u) } }

    func webExtensionController(_ c: WKWebExtensionController, presentActionPopup a: WKWebExtension.Action, for x: WKWebExtensionContext, completionHandler done: @escaping ((any Error)?) -> Void) {
        guard let p = a.popupPopover, let v = anchor() else { return done(Refused(errorDescription: "No window")) }
        p.show(relativeTo: v.bounds.width > 100 ? NSRect(x: 0, y: v.isFlipped ? 0 : v.bounds.height - 1, width: 40, height: 1) : v.bounds, of: v, preferredEdge: v.isFlipped ? .maxY : .minY)
        done(nil)
    }

    private func ask(_ x: WKWebExtensionContext, _ what: [String], _ done: @escaping (Bool) -> Void) {
        guard let w = browser?.window else { return done(false) }
        let a = NSAlert()
        a.messageText = "Allow “\(x.webExtension.displayName ?? "this extension")” more access?"
        a.informativeText = what.sorted().joined(separator: "\n")
        a.addButton(withTitle: "Allow"); a.addButton(withTitle: "Don’t Allow")
        a.beginSheetModal(for: w) { done($0 == .alertFirstButtonReturn) }
    }
    func webExtensionController(_ c: WKWebExtensionController, promptForPermissions p: Set<WKWebExtension.Permission>, in t: (any WKWebExtensionTab)?, for x: WKWebExtensionContext, completionHandler done: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void) {
        ask(x, p.map(\.rawValue)) { done($0 ? p : [], nil) }
    }
    func webExtensionController(_ c: WKWebExtensionController, promptForPermissionToAccess u: Set<URL>, in t: (any WKWebExtensionTab)?, for x: WKWebExtensionContext, completionHandler done: @escaping (Set<URL>, Date?) -> Void) {
        ask(x, Array(Set(u.map(\.shortHost)))) { done($0 ? u : [], nil) }
    }
    func webExtensionController(_ c: WKWebExtensionController, promptForPermissionMatchPatterns p: Set<WKWebExtension.MatchPattern>, in t: (any WKWebExtensionTab)?, for x: WKWebExtensionContext, completionHandler done: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void) {
        ask(x, p.map(\.string)) { done($0 ? p : [], nil) }
    }
}

// MARK: How extensions see tabs and the window

extension Tab: WKWebExtensionTab {
    func window(for x: WKWebExtensionContext) -> (any WKWebExtensionWindow)? { browser }
    func indexInWindow(for x: WKWebExtensionContext) -> Int { browser.flatMap { b in (b.everywhere + b.loose).firstIndex { $0 === self } } ?? NSNotFound }
    func webView(for x: WKWebExtensionContext) -> WKWebView? { url.scheme == "parabola" ? nil : webView }
    func title(for x: WKWebExtensionContext) -> String? { title }
    func url(for x: WKWebExtensionContext) -> URL? { url }
    func isPinned(for x: WKWebExtensionContext) -> Bool { pinned }
    func isSelected(for x: WKWebExtensionContext) -> Bool { browser?.selected === self }
    func isLoadingComplete(for x: WKWebExtensionContext) -> Bool { !(webView?.isLoading ?? false) }
    func loadURL(_ u: URL, for x: WKWebExtensionContext, completionHandler done: @escaping ((any Error)?) -> Void) {
        if let browser { load(delegate: browser).load(URLRequest(url: u)) }; done(nil)
    }
    func reload(fromOrigin: Bool, for x: WKWebExtensionContext, completionHandler done: @escaping ((any Error)?) -> Void) { if fromOrigin { webView?.reloadFromOrigin() } else { webView?.reload() }; done(nil) }
    func goBack(for x: WKWebExtensionContext, completionHandler done: @escaping ((any Error)?) -> Void) { webView?.goBack(); done(nil) }
    func goForward(for x: WKWebExtensionContext, completionHandler done: @escaping ((any Error)?) -> Void) { webView?.goForward(); done(nil) }
    func activate(for x: WKWebExtensionContext, completionHandler done: @escaping ((any Error)?) -> Void) { browser?.select(self); done(nil) }
    func close(for x: WKWebExtensionContext, completionHandler done: @escaping ((any Error)?) -> Void) { browser?.close(self); done(nil) }
}

extension Browser: WKWebExtensionWindow {
    func tabs(for x: WKWebExtensionContext) -> [any WKWebExtensionTab] { everywhere + loose }
    func activeTab(for x: WKWebExtensionContext) -> (any WKWebExtensionTab)? { selected }
    func windowType(for x: WKWebExtensionContext) -> WKWebExtension.WindowType { .normal }
    func windowState(for x: WKWebExtensionContext) -> WKWebExtension.WindowState {
        window?.isMiniaturized == true ? .minimized : window?.styleMask.contains(.fullScreen) == true ? .fullscreen : .normal
    }
    func isPrivate(for x: WKWebExtensionContext) -> Bool { kind == .secret }
    func frame(for x: WKWebExtensionContext) -> CGRect { window?.frame ?? .null }
    func screenFrame(for x: WKWebExtensionContext) -> CGRect { window?.screen?.frame ?? .null }
    func focus(for x: WKWebExtensionContext, completionHandler done: @escaping ((any Error)?) -> Void) { window?.makeKeyAndOrderFront(nil); done(nil) }
}
