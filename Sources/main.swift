import AppKit
import SwiftUI
import WebKit

final class ResizeHandle: NSView {
    var dragged: (CGFloat) -> Void = { _ in }, ended: () -> Void = {}
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) { dragged(event.locationInWindow.x) }
    override func mouseUp(with event: NSEvent) { ended() }
}

final class RootView: FlippedView, PageHost {
    let sidebar: Sidebar, content = NSView(), command: CommandBar, handle = ResizeHandle(), browser: Browser
    let toast = Toast(), zoomPill = Toast(centered: true), finder = FindBar(), switcher = Switcher(), loading = LoadingBar(), fill = FillMenu(), save = SaveCard(), ask = AskCard()
    private let card: LittleView, shade = PeekShade()
    private var closing: (() -> Void)?           // finishes a peek that is fading out
    private let glass: Glass
    private(set) var collapsed = false
    private var shown: CGFloat = 1              // 1 when the sidebar is fully out, 0 when hidden
    private var slide: (link: CADisplayLink, from: CGFloat, start: CFTimeInterval)?
    private var sidebarIsOut: Bool { !collapsed && slide == nil && !wide }
    private var wide = false                     // the page is laid out for a hidden sidebar
    private var lag: CGFloat = 0                 // how far to shift the page so its old picture stays put until WebKit draws the new size
    private var turn = 0                         // makes callbacks from an interrupted toggle harmless
    var didLayout: () -> Void = {}
    var page: Tab? { browser.selected }
    var front: PageHost { card.page != nil && closing == nil ? card : self }
    init(_ browser: Browser) {
        self.browser = browser; sidebar = Sidebar(browser); command = CommandBar(browser); card = LittleView(browser, card: true); glass = Glass(shade: browser.kind == .secret ? 0.78 : 0.45)
        super.init(frame: .zero)
        content.wantsLayer = true; content.layer?.cornerRadius = Style.contentRadius; content.layer?.cornerCurve = .continuous
        content.layer?.masksToBounds = true; content.layer?.backgroundColor = Style.emptyPage.cgColor
        [glass, content, sidebar, handle, loading, finder, fill, save, ask, shade, card, toast, zoomPill, command, switcher].forEach(addSubview)
        card.isHidden = true; card.close = { [unowned self] in closePeek() }; card.openIn = { [unowned self] in keepPeek(in: $0) }
        shade.clicked = { [unowned self] in closePeek() }
        switcher.clicked = { [unowned self] in switchToPicked() }
        switcher.shown = { [unowned self] on in
            let t = self.browser.selected
            t?.webView?.ignorePointer(on || t?.over != nil); t?.over?.webView?.ignorePointer(on)
        }
        handle.dragged = { [unowned self] x in browser.sidebarWidth = min(Style.maxSidebar, max(Style.minSidebar, x)); needsLayout = true }
        handle.ended = { browser.save() }
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        // Nothing needs to avoid the invisible title bar. Left alone, the docked Web Inspector leaves an empty strip inside itself. See also MainWindow.
        if safeAreaInsets.top != 0 { additionalSafeAreaInsets.top -= safeAreaInsets.top }
        glass.frame = bounds; command.frame = bounds
        let w = CGFloat(max(Style.minSidebar, browser.sidebarWidth)), g = Style.gutter
        let x = ((g + (w - g) * shown) * 2).rounded() / 2, height = bounds.height - 2 * g
        // The page's right edge never moves. Only its left edge follows the sidebar.
        let page = NSRect(x: x, y: g, width: bounds.width - x - g, height: height)
        sidebar.frame = NSRect(x: -w * (1 - shown), y: 0, width: w, height: bounds.height)
        content.frame = page
        // While sliding, the page is already at its widest and pinned to the right, so it reflows once and not on every frame.
        let inner = wide ? bounds.width - 2 * g : page.width
        content.subviews.forEach { $0.frame = NSRect(x: page.width - inner + lag, y: 0, width: inner, height: height) }
        shade.frame = page; card.frame = page.insetBy(dx: min(110, max(24, (page.width * 0.06).rounded())), dy: 24)
        handle.frame = NSRect(x: page.minX - 4, y: 0, width: 6, height: bounds.height); handle.isHidden = !sidebarIsOut
        loading.frame = NSRect(x: page.midX - LoadingBar.size.width / 2, y: (g - LoadingBar.size.height) / 2, width: LoadingBar.size.width, height: LoadingBar.size.height)
        finder.place(in: page); save.place(in: page); ask.place(in: page); toast.place(in: page); zoomPill.place(in: page); switcher.place(in: bounds)
        didLayout()
    }

    func switchToPicked() { let t = switcher.picked; switcher.close(); if let t { browser.select(t) } }

    func toggleSidebar() {
        collapsed.toggle()
        turn += 1
        slide?.link.invalidate(); slide = nil
        lag = 0
        // If anything behind the page does show for a moment, it matches the page.
        if let color = browser.selected?.webView?.underPageBackgroundColor { content.layer?.backgroundColor = color.cgColor }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || window?.occlusionState.contains(.visible) != true {
            shown = collapsed ? 0 : 1; wide = collapsed; needsLayout = true; return
        }
        // Widen the page before moving anything; it's only seen once the new size is drawn.
        if collapsed && !wide { widenPage { [unowned self] in startSlide() } } else { startSlide() }
    }

    /// WebKit draws a new size slightly later, anchored to the top left. Until then, keep the old picture where it was.
    private func widenPage(then: @escaping () -> Void) {
        wide = true; lag = CGFloat(max(Style.minSidebar, browser.sidebarWidth)) - Style.gutter
        needsLayout = true; layoutSubtreeIfNeeded()
        let mine = turn
        var done = false
        let finish = { [weak self] in
            guard let self, !done, mine == turn else { return }
            done = true; lag = 0; needsLayout = true; layoutSubtreeIfNeeded(); then()
        }
        // Private, but only used if present. The timer covers pages that are slow or missing.
        let signal = NSSelectorFromString("_doAfterNextPresentationUpdate:")
        if let page = browser.selected?.webView, page.responds(to: signal) {
            let block: @convention(block) () -> Void = { finish() }
            page.perform(signal, with: block)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: finish)
        } else { finish() }
    }

    private func startSlide() {
        let link = displayLink(target: self, selector: #selector(slideStep))
        slide = (link, shown, CACurrentMediaTime())
        link.add(to: .main, forMode: .common)
    }
    @objc private func slideStep(_ link: CADisplayLink) {
        guard let slide else { return }
        let t = min(1, (CACurrentMediaTime() - slide.start) / 0.3), eased = 1 - pow(1 - t, 4)
        shown = slide.from + ((collapsed ? 0 : 1) - slide.from) * eased
        if t >= 1 {
            link.invalidate(); self.slide = nil
            // Narrowing needs no holding: the old, wider picture covers the page area until the new one arrives.
            if !collapsed { wide = false }
        }
        needsLayout = true; layoutSubtreeIfNeeded()
    }

    // MARK: Peek

    /// Shows what's peeked at from the current tab, or nothing. Other tabs keep theirs for when you come back.
    func showPeek(animated: Bool) {
        closing?()
        let t = browser.selected?.over
        browser.selected?.webView?.ignorePointer(t != nil)
        if card.page !== t { card.command.hide(); card.finder.hide(); card.fill.hide(); card.show(t) }
        shade.isHidden = t == nil; card.isHidden = t == nil
        guard t != nil else { return }
        finder.hide(); fill.hide()
        if animated { fade(in: true) }
    }
    func closePeek() {
        guard closing == nil, let t = card.page else { return }
        browser.parent(of: t)?.over = nil
        browser.selected?.webView?.ignorePointer(false)
        closing = { [unowned self] in
            closing = nil
            for v in [card, shade] { v.layer?.removeAllAnimations(); v.isHidden = true }
            card.show(nil); browser.dropLoose(t); focusFront()
        }
        card.command.hide(); card.fill.hide()
        fade(in: false)
    }
    /// Turns the peeked page into a tab, still running.
    func keepPeek(in s: Space) {
        guard front === card, let t = card.page else { return }
        browser.parent(of: t)?.over = nil
        showPeek(animated: false)
        browser.keep(t, in: s)
    }
    /// The same motion as a little window: from 94% about the middle, on Arc's "firmSlow" spring.
    private func fade(in on: Bool) {
        guard let c = card.layer, let s = shade.layer else { return }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        layoutSubtreeIfNeeded()
        func scaled(_ k: CGFloat) -> CATransform3D {
            let x = c.bounds.width * (0.5 - c.anchorPoint.x), y = c.bounds.height * (0.5 - c.anchorPoint.y)
            return CATransform3DTranslate(CATransform3DScale(CATransform3DMakeTranslation(x, y, 0), k, k, 1), -x, -y, 0)
        }
        func opacity(_ time: Double) -> CABasicAnimation { let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = on ? 0 : 1; a.toValue = on ? 1 : 0; a.duration = time; return a }
        CATransaction.begin()
        if !on { let mine = card.page; CATransaction.setCompletionBlock { [weak self] in if let self, card.page === mine { closing?() } } }
        var all = [(c, opacity(on ? 0.12 : 0.16)), (s, opacity(0.16))]
        if !still {
            let a: CABasicAnimation
            if on { let p = CASpringAnimation(keyPath: "transform"); p.mass = 1; p.stiffness = 322.3; p.damping = 32.3; p.duration = p.settlingDuration; a = p } else { a = CABasicAnimation(keyPath: "transform"); a.duration = 0.16 }
            a.fromValue = on ? scaled(0.94) : CATransform3DIdentity; a.toValue = on ? CATransform3DIdentity : scaled(0.96)
            all.append((c, a))
        }
        for (l, a) in all { if !on { a.fillMode = .forwards; a.isRemovedOnCompletion = false }; l.add(a, forKey: a.keyPath) }
        CATransaction.commit()
    }
    func focusFront() { window?.makeFirstResponder(front.page?.webView) }

    func showPage(_ tab: Tab?) {
        defer { showPeek(animated: false); if command.isHidden { focusFront() } }
        loading.set(tab?.webView?.isLoading ?? false)
        content.layer?.backgroundColor = Style.emptyPage.cgColor
        guard let box = tab?.holder else { return content.subviews.forEach { $0.removeFromSuperview() } }
        guard content.subviews.first !== box else { return }
        content.subviews.forEach { $0.removeFromSuperview() }
        content.addSubview(box); needsLayout = true; layoutSubtreeIfNeeded()
    }
}

final class App: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private(set) var main: BrowserWindow!
    /// Windows without spaces, normal and private.
    private(set) var sides: [BrowserWindow] = []
    private weak var recent: BrowserWindow?
    /// The full window in front, or the one a little window in front belongs to. Commands act on it.
    private var front: BrowserWindow {
        let all = [main!] + sides
        if let k = all.first(where: { $0.window === NSApp.keyWindow }) { return k }
        if let l = keyLittle, let owner = all.first(where: { $0.browser === l.browser }) { return owner }
        return recent ?? main
    }
    var browser: Browser { front.browser }
    var root: RootView { front.root }
    var window: NSWindow { front.window }
    private var settings: NSWindow?, settingsFrame: NSRect?, settingsClosed: NSObjectProtocol?
    private var items: [(Command, NSMenuItem)] = []

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        buildMenu()
        main = BrowserWindow(self)
        let browser = main.browser, window = main.window
        browser.elsewhere = { [unowned self] in sides.filter { $0.kind == .plain }.flatMap { w in w.browser.everywhere.reversed().map(w.browser.saved) } + littles.filter { $0.browser.kind != .secret }.compactMap { l in l.view.page.map(l.browser.saved) } }
        Store.shared.failed = { [unowned self] why in
            main.root.toast.show("Couldn’t save your tabs: \(why)")
            retrySaving()
        }
        Shortcuts.shared.changed = { [unowned self] in applyShortcuts() }
        NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [unowned self] in handle($0) ? nil : $0 }
        Extensions.shared.anchor = { [unowned self] in root.collapsed ? root.content : root.sidebar.controls }
        Memory.shared.browsers = { [unowned self] in [main.browser] + sides.map(\.browser) }; Memory.shared.start()
        Health.shared.browsers = Memory.shared.browsers; Health.shared.start()
        Scripts.shared.reload()
        let first = browser.restore()
        Task { @MainActor in
            await Extensions.shared.start(browser)
            if browser.selected == nil { browser.select(first) }
            ready = true; let links = waiting; waiting = []; openLinks(links); Health.shared.opened()
            if let p = browser.problem { tell(p) }
        }
        // Started by a link: only its little window shows, over whatever you were doing.
        if waiting.isEmpty || UserDefaults.standard.bool(forKey: Little.linksInTab) { window.makeKeyAndOrderFront(nil) }
    }
    private func retrySaving() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            self?.main.browser.saveNow()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if Store.shared.isFailing { self?.retrySaving() } }
        }
    }
    private func tell(_ problem: String) {
        let a = NSAlert(); a.messageText = "Your spaces needed a repair"; a.informativeText = problem
        if main.window.isVisible { a.beginSheetModal(for: main.window) } else { a.runModal() }
    }

    // MARK: Windows without spaces

    @discardableResult private func open(_ kind: Browser.Kind) -> BrowserWindow {
        let w = BrowserWindow(self, kind, beside: front)
        sides.append(w); Extensions.shared.opened(w.browser)
        w.window.makeKeyAndOrderFront(nil)
        w.root.command.show(newTab: true)
        return w
    }
    @objc func newWindow() { open(.plain) }
    @objc func newPrivate() { open(.secret) }
    /// Right-clicking the Dock icon. macOS adds the open windows and Quit itself.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let m = NSMenu()
        for id in ["newWindow", "newPrivate"] { if let c = Command.all.first(where: { $0.id == id }) { m.addItem(withTitle: c.title, action: c.action, keyEquivalent: "").target = self } }
        return m
    }
    func cameForward(_ w: BrowserWindow) { recent = w; Extensions.shared.focused(w.browser) }
    func closing(_ w: BrowserWindow) {
        littles.filter { $0.browser === w.browser }.forEach { $0.window.close() }
        sides.removeAll { $0 === w }
        if recent === w { recent = nil }
        w.browser.shutDown()
        Extensions.shared.closed(w.browser)
        main.browser.save()
        // AppKit is still using the window, so let go of it afterwards.
        DispatchQueue.main.async { w.window.contentView = nil }
    }

    func applicationWillTerminate(_ n: Notification) { main?.browser.saveNow(wait: true); Health.shared.stop() }
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { (hasVisibleWindows ? front : main).window.makeKeyAndOrderFront(nil); return true }

    // MARK: Little windows

    private var littles: [Little] = []
    private var ready = false, waiting: [URL] = []        // links that arrive while starting up
    private var keyLittle: Little? { littles.first { $0.window === NSApp.keyWindow } }
    /// The window that commands act on, and its page.
    private var host: PageHost { keyLittle?.view ?? root.front }
    private var peeking: Bool { root.front !== root }
    private var current: Tab? { host.page }

    func little(showing t: Tab) -> Little? { littles.first { $0.view.page === t } }
    @discardableResult func little(_ browser: Browser, _ t: Tab?, _ size: NSSize? = nil) -> Little {
        let l = Little(browser, t, size: size, count: littles.count)
        l.closed = { [unowned self] l in littles.removeAll { $0 === l } }
        littles.append(l); l.window.appear()
        if t == nil { l.view.command.show(newTab: true) }
        return l
    }

    /// Links clicked in other apps, once Parabola is the default browser.
    func application(_ a: NSApplication, open urls: [URL]) { openLinks(urls) }
    func application(_ a: NSApplication, continue activity: NSUserActivity, restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard activity.activityType == NSUserActivityTypeBrowsingWeb, let u = activity.webpageURL else { return false }
        openLinks([u]); return true
    }
    private func openLinks(_ urls: [URL]) {
        guard ready else { waiting += urls; return }
        let urls = urls.filter { ["http", "https", "file"].contains($0.scheme?.lowercased()) }
        guard !urls.isEmpty else { return }
        if UserDefaults.standard.bool(forKey: Little.linksInTab) {
            main.window.makeKeyAndOrderFront(nil); urls.forEach { main.browser.open($0) }
        } else { urls.forEach { little(main.browser, main.browser.openLoose($0)) } }
    }

    // MARK: Keys

    /// Runs shortcuts before the page sees them. Returns true if the key was used.
    private func handle(_ e: NSEvent) -> Bool {
        let switcher = root.switcher, host = host
        if e.type == .flagsChanged {
            if switcher.active, !e.modifierFlags.isSuperset(of: switcher.held) { root.switchToPicked() }
            return false
        }
        guard let w = e.window, w === window || w === keyLittle?.window, w.attachedSheet == nil else { return false }
        if switcher.active, e.keyCode == 53 { switcher.close(); return true }
        if w === window, !root.command.isHidden { if e.keyCode == 53 { root.command.hide(); return true } } else if !host.command.isHidden, e.keyCode == 53 { host.command.hide(); return true }     // wherever the focus is
        else if host.command.isHidden {
            if host.fill.handle(e) { return true }
            if w === window, peeking, host.finder.isHidden, e.keyCode == 53, e.modifierFlags.isDisjoint(with: Shortcut.mask) { root.closePeek(); return true }
        }
        guard var s = Shortcut(e) else { return false }
        if s == Shortcut("=", [.command, .shift]), Shortcuts.shared.command(for: s) == nil { s.mods = .command }   // ⌘+ also zooms in
        guard let c = Shortcuts.shared.command(for: s), let item = items.first(where: { $0.0.id == c.id })?.1 else { return Extensions.shared.handles(e) }
        guard works(c) else { return false }
        if e.isARepeat, ["closeTab", "newLittle", "newWindow", "newPrivate", "openIn", "closeWindow", "sidebar", "pin", "clear", "fullScreen"].contains(c.id) { return true }
        return NSApp.sendAction(c.action, to: nil, from: item)
    }

    /// Commands about the sidebar do nothing while a little window is in front, and the other way around.
    private func works(_ c: Command) -> Bool {
        if keyLittle == nil {
            if main.window !== window, c.group == "Spaces" || ["pin", "favorite"].contains(c.id) { return false }
            if peeking { return !["pin", "favorite", "duplicate"].contains(c.id) }
            return !["openIn", "openInMenu"].contains(c.id) || front !== main && browser.selected != nil
        }
        return !["Tabs", "Spaces"].contains(c.group) && !["duplicate", "sidebar", "extensions"].contains(c.id) || ["back", "forward"].contains(c.id)
    }

    private func switchRecent(_ by: Int) {
        let switcher = root.switcher
        // The switcher stays open while the shortcut's modifiers are held; from the menu there are none.
        let held = NSApp.currentEvent?.type == .keyDown ? NSApp.currentEvent!.modifierFlags.intersection([.control, .option, .command]) : []
        let list = Array(browser.byRecency.prefix(7))
        guard list.count > 1 else { return }
        if held.isEmpty { return browser.select(by > 0 ? list[1] : list.last) }
        if !switcher.active { switcher.open(list, held: held) }
        switcher.step(by)
    }

    // MARK: Commands

    private func ask(newTab: Bool) { window.makeKeyAndOrderFront(nil); root.finder.hide(); root.command.show(newTab: newTab) }
    @objc func newTab() { ask(newTab: true) }
    @objc func editAddress() { if let v = host as? LittleView { root.command.hide(); v.finder.hide(); v.command.show(newTab: v.page == nil) } else { ask(newTab: false) } }
    @objc func newLittle() { little(main.browser, nil) }
    @objc func openIn() {
        if let l = keyLittle { l.keep(in: browser.space) } else if peeking { root.keepPeek(in: browser.space) }
        else if front !== main, let t = browser.selected { browser.give(t, to: main.browser.space) }
    }
    @objc func openInMenu() {
        if let v = host as? LittleView { return v.showSpaces() }
        if front !== main, let t = browser.selected { root.sidebar.showSpaces(for: t) }
    }
    @objc func showHistory() {
        main.window.makeKeyAndOrderFront(nil); main.root.command.hide()
        let browser = main.browser
        if let t = browser.all.first(where: { $0.url.scheme == "parabola" }) { browser.select(t) } else { browser.open(History.page) }
    }
    @objc func toggleSidebar() { root.toggleSidebar(); front.placeLights() }
    @objc func closeTab() {
        if let l = keyLittle, !l.view.command.isHidden { l.view.command.hide() }
        else if let k = NSApp.keyWindow, k !== window { k.performClose(nil) }
        else if !root.command.isHidden { root.command.hide() }
        else if !host.command.isHidden { host.command.hide() }
        else if peeking { root.closePeek() }
        else if let t = browser.selected { browser.close(t) } else { window.performClose(nil) }
    }
    @objc func reopenTab() { browser.reopen() }
    @objc func duplicateTab() { if let t = browser.selected { browser.open(t.url) } }
    @objc func clearTabs() { browser.clearTabs() }
    @objc func pinTab() { if let t = browser.selected { browser.move(t.id, to: t.pinned ? .tabs : .pins, animated: true) } }
    @objc func favoriteTab() { if let t = browser.selected { browser.move(t.id, to: t.favorite ? .pins : .favorites, animated: true) } }
    @objc func nextTab() { browser.step(1) }
    @objc func previousTab() { browser.step(-1) }
    @objc func recentForward() { switchRecent(1) }
    @objc func recentBackward() { switchRecent(-1) }
    @objc func jump(_ i: NSMenuItem) { let a = browser.all; if i.tag == 9 { browser.select(a.last) } else if i.tag <= a.count { browser.select(a[i.tag - 1]) } }
    @objc func newSpace() { if root.collapsed { toggleSidebar() }; root.sidebar.addSpace() }
    @objc func nextSpace() { browser.stepSpace(1) }
    @objc func previousSpace() { browser.stepSpace(-1) }
    @objc func jumpToSpace(_ i: NSMenuItem) { browser.goToSpace(i.tag - 1) }
    @objc func goBack() { current?.webView?.goBack() }
    @objc func goForward() { current?.webView?.goForward() }
    @objc func reloadPage() { current?.webView?.reload() }
    @objc func hardReload() { current?.webView?.reloadFromOrigin() }
    @objc func stopLoading() { current?.webView?.stopLoading() }
    private static let zooms: [CGFloat] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    private func zoom(_ next: (CGFloat) -> CGFloat?) {
        guard let v = current?.webView else { return }
        if let z = next(v.pageZoom) { v.pageZoom = z }
        host.zoomPill.show("\(Int((v.pageZoom * 100).rounded()))%")
    }
    @objc func zoomIn() { zoom { z in App.zooms.first { $0 > z + 0.001 } } }
    @objc func zoomOut() { zoom { z in App.zooms.last { $0 < z - 0.001 } } }
    /// Undoes a trackpad pinch too.
    @objc func zoomReset() { current?.webView?.magnification = 1; zoom { _ in 1 } }
    @objc func find() { if current?.webView != nil { host.finder.show() } }
    @objc func findNext() { host.finder.search() }
    @objc func findPrevious() { host.finder.search(backwards: true) }
    @objc func devTools() { current?.inspector("show") }
    @objc func devConsole() { current?.inspector("showConsole") }
    @objc func inspectElement() { current?.inspector("toggleElementSelection") }
    @objc func printPage() {
        guard let v = current?.webView else { return }
        let op = v.printOperation(with: .shared); op.view?.frame = v.bounds
        op.runModal(for: v.window ?? window, delegate: nil, didRun: nil, contextInfo: nil)
    }
    private func copy(_ s: String, _ message: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string); host.toast.show(message) }
    @objc func copyURL() { if let t = current { copy(t.url.absoluteString, "Copied URL") } }
    @objc func copyMarkdown() { if let t = current { copy("[\(t.title)](\(t.url.absoluteString))", "Copied URL as Markdown") } }
    @objc func showExtensions() {
        let v: NSView = root.collapsed ? root.content : root.sidebar.controls
        Extensions.shared.menu(manage: #selector(manageExtensions), target: self)
            .popUp(positioning: nil, at: NSPoint(x: 0, y: v.isFlipped ? v.bounds.height + 4 : v.bounds.height - 4), in: v)
    }
    @objc func manageExtensions() { SettingsPage.shared.page = .extensions; showSettings() }
    @objc func showPasswords() { SettingsPage.shared.page = .passwords; showSettings() }
    @objc func showSettings() {
        if settings == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            w.title = "Settings"; w.setContentSize(NSSize(width: 684, height: 650)); w.isReleasedWhenClosed = false; w.center()
            if let f = settingsFrame { w.setFrame(f, display: false) }
            settings = w
            // A closed window that stays alive keeps refreshing its pages, and SwiftUI's memory grows each time.
            settingsClosed = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                guard let self, let w = settings else { return }
                settingsFrame = w.frame; settings = nil
                settingsClosed.map(NotificationCenter.default.removeObserver); settingsClosed = nil
                DispatchQueue.main.async { w.contentViewController = nil }
            }
        }
        settings?.makeKeyAndOrderFront(nil); if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
    }

    func validateMenuItem(_ i: NSMenuItem) -> Bool {
        if let c = items.first(where: { $0.1 === i })?.0, !works(c) { return false }
        switch i.action {
        case #selector(pinTab): i.title = browser.selected?.pinned == true ? "Unpin Tab" : "Pin Tab"; return browser.selected != nil
        case #selector(favoriteTab): i.title = browser.selected?.favorite == true ? "Remove from Favorites" : "Add to Favorites"; return browser.selected != nil
        case #selector(goBack): return current?.webView?.canGoBack ?? false
        case #selector(goForward): return current?.webView?.canGoForward ?? false
        default: return true
        }
    }

    private func applyShortcuts() {
        for (c, i) in items { let s = Shortcuts.shared[c]; i.keyEquivalent = s?.key ?? ""; i.keyEquivalentModifierMask = s?.mods ?? [] }
    }

    private func buildMenu() {
        let bar = NSMenu(); NSApp.mainMenu = bar
        func menu(_ title: String, _ fill: (NSMenu) -> Void) { let m = NSMenu(title: title); fill(m); let top = NSMenuItem(); top.submenu = m; bar.addItem(top) }
        func fixed(_ m: NSMenu, _ title: String, _ action: Selector, _ key: String, _ mods: NSEvent.ModifierFlags = .command) { m.addItem(withTitle: title, action: action, keyEquivalent: key).keyEquivalentModifierMask = mods }
        func commands(_ m: NSMenu, _ group: String) {
            for c in Command.all where c.group == group { let i = m.addItem(withTitle: c.title, action: c.action, keyEquivalent: ""); i.tag = c.tag; items.append((c, i)) }
        }
        menu("Parabola") { m in
            commands(m, "App"); m.addItem(.separator())
            fixed(m, "Hide Parabola", #selector(NSApplication.hide(_:)), "h"); fixed(m, "Quit Parabola", #selector(NSApplication.terminate(_:)), "q")
        }
        menu("File") { commands($0, "File") }
        menu("Edit") { m in
            fixed(m, "Undo", Selector(("undo:")), "z"); fixed(m, "Redo", Selector(("redo:")), "z", [.command, .shift]); m.addItem(.separator())
            fixed(m, "Cut", #selector(NSText.cut(_:)), "x"); fixed(m, "Copy", #selector(NSText.copy(_:)), "c"); fixed(m, "Paste", #selector(NSText.paste(_:)), "v")
            fixed(m, "Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .shift]); fixed(m, "Select All", #selector(NSText.selectAll(_:)), "a"); m.addItem(.separator())
            commands(m, "Edit")
        }
        menu("View") { commands($0, "View") }
        menu("Tabs") { commands($0, "Tabs") }
        menu("Spaces") { commands($0, "Spaces") }
        menu("Window") { commands($0, "Window"); NSApp.windowsMenu = $0 }
        applyShortcuts()
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
