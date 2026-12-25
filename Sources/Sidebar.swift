import AppKit

let tabDragType = NSPasteboard.PasteboardType("local.parabola.tab")

final class Sidebar: FlippedView, NSPopoverDelegate {
    let browser: Browser
    var newTab: () -> Void = {}, editAddress: () -> Void = {}, toggle: () -> Void = {}, showHistory: () -> Void = {}
    /// Right edge of the traffic lights; the buttons start after it.
    var lightsEnd: CGFloat = 73 { didSet { if lightsEnd != oldValue { needsLayout = true } } }
    private let address = AddressBox()
    let favorites: FavoritesView
    private let pager = Pager(), dock = SpaceDock()
    private var editor: NSPopover?
    /// Where extensions show their popups.
    var controls: NSView { address.controls.isHidden ? address : address.controls }
    private var panel: NSPopover?, closedBy: Int?
    private lazy var toggleButton = IconButton("sidebar.left", "Hide Sidebar") { [unowned self] in toggle() }
    private lazy var back = IconButton("arrow.left", "Back") { [unowned self] in browser.selected?.webView?.goBack() }
    private lazy var forward = IconButton("arrow.right", "Forward") { [unowned self] in browser.selected?.webView?.goForward() }
    private lazy var reload = IconButton("arrow.clockwise", "Reload") { [unowned self] in
        guard let v = browser.selected?.webView else { return }
        if v.isLoading { v.stopLoading() } else { v.reload() }
    }

    init(_ browser: Browser) {
        self.browser = browser; favorites = FavoritesView(browser)
        super.init(frame: .zero)
        favorites.menuFor = { [unowned self] in menu(for: $0) }
        favorites.dragEnded = { [unowned self] in endDrag() }
        registerForDraggedTypes([tabDragType])
        address.clicked = { [unowned self] in editAddress() }
        address.controls.action = { [unowned self] in showControls() }
        pager.wantsLayer = true; pager.layer?.masksToBounds = true
        pager.pressed = { [unowned self] in if spring != nil { rest() } }
        dock.pick = { browser.go(to: $0) }
        dock.menuFor = { [unowned self] in menu(for: $0) }
        dock.history.action = { [unowned self] in showHistory() }
        dock.add.action = { [unowned self] in addMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: -52), in: dock.add) }
        pager.current = { [unowned self] in pages.isEmpty ? nil : page }
        [toggleButton, back, forward, reload, address, favorites, pager, dock].forEach(addSubview)
        dock.isHidden = browser.kind != .main
        syncPages()
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width
        let first = lightsEnd + 20, top = Style.rowY
        let step = min(34, (w - 22 - first) / 3)       // closer together when narrow, so they never reach the sidebar button
        for (b, x) in zip([toggleButton, back, forward, reload], [first, w - 22 - 2 * step, w - 22 - step, w - 22]) {
            b.frame = NSRect(x: x - 14, y: top - 14, width: 28, height: 28)
        }
        address.frame = NSRect(x: Style.pad, y: top + 22, width: w - 2 * Style.pad, height: 36)
        let tiles = favorites.height(for: w - 2 * Style.pad)
        favorites.frame = NSRect(x: Style.pad, y: top + 66, width: w - 2 * Style.pad, height: tiles)
        let space = top + (tiles > 0 ? tiles + 8 : 0)
        pager.frame = NSRect(x: 0, y: space + 70, width: w, height: max(0, bounds.height - space - 70 - (dock.isHidden ? 0 : SpaceDock.height)))
        dock.frame = NSRect(x: 0, y: bounds.height - SpaceDock.height, width: w, height: SpaceDock.height)
        placePages()
    }

    // Empty parts of the sidebar move the window, like a title bar.
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: event) }
    }

    func reloadList() {
        syncPages(); pages.forEach { $0.reload() }
        favorites.reload(); glide()
    }

    /// Brings the shown tab into view in the list. A space that isn't on screen yet gets there before it slides in.
    func reveal() { if let t = browser.selected { page.reveal(t, animated: !page.isHidden) } }

    // MARK: Spaces

    private var pages: [SpacePage] = []
    private var strip: [SpacePage] = []          // the pages side by side now; just two while jumping past others
    private var position: CGFloat = 0            // which page of the strip is in view, with fractions while sliding
    private var spring: Slide?                   // the slide macOS is playing now
    private var fling: CGFloat = 0               // pages per second when the fingers lift
    private var page: SpacePage { pages.first { $0.space === browser.space } ?? pages[0] }

    private func syncPages() {
        let old = pages
        pages = browser.spaces.map { s in old.first { $0.space === s } ?? SpacePage(s, self) }
        for p in old where !pages.contains(where: { $0 === p }) { p.removeFromSuperview() }
        for p in pages where p.superview == nil { pager.addSubview(p) }
        dock.show(browser.spaces)
        if !pages.elementsEqual(old, by: ===) { rest() } else { placePages() }
        warmUp()
    }
    /// Stops any sliding with the current space in view.
    private func rest() {
        stop()
        strip = pages; position = CGFloat(pages.firstIndex { $0 === page } ?? 0)
        placePages()
    }
    /// Ends the slide where it is now, so that something else can take over from there.
    private func stop() {
        guard let s = spring else { return }
        spring = nil; position = s.target + s.away(CGFloat(CACurrentMediaTime() - s.start))
        for p in pages { p.layer?.removeAnimation(forKey: "slide") }
        dock.stop()
    }
    /// Builds the lists of the spaces that haven't been in view yet, one at a time, so the first swipe to them doesn't have to.
    private func warmUp() {
        guard !warming else { return }
        warming = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            warming = false
            guard let p = pages.first(where: { !$0.warm && $0.isHidden }), pager.bounds.width > 0 else { return }
            if spring == nil, finger == nil, window?.occlusionState.contains(.visible) == true {
                p.alphaValue = 0; p.isHidden = false; p.frame = pager.bounds; p.shift = 0
                p.build(); CATransaction.flush()
                p.isHidden = true; p.alphaValue = 1
            }
            warmUp()
        }
    }
    private var warming = false
    private func placePages() {
        let size = pager.bounds.size
        if let s = spring {
            if s.width != size.width { return rest() }
            return            // macOS is moving them
        }
        for p in pages where !strip.contains(where: { $0 === p }) { p.isHidden = true }
        for (i, p) in strip.enumerated() {
            let away = CGFloat(i) - position
            p.isHidden = abs(away) >= 1
            p.frame = NSRect(origin: .zero, size: size); p.shift = (away * size.width * 2).rounded() / 2
        }
        dock.light { s in self.strip.firstIndex { $0.space === s }.map { max(0, 1 - abs(CGFloat($0) - self.position)) } ?? 0 }
    }

    /// Slides to the browser's current space. Spaces in between are skipped, as if the two were neighbors.
    func slideToSpace() {
        let speed = fling; fling = 0
        stop()
        if strip.count != pages.count {
            // Interrupted mid-jump: carry on from whichever page is closest.
            let near = strip[min(strip.count - 1, max(0, Int(position.rounded())))]
            strip = pages; position = CGFloat(pages.firstIndex { $0 === near } ?? 0)
        }
        let to = CGFloat(pages.firstIndex { $0 === page } ?? 0)
        if abs(to - position) > 1.01 {
            let near = pages[min(pages.count - 1, max(0, Int(position.rounded())))]
            strip = to > position ? [near, page] : [page, near]; position = to > position ? 0 : 1
        }
        settle(speed: speed)
    }
    /// Slides to the current space. macOS plays it outside of this app, so it stays smooth while a page is being opened.
    private func settle(speed: CGFloat) {
        let width = pager.bounds.width
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || window?.occlusionState.contains(.visible) != true || width <= 0 { return rest() }
        let target = CGFloat(strip.firstIndex { $0 === page } ?? 0)
        var s = Slide(target: target, from: position - target, speed: speed, width: width)
        guard s.duration > 0 else { return rest() }
        let path = s.path
        placePages()
        for (i, p) in strip.enumerated() {
            // Every page that comes by on the way, even if it isn't in view yet.
            guard path.contains(where: { abs(CGFloat(i) - target - $0) < 1 }) else { continue }
            p.isHidden = false
            let a = CAKeyframeAnimation(keyPath: "sublayerTransform.translation.x")
            a.values = path.map { (CGFloat(i) - target - $0) * width }
            a.duration = s.duration; a.fillMode = .forwards; a.isRemovedOnCompletion = false; a.calculationMode = .linear
            p.layer?.add(a, forKey: "slide")
        }
        dock.slide(s.duration) { space in path.map { x in self.strip.firstIndex { $0.space === space }.map { max(0, 1 - abs(CGFloat($0) - target - x)) } ?? 0 } }
        pager.layoutSubtreeIfNeeded()
        CATransaction.flush()                 // off it goes, before anything slow
        s.start = CACurrentMediaTime(); spring = s
        let id = s.id
        DispatchQueue.main.asyncAfter(deadline: .now() + s.duration) { [weak self] in if let self, spring?.id == id { rest(); warmUp() } }
    }

    // A two-finger gesture that starts sideways moves the spaces; any other scrolls the list. It stays what it started as.
    private var sideways: Bool?, waiting: [NSEvent] = [], sorting = false
    private var finger: (start: CGFloat, moved: CGFloat, home: Int, speed: CGFloat, time: TimeInterval)?

    override func scrollWheel(with e: NSEvent) { sort(e) { _ in } }
    func sort(_ e: NSEvent, list: (NSEvent) -> Void) {
        guard !sorting else { return }            // the list passing on what it didn't use
        sorting = true; defer { sorting = false }
        if e.phase.isEmpty && e.momentumPhase.isEmpty { return list(e) }        // a mouse wheel
        if e.phase.contains(.began) || e.phase.contains(.mayBegin) { sideways = nil; waiting = [] }
        if let sideways {
            if !sideways { list(e) } else if e.momentumPhase.isEmpty { swipe(e) }
            return
        }
        waiting.append(e)
        let x = abs(waiting.reduce(0) { $0 + $1.scrollingDeltaX }), y = abs(waiting.reduce(0) { $0 + $1.scrollingDeltaY })
        if x == 0 && y == 0 && e.phase.isDisjoint(with: [.ended, .cancelled]) { return }
        sideways = x > y
        for e in waiting { if x > y { swipe(e) } else { list(e) } }
        waiting = []
    }
    private func swipe(_ e: NSEvent) {
        if finger == nil {
            stop()
            if strip.count != pages.count { rest() }
            finger = (position, 0, pages.firstIndex { $0 === page } ?? 0, 0, e.timestamp)
        }
        guard var f = finger else { return }
        let step = -e.scrollingDeltaX / max(1, pager.bounds.width), dt = e.timestamp - f.time
        f.moved += step
        if dt > 0 { f.speed = dt > 0.08 ? 0 : f.speed * 0.6 + step / dt * 0.4; f.time = e.timestamp }
        finger = f
        // One space per swipe, and a soft stop past the first and last.
        func soft(_ d: CGFloat) -> CGFloat { 0.4 * (1 - 1 / (d * 1.5 + 1)) }
        let end = CGFloat(pages.count - 1), at = min(CGFloat(f.home + 1), max(CGFloat(f.home - 1), f.start + f.moved))
        position = at < 0 ? -soft(-at) : at > end ? end + soft(at - end) : at
        placePages()
        guard !e.phase.isDisjoint(with: [.ended, .cancelled]) else { return }
        finger = nil
        let away = position - CGFloat(f.home)
        var to = f.home
        if e.phase.contains(.ended) {
            if away > 0.02, f.speed > 1 || (away > 0.5 && f.speed > -1) { to += 1 }
            if away < -0.02, f.speed < -1 || (away < -0.5 && f.speed < 1) { to -= 1 }
        }
        to = min(pages.count - 1, max(0, to))
        if to == f.home { settle(speed: f.speed) } else { fling = f.speed; browser.go(to: pages[to].space) }
    }

    func menu(for s: Space) -> NSMenu {
        let m = NSMenu(); m.autoenablesItems = false
        m.addItem(ActionItem("Edit Space…") { [unowned self] in edit(s) })
        let delete = ActionItem("Delete Space…") { [unowned self] in remove(s) }
        delete.isEnabled = browser.spaces.count > 1; m.addItem(delete)
        return m
    }
    private func addMenu() -> NSMenu {
        let m = NSMenu()
        m.addItem(ActionItem("New Tab…") { [unowned self] in newTab() })
        m.addItem(ActionItem("New Space…") { [unowned self] in addSpace() })
        return m
    }
    func addSpace() { edit(browser.addSpace()) }
    private func edit(_ s: Space) {
        guard let v = dock.icon(for: s) else { return }
        layoutSubtreeIfNeeded(); editor?.close()
        let p = NSPopover(); p.behavior = .transient; p.contentViewController = SpaceEditor(s) { [unowned self] in browser.edited(s) }
        p.show(relativeTo: v.bounds, of: v, preferredEdge: .minY)
        editor = p
    }
    private func remove(_ s: Space) {
        guard !s.all.isEmpty, let window else { return browser.remove(s) }
        let a = NSAlert(), n = s.all.count
        a.messageText = "Delete “\(s.name)”?"; a.informativeText = "Its \(n == 1 ? "tab or pin is" : "\(n) tabs and pins are") deleted too."
        a.addButton(withTitle: "Delete").hasDestructiveAction = true; a.addButton(withTitle: "Cancel")
        a.beginSheetModal(for: window) { [unowned self] in if $0 == .alertFirstButtonReturn { browser.remove(s) } }
    }

    // MARK: Moving

    /// Close to Arc's "firmSlow" spring, which settles in 0.35 s.
    private func animate(implicit: Bool, _ change: () -> Void, done: (() -> Void)? = nil) {
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || window?.isVisible != true
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = still ? 0 : 0.35; c.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            c.allowsImplicitAnimation = implicit
            change()
        }, completionHandler: done)
    }
    /// Moves the tiles, the space name and the list to where they now belong.
    private func glide() { animate(implicit: true) { needsLayout = true; favorites.needsLayout = true; layoutSubtreeIfNeeded() } }

    /// Slides a tab between pins and tabs. To or from the favorites, its icon flies across.
    func animateMove(of t: Tab) {
        let page = page, start = iconFrame(of: t), old = page.row(of: t)
        animate(implicit: false) { page.moveRow(of: t) }
        let new = page.row(of: t)
        favorites.reload(); refresh(); glide()
        guard (old == nil) != (new == nil), let start, let end = iconFrame(of: t) else { return }
        let ghost = NSImageView(frame: start)
        ghost.image = t.icon ?? globe; ghost.contentTintColor = Style.dim; ghost.imageScaling = .scaleProportionallyUpOrDown
        addSubview(ghost)
        let tile = favorites.tile(for: t)
        tile?.icon.isHidden = true
        animate(implicit: false, { ghost.animator().frame = end }, done: { ghost.removeFromSuperview(); tile?.icon.isHidden = false })
    }
    private func iconFrame(of t: Tab) -> NSRect? {
        if let v = favorites.tile(for: t) { return convert(NSRect(x: v.bounds.midX - 8, y: v.bounds.midY - 8, width: 16, height: 16), from: v) }
        guard let r = page.frame(of: t) else { return nil }
        return NSRect(x: 18, y: convert(r, from: page).midY - 8, width: 16, height: 16)
    }

    func menu(for t: Tab) -> NSMenu? {
        if browser.kind != .main {
            let m = spacesMenu(for: t); m.insertItem(.sectionHeader(title: "Open in"), at: 0); m.addItem(.separator())
            addMemory(m, t)
            m.addItem(ActionItem("Close Tab") { [unowned self] in browser.close(t) })
            return m
        }
        let m = NSMenu(), place = browser.place(of: t)
        m.addItem(ActionItem(place == .favorites ? "Remove from Favorites" : "Add to Favorites") { [unowned self] in browser.move(t.id, to: place == .favorites ? .pins : .favorites, animated: true) })
        m.addItem(ActionItem(t.pinned ? "Unpin Tab" : "Pin Tab") { [unowned self] in browser.move(t.id, to: t.pinned ? .tabs : .pins, animated: true) })
        if place != .favorites, browser.spaces.count > 1 {
            let others = NSMenu(), i = NSMenuItem(title: "Move to Space", action: nil, keyEquivalent: "")
            for s in browser.spaces where s !== browser.space {
                let to = ActionItem(s.name) { [unowned self] in browser.move(t.id, to: place, in: s) }
                to.image = SpaceIcon.image(s.icon); others.addItem(to)
            }
            i.submenu = others; m.addItem(i)
        }
        m.addItem(.separator()); addMemory(m, t)
        if !t.pinned || t.webView != nil {
            m.addItem(ActionItem(t.pinned ? "Unload Page" : "Close Tab") { [unowned self] in browser.close(t) })
        }
        return m
    }

    private func addMemory(_ m: NSMenu, _ t: Tab) {
        let keep = ActionItem("Keep Loaded") { [unowned self] in browser.setStays(t, !t.stays) }
        keep.state = t.stays ? .on : .off; m.addItem(keep)
        if !t.pinned, t.webView != nil, !browser.isOnScreen(t) { m.addItem(ActionItem("Unload Page") { [unowned self] in browser.rest(t) }) }
    }
    private func spacesMenu(for t: Tab) -> NSMenu {
        let m = NSMenu()
        for s in Browser.main.spaces { let i = ActionItem(s.name) { [unowned self] in browser.give(t, to: s) }; i.image = SpaceIcon.image(s.icon); m.addItem(i) }
        return m
    }
    func showSpaces(for t: Tab) { spacesMenu(for: t).popUp(positioning: nil, at: NSPoint(x: 0, y: address.bounds.height + 4), in: address) }

    private func showControls() {
        if let panel { panel.close(); return }
        if let e = NSApp.currentEvent, e.type == .leftMouseUp, e.eventNumber == closedBy { return }
        guard let t = browser.selected, let v = SitePanel(browser, t) else { return }
        let p = NSPopover(), c = NSViewController()
        c.view = v; p.contentViewController = c; p.contentSize = v.frame.size; p.behavior = .transient; p.delegate = self
        v.close = { [weak p] in p?.close() }
        panel = p; address.open = true
        p.show(relativeTo: address.controls.bounds, of: address.controls, preferredEdge: .maxY)
    }
    func popoverWillClose(_ n: Notification) {
        guard n.object as? NSPopover === panel else { return }
        panel = nil; address.open = false
        // The click that closes it may be on the button itself, which would open it again.
        if let e = NSApp.currentEvent, e.type == .leftMouseDown { closedBy = e.eventNumber }
    }

    func refresh(_ t: Tab? = nil) {
        pages.forEach { $0.refresh(t) }
        favorites.refresh()
        let v = browser.selected?.webView
        address.text = browser.selected?.url.shortHost ?? ""; address.isSite = browser.selected.flatMap { Sites.key($0.url) } != nil
        if let p = panel, let c = p.contentViewController?.view as? SitePanel { if c.fits(browser.selected) { c.refresh() } else { p.close() } }
        back.enabled = v?.canGoBack ?? false
        forward.enabled = v?.canGoForward ?? false
        reload.enabled = v != nil
        reload.image.image = symbol(v?.isLoading == true ? "xmark" : "arrow.clockwise", 14)
    }

    // MARK: Dragging

    func endDrag() { if favorites.drag != nil { favorites.drag = nil; glide() } }

    // Anything dropped above the list becomes a favorite.
    override func draggingEntered(_ info: NSDraggingInfo) -> NSDragOperation { draggingUpdated(info) }
    override func draggingUpdated(_ info: NSDraggingInfo) -> NSDragOperation {
        guard browser.kind == .main, let s = info.draggingPasteboard.string(forType: tabDragType), let id = UUID(uuidString: s) else { return [] }
        let p = convert(info.draggingLocation, from: nil)
        let at = p.y < pager.frame.minY + 32 ? favorites.index(at: favorites.convert(p, from: self), for: id) : nil
        if favorites.drag?.id != id || favorites.drag?.at != at { favorites.drag = (id, at); glide() }
        return at == nil ? [] : .move
    }
    override func draggingExited(_ info: NSDraggingInfo?) { if favorites.drag?.at != nil { favorites.drag?.at = nil; glide() } }
    override func performDragOperation(_ info: NSDraggingInfo) -> Bool {
        guard let d = favorites.drag, var at = d.at else { return false }
        if let i = browser.favorites.firstIndex(where: { $0.id == d.id }), at >= i { at += 1 }
        favorites.drag = nil
        browser.move(d.id, to: .favorites, at: at)
        return true
    }
}

private final class AddressBox: HoverView {
    var clicked: () -> Void = {}
    let controls = IconButton("slider.horizontal.2.square", "Site Settings", size: 18) {}
    /// Only websites have settings; the history page doesn't.
    var isSite = false { didSet { controls.isHidden = !isSite; needsLayout = true } }
    /// The button stays while its popover is open.
    var open = false { didSet { hoverChanged() } }
    private let field = label("Search…", .systemFont(ofSize: 13), Style.dim), search = NSImageView()
    /// Empty when no tab is open; the box then shows a magnifying glass, like Arc.
    var text = "" {
        didSet {
            field.stringValue = text.isEmpty ? "Search…" : text; field.textColor = text.isEmpty ? Style.dim : Style.address
            search.isHidden = !text.isEmpty;  needsLayout = true
        }
    }
    init() {
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = 12; layer?.cornerCurve = .continuous; layer?.backgroundColor = Style.field.cgColor
        controls.image.contentTintColor = Style.dim
        search.image = symbol("magnifyingglass", 13); search.contentTintColor = Style.dim; search.imageScaling = .scaleNone
        controls.isHidden = true; controls.alphaValue = 0
        [field, search, controls].forEach(addSubview)
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel("Address")
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() { super.layout(); let x: CGFloat = text.isEmpty ? 34 : 12; field.frame = NSRect(x: x, y: 9.5, width: bounds.width - ((hovering || open) && isSite ? 34 : 12) - x, height: 16); search.frame = NSRect(x: 10, y: 10, width: 16, height: 16); controls.frame = NSRect(x: bounds.width - 32, y: 5, width: 26, height: 26) }
    override func hoverChanged() {
        layer?.backgroundColor = (hovering ? Style.fieldHover : Style.field).cgColor
        controls.alphaValue = hovering || open ? 1 : 0        // see-through instead of hidden, so a popup can still point at it
        needsLayout = true
    }
    override func hitTest(_ p: NSPoint) -> NSView? { !frame.contains(p) ? nil : !controls.isHidden && controls.frame.contains(convert(p, from: superview)) ? controls : self }
    override func mouseDown(with event: NSEvent) { clicked() }
    override func accessibilityPerformPress() -> Bool { clicked(); return true }
}

/// Arc's spring, measured from its own demo: critically damped, 0.2 s. Distances are in pages.
private struct Slide {
    let id = UUID(), target: CGFloat, from: CGFloat, speed: CGFloat, width: CGFloat
    private(set) var duration: Double = 0
    var start: CFTimeInterval = 0
    init(target: CGFloat, from: CGFloat, speed: CGFloat, width: CGFloat) {
        self.target = target; self.from = from; self.speed = speed; self.width = width
        while duration < 1, abs(away(duration)) > 0.0008 { duration += 1 / 240 }
    }
    /// How far from the target after `t` seconds. It stops there instead of swinging past.
    func away(_ t: CGFloat) -> CGFloat {
        let k = 2 * CGFloat.pi / 0.2, x = (from + (speed + k * from) * t) * exp(-k * t)
        return x * from <= 0 ? 0 : x
    }
    var path: [CGFloat] { let n = max(2, Int((duration * 240).rounded()) + 1); return (0..<n).map { $0 == n - 1 ? 0 : away(CGFloat(duration) * CGFloat($0) / CGFloat(n - 1)) } }
}

/// Holds the pages, all of them in the same place: AppKit doesn't draw what it thinks is out of view, so only their layers move.
/// A click ends a slide first, so it lands on what's under the pointer.
private final class Pager: FlippedView {
    var pressed: () -> Void = {}, current: () -> NSView? = { nil }
    override func hitTest(_ p: NSPoint) -> NSView? {
        if let t = NSApp.currentEvent?.type, [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(t), frame.contains(p) { pressed() }
        guard frame.contains(p) else { return nil }
        return current()?.hitTest(convert(p, from: superview)) ?? self
    }
}
