import AppKit

/// One space in the sidebar: its icon and name, and the list of its pins and tabs.
final class SpacePage: FlippedView, NSTableViewDataSource, NSTableViewDelegate {
    enum Row { case tab(Tab), divider, newTab }
    /// Windows without spaces have no pins, and only private ones a name.
    private var spaces: Bool { browser.kind == .main }
    private var listY: CGFloat { browser.kind == .plain ? 0 : 32 }
    let space: Space
    private unowned let sidebar: Sidebar
    private var browser: Browser { sidebar.browser }
    private var rows: [Row] = []
    /// How far aside it's drawn while spaces slide. The view itself stays put.
    var shift: CGFloat = 0 {
        didSet {
            guard shift != oldValue else { return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            layer?.sublayerTransform = CATransform3DMakeTranslation(shift, 0, 0)
            CATransaction.commit()
        }
    }
    private(set) var warm = false         // its rows exist
    private let table = TabTable(), scroll = ListScroll()
    private let icon = NSImageView(), name = label("", .systemFont(ofSize: 13, weight: .semibold), Style.dim)

    init(_ space: Space, _ sidebar: Sidebar) {
        self.space = space; self.sidebar = sidebar
        super.init(frame: .zero)
        wantsLayer = true
        icon.contentTintColor = Style.dim; icon.imageScaling = .scaleProportionallyUpOrDown
        table.menuFor = { [unowned self] in rows.indices.contains($0) ? tab(rows[$0]).flatMap(self.sidebar.menu(for:)) : nil }
        table.addTableColumn(NSTableColumn(identifier: .init("tab")))
        table.headerView = nil; table.style = .plain; table.backgroundColor = .clear
        table.selectionHighlightStyle = .none; table.intercellSpacing = .zero; table.focusRingType = .none; table.refusesFirstResponder = true
        table.dataSource = self; table.delegate = self
        table.target = self; table.action = #selector(clicked)
        table.registerForDraggedTypes([tabDragType]); table.draggingDestinationFeedbackStyle = .gap
        scroll.sort = { [unowned sidebar] in sidebar.sort($0, list: $1) }
        scroll.documentView = table; scroll.drawsBackground = false; scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay; scroll.automaticallyAdjustsContentInsets = false
        [icon, name, scroll].forEach(addSubview)
        icon.isHidden = browser.kind == .plain; name.isHidden = icon.isHidden
        reload()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 18, y: 6, width: 16, height: 16)
        name.frame = NSRect(x: Style.titleX, y: 6, width: bounds.width - 16 - Style.titleX, height: 17)
        scroll.frame = NSRect(x: 0, y: listY, width: bounds.width, height: max(0, bounds.height - listY))
        table.tableColumns[0].width = bounds.width
        if let t = awaited, scroll.frame.height > 0 { awaited = nil; reveal(t, animated: false) }
    }
    private weak var awaited: Tab?        // to be scrolled to once the list has a size

    /// Scrolls the list to the tab. One that's partly in view moves just enough; any other lands in the middle.
    func reveal(_ t: Tab, animated: Bool) {
        guard row(of: t) != nil else { return }
        guard scroll.frame.height > 0 else { awaited = t; return }
        table.layoutSubtreeIfNeeded()
        guard let i = row(of: t), i < table.numberOfRows else { return }
        let r = table.rect(ofRow: i), clip = scroll.contentView, now = clip.bounds
        guard r.minY < now.minY || r.maxY > now.maxY else { return }
        var y = r.midY - now.height / 2
        if r.maxY > now.minY, r.minY < now.minY { y = r.minY } else if r.minY < now.maxY, r.maxY > now.maxY { y = r.maxY - now.height }
        let to = NSPoint(x: now.minX, y: max(0, min(y, table.frame.height - now.height)).rounded())
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, window?.occlusionState.contains(.visible) == true else {
            clip.scroll(to: to); return scroll.reflectScrolledClipView(clip)
        }
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.25; c.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            clip.animator().setBoundsOrigin(to)
        }, completionHandler: { [weak scroll] in if let scroll { scroll.reflectScrolledClipView(scroll.contentView) } })
    }
    override func menu(for e: NSEvent) -> NSMenu? { spaces && convert(e.locationInWindow, from: nil).y < listY ? sidebar.menu(for: space) : nil }

    func reload() {
        icon.image = SpaceIcon.image(space.icon); name.stringValue = space.name; table.setAccessibilityLabel("Tabs in \(space.name)")
        let old = rows
        updateRows()
        // Most changes are in one space; the others keep their rows.
        if table.numberOfRows == rows.count, zip(old, rows).allSatisfy({ tab($0) === tab($1) }), old.count == rows.count { return refresh(nil) }
        table.reloadData(); warm = false
    }
    /// Creates the rows in view now instead of when they first appear.
    func build() { layoutSubtreeIfNeeded(); table.layoutSubtreeIfNeeded(); displayIfNeeded(); warm = true }
    private func updateRows() { rows = space.pins.map(Row.tab) + (spaces ? [.divider, .newTab] : [.newTab]) + space.tabs.map(Row.tab) }
    private func tab(_ r: Row) -> Tab? { if case .tab(let t) = r { t } else { nil } }
    func row(of t: Tab) -> Int? { rows.firstIndex { tab($0) === t } }
    func frame(of t: Tab) -> NSRect? { row(of: t).flatMap { $0 < table.numberOfRows ? convert(table.rect(ofRow: $0), from: table) : nil } }

    /// Moves, removes or adds the tab's row to match the space.
    func moveRow(of t: Tab) {
        let old = row(of: t)
        updateRows()
        let new = row(of: t)
        table.beginUpdates()
        if let old, let new { if old != new { table.moveRow(at: old, to: new) } }
        else if let old { table.removeRows(at: [old], withAnimation: .effectFade) }
        else if let new { table.insertRows(at: [new], withAnimation: .effectFade) }
        table.endUpdates()
    }
    func refresh(_ t: Tab?) {
        table.enumerateAvailableRowViews { view, _ in
            if let c = view.view(atColumn: 0) as? TabCell, t == nil || c.tab === t { c.show(selected: c.tab === self.browser.selected) }
        }
    }

    @objc private func clicked() {
        guard rows.indices.contains(table.clickedRow) else { return }
        switch rows[table.clickedRow] {
        case .tab(let t): browser.select(t)
        case .newTab: sidebar.newTab()
        case .divider: break
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if case .divider = rows[row] { return Style.dividerRow }
        return Style.rowPitch
    }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .divider: return DividerCell()
        case .newTab: return NewTabCell()
        case .tab(let t):
            let c = tableView.makeView(withIdentifier: TabCell.id, owner: nil) as? TabCell ?? TabCell()
            c.tab = t
            c.close = { [unowned self] in browser.close($0) }
            c.show(selected: t === browser.selected)
            return c
        }
    }

    // MARK: Dragging

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard case .tab(let t) = rows[row] else { return nil }
        let item = NSPasteboardItem(); item.setString(t.id.uuidString, forType: tabDragType); return item
    }
    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
        if !spaces { tableView.setDropRow(max(1, row), dropOperation: .above); return .move }
        // Nothing can go between the divider and New Tab.
        tableView.setDropRow(row == space.pins.count + 1 ? row + 1 : row, dropOperation: .above)
        return .move
    }
    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        guard let s = info.draggingPasteboard.string(forType: tabDragType), let id = UUID(uuidString: s) else { return false }
        if !spaces { browser.move(id, to: .tabs, at: max(0, row - 1)); return true }
        let pins = space.pins.count
        sidebar.favorites.drag = nil
        browser.move(id, to: row <= pins ? .pins : .tabs, at: row <= pins ? row : max(0, row - pins - 2), in: space)
        return true
    }
    func tableView(_ tableView: NSTableView, draggingSession: NSDraggingSession, endedAt p: NSPoint, operation: NSDragOperation) { sidebar.endDrag() }
}

/// Scrolls the list, unless the gesture is a sideways one.
private final class ListScroll: NSScrollView {
    var sort: (NSEvent, (NSEvent) -> Void) -> Void = { $1($0) }
    override func scrollWheel(with e: NSEvent) { sort(e) { super.scrollWheel(with: $0) } }
}

private class RowCell: HoverView {
    let back = CALayer()
    init() {
        super.init(frame: .zero)
        wantsLayer = true; layer?.addSublayer(back)
        back.cornerRadius = Style.rowRadius; back.cornerCurve = .continuous
        back.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        back.frame = NSRect(x: Style.pad, y: (bounds.height - Style.rowHeight) / 2, width: bounds.width - 2 * Style.pad, height: Style.rowHeight)
    }
}

private final class TabCell: RowCell {
    static let id = NSUserInterfaceItemIdentifier("tab")
    var tab: Tab?, close: (Tab) -> Void = { _ in }
    private var selected = false, shown: (Tab, String, NSImage?, Bool, Bool, Bool)?
    private let icon = NSImageView(), title = label("", .systemFont(ofSize: 14), Style.title)
    private lazy var closeButton = IconButton("xmark", "Close Tab", size: 11) { [unowned self] in if let tab { close(tab) } }
    override init() {
        super.init()
        identifier = TabCell.id
        icon.imageScaling = .scaleProportionallyUpOrDown; icon.wantsLayer = true; icon.layer?.cornerRadius = 3
        [icon, title, closeButton].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(selected: Bool) {
        guard let tab else { return }
        let now = (tab, tab.title, tab.icon, tab.webView != nil, tab.pinned, selected)
        if let s = shown, s.0 === now.0, s.1 == now.1, s.2 === now.2, s.3 == now.3, s.4 == now.4, s.5 == now.5 { return }
        shown = now
        self.selected = selected
        title.stringValue = tab.title; toolTip = tab.title
        setAccessibilityLabel(tab.title)
        icon.image = tab.icon ?? globe; icon.contentTintColor = Style.dim
        icon.alphaValue = tab.webView == nil ? 0.6 : 1        // dimmed while the page isn't in memory
        closeButton.image.image = symbol(tab.pinned ? "minus" : "xmark", 11)
        closeButton.toolTip = tab.pinned ? "Unload Page" : "Close Tab"
        hoverChanged()
    }
    override func hoverChanged() {
        back.backgroundColor = selected ? Style.current.cgColor : hovering ? Style.hover.cgColor : nil
        title.textColor = selected ? Style.bright : Style.title
        if hovering, let tab { toolTip = tab.tip }
        closeButton.isHidden = !hovering || (tab?.pinned == true && tab?.webView == nil)
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let mid = bounds.height / 2
        icon.frame = NSRect(x: 18, y: mid - 8, width: 16, height: 16)
        closeButton.frame = NSRect(x: bounds.width - Style.pad - 30, y: mid - 12, width: 24, height: 24)
        title.frame = NSRect(x: Style.titleX, y: mid - 9, width: (closeButton.isHidden ? bounds.width - 18 : closeButton.frame.minX - 4) - Style.titleX, height: 18)
    }
}

private final class NewTabCell: RowCell {
    private let icon = NSImageView(), title = label("New Tab", .systemFont(ofSize: 14), Style.dim)
    override init() {
        super.init()
        icon.image = symbol("plus", 13); icon.contentTintColor = Style.dim
        [icon, title].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hoverChanged() { back.backgroundColor = hovering ? Style.hover.cgColor : nil }
    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 18, y: bounds.height / 2 - 8, width: 16, height: 16)
        title.frame = NSRect(x: Style.titleX, y: bounds.height / 2 - 9, width: bounds.width - 18 - Style.titleX, height: 18)
    }
}

private final class DividerCell: FlippedView {
    override func draw(_ dirtyRect: NSRect) { Style.separator.setFill(); NSRect(x: 18, y: bounds.midY - 0.5, width: bounds.width - 36, height: 1).fill() }
}
