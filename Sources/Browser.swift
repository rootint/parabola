import AppKit
import WebKit

/// A named set of pins and tabs with its own place in the sidebar.
final class Space {
    let id: UUID
    var name: String, icon: String
    fileprivate(set) var pins: [Tab] = [], tabs: [Tab] = []
    fileprivate(set) var last: UUID?          // what to show on coming back; may be a favorite
    var all: [Tab] { pins + tabs }
    init(id: UUID = UUID(), name: String, icon: String) { self.id = id; self.name = name; self.icon = icon }
}

/// The model: favorites, and spaces with pins and tabs. Views only display it and call back into it.
final class Browser: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    enum Place { case favorites, pins, tabs }
    /// The main window has the spaces and is saved. Others only have tabs; a private one also starts signed out and leaves nothing behind.
    enum Kind { case main, plain, secret }
    let kind: Kind
    private(set) static weak var main: Browser!
    /// Cookies and everything else sites store.
    var data: WKWebsiteDataStore { privateData ?? .default() }
    private var privateData: WKWebsiteDataStore?
    private(set) lazy var sites = kind == .secret ? Sites(saved: false) : Sites.shared
    init(_ kind: Kind = .main) {
        self.kind = kind
        spaces = [kind == .main ? Space(name: "Space 1", icon: "airplane") : kind == .plain ? Space(name: "This Window", icon: "macwindow") : Space(name: "Private", icon: "hand.raised.fill")]
        super.init()
        if kind == .main { Browser.main = self }
        if kind == .secret { privateData = .nonPersistent() }
    }
    private(set) var favorites: [Tab] = []
    private(set) var spaces: [Space]
    private(set) lazy var space = spaces[0]
    var pins: [Tab] { space.pins }
    var tabs: [Tab] { space.tabs }
    private(set) var selected: Tab?
    private var closed: [SavedTab] = []
    private var recent: [UUID] = []
    var sidebarWidth: Double = 212
    weak var window: NSWindow?
    /// The page that last asked to open another app. See openApp.
    var refused: (view: ObjectIdentifier, page: URL?)?
    private var extensions: WKWebExtensionController { Extensions.shared.controller }
    var listChanged: () -> Void = {}
    var moved: (Tab) -> Void = { _ in }          // like listChanged, but worth animating
    var tabChanged: (Tab) -> Void = { _ in }
    var selectionChanged: () -> Void = {}
    var spaceChanged: () -> Void = {}
    /// What the sidebar shows now, in order.
    var all: [Tab] { favorites + space.all }
    var everywhere: [Tab] { favorites + spaces.flatMap(\.all) }
    /// Tabs shown in little windows and peeks. They aren't in the sidebar and aren't saved.
    private(set) var loose: [Tab] = []
    private var known: [Tab] { everywhere + loose }
    func isLoose(_ t: Tab) -> Bool { loose.contains { $0 === t } }
    var peeked: () -> Void = {}
    var showLoose: (Tab, NSSize?) -> Void = { _, _ in }, closeLoose: (Tab) -> Void = { _ in }

    // MARK: Saving

    /// Fills the sidebar and returns the tab to show, without loading it yet.
    func restore() -> Tab? {
        let (saved, trouble) = Store.shared.load()
        problem = trouble
        if let saved {
            if let list = saved.spaces, !list.isEmpty {
                spaces = list.map { let s = Space(id: $0.id, name: $0.name, icon: $0.icon); s.last = $0.last; return s }
                space = spaces.first { $0.id == saved.space } ?? spaces[0]
            }
            for s in saved.tabs {
                guard let t = make(s) else { continue }
                let home = spaces.first { $0.id == s.space } ?? space
                if t.favorite { favorites.append(t) } else if t.pinned { home.pins.append(t) } else { home.tabs.append(t) }
            }
            sidebarWidth = saved.sidebarWidth
            closed = saved.closed ?? []; recent = saved.recent ?? []
        } else {
            for (name, link) in [("YouTube", "https://www.youtube.com/"), ("GitHub", "https://github.com/"),
                                 ("Hacker News", "https://news.ycombinator.com/"), ("Wikipedia", "https://en.wikipedia.org/wiki/Main_Page")] {
                space.pins.append(adopt(Tab(url: URL(string: link)!, title: name, pinned: true)))
            }
            space.tabs.append(adopt(Tab(url: URL(string: "https://www.apple.com/mac/")!, title: "Mac")))
        }
        // One request per site, however many tabs it has.
        for (_, list) in Dictionary(grouping: everywhere.filter { $0.icon == nil }, by: \.url.shortHost) {
            if let u = URL(string: "/favicon.ico", relativeTo: list[0].url)?.absoluteURL { Favicons.fetch(u, for: list[0].url) { i in list.forEach { $0.icon = i; self.tabChanged($0) } } }
        }
        listChanged()
        restored = true
        Store.shared.forgetSessions(except: Set(everywhere.map(\.id) + closed.map(\.id)))
        let first = all.first { $0.id == saved?.selected } ?? tabs.first ?? pins.first
        first?.visited = first?.url          // reopening the app isn't a visit
        return first
    }

    /// What went wrong with the saved file at the start, for the user to read.
    private(set) var problem: String?
    private var restored = false, saving = false
    private var wandered: Set<UUID> = []         // tabs whose back and forward pages changed since the last save
    /// Pages open in other windows. After a crash, Restore Last Closed Tab brings them back.
    var elsewhere: () -> [SavedTab] = { [] }

    /// Call after any change. Everything within half a second is written together, off the main thread.
    func save() {
        if kind == .plain { return Browser.main.save() }         // see elsewhere
        guard kind == .main, restored, !saving else { return }
        saving = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.saveNow() }
    }
    func saveNow(wait: Bool = false) {
        guard kind == .main, restored else { return }
        saving = false
        if wait { wandered.formUnion(everywhere.filter { $0.webView != nil }.map(\.id)) }
        let state = SavedState(tabs: everywhere.map(saved), selected: selected?.id, sidebarWidth: sidebarWidth,
                               spaces: spaces.map { SavedSpace(id: $0.id, name: $0.name, icon: $0.icon, last: $0.last) }, space: space.id,
                               closed: closed.suffix(100) + elsewhere(), recent: Array(recent.prefix(100)))
        var sessions: [UUID: (url: String, state: Data)] = [:]
        for t in everywhere where wandered.contains(t.id) {
            if let v = t.webView, t.url.kind == "web", v.url == t.url, let d = v.interactionState as? Data, d.count < 2_000_000 { sessions[t.id] = (t.url.absoluteString, d) }
        }
        wandered = []
        Store.shared.save(state, sessions: sessions, wait: wait)
    }

    func saved(_ t: Tab) -> SavedTab { var s = t.saved; s.space = kind == .main ? home(of: t)?.id : nil; return s }
    /// Tabs from a window that closed, so they can be restored here.
    func remember(_ list: [SavedTab]) { closed += list; save() }

    private func make(_ s: SavedTab) -> Tab? {
        guard let u = URL(string: s.url) else { return nil }
        let t = adopt(Tab(id: s.id, url: u, title: s.title, pinned: s.pinned, home: s.home.flatMap(URL.init(string:))))
        t.favorite = s.favorite ?? false; t.folder = s.folder; t.stays = s.stays ?? false
        return t
    }

    private func adopt(_ t: Tab) -> Tab {
        t.browser = self
        t.onChange = { [weak self] t, what in
            self?.tabChanged(t)
            if what.contains(.URL) { self?.wandered.insert(t.id) }
            if !what.isDisjoint(with: [.URL, .title]) { self?.save() }
            // Sites like YouTube change the address without loading a page.
            if what.contains(.URL), t.webView?.isLoading == false { self?.noteVisit(t) }
            if self?.kind != .secret, what.contains(.title), let u = t.visited, u == t.webView?.url { History.shared.name(u, t.title) }
            if !what.isEmpty { self?.extensions.didChangeTabProperties(what, for: t) }
        }
        return t
    }

    private func noteVisit(_ t: Tab) {
        guard kind != .secret, let u = t.webView?.url, ["http", "https"].contains(u.scheme), u != t.visited else { return }
        t.visited = u
        History.shared.visit(u)
        // Some pages never announce a new title, so look again once things have settled.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak t] in
            if let v = t?.webView, v.url == u, let title = v.title, !title.isEmpty { History.shared.name(u, title) }
        }
    }

    // MARK: Tabs

    func select(_ t: Tab?) {
        if let t, isLoose(t) { return showLoose(t, nil) }
        show(t, in: t.flatMap(home(of:)) ?? space)
    }
    private func show(_ t: Tab?, in s: Space) {
        let before = selected, from = space
        if let before, before.webView != nil { wandered.insert(before.id) }       // where it was scrolled to
        before?.seen = Date(); t?.seen = Date()
        space = s; selected = t; space.last = t?.id
        if space !== from { spaceChanged() }         // first, so the slide is on its way before the page takes its time
        if let t { recent.removeAll { $0 == t.id }; recent.insert(t.id, at: 0); _ = t.load(delegate: self) }
        if let t, t !== before { extensions.didActivateTab(t, previousActiveTab: before) }
        selectionChanged()
        save()
    }

    private func insert(_ t: Tab, in s: Space? = nil) { (s ?? space).tabs.insert(t, at: 0); extensions.didOpenTab(t); listChanged() }

    @discardableResult func open(_ url: URL, background: Bool = false, in s: Space? = nil) -> Tab {
        // History and extension pages only work in the main window.
        if kind != .main, url.kind != "web" { Browser.main.window?.makeKeyAndOrderFront(nil); return Browser.main.open(url, background: background) }
        let t = adopt(Tab(url: url))
        insert(t, in: s)
        if background { _ = t.load(delegate: self); save() } else { select(t) }
        return t
    }

    func navigate(_ url: URL) {
        // See URL.kind: going from one kind of page to another takes a new tab.
        guard let t = selected, t.url.kind == url.kind else { open(url); return }
        t.load(delegate: self).load(URLRequest(url: url))
    }

    /// Closing a pin only unloads it; closing a tab removes it.
    func close(_ t: Tab) {
        if isLoose(t) { return closeLoose(t) }
        let wasSelected = t === selected
        recent.removeAll { $0 == t.id }
        if t.pinned {
            t.unload()
            if wasSelected { select(latest ?? tabs.first) }
        } else if let s = home(of: t), let i = s.tabs.firstIndex(where: { $0 === t }) {
            closed.append(saved(t))
            t.onChange = nil; t.unload()
            s.tabs.remove(at: i); extensions.didCloseTab(t, windowIsClosing: false); listChanged()
            if wasSelected { select(latest ?? (i < tabs.count ? tabs[i] : tabs.last)) }
        }
        save()
    }

    /// The tab used last, among those in this space and the favorites.
    private var latest: Tab? { byRecency(all).first { recent.contains($0.id) } }

    /// Whether a window shows it. Pages in little windows and peeks always count.
    func isOnScreen(_ t: Tab) -> Bool { t === selected || isLoose(t) }
    /// Unloads the page to save memory.
    func rest(_ t: Tab) {
        guard !isOnScreen(t), let d = t.rest() else { return }
        wandered.remove(t.id)
        if kind == .main, d.count < 2_000_000 { Store.shared.keep(t.id, at: t.url, d) }
    }
    func setStays(_ t: Tab, _ on: Bool) { t.stays = on; save() }

    func reopen() {
        guard let s = closed.popLast(), let t = make(s) else { return }
        insert(t, in: spaces.first { $0.id == s.space }); select(t)
    }

    func clearTabs() {
        let gone = tabs
        for t in tabs { closed.append(saved(t)); t.onChange = nil; t.unload() }
        let lost = selected.map { !$0.pinned } ?? false
        space.tabs = []; gone.forEach { extensions.didCloseTab($0, windowIsClosing: false) }; listChanged()
        if lost { select(nil) }
        save()
    }

    func place(of t: Tab) -> Place { t.favorite ? .favorites : t.pinned ? .pins : .tabs }

    /// `index` counts the tab itself if it's already in that list. Without one, it goes where a shortcut would put it.
    /// The space is the current one unless given.
    func move(_ id: UUID, to place: Place, at index: Int? = nil, in target: Space? = nil, animated: Bool = false) {
        guard kind == .main || place == .tabs, let t = everywhere.first(where: { $0.id == id }) else { return }
        let owner = home(of: t) ?? space, target = target ?? space
        func list(_ p: Place, _ s: Space) -> ReferenceWritableKeyPath<Browser, [Tab]> {
            let i = spaces.firstIndex { $0 === s }!
            return p == .favorites ? \.favorites : p == .pins ? \.spaces[i].pins : \.spaces[i].tabs
        }
        let from = list(self.place(of: t), owner), to = list(place, target)
        var index = index ?? (place == .tabs ? 0 : self[keyPath: to].count)
        if let i = self[keyPath: from].firstIndex(where: { $0 === t }) { self[keyPath: from].remove(at: i); if from == to && i < index { index -= 1 } }
        if place == .tabs { t.home = nil } else if !t.pinned { t.home = t.url }
        t.pinned = place != .tabs; t.favorite = place == .favorites
        self[keyPath: to].insert(t, at: min(index, self[keyPath: to].count))
        extensions.didChangeTabProperties(.pinned, for: t)
        if animated { moved(t) } else { listChanged() }
        if t === selected, target !== space { owner.last = nil; select(t) }        // the shown tab takes you along
        save()
    }

    // MARK: Little windows

    func openLoose(_ url: URL) -> Tab { let t = adopt(Tab(url: url)); addLoose(t); return t }
    private func addLoose(_ t: Tab) { loose.append(t); extensions.didOpenTab(t) }
    func dropLoose(_ t: Tab) {
        guard isLoose(t) else { return }
        loose.removeAll { $0 === t }; t.onChange = nil; t.unload()
        extensions.didCloseTab(t, windowIsClosing: false)
    }
    func peek(_ url: URL, from view: WKWebView) {
        guard let t = tab(for: view), ["http", "https"].contains(url.scheme?.lowercased()) else { return }
        if parent(of: t) != nil { t.load(delegate: self).load(URLRequest(url: url)) }        // a peek stays one card
        else if isLoose(t) { showLoose(openLoose(url), nil) }
        else {
            if let old = t.over { dropLoose(old) }
            t.over = openLoose(url)
            if t === selected { peeked() }
        }
    }
    /// The tab this one is peeked at from.
    func parent(of t: Tab) -> Tab? { everywhere.first { $0.over === t } }
    /// Turns a little window's page into a normal tab, still running.
    func keep(_ t: Tab, in s: Space) {
        guard isLoose(t) else { return }
        loose.removeAll { $0 === t }; s.tabs.insert(t, at: 0)
        listChanged(); select(t)
    }

    // MARK: Other windows

    /// Moves a tab of this window into one of the spaces. It keeps running, except that a private page has to load again there, signed in as you.
    func give(_ t: Tab, to s: Space) {
        guard kind != .main, let main = Browser.main, let i = tabs.firstIndex(where: { $0 === t }) else { return }
        if kind == .secret { let u = t.url; close(t); main.open(u, in: s) } else {
            if let o = t.over { t.over = nil; dropLoose(o) }
            let was = everywhere.firstIndex { $0 === t } ?? 0
            space.tabs.remove(at: i); listChanged()
            if t === selected { select(i < tabs.count ? tabs[i] : tabs.last) }
            t.hand(to: main); _ = main.adopt(t); s.tabs.insert(t, at: 0)
            extensions.didMoveTab(t, from: was, in: self)
            main.listChanged(); main.select(t)
        }
        main.window?.makeKeyAndOrderFront(nil)
        if tabs.isEmpty { window?.close() }
    }
    /// The window is closing.
    func shutDown() {
        if kind == .plain { Browser.main.remember(tabs.reversed().map(saved)) }
        let gone = everywhere + loose
        for t in gone { t.onChange = nil; t.over = nil; t.unload(); extensions.didCloseTab(t, windowIsClosing: true) }
        space.tabs = []; loose = []; selected = nil; closed = []; recent = []
        // Even if something still holds on to this object, nothing private is left in it.
        if privateData != nil { privateData = .nonPersistent() }
        listChanged = {}; tabChanged = { _ in }; selectionChanged = {}; spaceChanged = {}
    }

    // MARK: Spaces

    /// Nil for favorites, which belong to every space.
    func home(of t: Tab) -> Space? { t.favorite ? nil : spaces.first { s in s.pins.contains { $0 === t } || s.tabs.contains { $0 === t } } }

    /// Switches space and brings back the tab last used there.
    func go(to s: Space) {
        guard s !== space else { return }
        show((favorites + s.all).first { $0.id == s.last }, in: s)
    }
    func goToSpace(_ i: Int) { if spaces.indices.contains(i) { go(to: spaces[i]) } }
    func stepSpace(_ by: Int) { goToSpace((spaces.firstIndex { $0 === space } ?? 0) + by) }

    func addSpace() -> Space {
        let s = Space(name: "Space \(spaces.count + 1)", icon: "planet")
        spaces.append(s); listChanged(); go(to: s)
        return s
    }
    func edited(_ s: Space) { listChanged(); save() }

    /// Closes the space's tabs with it. There's always at least one space.
    func remove(_ s: Space) {
        guard spaces.count > 1, let i = spaces.firstIndex(where: { $0 === s }) else { return }
        if s === space { go(to: spaces[i == 0 ? 1 : i - 1]) }
        for t in s.tabs { closed.append(saved(t)) }
        for t in s.all { t.onChange = nil; t.unload() }
        spaces.remove(at: i)
        s.all.forEach { extensions.didCloseTab($0, windowIsClosing: false) }
        listChanged(); save()
    }

    /// Most recently used first, then the rest in sidebar order.
    var byRecency: [Tab] { byRecency(all) }
    func byRecency(_ list: [Tab]) -> [Tab] {
        let order = Dictionary(recent.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        return list.filter { order[$0.id] != nil }.sorted { order[$0.id]! < order[$1.id]! } + list.filter { order[$0.id] == nil }
    }

    func step(_ by: Int) {
        guard !all.isEmpty else { return }
        let i = all.firstIndex { $0 === selected } ?? 0
        select(all[(i + by + all.count) % all.count])
    }

    func tab(for view: WKWebView) -> Tab? { known.first { $0.webView === view } }

    // MARK: Pages

    func webView(_ view: WKWebView, didCommit navigation: WKNavigation!) {
        guard let t = tab(for: view) else { return }
        noteVisit(t); t.typing = []; t.asking = []
        Autofill.shared.host(of: view)?.fill.hide()
    }

    func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
        guard let t = tab(for: view) else { return }
        wandered.insert(t.id); save()
        view.evaluateJavaScript(Favicons.script) { link, _ in
            guard let s = link as? String, let u = URL(string: s) else { return }
            Favicons.fetch(u, for: t.url, keep: self.kind != .secret) { t.icon = $0; self.tabChanged(t) }
        }
    }

    func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let e = error as NSError
        if e.code == NSURLErrorCancelled || (e.domain == "WebKitErrorDomain" && e.code == 102) { return }   // stopped, or became a download
        tab(for: view)?.visited = e.userInfo[NSURLErrorFailingURLErrorKey] as? URL      // keeps the error page out of the history
        let text = e.localizedDescription.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        view.loadHTMLString("<meta name=color-scheme content='light dark'><body style='font:15px system-ui;display:grid;place-items:center;height:90vh'><p>\(text)</p>",
                            baseURL: e.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
    }

    /// The page crashed, or macOS needed its memory. One that isn't on screen can wait until it's opened.
    func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
        if let t = tab(for: view) { Health.shared.note(t, "crashed") }
        guard let t = tab(for: view), !isOnScreen(t) else { view.reload(); return }
        if let o = t.over { t.over = nil; dropLoose(o) }
        rest(t)
    }

    func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if action.shouldPerformDownload { return decisionHandler(.download) }
        guard let url = action.request.url else { return decisionHandler(.allow) }
        if Apps.owns(url) { openApp(url, from: view, action); return decisionHandler(.cancel) }
        if action.navigationType == .linkActivated, action.modifierFlags.intersection(Shortcut.mask) == .shift, ["http", "https"].contains(url.scheme) {
            peek(url, from: view); return decisionHandler(.cancel)          // where the script doesn't run, such as the history page
        }
        if view.url?.scheme == "parabola", url.scheme != "parabola" {
            open(url, background: action.modifierFlags.contains(.command)); return decisionHandler(.cancel)
        }
        if action.navigationType == .linkActivated, action.modifierFlags.contains(.command) {
            open(url, background: true); return decisionHandler(.cancel)
        }
        decisionHandler(.allow)
    }

    func webView(_ view: WKWebView, decidePolicyFor response: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        decisionHandler(response.canShowMIMEType ? .allow : .download)
    }

    func webView(_ view: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let t = adopt(Tab(url: action.request.url ?? URL(string: "about:blank")!))
        let v = t.load(configuration: configuration, delegate: self)
        if let from = tab(for: view), isLoose(from) {
            addLoose(t)
            showLoose(t, windowFeatures.width.flatMap { w in windowFeatures.height.map { NSSize(width: w.doubleValue, height: $0.doubleValue) } })
            return v
        }
        insert(t); select(t)
        return v
    }

    func webViewDidClose(_ view: WKWebView) { if let t = tab(for: view) { close(t) } }

    // MARK: Dialogs and downloads

    private func ask(_ view: WKWebView, _ text: String, cancel: Bool, field: NSTextField? = nil, done: @escaping (Bool) -> Void) {
        let a = NSAlert(); a.messageText = view.url?.shortHost ?? "Page"; a.informativeText = text; a.accessoryView = field
        a.addButton(withTitle: "OK"); if cancel { a.addButton(withTitle: "Cancel") }
        guard let w = view.window else { return done(false) }
        a.beginSheetModal(for: w) { done($0 == .alertFirstButtonReturn) }
    }
    func webView(_ v: WKWebView, runJavaScriptAlertPanelWithMessage m: String, initiatedByFrame f: WKFrameInfo, completionHandler done: @escaping () -> Void) { ask(v, m, cancel: false) { _ in done() } }
    func webView(_ v: WKWebView, runJavaScriptConfirmPanelWithMessage m: String, initiatedByFrame f: WKFrameInfo, completionHandler done: @escaping (Bool) -> Void) { ask(v, m, cancel: true, done: done) }
    func webView(_ v: WKWebView, runJavaScriptTextInputPanelWithPrompt m: String, defaultText: String?, initiatedByFrame f: WKFrameInfo, completionHandler done: @escaping (String?) -> Void) {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24)); field.stringValue = defaultText ?? ""
        ask(v, m, cancel: true, field: field) { done($0 ? field.stringValue : nil) }
    }
    func webView(_ v: WKWebView, runOpenPanelWith p: WKOpenPanelParameters, initiatedByFrame f: WKFrameInfo, completionHandler done: @escaping ([URL]?) -> Void) {
        let o = NSOpenPanel(); o.allowsMultipleSelection = p.allowsMultipleSelection; o.canChooseDirectories = p.allowsDirectories
        o.begin { done($0 == .OK ? o.urls : nil) }
    }

    private(set) static var downloads: [WKDownload] = []
    private func track(_ d: WKDownload) { d.delegate = self; Browser.downloads.append(d) }
    private func done(_ d: WKDownload) { Browser.downloads.removeAll { $0 === d } }
    func webView(_ v: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { track(download) }
    func webView(_ v: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { track(download) }
    func download(_ d: WKDownload, didFailWithError error: Error, resumeData: Data?) { done(d) }
    func download(_ d: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename name: String, completionHandler done: @escaping (URL?) -> Void) {
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var url = folder.appending(path: name), n = 2
        while FileManager.default.fileExists(atPath: url.path) { url = folder.appending(path: "\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)")); n += 1 }
        done(url)
    }
    func downloadDidFinish(_ d: WKDownload) { done(d); NSApp.requestUserAttention(.informationalRequest) }
}
