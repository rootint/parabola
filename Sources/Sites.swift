import AppKit
import AVFoundation
import WebKit

/// Which websites may use the camera and microphone. A private window has its own list, which is never saved.
final class Sites {
    enum Device: String, CaseIterable {
        case camera, microphone
        var name: String { rawValue.capitalized }
        /// macOS has a switch of its own for the whole app.
        var isOffInMacOS: Bool { [.denied, .restricted].contains(AVCaptureDevice.authorizationStatus(for: self == .camera ? .video : .audio)) }
    }
    static let shared = Sites(saved: true)
    private let saved: Bool
    private var all: [String: [String: Bool]]
    init(saved: Bool) { self.saved = saved; all = saved ? UserDefaults.standard.dictionary(forKey: "sites") as? [String: [String: Bool]] ?? [:] : [:] }

    /// "https://meet.google.com", or nil for anything that isn't a website.
    static func key(_ u: URL) -> String? {
        guard let s = u.scheme, ["http", "https"].contains(s), let h = u.host(), !h.isEmpty else { return nil }
        return "\(s)://\(h)" + (u.port.map { ":\($0)" } ?? "")
    }
    /// nil until the site has asked and you've answered.
    subscript(site: String, d: Device) -> Bool? {
        get { all[site]?[d.rawValue] }
        set { all[site, default: [:]][d.rawValue] = newValue; if saved { UserDefaults.standard.set(all, forKey: "sites") } }
    }
}

/// A page waiting to hear whether it may use the camera or microphone. If it goes away first, the answer is no.
final class Question {
    let site: String, devices: [Sites.Device]
    private var reply: ((WKPermissionDecision) -> Void)?
    init(_ site: String, _ devices: [Sites.Device], _ reply: @escaping (WKPermissionDecision) -> Void) { self.site = site; self.devices = devices; self.reply = reply }
    deinit { reply?(.deny) }
    func open(_ s: Sites) -> [Sites.Device] { devices.filter { s[site, $0] == nil } }
    /// Answers the page if that's already decided.
    func settle(_ s: Sites) -> Bool {
        let known = devices.map { s[site, $0] }
        guard known.contains(false) || !known.contains(nil) else { return false }
        reply?(known.contains(false) ? .deny : .grant); reply = nil
        return true
    }
}

extension Browser {
    func webView(_ v: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame f: WKFrameInfo, type: WKMediaCaptureType, decisionHandler reply: @escaping (WKPermissionDecision) -> Void) {
        // The answer belongs to the website in the address bar, also when a page inside it asks.
        guard let t = tab(for: v), let site = v.url.flatMap(Sites.key) else { return reply(.deny) }
        t.asking.append(Question(site, type == .camera ? [.camera] : type == .microphone ? [.microphone] : [.camera, .microphone], reply))
        settle(t)
    }
    private func settle(_ t: Tab) { t.asking.removeAll { $0.settle(sites) }; tabChanged(t) }

    func allow(_ site: String, _ devices: [Sites.Device], _ yes: Bool) {
        devices.forEach { sites[site, $0] = yes }
        for t in everywhere + loose where t.webView?.url.flatMap(Sites.key) == site {
            settle(t)
            // Only what's running: stopping also cancels a question the page still waits on.
            guard !yes, let v = t.webView else { continue }
            if devices.contains(.camera), v.cameraCaptureState != .none { v.setCameraCaptureState(.none) }
            if devices.contains(.microphone), v.microphoneCaptureState != .none { v.setMicrophoneCaptureState(.none) }
        }
    }

    /// Clears what one website stored, then loads its page again.
    func clearCache(of t: Tab) {
        guard let v = t.webView, let host = v.url?.host() else { return }
        let types: Set = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache]
        let store = v.configuration.websiteDataStore
        store.fetchDataRecords(ofTypes: types) { list in
            store.removeData(ofTypes: types, for: list.filter { host == $0.displayName || host.hasSuffix("." + $0.displayName) }) { v.reloadFromOrigin() }
        }
    }
    func clearCookies(of t: Tab) {
        guard let v = t.webView, let host = v.url?.host() else { return }
        let store = v.configuration.websiteDataStore.httpCookieStore
        store.getAllCookies { list in
            let group = DispatchGroup()
            for c in list where c.domain == host || c.domain.hasPrefix(".") && ("." + host).hasSuffix(c.domain) { group.enter(); store.delete(c) { group.leave() } }
            group.notify(queue: .main) { v.reload() }
        }
    }
}

/// "wants to use your camera", in the page's top right corner. Like the password card, it only shows with its own tab.
final class AskCard: FlippedView {
    private let icon = NSImageView(), title = label("", .systemFont(ofSize: 13, weight: .semibold), Style.bright), detail = label("", .systemFont(ofSize: 13), Style.dim)
    private weak var tab: Tab?
    private var site = "", devices: [Sites.Device] = []
    private lazy var buttons = ["Block", "Allow"].enumerated().map { i, t in
        let b = NSButton(title: t, target: self, action: #selector(press(_:))); b.bezelStyle = .rounded; b.refusesFirstResponder = true; b.tag = i
        if i == 1 { b.bezelColor = .controlAccentColor }
        return b
    }
    override init(frame: NSRect) {
        super.init(frame: frame); dress(self, radius: 12); isHidden = true
        icon.contentTintColor = Style.title; title.lineBreakMode = .byTruncatingHead       // the end of a long address is the part that counts
        ([icon, title, detail] + buttons).forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func mouseDown(with event: NSEvent) {}
    func place(in page: NSRect) {
        let w: CGFloat = 340
        frame = NSRect(x: page.maxX - w - 16, y: page.minY + 16, width: w, height: 112)
        icon.frame = NSRect(x: 14, y: 17, width: 24, height: 20)
        title.frame = NSRect(x: 44, y: 16, width: w - 60, height: 17); detail.frame = NSRect(x: 44, y: 37, width: w - 60, height: 17)
        for (i, b) in buttons.enumerated() { b.frame = NSRect(x: w - 12 - CGFloat(2 - i) * 84 + 4, y: 70, width: 80, height: 28) }
    }
    func show(_ t: Tab?) {
        guard let t, let b = t.browser, let q = t.asking.first else { tab = nil; isHidden = true; return }
        tab = t; site = q.site; devices = q.open(b.sites)
        title.stringValue = URL(string: site)?.shortHost ?? site
        detail.stringValue = "wants to use your " + devices.map(\.rawValue).joined(separator: " and ")
        icon.image = symbol(devices.contains(.camera) ? "video.fill" : "mic.fill", 14)
        isHidden = false
    }
    @objc private func press(_ b: NSButton) { if let t = tab { t.browser?.allow(site, devices, b.tag == 1) } }
}

/// What the address bar's button opens: what the site may use, and whether the connection is secure. Sizes are from Arc.
final class SitePanel: FlippedView {
    private let browser: Browser, tab: Tab, site: String
    private var rows: [(Sites.Device, SettingRow)] = []
    var close: () -> Void = {}

    init?(_ browser: Browser, _ tab: Tab) {
        guard let v = tab.webView, let u = v.url, let site = Sites.key(u) else { return nil }
        self.browser = browser; self.tab = tab; self.site = site
        super.init(frame: NSRect(x: 0, y: 0, width: 236, height: 0))
        var y: CGFloat = 10
        let devices = Sites.Device.allCases.filter { d in browser.sites[site, d] != nil || tab.asking.contains { $0.devices.contains(d) } }
        if !devices.isEmpty {
            let head = label("Settings", .systemFont(ofSize: 14, weight: .semibold), Style.title)
            head.frame = NSRect(x: 8, y: y, width: 200, height: 18); addSubview(head); y += 27.5
            for d in devices {
                let r = SettingRow(d.name) { [unowned self] in press(d) }
                r.frame = NSRect(x: 6, y: y - 4, width: 224, height: 40); addSubview(r); rows.append((d, r)); y += 43
            }
            y += 5
            let line = NSView(frame: NSRect(x: 10, y: y, width: 216, height: 1)); line.wantsLayer = true; line.layer?.backgroundColor = Style.separator.cgColor
            addSubview(line); y += 10.5
        }
        // The popover's corners are 20 pt and the gap is 10, so 10 makes the two curves run parallel.
        let secure = u.scheme == "https" && v.hasOnlySecureContent
        let pill = NSView(), lock = NSImageView(), text = label(secure ? "Secure" : "Not Secure", .systemFont(ofSize: 14, weight: .semibold), Style.title)
        let w = ceil(text.intrinsicContentSize.width)
        pill.wantsLayer = true; pill.layer?.cornerRadius = 10; pill.layer?.cornerCurve = .continuous; pill.layer?.backgroundColor = Style.hover.cgColor
        lock.image = symbol(secure ? "lock.fill" : "lock.slash.fill", 13); lock.contentTintColor = Style.title; lock.imageScaling = .scaleNone
        pill.frame = NSRect(x: 10, y: y, width: w + 38, height: 32); lock.frame = NSRect(x: 7, y: 7, width: 18, height: 18); text.frame = NSRect(x: 27, y: 7, width: w + 4, height: 18)
        pill.addSubview(lock); pill.addSubview(text); addSubview(pill)
        let more = IconButton("ellipsis", "More") {}
        more.action = { [unowned self, unowned more] in menu().popUp(positioning: nil, at: NSPoint(x: 0, y: 36), in: more) }
        more.frame = NSRect(x: 194, y: y, width: 32, height: 32); more.layer?.cornerRadius = 16; more.rest = Style.hover; addSubview(more)
        setFrameSize(NSSize(width: 236, height: y + 42))
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Whether it still describes what's on screen.
    func fits(_ t: Tab?) -> Bool { t === tab && t?.webView?.url.flatMap(Sites.key) == site }
    func refresh() {
        for (d, r) in rows {
            let a = browser.sites[site, d]
            r.show(d.isOffInMacOS ? "Off in System Settings" : a == nil ? "Ask" : a! ? "Allowed" : "Blocked", on: a == true && !d.isOffInMacOS)
        }
    }
    private func press(_ d: Sites.Device) {
        if d.isOffInMacOS {
            close(); NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(d.name)")!); return
        }
        browser.allow(site, [d], browser.sites[site, d] != true); refresh()
    }
    func menu() -> NSMenu {
        let m = NSMenu()
        m.addItem(ActionItem("Clear Cache") { [browser, tab, close] in close(); browser.clearCache(of: tab) })
        m.addItem(ActionItem("Clear Cookies") { [browser, tab, close] in close(); browser.clearCookies(of: tab) })
        return m
    }
}

/// A round icon with a name and what it's set to. A click changes it.
private final class SettingRow: HoverView {
    private let action: () -> Void, circle = NSView(), icon = NSImageView(), name: NSTextField, state = label("", .systemFont(ofSize: 13), Style.dim)
    init(_ title: String, action: @escaping () -> Void) {
        self.action = action; name = label(title, .systemFont(ofSize: 14, weight: .semibold), Style.title)
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = 8; layer?.cornerCurve = .continuous
        circle.wantsLayer = true; circle.layer?.cornerRadius = 16
        icon.image = symbol("gearshape.fill", 13); icon.imageScaling = .scaleNone
        [circle, icon, name, state].forEach(addSubview)
        circle.frame = NSRect(x: 4, y: 4, width: 32, height: 32); icon.frame = circle.frame
        name.frame = NSRect(x: 44, y: 3.5, width: 172, height: 18); state.frame = NSRect(x: 44, y: 20, width: 172, height: 17)
        setAccessibilityElement(true); setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(_ s: String, on: Bool) {
        state.stringValue = s; setAccessibilityLabel("\(name.stringValue), \(s)")
        circle.layer?.backgroundColor = NSColor(white: on ? 0.95 : 0.47, alpha: 1).cgColor; icon.contentTintColor = NSColor(white: 0.2, alpha: 1)
    }
    override func hoverChanged() { layer?.backgroundColor = hovering ? Style.hover.cgColor : nil }
    override func hitTest(_ p: NSPoint) -> NSView? { frame.contains(p) ? self : nil }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { action() } }
    override func accessibilityPerformPress() -> Bool { action(); return true }
}
