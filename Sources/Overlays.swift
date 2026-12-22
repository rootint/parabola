import AppKit
import WebKit

func dress(_ v: NSView, radius: CGFloat) {
    v.wantsLayer = true
    v.layer?.backgroundColor = NSColor(white: 0.15, alpha: 1).cgColor
    v.layer?.cornerRadius = radius; v.layer?.cornerCurve = .continuous
    v.layer?.borderWidth = 0.5; v.layer?.borderColor = NSColor(white: 1, alpha: 0.2).cgColor
}

/// A brief confirmation, such as "Copied URL", in the page's corner. Centered, it's the pill that shows the zoom.
final class Toast: FlippedView {
    private let centered: Bool
    private let text = label("", .systemFont(ofSize: 13, weight: .medium), Style.bright)
    private var hide: DispatchWorkItem?
    init(centered: Bool = false) { self.centered = centered; super.init(frame: .zero); dress(self, radius: centered ? 18 : 10); alphaValue = 0; text.alignment = .center; addSubview(text) }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ p: NSPoint) -> NSView? { nil }
    func place(in page: NSRect) {
        let w = ceil((text.stringValue as NSString).size(withAttributes: [.font: text.font!]).width) + 36
        frame = NSRect(x: centered ? (page.midX - w / 2).rounded() : page.maxX - w - 16, y: page.minY + 16, width: w, height: 36)
        text.frame = NSRect(x: 14, y: 10, width: w - 28, height: 17)
    }
    func show(_ s: String) {
        text.stringValue = s; superview?.needsLayout = true
        NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [.announcement: s])
        hide?.cancel()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.13; animator().alphaValue = 1 }
        let w = DispatchWorkItem { [weak self] in NSAnimationContext.runAnimationGroup { $0.duration = 0.25; self?.animator().alphaValue = 0 } }
        hide = w; DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: w)
    }
}

final class FindBar: FlippedView, NSTextFieldDelegate {
    private let field = NSTextField(), count = label("", .monospacedDigitSystemFont(ofSize: 12, weight: .regular), Style.dim)
    private weak var marked: WKWebView?
    private var latest = 0, typing: DispatchWorkItem?
    var page: () -> WKWebView? = { nil }, closed: () -> Void = {}
    private lazy var previous = IconButton("chevron.up", "Find Previous", size: 12) { [unowned self] in search(backwards: true) }
    private lazy var next = IconButton("chevron.down", "Find Next", size: 12) { [unowned self] in search() }
    private lazy var done = IconButton("xmark", "Close Find", size: 12) { [unowned self] in hide() }
    override init(frame: NSRect) {
        super.init(frame: frame)
        dress(self, radius: 10); isHidden = true
        field.font = .systemFont(ofSize: 13); field.isBordered = false; field.drawsBackground = false; field.focusRingType = .none
        field.placeholderString = "Find on page"; field.textColor = Style.bright; field.delegate = self
        field.cell?.usesSingleLineMode = true; field.cell?.isScrollable = true; field.setAccessibilityLabel("Find on page")
        count.alignment = .right
        [field, count, previous, next, done].forEach(addSubview)
        NotificationCenter.default.addObserver(forName: Find.changed, object: nil, queue: .main) { [weak self] n in
            if let self, let v = n.object as? WKWebView, v === marked, typing == nil, let i = n.userInfo?["at"] as? Int, let of = n.userInfo?["of"] as? Int { show(i, of) }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    func place(in page: NSRect) {
        frame = NSRect(x: page.maxX - 320 - 16, y: page.minY + 16, width: 320, height: 40)
        field.frame = NSRect(x: 14, y: 11, width: 118, height: 18)
        count.frame = NSRect(x: 134, y: 12, width: 76, height: 16)
        for (b, x) in zip([previous, next, done], [CGFloat(216), 248, 284]) { b.frame = NSRect(x: x, y: 6, width: 28, height: 28) }
    }
    func show() { isHidden = false; window?.makeFirstResponder(field); field.currentEditor()?.selectAll(nil); if !field.stringValue.isEmpty { search(step: 0) } }
    func hide() { clear(); guard !isHidden else { return }; isHidden = true; closed() }
    private func clear() { typing?.cancel(); typing = nil; latest += 1; if let marked { Find.run("", step: 0, in: marked) { _, _ in } }; marked = nil }
    func search(backwards: Bool = false) { search(step: backwards ? -1 : 1) }
    private func search(step: Int) {
        typing?.cancel(); typing = nil
        guard let page = page() else { return }
        let text = field.stringValue
        if text.trimmingCharacters(in: .whitespaces).isEmpty { clear(); count.stringValue = ""; return }
        if isHidden { isHidden = false }        // ⌘G after closing brings the bar back
        latest += 1; marked = page
        let mine = latest
        Find.run(text, step: step, in: page) { [weak self] i, n in
            guard let self, mine == latest else { return }
            show(i, n)
        }
    }
    private func show(_ i: Int, _ n: Int) {
        count.stringValue = n == 0 ? "No results" : "\(i) of \(n)\(n == 5000 ? "+" : "")"
        count.textColor = n == 0 ? .systemRed : Style.dim
    }
    /// Searches once typing pauses. A single letter matches half the page, so that waits longer; Return doesn't wait.
    func controlTextDidChange(_ n: Notification) {
        typing?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.search(step: 0) }
        typing = w
        DispatchQueue.main.asyncAfter(deadline: .now() + (field.stringValue.count == 1 ? 0.25 : field.stringValue.isEmpty ? 0 : 0.09), execute: w)
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
        if s == #selector(cancelOperation(_:)) { hide(); return true }
        if s == #selector(insertNewline(_:)) { search(backwards: NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false); return true }
        return false
    }
}

/// The ⌃⇥ switcher: recent tabs first, chosen when the keys are released, or with a click. A quick tap switches without showing it.
final class Switcher: FlippedView {
    private(set) var tabs: [Tab] = []
    private var index = 0
    private(set) var active = false
    private var reveal: DispatchWorkItem?
    private(set) var held: NSEvent.ModifierFlags = []
    private let size = NSSize(width: 132, height: 96)
    var clicked: () -> Void = {}, shown: (Bool) -> Void = { _ in }
    var picked: Tab? { tabs.indices.contains(index) ? tabs[index] : nil }
    override init(frame: NSRect) { super.init(frame: frame); dress(self, radius: 16); isHidden = true }
    required init?(coder: NSCoder) { fatalError() }

    func open(_ list: [Tab], held: NSEvent.ModifierFlags) {
        tabs = list; index = 0; self.held = held; active = true
        let show = DispatchWorkItem { [weak self] in self?.isHidden = false; self?.shown(true) }
        reveal = show; DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: show)
        subviews.forEach { $0.removeFromSuperview() }
        for (i, t) in list.enumerated() {
            let tile = FlippedView(frame: NSRect(x: 10 + CGFloat(i) * size.width, y: 10, width: size.width, height: size.height))
            tile.wantsLayer = true; tile.layer?.cornerRadius = 10; tile.layer?.cornerCurve = .continuous
            let icon = NSImageView(frame: NSRect(x: (size.width - 32) / 2, y: 18, width: 32, height: 32))
            icon.image = t.icon ?? symbol("globe", 24); icon.imageScaling = .scaleProportionallyUpOrDown; icon.contentTintColor = Style.dim
            let name = label(t.title, .systemFont(ofSize: 12), Style.title)
            name.alignment = .center; name.frame = NSRect(x: 8, y: 64, width: size.width - 16, height: 16)
            tile.addSubview(icon); tile.addSubview(name); addSubview(tile)
        }
        superview?.needsLayout = true
    }
    func step(_ by: Int) {
        guard !tabs.isEmpty else { return }
        pick((index + by + tabs.count) % tabs.count)
    }
    private func pick(_ n: Int) {
        index = n
        for (i, v) in subviews.enumerated() { v.layer?.backgroundColor = i == index ? Style.current.cgColor : nil }
    }
    func close() { reveal?.cancel(); active = false; if !isHidden { isHidden = true; shown(false) }; tabs = [] }

    // MARK: Mouse

    override var mouseDownCanMoveWindow: Bool { false }
    override func hitTest(_ p: NSPoint) -> NSView? { !isHidden && frame.contains(p) ? self : nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    private func tile(_ e: NSEvent) -> Int? { let p = convert(e.locationInWindow, from: nil); return subviews.firstIndex { $0.frame.contains(p) } }
    /// Only a moving pointer picks. One that merely lies where the switcher appears doesn't.
    override func mouseMoved(with event: NSEvent) { NSCursor.arrow.set(); if let i = tile(event), i != index { pick(i) } }
    override func mouseDown(with event: NSEvent) { if let i = tile(event) { pick(i); clicked() } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    /// With ⌃ held, macOS makes a click a right-click.
    override func rightMouseDown(with event: NSEvent) { mouseDown(with: event) }
    func place(in b: NSRect) {
        let w = CGFloat(tabs.count) * size.width + 20, h = size.height + 20
        frame = NSRect(x: (b.width - w) / 2, y: (b.height - h) / 2, width: w, height: h)
    }
}

/// Arc's page loading mark: a short track above the page with a bar gliding back and forth.
final class LoadingBar: NSView {
    static let size = NSSize(width: 96, height: 3)
    private let track = CALayer(), bar = CALayer()
    private var loading = false
    private let short: CGFloat = 32
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        track.frame = NSRect(origin: .zero, size: LoadingBar.size); track.cornerRadius = 1.5; track.masksToBounds = true
        track.backgroundColor = NSColor(white: 1, alpha: 0.18).cgColor; track.opacity = 0
        bar.backgroundColor = Style.bright.cgColor; bar.cornerRadius = 1.5
        bar.frame = NSRect(x: 0, y: 0, width: short, height: LoadingBar.size.height)
        track.addSublayer(bar); layer?.addSublayer(track)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ p: NSPoint) -> NSView? { nil }

    func set(_ on: Bool) {
        guard on != loading else { return }
        loading = on
        let w = LoadingBar.size.width, mid = LoadingBar.size.height / 2
        if on {
            CATransaction.begin(); CATransaction.setDisableActions(true)
            bar.removeAllAnimations(); bar.bounds.size.width = short; bar.position = CGPoint(x: short / 2, y: mid)
            CATransaction.commit()
            let glide = CABasicAnimation(keyPath: "position.x")
            glide.fromValue = short / 2; glide.toValue = w - short / 2
            glide.duration = 0.6; glide.autoreverses = true; glide.repeatCount = .infinity
            glide.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            bar.add(glide, forKey: "glide")
            CATransaction.begin(); CATransaction.setAnimationDuration(0.15); track.opacity = 1; CATransaction.commit()
        } else {
            // Fill the track from wherever the bar is, then fade.
            let x = bar.presentation()?.position.x ?? w / 2
            CATransaction.begin(); CATransaction.setDisableActions(true)
            bar.removeAllAnimations(); bar.position.x = x
            CATransaction.commit(); CATransaction.flush()
            CATransaction.begin(); CATransaction.setAnimationDuration(0.18)
            bar.bounds.size.width = w; bar.position.x = w / 2
            CATransaction.commit()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, !loading else { return }
                CATransaction.begin(); CATransaction.setAnimationDuration(0.25); track.opacity = 0; CATransaction.commit()
            }
        }
    }
}
