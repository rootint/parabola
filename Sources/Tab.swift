import AppKit
import WebKit

struct SavedTab: Codable { var id: UUID; var url: String; var title: String; var pinned: Bool; var home: String?; var favorite: Bool?; var space: UUID?; var folder: String?; var stays: Bool? }
struct SavedSpace: Codable { var id: UUID; var name: String; var icon: String; var last: UUID? }
struct SavedState: Codable { var tabs: [SavedTab]; var selected: UUID?; var sidebarWidth: Double; var spaces: [SavedSpace]?; var space: UUID?; var closed: [SavedTab]?; var recent: [UUID]? }

/// WebKit hands back keys the page didn't claim, even ones it reacted to, and macOS beeps for those. Browsers stay quiet.
final class PageView: WKWebView {
    @objc(_web_superKeyDown:) func unclaimedKey(_ e: NSEvent) {
        // In a full-screen video, Escape still has to reach WebKit's own window.
        if e.keyCode == 53, let window, !(window.contentView is PageHost) { nextResponder?.keyDown(with: e) }
    }
}

/// A tab outlives its web view: `webView` is nil until first shown, and again after `unload()`.
final class Tab: NSObject {
    let id: UUID
    var url: URL
    var title: String
    var pinned: Bool          // true for favorites too
    var favorite = false
    var visited: URL?         // the last page added to the history
    var home: URL?            // where a pin goes back to when closed
    var icon: NSImage?
    var over: Tab?            // the page peeked at on top of this one
    var seen = Date()         // when it was last on screen
    var stays = false         // never unloaded to save memory
    var typing: Set<String> = []          // frames with unsent text
    var asking: [Question] = []           // waiting for an answer about the camera or microphone
    private var parked: (state: Data?, zoom: CGFloat)?        // what an unloaded page comes back with
    var folder: String?       // the Arc folder it came from; not shown yet
    private(set) var webView: WKWebView?
    private(set) var holder: NSView?      // the web view lives in its own box so the Web Inspector can dock beside it
    private var watchers: [NSKeyValueObservation] = []
    var onChange: ((Tab, WKWebExtension.TabChangedProperties) -> Void)?
    weak var browser: Browser?

    init(id: UUID = UUID(), url: URL, title: String? = nil, pinned: Bool = false, home: URL? = nil) {
        // Extension pages saved before Extensions.scheme changed.
        let url = url.scheme == "webkit-extension" ? URL(string: Extensions.scheme + url.absoluteString.dropFirst("webkit-extension".count)) ?? url : url
        self.id = id; self.url = url; self.title = title ?? url.shortHost; self.pinned = pinned
        self.home = home ?? (pinned ? url : nil)
        super.init()
        icon = url.scheme == "parabola" ? symbol("clock", 13) : Favicons.cached(url)
    }

    func load(configuration: WKWebViewConfiguration? = nil, delegate: Browser) -> WKWebView {
        if let webView { return webView }
        let view = PageView(frame: .zero, configuration: configuration ?? Extensions.shared.configuration(for: url) ?? History.shared.configuration(for: url) ?? Tab.makeConfiguration(delegate.data))
        view.allowsBackForwardNavigationGestures = true
        view.allowsMagnification = true
        view.isInspectable = true
        view.navigationDelegate = delegate
        view.uiDelegate = delegate
        webView = view
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        view.frame = box.bounds; view.autoresizingMask = [.width, .height]; box.addSubview(view)
        holder = box
        watchers = [
            view.observe(\.title) { [weak self] v, _ in
                guard let self, let t = v.title, !t.isEmpty else { return }
                self.title = t; self.onChange?(self, .title)
            },
            view.observe(\.url) { [weak self] v, _ in
                guard let self, let u = v.url, u.absoluteString != "about:blank" else { return }
                self.url = u; self.onChange?(self, .URL)
            },
            view.observe(\.isLoading) { [weak self] _, _ in self.map { $0.onChange?($0, .loading) } },
            view.observe(\.canGoBack) { [weak self] _, _ in self.map { $0.onChange?($0, []) } },
            view.observe(\.canGoForward) { [weak self] _, _ in self.map { $0.onChange?($0, []) } },
        ]
        // A popup's configuration comes from WebKit, which loads the page itself.
        if configuration == nil { 
            if url.isFileURL { view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent()) } else {
                // Comes back with its back and forward pages, if they were saved.
                if let s = parked?.state ?? (delegate.kind == .main && url.kind == "web" ? Store.shared.session(id, at: url) : nil) { view.interactionState = s }
                if view.url == nil { view.load(URLRequest(url: url)) }
                if let z = parked?.zoom { view.pageZoom = z }
            }
            parked = nil
        }
        return view
    }

    /// WebKit has no public way to open its inspector, so this uses a private one and does nothing if it ever goes away.
    func inspector(_ action: String) {
        let get = NSSelectorFromString("_inspector"), act = NSSelectorFromString(action)
        guard let webView, webView.responds(to: get), let i = webView.perform(get)?.takeUnretainedValue() as? NSObject, i.responds(to: act) else { return NSSound.beep() }
        if action == "show", i.responds(to: NSSelectorFromString("isVisible")), i.value(forKey: "isVisible") as? Bool == true { i.perform(NSSelectorFromString("close")) } else { i.perform(act) }
    }

    /// Another window takes over the running page.
    func hand(to b: Browser) { holder?.removeFromSuperview(); webView?.navigationDelegate = b; webView?.uiDelegate = b }

    /// Gives the page's memory back. The tab stays as it is, and the page returns with its back and forward pages.
    func rest() -> Data? {
        guard let v = webView else { return nil }
        let state = url.kind == "web" && v.url == url ? v.interactionState as? Data : nil
        parked = (state, v.pageZoom)
        drop(); onChange?(self, [])
        return state
    }
    private func drop() {
        watchers = []; typing = []; asking = []
        webView?.stopLoading()
        holder?.removeFromSuperview()
        webView = nil; holder = nil
    }

    func unload() {
        if let o = over { over = nil; browser?.dropLoose(o) }
        drop(); parked = nil
        if pinned, let home, url != home { url = home; if browser?.kind == .main { Store.shared.forget(id) } }
        onChange?(self, [])
    }

    static func makeConfiguration(_ data: WKWebsiteDataStore) -> WKWebViewConfiguration {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = data
        c.applicationNameForUserAgent = "Version/27.2 Safari/605.1.15"   // sites serve odd pages to unknown browsers
        c.webExtensionController = Extensions.shared.controller
        c.userContentController = Scripts.shared.content
        c.preferences.isElementFullscreenEnabled = true
        c.preferences.setValue(true, forKey: "developerExtrasEnabled")   // "Inspect Element" in the page menu
        Tab.smooth(c.preferences, UserDefaults.standard.bool(forKey: Tab.smoothPages))
        return c
    }

    static let smoothPages = "smoothPages"
    /// WebKit draws page animations about 60 times a second, also on a 120 Hz screen, unless this private setting is off.
    /// It counts for pages made afterwards.
    static func smooth(_ p: WKPreferences, _ on: Bool) {
        let list = NSSelectorFromString("_features"), key = NSSelectorFromString("key"), set = NSSelectorFromString("_setEnabled:forFeature:")
        guard on, WKPreferences.responds(to: list), p.responds(to: set),
              let f = (WKPreferences.perform(list)?.takeUnretainedValue() as? [NSObject])?.first(where: { $0.responds(to: key) && $0.perform(key)?.takeUnretainedValue() as? String == "PreferPageRenderingUpdatesNear60FPSEnabled" }) else { return }
        unsafeBitCast(p.method(for: set), to: (@convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void).self)(p, set, false, f)
    }

    var saved: SavedTab { SavedTab(id: id, url: url.absoluteString, title: title, pinned: pinned, home: home?.absoluteString, favorite: favorite, folder: folder, stays: stays ? true : nil) }
}

extension URL {
    var shortHost: String {
        guard let h = host(percentEncoded: false) else { return absoluteString }
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }

    /// The front page of this address's site.
    var site: URL? {
        var c = URLComponents(url: self, resolvingAgainstBaseURL: false)
        c?.path = "/"; c?.query = nil; c?.fragment = nil; c?.user = nil; c?.password = nil
        return c?.url
    }
    /// Pages of Parabola itself and of extensions need web views set up differently from websites.
    var kind: String { [Extensions.scheme, "parabola"].contains(scheme) ? scheme! : "web" }

    /// Turns what was typed into an address, or a search if it doesn't look like one.
    static func typed(_ text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : address(t) ?? search(t)
    }
    static func address(_ t: String) -> URL? {
        if t.contains("://") || t.hasPrefix("about:"), let u = URL(string: t) { return u }
        if !t.contains(" ") {
            let isLocal = t.hasPrefix("localhost") || t.hasPrefix("127.0.0.1")
            if isLocal || t.contains("."), let u = URL(string: (isLocal ? "http://" : "https://") + t), u.host() != nil { return u }
        }
        return nil
    }
    static func search(_ t: String) -> URL {
        var c = URLComponents(string: "https://www.google.com/search")!
        c.queryItems = [URLQueryItem(name: "q", value: t)]
        return c.url!
    }
}

enum Files {
    static let folder: URL = {
        let f = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Parabola")
        try? FileManager.default.createDirectory(at: f.appending(path: "Icons"), withIntermediateDirectories: true)
        return f
    }()
    static var state: URL { folder.appending(path: "state.json") }
}

enum Favicons {
    private static var memory: [String: NSImage] = [:]
    private static func file(_ host: String) -> URL { Files.folder.appending(path: "Icons").appending(path: host.replacingOccurrences(of: "/", with: "_")) }

    static func cached(_ url: URL) -> NSImage? {
        let host = url.shortHost
        if let i = memory[host] { return i }
        guard let i = NSImage(contentsOf: file(host)), i.isValid else { return nil }
        memory[host] = i; return i
    }

    private static let quiet = URLSession(configuration: .ephemeral)
    /// With `keep` off, nothing about the site is left on disk or in memory.
    static func fetch(_ link: URL, for page: URL, keep: Bool = true, done: @escaping (NSImage) -> Void) {
        guard ["http", "https"].contains(link.scheme) else { return }
        (keep ? URLSession.shared : quiet).dataTask(with: link) { data, response, _ in
            guard let data, (response as? HTTPURLResponse)?.statusCode == 200, let image = NSImage(data: data), image.isValid else { return }
            if keep { try? data.write(to: file(page.shortHost)) }
            DispatchQueue.main.async { if keep { memory[page.shortHost] = image }; done(image) }
        }.resume()
    }

    /// Picks the page's best declared icon, falling back to /favicon.ico.
    static let script = """
    (() => { const l = [...document.querySelectorAll('link[rel~="icon"]')].filter(x => x.href);
      const size = x => parseInt((x.getAttribute('sizes') || '0').split('x')[0]) || 0;
      l.sort((a, b) => Math.abs(size(a) - 32) - Math.abs(size(b) - 32));
      return l.length ? l[0].href : location.origin + '/favicon.ico'; })()
    """
}
