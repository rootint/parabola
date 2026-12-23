import AppKit

/// The floating box for ⌘T and ⌘L: open tabs, history, addresses and search suggestions. Measured from Arc's.
final class CommandBar: FlippedView, NSTextFieldDelegate {
    enum Target { case tab(Tab), page(URL), search(String) }
    struct Result { let target: Target, title: String; var detail = "", trailing = "", icon: NSImage? }

    private let browser: Browser
    private let panel = FlippedView(), field = NSTextField(), icon = NSImageView(), divider = NSView()
    private let rows = (0..<8).map { _ in ResultRow() }
    private var results: [Result] = [], picked: Int?
    private var newTab = true
    private var typed = ""
    private var site: URL?                      // the site being completed; shown as a hint, never put into the field
    private let hint = label("", .systemFont(ofSize: 18), NSColor(white: 1, alpha: 0.3))
    private var suggested: [String] = []
    private let suggestions = Suggestions()
    var closed: () -> Void = {}
    // A little window has its own page, and opens addresses itself.
    lazy var page: () -> Tab? = { [unowned browser] in browser.selected }
    var opens: ((URL) -> Void)?

    init(_ browser: Browser) {
        self.browser = browser
        super.init(frame: .zero)
        isHidden = true
        panel.wantsLayer = true; panel.layer?.backgroundColor = NSColor(white: 0.106, alpha: 1).cgColor
        panel.layer?.cornerRadius = 12; panel.layer?.cornerCurve = .continuous
        panel.layer?.borderWidth = 0.5; panel.layer?.borderColor = NSColor(white: 1, alpha: 0.35).cgColor
        shadow = NSShadow(); shadow?.shadowBlurRadius = 40; shadow?.shadowOffset = NSSize(width: 0, height: 12); shadow?.shadowColor = .black.withAlphaComponent(0.5)
        wantsLayer = true
        icon.image = symbol("magnifyingglass", 16); icon.contentTintColor = Style.bright; icon.imageScaling = .scaleNone
        divider.wantsLayer = true; divider.layer?.backgroundColor = NSColor(white: 1, alpha: 0.12).cgColor
        field.font = .systemFont(ofSize: 18); field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.textColor = Style.bright; field.placeholderString = "Search or Enter URL…"; field.cell?.usesSingleLineMode = true; field.cell?.isScrollable = true
        field.delegate = self; field.isAutomaticTextCompletionEnabled = false; hint.lineBreakMode = .byClipping
        field.setAccessibilityLabel("Command Bar")
        addSubview(panel); [icon, hint, field, divider].forEach(panel.addSubview)
        for (i, r) in rows.enumerated() {
            r.hovered = { [unowned self] in pick(i) }; r.clicked = { [unowned self] in pick(i); run() }
            panel.addSubview(r)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = min(766, bounds.width - 40), n = CGFloat(results.count)
        panel.frame = NSRect(x: (bounds.width - w) / 2, y: top, width: w, height: n == 0 ? 64 : 78.5 + n * ResultRow.height)
        icon.frame = NSRect(x: 20, y: 20.5, width: 24, height: 24)        // placed by eye; its line is as thick as the letters
        field.frame = NSRect(x: 50, y: 21, width: w - 72, height: 24)          // text fields inset their text by 2
        let end = ceil((typed as NSString).size(withAttributes: [.font: field.font!]).width)
        hint.frame = NSRect(x: 50 + end, y: 21, width: max(0, w - 72 - end), height: 24)
        divider.frame = NSRect(x: 12, y: 63.5, width: w - 24, height: 0.5); divider.isHidden = n == 0
        for (i, r) in rows.enumerated() { r.frame = NSRect(x: 9, y: 68.5 + CGFloat(i) * ResultRow.height, width: w - 18, height: ResultRow.height) }
    }
    private var top: CGFloat { (bounds.height * 0.314).rounded() }
    private var room: Int { max(0, Int((bounds.height - top - 78.5 - 10) / ResultRow.height)) }

    // MARK: Opening and closing

    func show(newTab: Bool) {
        self.newTab = newTab
        field.stringValue = newTab ? "" : page()?.url.absoluteString ?? ""
        typed = ""; site = nil; suggested = []; suggestions.cancel()
        isHidden = false
        update()
        focus()
        // A click on New Tab can still hand focus to the list or page afterwards, so make sure once it's over.
        DispatchQueue.main.async { [weak self] in if let self, !isHidden, field.currentEditor() == nil { focus() } }
    }
    private func focus() {
        window?.makeFirstResponder(field)
        (field.currentEditor() as? NSTextView)?.inlinePredictionType = .no      // macOS's own guesses would mix with ours
        field.currentEditor()?.selectAll(nil)
    }
    func hide() { guard !isHidden else { return }; isHidden = true; suggestions.cancel(); closed() }
    override func mouseDown(with event: NSEvent) { if !panel.frame.contains(convert(event.locationInWindow, from: nil)) { hide() } }

    private func run() {
        guard let i = picked, results.indices.contains(i) else {
            let u = URL.typed(field.stringValue); hide(); if let u { go(u) }; return
        }
        let target = results[i].target
        hide()
        switch target {
        case .tab(let t): browser.select(t); if opens != nil { browser.window?.makeKeyAndOrderFront(nil) }
        case .page(let u): go(u)
        case .search(let s): go(.search(s))
        }
    }
    private func go(_ u: URL) { if Apps.owns(u), Apps.name(for: u) != nil { Apps.launch(u) } else if let opens { opens(u) } else if newTab { browser.open(u) } else { browser.navigate(u) } }

    // MARK: Typing

    func controlTextDidChange(_ n: Notification) {
        guard let editor = field.currentEditor() as? NSTextView else { return }
        let text = editor.string, q = text.trimmingCharacters(in: .whitespaces)
        // Not while deleting, and only once there are enough letters to mean a site.
        let grew = text.count > typed.count
        typed = text
        site = grew && text.count >= 3 && !text.contains(where: \.isWhitespace) && !editor.hasMarkedText() ? site(for: text) : nil
        suggested = suggested.filter { $0.lowercased().hasPrefix(q.lowercased()) }      // keep what still fits until new ones arrive
        update()
        // Addresses are never sent to the search engine.
        if q.isEmpty || q.count > 100 || URL.address(q) != nil { suggested = []; return suggestions.cancel() }
        suggestions.fetch(q) { [weak self] list in
            guard let self, !isHidden, typed == text else { return }
            suggested = list; update(keep: true)
        }
    }
    /// → at the end of the text takes the hint.
    private func takeHint(_ editor: NSTextView) -> Bool {
        guard let site, editor.selectedRange() == NSRange(location: (editor.string as NSString).length, length: 0) else { return false }
        editor.insertText(String(site.shortHost.dropFirst(typed.count)), replacementRange: editor.selectedRange())
        return true
    }
    private func site(for text: String) -> URL? {
        if let u = History.shared.site(startingWith: text) { return u }
        return browser.everywhere.first { $0.pinned && $0.url.shortHost.lowercased().hasPrefix(text.lowercased()) && $0.url.host() != nil }?.url.site
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(cancelOperation(_:)): hide()
        case #selector(insertNewline(_:)): run()
        case #selector(moveDown(_:)), #selector(insertTab(_:)): move(1)
        case #selector(moveUp(_:)), #selector(insertBacktab(_:)): move(-1)
        case #selector(moveRight(_:)), #selector(moveToEndOfLine(_:)), #selector(moveToRightEndOfLine(_:)): return takeHint(textView)
        default: return false
        }
        return true
    }
    private func move(_ by: Int) {
        guard !results.isEmpty else { return }
        pick(picked.map { ($0 + by + results.count) % results.count } ?? (by > 0 ? 0 : results.count - 1))
    }
    private func pick(_ i: Int?) { picked = i; for (n, r) in rows.enumerated() { r.selected = n == i } }

    // MARK: Results

    private func update(keep: Bool = false) {
        hint.stringValue = site.map { String($0.shortHost.dropFirst(typed.count)) } ?? ""
        let q = typed.trimmingCharacters(in: .whitespaces)
        let tabs = browser.byRecency(q.isEmpty ? browser.all : browser.everywhere).filter { $0 !== page() }      // typing searches every space
        let open = Set(browser.everywhere.map(\.url))
        func row(_ t: Tab) -> Result { Result(target: .tab(t), title: t.title, trailing: "Switch to Tab", icon: t.icon ?? globe) }
        func row(_ p: History.Page) -> Result { Result(target: .page(p.url), title: p.title, detail: p.title == p.url.shortHost ? "" : p.url.shortHost, icon: Favicons.cached(p.url) ?? globe) }
        func row(_ u: URL) -> Result { Result(target: .page(u), title: u.host() == nil ? u.absoluteString : u.shortHost + (u.path() == "/" ? "" : u.path(percentEncoded: false)), trailing: "Open Site", icon: Favicons.cached(u) ?? globe) }
        func row(_ s: String, _ note: String = "") -> Result { Result(target: .search(s), title: s, trailing: note, icon: symbol("magnifyingglass", 12)) }

        var list: [Result] = []
        if q.isEmpty {
            list = tabs.prefix(4).map(row)
            list += History.shared.pages(matching: "", limit: 20).filter { !open.contains($0.url) }.prefix(5 - list.count).map(row)
        } else {
            let address = site ?? URL.address(q)
            list.append(address.map(row) ?? row(q, "Search Google"))
            let words = q.lowercased().split(whereSeparator: \.isWhitespace)
            list += tabs.filter { t in let s = "\(t.title) \(t.url.shortHost)".lowercased(); return words.allSatisfy { s.contains($0) } }.prefix(3).map(row)
            list += History.shared.pages(matching: q, limit: 8).filter { !open.contains($0.url) && $0.url != address }.prefix(3).map(row)
            if address != nil { list.append(row(q, "Search Google")) }
            list += suggested.filter { $0.lowercased() != q.lowercased() }.map { row($0) }
        }
        results = Array(list.prefix(min(rows.count, room)))
        for (i, r) in rows.enumerated() { r.isHidden = i >= results.count; if i < results.count { r.show(results[i]) } }
        // With ⌘L, Return on the unchanged address goes there. Suggestions arriving late don't move the choice.
        if !keep { pick(results.isEmpty || (q.isEmpty && !newTab && !field.stringValue.isEmpty) ? nil : 0) }
        else if let p = picked, p >= results.count { pick(results.isEmpty ? nil : 0) }
        needsLayout = true
    }
}

private final class ResultRow: FlippedView {
    static let height: CGFloat = 50
    var hovered: () -> Void = {}, clicked: () -> Void = {}
    var selected = false { didSet { if selected != oldValue { recolor() } } }
    private let back = NSView(), well = NSView(), icon = NSImageView(), arrow = NSView(), arrowIcon = NSImageView()
    private let title = label("", .systemFont(ofSize: 13, weight: .medium), Style.title), trailing = label("", .systemFont(ofSize: 13, weight: .medium), Style.dim)
    private var result: CommandBar.Result?

    init() {
        super.init(frame: .zero)
        for (v, r) in [(back, 6.0), (well, 4), (arrow, 4)] { v.wantsLayer = true; v.layer?.cornerRadius = r; v.layer?.cornerCurve = .continuous }
        icon.imageScaling = .scaleProportionallyUpOrDown; icon.wantsLayer = true; icon.layer?.cornerRadius = 3
        arrowIcon.image = symbol("arrow.right", 12); arrowIcon.imageScaling = .scaleNone
        trailing.alignment = .right
        [back, well, icon, title, trailing, arrow, arrowIcon].forEach(addSubview)
        setAccessibilityElement(true); setAccessibilityRole(.button)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ r: CommandBar.Result) {
        result = r
        icon.image = r.icon; trailing.stringValue = r.trailing
        arrow.isHidden = r.trailing.isEmpty; arrowIcon.isHidden = r.trailing.isEmpty
        setAccessibilityLabel([r.title, r.detail, r.trailing].filter { !$0.isEmpty }.joined(separator: ", "))
        recolor(); needsLayout = true
    }
    private func recolor() {
        guard let r = result else { return }
        let glyph = r.icon?.isTemplate == true, font = NSFont.systemFont(ofSize: 13, weight: .medium)
        back.layer?.backgroundColor = selected ? NSColor(white: 1, alpha: 0.09).cgColor : nil
        well.layer?.backgroundColor = selected ? .white : glyph ? NSColor(white: 1, alpha: 0.07).cgColor : nil
        icon.contentTintColor = selected ? NSColor(white: 0.15, alpha: 1) : Style.title
        arrow.layer?.backgroundColor = selected ? .white : NSColor(white: 1, alpha: 0.07).cgColor
        arrowIcon.contentTintColor = selected ? NSColor(white: 0.15, alpha: 1) : Style.title
        trailing.textColor = selected ? .white : NSColor(white: 0.45, alpha: 1)
        let cut = NSMutableParagraphStyle(); cut.lineBreakMode = .byTruncatingTail
        let s = NSMutableAttributedString(string: r.title, attributes: [.font: font, .foregroundColor: selected ? NSColor.white : Style.title, .paragraphStyle: cut])
        if !r.detail.isEmpty { s.append(NSAttributedString(string: "  —  " + r.detail, attributes: [.font: font, .foregroundColor: NSColor(white: selected ? 0.65 : 0.45, alpha: 1), .paragraphStyle: cut])) }
        title.attributedStringValue = s
    }
    override func layout() {
        super.layout()
        let w = bounds.width, mid = bounds.midY
        back.frame = bounds.insetBy(dx: 0, dy: 2)
        well.frame = NSRect(x: 11, y: mid - 12, width: 24, height: 24); icon.frame = NSRect(x: 15, y: mid - 8, width: 16, height: 16)
        arrow.frame = NSRect(x: w - 38, y: mid - 12, width: 24, height: 24); arrowIcon.frame = arrow.frame
        let note = trailing.stringValue.isEmpty ? 0 : ceil(trailing.intrinsicContentSize.width) + 4
        trailing.frame = NSRect(x: w - 46 - note, y: mid - 8, width: note, height: 16)
        title.frame = NSRect(x: 41, y: mid - 8, width: (note > 0 ? trailing.frame.minX - 12 : w - 14) - 41, height: 16)
    }
    override func hitTest(_ p: NSPoint) -> NSView? { !isHidden && frame.contains(p) ? self : nil }
    override func mouseMoved(with event: NSEvent) { if !selected { hovered() } }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { clicked() } }
    override func accessibilityPerformPress() -> Bool { clicked(); return true }
}

/// Google's suggestions for what's being typed. Sent without cookies or anything else that identifies the user.
final class Suggestions {
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false; c.httpCookieAcceptPolicy = .never; c.timeoutIntervalForRequest = 3
        return URLSession(configuration: c)
    }()
    private var waiting: DispatchWorkItem?, task: URLSessionDataTask?
    func cancel() { waiting?.cancel(); task?.cancel() }
    func fetch(_ q: String, done: @escaping ([String]) -> Void) {
        cancel()
        var c = URLComponents(string: "https://suggestqueries.google.com/complete/search")!
        c.queryItems = [("client", "firefox"), ("ie", "utf-8"), ("oe", "utf-8"), ("q", q)].map { URLQueryItem(name: $0.0, value: $0.1) }
        let url = c.url!
        let start = DispatchWorkItem { [weak self] in
            self?.task = self?.session.dataTask(with: url) { data, _, _ in
                guard let data, let a = try? JSONSerialization.jsonObject(with: data) as? [Any], a.count > 1, let list = a[1] as? [String] else { return }
                DispatchQueue.main.async { done(list) }
            }
            self?.task?.resume()
        }
        waiting = start
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: start)     // skip requests for letters typed in a burst
    }
}
