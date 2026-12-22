import AppKit
import WebKit

/// A window that shows a page, with everything that can lie on top of it.
protocol PageHost: NSView {
    var page: Tab? { get }
    var content: NSView { get }
    var command: CommandBar { get }
    var fill: FillMenu { get }
    var save: SaveCard { get }
    var ask: AskCard { get }
    var toast: Toast { get }
    var zoomPill: Toast { get }
    var finder: FindBar { get }
    /// What lies on top: the peeked page if there is one, or else this.
    var front: PageHost { get }
}
extension PageHost {
    var front: PageHost { self }
    func nilUnless(_ test: (PageHost) -> Bool) -> PageHost? { test(self) ? self : nil }
}

/// Keeps a window's traffic lights in the middle of a row, moved as one group. Their spacing stays the macOS default.
final class Lights {
    private unowned let window: NSWindow
    private let row: CGFloat
    private var xs: [CGFloat] = [], placing = false
    /// macOS sometimes lays its title bar out again; this is called to put the group back.
    var moved: () -> Void = {}
    init(_ window: NSWindow, row: CGFloat) { self.window = window; self.row = row }

    /// Returns where the last light ends.
    func place(x: CGFloat = 0) -> CGFloat? {
        let lights = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap(window.standardWindowButton)
        guard !placing, !window.styleMask.contains(.fullScreen), lights.count == 3, let box = lights[0].superview?.superview else { return nil }
        if xs.isEmpty {
            xs = lights.map(\.frame.origin.x)
            for v in [box, lights[0]] {
                v.postsFrameChangedNotifications = true
                NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: v, queue: nil) { [weak self] _ in if let self, !placing { moved() } }
            }
        }
        placing = true; defer { placing = false }
        let h = row * 2
        box.frame = NSRect(x: x, y: window.frame.height - h, width: 80, height: h)
        let shift = Style.lightsInset - (xs[0] + lights[0].frame.width / 2)
        for (b, x) in zip(lights, xs) {
            let p = NSPoint(x: x + shift, y: (h - b.frame.height) / 2)
            if b.frame.origin != p { b.setFrameOrigin(p) }
        }
        return lights[2].frame.maxX
    }
}

/// Set up like Arc's little window: a panel that takes the keyboard without activating the app, so macOS doesn't switch desktops,
/// and that may lie over another app's full-screen window.
final class LittlePanel: NSPanel {
    override var contentLayoutRect: NSRect { contentView?.frame ?? super.contentLayoutRect }       // see MainWindow
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) {}          // Escape would close a panel

    func appear() {
        let first = !isVisible
        if first { animationBehavior = .none; alphaValue = 0 }
        // Comes to the desktop in view, then stays there.
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        orderFrontRegardless(); makeKey()
        if first, Growth(self) == nil { alphaValue = 1 }
        DispatchQueue.main.async { [weak self] in self?.collectionBehavior.remove(.moveToActiveSpace); self?.animationBehavior = .documentWindow }
    }
    /// Going full screen itself takes an ordinary window; `settle` turns it back.
    override func toggleFullScreen(_ sender: Any?) {
        if !styleMask.contains(.fullScreen) { styleMask.remove(.nonactivatingPanel); collectionBehavior = .fullScreenPrimary; NSApp.activate(ignoringOtherApps: true) }
        super.toggleFullScreen(sender)
    }
    func settle() { styleMask.insert(.nonactivatingPanel); collectionBehavior = .fullScreenAuxiliary }
}

/// A small window with one page and no sidebar, for links from other apps. Its page can move into a space.
final class Little: NSObject, NSWindowDelegate {
    static let linksInTab = "linksInTab"
    private static let savedSize = "littleSize"
    let window: LittlePanel, view: LittleView
    var closed: (Little) -> Void = { _ in }
    let browser: Browser
    private let lights: Lights, isPopup: Bool

    init(_ browser: Browser, _ tab: Tab?, size: NSSize?, count: Int) {
        self.browser = browser; isPopup = size != nil
        view = LittleView(browser)
        let screen = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var z = UserDefaults.standard.string(forKey: Little.savedSize).map(NSSizeFromString) ?? NSSize(width: 1000, height: 760)
        if let size { z = NSSize(width: size.width + 2 * Style.gutter, height: size.height + LittleView.bar + Style.gutter) }       // what the page asked for
        z = NSSize(width: min(max(z.width, 560), screen.width), height: min(max(z.height, 360), screen.height))
        let step = CGFloat(count % 6) * 24
        let at = NSPoint(x: min(screen.midX - z.width / 2 + step, screen.maxX - z.width), y: max(screen.midY - z.height / 2 - step, screen.minY))
        window = LittlePanel(contentRect: NSRect(origin: at, size: z), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
        lights = Lights(window, row: LittleView.bar / 2)
        super.init()
        window.titlebarAppearsTransparent = true; window.titleVisibility = .hidden; window.title = "Parabola"
        window.isOpaque = false; window.backgroundColor = .clear; window.minSize = NSSize(width: 560, height: 360)
        window.isReleasedWhenClosed = false; window.delegate = self; window.contentView = view
        window.hidesOnDeactivate = false; window.isExcludedFromWindowsMenu = false
        lights.moved = { [weak self] in self?.placeLights() }
        view.didLayout = { [weak self] in self?.placeLights() }
        view.openIn = { [weak self] in self?.keep(in: $0) }
        view.command.opens = { [weak self] in self?.go($0) }
        // An empty window goes away with its command bar, unless an address was just entered.
        view.command.closed = { [weak self] in DispatchQueue.main.async { if let self { if self.view.page == nil { self.window.close() } else { self.view.focus() } } } }
        if let tab { view.show(tab) }
        placeLights()
    }

    private func go(_ u: URL) {
        if u.kind != "web" { browser.open(u); browser.window?.makeKeyAndOrderFront(nil) }
        else if let t = view.page { t.load(delegate: browser).load(URLRequest(url: u)) }
        else { view.show(browser.openLoose(u)) }
    }
    /// Moves the page into a space as it is, without loading it again.
    func keep(in s: Space) {
        guard let t = view.page else { return }
        view.finder.hide(); view.show(nil)
        browser.keep(t, in: s)
        browser.window?.makeKeyAndOrderFront(nil)
        window.close()
    }

    private func placeLights() { if let end = lights.place() { view.lightsEnd = end } }
    func windowDidResize(_ n: Notification) { placeLights() }
    func windowDidBecomeKey(_ n: Notification) { placeLights(); view.refresh() }
    func windowDidExitFullScreen(_ n: Notification) { window.settle(); placeLights() }
    func windowDidEndLiveResize(_ n: Notification) { if !isPopup { UserDefaults.standard.set(NSStringFromSize(window.frame.size), forKey: Little.savedSize) } }
    func windowWillClose(_ n: Notification) { if let t = view.page { view.show(nil); browser.dropLoose(t) }; DispatchQueue.main.async { self.closed(self) } }
}

/// The page and its bar, filling a little window or lying in the main one as a card.
final class LittleView: FlippedView, PageHost {
    static let bar: CGFloat = 44
    private let card: Bool
    var close: () -> Void = {}
    private(set) var page: Tab?
    let content = NSView(), command: CommandBar, fill = FillMenu(), save = SaveCard(), ask = AskCard(), toast = Toast(), zoomPill = Toast(centered: true), finder = FindBar()
    var didLayout: () -> Void = {}, openIn: (Space) -> Void = { _ in }
    var lightsEnd: CGFloat = 73 { didSet { if lightsEnd != oldValue { needsLayout = true } } }
    private let browser: Browser
    private let tint = NSView(), glass = NSVisualEffectView(), loading = LoadingBar(), address = AddressPill(), open = OpenButton()
    private lazy var back = IconButton("arrow.left", "Back") { [unowned self] in page?.webView?.goBack() }
    private lazy var cross = IconButton("xmark", "Close Peek", size: 13) { [unowned self] in close() }
    private lazy var link = IconButton("link", "Copy URL", size: 13) { NSApp.sendAction(#selector(App.copyURL), to: nil, from: nil) }

    init(_ browser: Browser, card: Bool = false) {
        self.browser = browser; self.card = card; command = CommandBar(browser)
        super.init(frame: .zero)
        if card {
            dress(self, radius: 12)
            shadow = NSShadow(); shadow?.shadowBlurRadius = 40; shadow?.shadowOffset = NSSize(width: 0, height: 12); shadow?.shadowColor = .black.withAlphaComponent(0.5)
            command.closed = { [unowned self] in focus() }
            command.opens = { [unowned self] u in
                if u.kind == "web", let page { page.load(delegate: browser).load(URLRequest(url: u)) } else { browser.open(u) }
            }
        }
        glass.material = .hudWindow; glass.blendingMode = .behindWindow; glass.state = .active
        tint.wantsLayer = true; tint.layer?.backgroundColor = NSColor(white: 0, alpha: browser.kind == .secret ? 0.78 : 0.45).cgColor
        content.wantsLayer = true; content.layer?.cornerRadius = Style.contentRadius; content.layer?.cornerCurve = .continuous
        content.layer?.masksToBounds = true; content.layer?.backgroundColor = Style.emptyPage.cgColor
        (card ? [cross] : [glass, tint]).forEach(addSubview)
        [content, back, address, link, open, loading, finder, fill, save, ask, toast, zoomPill, command].forEach(addSubview)
        address.clicked = { [unowned self] in command.show(newTab: page == nil) }
        open.clicked = { [unowned self] in openIn(browser.space) }
        open.more = { [unowned self] in showSpaces() }
        command.page = { [unowned self] in page }
        finder.page = { [unowned self] in page?.webView }
        finder.closed = { [unowned self] in focus() }
        fill.managePasswords = { NSApp.sendAction(#selector(App.showPasswords), to: nil, from: nil) }
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    func focus() { window?.makeFirstResponder(page?.webView) }
    func show(_ t: Tab?) {
        page = t
        content.subviews.forEach { $0.removeFromSuperview() }
        if let t { _ = t.load(delegate: browser); if let box = t.holder { content.addSubview(box) } }
        needsLayout = true; layoutSubtreeIfNeeded(); refresh()
        if command.isHidden { focus() }
    }
    func refresh() {
        let v = page?.webView
        address.text = page?.url.shortHost ?? ""
        back.isHidden = v?.canGoBack != true
        for b in [link, open] { b.isHidden = page == nil }
        open.show(browser.space, Command.all.first { $0.id == "openIn" }.flatMap { Shortcuts.shared[$0]?.text } ?? "")
        loading.set(v?.isLoading ?? false); ask.show(page)
        if !card { window?.title = page?.title ?? "Parabola" }
        needsLayout = true
    }
    func showSpaces() {
        guard page != nil else { return }
        let m = NSMenu()
        for s in browser.spaces { let i = ActionItem(s.name) { [unowned self] in openIn(s) }; i.image = SpaceIcon.image(s.icon); m.addItem(i) }
        m.popUp(positioning: nil, at: NSPoint(x: 0, y: open.bounds.height + 4), in: open)
    }

    override func layout() {
        super.layout()
        if !card, safeAreaInsets.top != 0 { additionalSafeAreaInsets.top -= safeAreaInsets.top }       // see RootView
        glass.frame = bounds; tint.frame = bounds; command.frame = bounds
        let w = bounds.width, g = card ? 8 : Style.gutter, mid = Self.bar / 2, left = card ? g + 28 : lightsEnd + 12
        cross.frame = NSRect(x: g, y: mid - 14, width: 28, height: 28)
        let area = NSRect(x: g, y: Self.bar, width: w - 2 * g, height: max(0, bounds.height - Self.bar - g))
        content.frame = area
        content.subviews.forEach { $0.frame = content.bounds }
        let o = open.isHidden ? 0 : open.fittingWidth
        open.frame = NSRect(x: w - g - o, y: mid - 14, width: o, height: 28)
        link.frame = NSRect(x: open.frame.minX - 34, y: mid - 14, width: 28, height: 28)
        back.frame = NSRect(x: left + (card ? 4 : 0), y: mid - 14, width: 28, height: 28)
        // In the middle of the window, or as close to it as the buttons allow.
        let from = back.isHidden ? left : back.frame.maxX + 6, to = open.isHidden ? w - g : link.frame.minX - 6
        let size = min(340, max(80, to - from))
        address.frame = NSRect(x: min(max(w / 2 - size / 2, from), to - size), y: mid - 14, width: size, height: 28)
        loading.frame = NSRect(x: area.midX - LoadingBar.size.width / 2, y: Self.bar - 5.5, width: LoadingBar.size.width, height: LoadingBar.size.height)
        finder.place(in: area); save.place(in: area); ask.place(in: area); toast.place(in: area); zoomPill.place(in: area)
        didLayout()
    }
    override func scrollWheel(with event: NSEvent) { if !card { super.scrollWheel(with: event) } }
    override func mouseDown(with event: NSEvent) { if card { return }; if event.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: event) } }
}

private final class AddressPill: HoverView {
    var clicked: () -> Void = {}
    private let field = label("", .systemFont(ofSize: 13), Style.title)
    var text = "" { didSet { field.stringValue = text.isEmpty ? "Search…" : text; field.textColor = text.isEmpty ? Style.dim : Style.title } }
    init() {
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = 8; layer?.cornerCurve = .continuous; layer?.backgroundColor = Style.field.cgColor
        field.alignment = .center; addSubview(field)
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel("Address")
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() { super.layout(); field.frame = NSRect(x: 10, y: 5.5, width: bounds.width - 20, height: 16) }
    override func hoverChanged() { layer?.backgroundColor = (hovering ? Style.fieldHover : Style.field).cgColor }
    override func hitTest(_ p: NSPoint) -> NSView? { frame.contains(p) ? self : nil }
    override func mouseDown(with event: NSEvent) { clicked() }
    override func accessibilityPerformPress() -> Bool { clicked(); return true }
}

/// "Open in Work ⌘O", with an arrow for the other spaces.
private final class OpenButton: HoverView {
    var clicked: () -> Void = {}, more: () -> Void = {}
    private let verb = label("Open in", .systemFont(ofSize: 13, weight: .medium), Style.title), name = label("", .systemFont(ofSize: 13, weight: .medium), Style.bright)
    private let keys = label("", .systemFont(ofSize: 12), Style.dim), icon = NSImageView(), arrow = NSImageView(), line = NSView()
    init() {
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = 8; layer?.cornerCurve = .continuous; layer?.backgroundColor = Style.field.cgColor
        icon.contentTintColor = Style.bright; icon.imageScaling = .scaleProportionallyUpOrDown
        arrow.image = symbol("chevron.down", 10); arrow.contentTintColor = Style.dim; arrow.imageScaling = .scaleNone
        line.wantsLayer = true; line.layer?.backgroundColor = Style.separator.cgColor
        [verb, icon, name, keys, line, arrow].forEach(addSubview)
        setAccessibilityElement(true); setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(_ s: Space, _ shortcut: String) {
        icon.image = SpaceIcon.image(s.icon); name.stringValue = s.name; keys.stringValue = shortcut
        setAccessibilityLabel("Open in \(s.name)"); needsLayout = true
    }
    private func width(_ l: NSTextField) -> CGFloat { l.stringValue.isEmpty ? 0 : ceil(l.intrinsicContentSize.width) + 4 }          // labels need a little more than their text
    private var nameWidth: CGFloat { min(120, width(name)) }
    var fittingWidth: CGFloat { 8 + width(verb) + 3 + 14 + 3 + nameWidth + (keys.stringValue.isEmpty ? 0 : 4 + width(keys)) + 6 + 25 }
    override func layout() {
        super.layout()
        var x: CGFloat = 8
        verb.frame = NSRect(x: x, y: 5.5, width: width(verb), height: 16); x += width(verb) + 3
        icon.frame = NSRect(x: x, y: 7, width: 14, height: 14); x += 17
        name.frame = NSRect(x: x, y: 5.5, width: nameWidth, height: 16); x += nameWidth + 4
        keys.frame = NSRect(x: x, y: 6, width: width(keys), height: 15)
        line.frame = NSRect(x: bounds.width - 25, y: 7, width: 1, height: 14)
        arrow.frame = NSRect(x: bounds.width - 24, y: 0, width: 24, height: 28)
    }
    override func hoverChanged() { layer?.backgroundColor = (hovering ? Style.fieldHover : Style.field).cgColor }
    override func hitTest(_ p: NSPoint) -> NSView? { !isHidden && frame.contains(p) ? self : nil }
    override func mouseDown(with e: NSEvent) { if convert(e.locationInWindow, from: nil).x > bounds.width - 25 { more() } }
    override func mouseUp(with e: NSEvent) { let p = convert(e.locationInWindow, from: nil); if bounds.contains(p), p.x <= bounds.width - 25 { clicked() } }
    override func accessibilityPerformPress() -> Bool { clicked(); return true }
}
