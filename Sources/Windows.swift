import AppKit
import WebKit

/// The page runs under the invisible title bar, so the whole window counts as usable. WebKit sizes the docked Web Inspector from this.
final class MainWindow: NSWindow {
    override var contentLayoutRect: NSRect { contentView?.frame ?? super.contentLayoutRect }
    /// A little window can have the keyboard while another app is active.
    override func makeKeyAndOrderFront(_ sender: Any?) { super.makeKeyAndOrderFront(sender); if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) } }
}

/// A full window with a sidebar: the main one with the spaces, or one that only has its own tabs.
final class BrowserWindow: NSObject, NSWindowDelegate {
    let browser: Browser, root: RootView, window: MainWindow
    private let lights: Lights
    private unowned let app: App
    var kind: Browser.Kind { browser.kind }

    init(_ app: App, _ kind: Browser.Kind = .main, beside other: BrowserWindow? = nil) {
        self.app = app
        browser = Browser(kind)
        if let other { browser.sidebarWidth = other.browser.sidebarWidth }
        root = RootView(browser)
        window = MainWindow(contentRect: NSRect(x: 0, y: 0, width: 1309, height: 908), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        lights = Lights(window, row: Style.rowY)
        super.init()
        window.titlebarAppearsTransparent = true; window.titleVisibility = .hidden
        window.title = kind == .main ? "Parabola" : kind == .plain ? "Parabola Window" : "Private Window"
        // Opaque: a see-through window is blended with everything behind it on every change, at over 1 W. See also Glass.
        window.isOpaque = true; window.backgroundColor = .black; window.minSize = NSSize(width: 640, height: 420)
        window.isReleasedWhenClosed = false; window.delegate = self; window.contentView = root
        lights.moved = { [weak self] in self?.placeLights() }
        if kind == .main { window.center(); window.setFrameAutosaveName("main") } else { place(beside: other?.window) }
        browser.window = window
        root.sidebar.newTab = { [weak app] in app?.newTab() }
        root.sidebar.editAddress = { [weak app] in app?.editAddress() }
        root.sidebar.showHistory = { [weak app] in app?.showHistory() }
        root.sidebar.toggle = { [weak app] in app?.toggleSidebar() }
        root.fill.managePasswords = { [weak app] in app?.showPasswords() }
        root.command.closed = { [weak self] in self?.root.focusFront() }
        root.finder.closed = { [weak self] in self?.root.focusFront() }
        root.finder.page = { [weak self] in self?.browser.selected?.webView }
        root.didLayout = { [weak self] in self?.placeLights() }
        connect()
    }

    /// The model tells the views what changed.
    private func connect() {
        browser.listChanged = { [weak self] in self?.root.sidebar.reloadList() }
        browser.spaceChanged = { [weak self] in self?.root.sidebar.refresh(); self?.root.sidebar.reveal(); self?.root.sidebar.slideToSpace() }
        browser.moved = { [weak self] in self?.root.sidebar.animateMove(of: $0) }
        browser.tabChanged = { [weak self] t in
            guard let self else { return }
            root.sidebar.refresh(t)
            app.little(showing: t)?.view.refresh()
            if t === browser.selected?.over { (root.front as? LittleView)?.refresh() }
            if t === browser.selected { root.loading.set(t.webView?.isLoading ?? false); root.ask.show(t) }
        }
        browser.selectionChanged = { [weak self] in
            guard let self else { return }
            root.finder.hide(); root.fill.hide(); root.save.tabChanged(to: browser.selected); root.ask.show(browser.selected); root.showPage(browser.selected); root.sidebar.refresh(); root.sidebar.reveal()
        }
        browser.peeked = { [weak self] in self?.root.showPeek(animated: true) }
        browser.showLoose = { [weak self] t, size in
            guard let self else { return }
            if let p = browser.parent(of: t) { browser.select(p) }
            else if let l = app.little(showing: t) { l.window.appear() } else { app.little(browser, t, size) }
        }
        browser.closeLoose = { [weak self] t in
            guard let self else { return }
            if let p = browser.parent(of: t) { if p === browser.selected { root.closePeek() } else { p.over = nil; browser.dropLoose(t) } }
            else { app.little(showing: t)?.window.close() }
        }
    }

    /// A little down and to the right of the window in front, and never past the edge of the screen.
    private func place(beside other: NSWindow?) {
        let screen = (other?.screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var f = other.flatMap { $0.isVisible && !$0.styleMask.contains(.fullScreen) ? $0.frame : nil } ?? screen.insetBy(dx: 40, dy: 30)
        f = f.offsetBy(dx: 28, dy: -28).intersection(screen)
        if f.width < window.minSize.width || f.height < window.minSize.height { f = screen.insetBy(dx: 60, dy: 50) }
        window.setFrame(f, display: false)
    }

    func placeLights() { if let end = lights.place(x: root.sidebar.frame.minX) { root.sidebar.lightsEnd = end } }
    func windowDidResize(_ n: Notification) { placeLights() }
    func windowDidBecomeKey(_ n: Notification) { placeLights(); app.cameForward(self) }
    func windowDidResignKey(_ n: Notification) { root.switcher.close() }
    func windowDidExitFullScreen(_ n: Notification) { placeLights() }
    func windowWillClose(_ n: Notification) { if kind != .main { app.closing(self) } }
}
