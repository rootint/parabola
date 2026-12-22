import AppKit
import WebKit

/// Unloads pages nobody has looked at for a while. Their tabs stay in the sidebar and load again when opened.
final class Memory: NSObject, ObservableObject, WKScriptMessageHandler {
    static let shared = Memory()
    static let hours = "unloadAfterHours", limit = "memoryLimitGB", large = "unloadLargeSooner"       // 0 means never, or no limit
    /// A page over this size only gets half an hour.
    static let largeSize = 500 << 20, largeTime: TimeInterval = 30 * 60
    /// This many of the last tabs looked at always stay, besides the ones on screen.
    static let recent = 5

    var browsers: () -> [Browser] = { [] }
    var now: () -> Date = Date.init
    var size: (pid_t) -> Int = Memory.footprint
    private var timer: Timer?, pressure: DispatchSourceMemoryPressure?

    func start() {
        UserDefaults.standard.register(defaults: [Memory.hours: 2.0, Memory.limit: 8.0, Memory.large: true])
        let t = Timer(timeInterval: 30, repeats: true) { [weak self] _ in self?.check() }
        t.tolerance = 5; RunLoop.main.add(t, forMode: .common); timer = t
        let p = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        p.setEventHandler { [weak self, weak p] in if let self, let p { check(low: p.data.contains(.critical) ? .max : 1 << 30) } }
        p.activate(); pressure = p
    }

    // MARK: Measuring

    /// What Activity Monitor calls Memory, in bytes.
    static func footprint(_ p: pid_t) -> Int {
        guard p > 0 else { return 0 }
        var i = rusage_info_v4()
        let r = withUnsafeMutablePointer(to: &i) { $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(p, RUSAGE_INFO_V4, $0) } }
        return r == 0 ? Int(i.ri_phys_footprint) : 0
    }
    private var pages: [Tab] { browsers().flatMap { $0.everywhere + $0.loose }.filter { $0.webView != nil } }
    /// Pages of one site can share a process, and then each counts for its part.
    private func sizes(_ list: [Tab]) -> [ObjectIdentifier: Int] {
        let groups = Dictionary(grouping: list) { $0.process }
        var out: [ObjectIdentifier: Int] = [:]
        for (p, tabs) in groups { let s = size(p); for t in tabs { out[ObjectIdentifier(t)] = s / tabs.count } }
        return out
    }
    func size(of t: Tab) -> Int { sizes(pages)[ObjectIdentifier(t)] ?? 0 }
    var used: (bytes: Int, pages: Int) { let p = pages; return (sizes(p).values.reduce(0, +), p.count) }
    static func text(_ bytes: Int) -> String { bytes >= 1 << 30 ? String(format: "%.1f GB", Double(bytes) / Double(1 << 30)) : "\(bytes >> 20) MB" }

    // MARK: Deciding

    /// `low` is how much to free because the Mac is short of memory.
    func check(low: Int = 0) {
        let all = pages, size = sizes(all), now = self.now(), set = UserDefaults.standard
        let hidden = all.filter { t in !(t.browser?.isOnScreen(t) ?? true) }.sorted { $0.seen > $1.seen }
        // Oldest first.
        var list = Array(hidden.dropFirst(Memory.recent).filter { $0.busy == nil }.reversed())
        var total = size.values.reduce(0, +), freed = 0
        func unload(_ t: Tab) { let s = size[ObjectIdentifier(t)] ?? 0; total -= s; freed += s; Health.shared.note(t, "was unloaded, which freed " + Memory.text(s), problem: false); t.browser?.rest(t) }
        let after = set.double(forKey: Memory.hours) * 3600
        list.removeAll { t in
            let idle = now.timeIntervalSince(t.seen)
            guard after > 0 && idle > after || set.bool(forKey: Memory.large) && idle > Memory.largeTime && size[ObjectIdentifier(t)] ?? 0 > Memory.largeSize else { return false }
            unload(t); return true
        }
        let limit = Int(set.double(forKey: Memory.limit) * Double(1 << 30))
        while !list.isEmpty, limit > 0 && total > limit || freed < low { unload(list.removeFirst()) }
    }

    // MARK: Unsent text

    static let world = WKContentWorld.world(name: "memory")
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let v = m.webView, let t = (v.navigationDelegate as? Browser)?.tab(for: v), let b = m.body as? [Any], b.count == 2, let frame = b[0] as? String, let on = b[1] as? Bool else { return }
        if on { t.typing.insert(frame) } else { t.typing.remove(frame) }
    }
    /// Tells whether this frame holds text that was typed and not sent. Never says what it is. Searches and passwords don't count.
    static let script = WKUserScript(source: #"""
    (() => {
      const id = String(Math.random()), typed = new Set(); let on = false, timer = 0;
      const text = e => (e.isContentEditable ? e.innerText : e.value) ?? '';
      const field = e => {
        if (!(e instanceof HTMLElement)) return null;
        if (e.isContentEditable) { while (e.parentElement?.isContentEditable) e = e.parentElement; }
        else if (!(e instanceof HTMLTextAreaElement) && !(e instanceof HTMLInputElement && /^(text|email|url|tel|number)$/.test(e.type))) return null;
        return /^(searchbox|combobox)$/.test(e.getAttribute('role') ?? '') || e.closest('search,[role=search]') || /search/i.test(e.name ?? '') ? null : e;
      };
      const check = () => {
        for (const e of typed) if (!e.isConnected || !text(e).trim()) typed.delete(e);
        if (on !== typed.size > 0) { on = !on; webkit.messageHandlers.memory.postMessage([id, on]); }
        clearInterval(timer); timer = on ? setInterval(check, 3000) : 0;
      };
      addEventListener('input', e => { const f = e.isTrusted && field(e.composedPath()[0]); if (f) { typed.add(f); check(); } }, true);
      addEventListener('submit', e => { for (const f of typed) if (e.target.contains(f)) typed.delete(f); check(); }, true);
      addEventListener('keydown', e => { if (e.isTrusted && e.key === 'Enter' && e.target instanceof HTMLInputElement) { typed.delete(e.target); check(); } }, true);
      addEventListener('pagehide', () => { if (on) { on = false; clearInterval(timer); webkit.messageHandlers.memory.postMessage([id, false]); } });
      addEventListener('pageshow', e => { if (e.persisted) check(); });
    })();
    """#, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
}

extension WKWebView {
    /// Private getters, each skipped if it ever goes away.
    fileprivate func number(_ name: String) -> Int32 {
        let s = NSSelectorFromString(name)
        guard responds(to: s), let m = method(for: s) else { return 0 }
        return unsafeBitCast(m, to: (@convention(c) (AnyObject, Selector) -> Int32).self)(self, s)
    }
    fileprivate func flag(_ name: String) -> Bool {
        let s = NSSelectorFromString(name)
        guard responds(to: s), let m = method(for: s) else { return false }
        return unsafeBitCast(m, to: (@convention(c) (AnyObject, Selector) -> Bool).self)(self, s)
    }
}

extension Tab {
    var process: pid_t { webView?.number("_webProcessIdentifier") ?? 0 }
    /// Why the page must not be unloaded, or nil.
    var busy: String? {
        guard let v = webView else { return nil }
        if stays { return "kept loaded" }
        if v.flag("_isPlayingAudio") { return "playing sound" }
        if v.cameraCaptureState != .none || v.microphoneCaptureState != .none { return "using the camera or microphone" }
        if v.fullscreenState != .notInFullscreen { return "in full screen" }
        if !typing.isEmpty { return "unsent text" }
        if over != nil { return "a peek is open" }
        if inspecting { return "developer tools are open" }
        if Browser.downloads.contains(where: { $0.webView === v }) { return "downloading" }
        return url.kind == "web" ? nil : "not a website"
    }
    private var inspecting: Bool {
        let get = NSSelectorFromString("_inspector"), shown = NSSelectorFromString("isVisible")
        guard let v = webView, v.responds(to: get), let i = v.perform(get)?.takeUnretainedValue() as? NSObject, i.responds(to: shown) else { return false }
        return i.value(forKey: "isVisible") as? Bool ?? false
    }
    /// The title, and what the page costs.
    var tip: String { webView == nil ? "\(title)\nNot loaded" : "\(title)\n\(Memory.text(Memory.shared.size(of: self)))" + (stays ? ", kept loaded" : "") }
}
