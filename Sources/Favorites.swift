import AppKit

/// Icon tiles above the space name. They belong to the window, not to a space, and don't scroll with the list.
final class FavoritesView: FlippedView, NSDraggingSource {
    static let tile: CGFloat = 47, space: CGFloat = 8, narrowest: CGFloat = 44
    private let browser: Browser
    private var tiles: [UUID: FavoriteTile] = [:]
    private let gap = NSView()
    /// The tab being dragged, and where it would land here. No place means it's over something else.
    var drag: (id: UUID, at: Int?)?
    var dragEnded: () -> Void = {}, menuFor: (Tab) -> NSMenu? = { _ in nil }

    init(_ browser: Browser) {
        self.browser = browser
        super.init(frame: .zero)
        gap.wantsLayer = true; gap.layer?.cornerRadius = Style.rowRadius; gap.layer?.cornerCurve = .continuous
        gap.layer?.backgroundColor = Style.fill(0.06).cgColor; gap.isHidden = true
        addSubview(gap)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// What's shown, in order; nil is the gap for a tab being dragged in.
    private var order: [UUID?] {
        var o: [UUID?] = browser.favorites.map(\.id).filter { $0 != drag?.id }
        if let at = drag?.at { o.insert(nil, at: min(at, o.count)) }
        return o
    }
    private func columns(_ count: Int, _ w: CGFloat) -> Int { max(1, min(count, Int((w + Self.space) / (Self.narrowest + Self.space)))) }
    func height(for w: CGFloat) -> CGFloat {
        let n = order.count
        return n == 0 ? 0 : CGFloat((n - 1) / columns(n, w) + 1) * (Self.tile + Self.space) - Self.space
    }

    /// Where a tab dropped at this point goes, not counting the tab itself.
    func index(at p: NSPoint, for id: UUID) -> Int {
        let others = browser.favorites.filter { $0.id != id }.count, c = columns(others + 1, bounds.width)
        let col = Int(max(0, p.x) / ((bounds.width + Self.space) / CGFloat(c))), row = Int(max(0, p.y) / (Self.tile + Self.space))
        return min(row * c + min(col, c - 1), others)
    }

    func reload() {
        let now = Set(browser.favorites.map(\.id))
        for (id, v) in tiles where !now.contains(id) { v.removeFromSuperview(); tiles[id] = nil }
        for t in browser.favorites where tiles[t.id] == nil {
            let v = FavoriteTile(t)
            v.click = { [unowned self] in browser.select($0) }
            v.beginDrag = { [unowned self] in beginDrag($0, $1) }
            v.menuFor = { [unowned self] in menuFor($0) }
            tiles[t.id] = v; addSubview(v)
        }
        refresh(); needsLayout = true
    }
    func refresh() { tiles.values.forEach { $0.show(selected: $0.tab === browser.selected) } }
    func tile(for t: Tab) -> FavoriteTile? { tiles[t.id] }

    override func layout() {
        super.layout()
        let o = order, c = columns(o.count, bounds.width)
        let w = (bounds.width - CGFloat(c - 1) * Self.space) / CGFloat(c)
        gap.isHidden = !o.contains(nil)
        for (id, v) in tiles { v.isHidden = id == drag?.id }
        for (i, id) in o.enumerated() {
            let f = NSRect(x: CGFloat(i % c) * (w + Self.space), y: CGFloat(i / c) * (Self.tile + Self.space), width: w, height: Self.tile)
            if let id { place(tiles[id], f) } else { gap.frame = f }
        }
    }
    /// A new tile appears where it belongs instead of flying in from the corner.
    private func place(_ v: NSView?, _ f: NSRect) {
        guard let v else { return }
        if v.frame.isEmpty { NSAnimationContext.runAnimationGroup { $0.duration = 0; $0.allowsImplicitAnimation = false; v.frame = f; v.layoutSubtreeIfNeeded() } } else { v.frame = f }
    }

    // MARK: Dragging a tile out

    private func beginDrag(_ v: FavoriteTile, _ e: NSEvent) {
        let p = NSPasteboardItem(); p.setString(v.tab.id.uuidString, forType: tabDragType)
        let item = NSDraggingItem(pasteboardWriter: p)
        let image = NSImage(size: v.bounds.size)
        if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) { v.cacheDisplay(in: v.bounds, to: rep); image.addRepresentation(rep) }
        item.setDraggingFrame(v.frame, contents: image)
        beginDraggingSession(with: [item], event: e, source: self)
    }
    func draggingSession(_ s: NSDraggingSession, sourceOperationMaskFor c: NSDraggingContext) -> NSDragOperation { c == .withinApplication ? .move : [] }
    func draggingSession(_ s: NSDraggingSession, endedAt p: NSPoint, operation: NSDragOperation) { dragEnded() }
}

final class FavoriteTile: HoverView {
    let tab: Tab, icon = NSImageView()
    var click: (Tab) -> Void = { _ in }, beginDrag: (FavoriteTile, NSEvent) -> Void = { _, _ in }, menuFor: (Tab) -> NSMenu? = { _ in nil }
    private var selected = false, pressed: NSPoint?
    // When selected, the glow shows fully in a 2 pt ring and through gray inside it.
    private let glow = CALayer(), veil = CALayer()
    private weak var glowing: NSImage?
    init(_ tab: Tab) {
        self.tab = tab
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = Style.rowRadius; layer?.cornerCurve = .continuous
        glow.cornerRadius = Style.rowRadius; glow.cornerCurve = .continuous; glow.masksToBounds = true; glow.opacity = 0
        veil.cornerRadius = Style.rowRadius - 2; veil.cornerCurve = .continuous; veil.backgroundColor = NSColor(white: 0.486, alpha: 0.775).cgColor
        glow.addSublayer(veil); layer?.addSublayer(glow)
        icon.imageScaling = .scaleProportionallyUpOrDown; icon.wantsLayer = true; icon.layer?.cornerRadius = 3
        addSubview(icon)
        setAccessibilityElement(true); setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(selected: Bool) {
        self.selected = selected
        icon.image = tab.icon ?? globe; icon.contentTintColor = Style.dim
        icon.alphaValue = tab.webView == nil ? 0.6 : 1        // dimmed while the page isn't in memory
        toolTip = tab.title; setAccessibilityLabel(tab.title)
        if selected, let i = tab.icon, i !== glowing { glowing = i; glow.contents = Glow.image(for: i, size: NSSize(width: 60, height: 47)) }
        if tab.icon == nil { glowing = nil; glow.contents = nil }
        glow.opacity = selected && glow.contents != nil ? 1 : 0
        hoverChanged()
    }
    override func hoverChanged() { if hovering { toolTip = tab.tip }; layer?.backgroundColor = (selected && glow.opacity == 0 ? Style.current : hovering ? Style.fieldHover : Style.field).cgColor }
    override func layout() {
        super.layout()
        icon.frame = NSRect(x: bounds.midX - 8, y: bounds.midY - 8, width: 16, height: 16)
        CATransaction.begin(); if glow.frame.isEmpty { CATransaction.setDisableActions(true) }
        glow.frame = bounds; veil.frame = bounds.insetBy(dx: 2, dy: 2)
        CATransaction.commit()
    }
    override func hitTest(_ p: NSPoint) -> NSView? { !isHidden && frame.contains(p) ? self : nil }
    override func mouseDown(with e: NSEvent) { pressed = e.locationInWindow }
    override func mouseDragged(with e: NSEvent) {
        guard let p = pressed, hypot(e.locationInWindow.x - p.x, e.locationInWindow.y - p.y) > 4 else { return }
        pressed = nil; beginDrag(self, e)
    }
    override func mouseUp(with e: NSEvent) { if pressed != nil, bounds.contains(convert(e.locationInWindow, from: nil)) { click(tab) }; pressed = nil }
    override func menu(for e: NSEvent) -> NSMenu? { menuFor(tab) }
    override func accessibilityPerformPress() -> Bool { click(tab); return true }
}

/// The list, with a right-click menu that doesn't draw a ring around the row.
final class TabTable: NSTableView {
    var menuFor: (Int) -> NSMenu? = { _ in nil }
    override func menu(for e: NSEvent) -> NSMenu? { menuFor(row(at: convert(e.locationInWindow, from: nil))) }
}

final class ActionItem: NSMenuItem {
    private var run: () -> Void = {}
    convenience init(_ title: String, _ run: @escaping () -> Void) {
        self.init(title: title, action: #selector(fire), keyEquivalent: "")
        self.run = run; target = self
    }
    @objc private func fire() { run() }
}
