import AppKit

/// The icons Arc offers for spaces, from Ionicons (MIT).
enum SpaceIcon {
    static let names = ["airplane", "file-tray-full", "receipt", "construct", "planet", "home", "briefcase", "school",
                        "book", "library", "newspaper", "code-slash", "terminal", "hardware-chip", "flask", "rocket",
                        "bulb", "flash", "star", "heart", "flame", "leaf", "paw", "rose",
                        "cafe", "pizza", "cart", "card", "cash", "wallet", "musical-notes", "film",
                        "game-controller", "camera", "color-palette", "map", "compass", "car", "bicycle", "boat",
                        "bed", "fitness", "football", "trophy", "people", "chatbubble", "mail", "calendar"]
    private static var made: [String: NSImage] = [:]
    static func image(_ name: String) -> NSImage? {
        if let i = made[name] { return i }
        let i = Bundle.main.url(forResource: name, withExtension: "svg", subdirectory: "SpaceIcons").flatMap(NSImage.init(contentsOf:))
        guard let i else { let s = symbol(name, 12) ?? symbol("circle.fill", 10); made[name] = s; return s }      // not a space: see Browser.Kind
        i.size = NSSize(width: 16, height: 16); i.isTemplate = true
        made[name] = i
        return i
    }
}

/// The bar at the bottom of the sidebar: history, one icon per space, and +. Sizes measured from Arc.
final class SpaceDock: FlippedView {
    static let height: CGFloat = 48
    let history = IconButton("archivebox.fill", "History", size: 13) {}, add = IconButton("plus", "New…", size: 15) {}
    var pick: (Space) -> Void = { _ in }, menuFor: (Space) -> NSMenu? = { _ in nil }
    private var icons: [DockIcon] = []

    init() {
        super.init(frame: .zero)
        for b in [history, add] { b.image.contentTintColor = NSColor(white: 0.67, alpha: 1); addSubview(b) }
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ spaces: [Space]) {
        let old = icons
        icons = spaces.map { s in old.first { $0.space === s } ?? DockIcon(s) }
        for v in old where !icons.contains(where: { $0 === v }) { v.removeFromSuperview() }
        for (i, v) in icons.enumerated() {
            if v.superview == nil { addSubview(v) }
            v.click = { [unowned self] in pick($0) }; v.menuFor = { [unowned self] in menuFor($0) }
            v.show(Command.all.first { $0.id == "space\(i + 1)" }.flatMap { Shortcuts.shared[$0]?.text })
        }
        needsLayout = true
    }
    func icon(for s: Space) -> NSView? { icons.first { $0.space === s } }
    /// How much each space is in view, from 0 to 1.
    func light(_ amount: (Space) -> CGFloat) { icons.forEach { $0.amount = amount($0.space) } }
    /// The same over time, played by macOS along with the sliding pages.
    func slide(_ time: Double, _ amounts: (Space) -> [CGFloat]) { icons.forEach { $0.slide(time, amounts($0.space)) } }
    func stop() { icons.forEach { $0.stop() } }

    override func layout() {
        super.layout()
        let w = bounds.width, y = bounds.height - 24
        history.frame = NSRect(x: 24 - 14, y: y - 14, width: 28, height: 28)
        add.frame = NSRect(x: w - 24 - 14, y: y - 14, width: 28, height: 28)
        // The icons sit 32 pt apart and move closer when there isn't room.
        let n = CGFloat(icons.count), step = min(32, (w - 84) / max(1, n))
        for (i, v) in icons.enumerated() {
            v.small = step < 18
            v.frame = NSRect(x: w / 2 + (CGFloat(i) - (n - 1) / 2) * step - min(30, step) / 2, y: y - 14, width: min(30, step), height: 28)
        }
    }
}

private final class DockIcon: HoverView {
    let space: Space
    var click: (Space) -> Void = { _ in }, menuFor: (Space) -> NSMenu? = { _ in nil }
    var amount: CGFloat = 0 { didSet { if amount != oldValue { image.alphaValue = 0.2 + 0.75 * amount; if small { needsLayout = true } } } }
    /// Too little room: spaces out of view shrink to dots.
    var small = false { didSet { if small != oldValue { needsLayout = true } } }
    private let image = NSImageView()

    init(_ space: Space) {
        self.space = space
        super.init(frame: .zero)
        wantsLayer = true; layer?.cornerRadius = 6; layer?.cornerCurve = .continuous
        image.contentTintColor = .white; image.imageScaling = .scaleProportionallyUpOrDown; image.alphaValue = 0.2; image.wantsLayer = true
        addSubview(image)
        setAccessibilityElement(true); setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { fatalError() }
    func show(_ shortcut: String?) {
        image.image = SpaceIcon.image(space.icon)
        toolTip = space.name + (shortcut.map { "  \($0)" } ?? ""); setAccessibilityLabel(space.name)
    }
    override func layout() {
        super.layout()
        let s = small ? 5 + 9 * amount : 14
        image.frame = NSRect(x: bounds.midX - s / 2, y: bounds.midY - s / 2, width: s, height: s)
    }
    func slide(_ time: Double, _ amounts: [CGFloat]) {
        amount = amounts.last ?? 0
        let a = CAKeyframeAnimation(keyPath: "opacity")
        a.values = amounts.map { 0.2 + 0.75 * $0 }; a.duration = time; a.calculationMode = .linear
        image.layer?.add(a, forKey: "slide")
    }
    func stop() { image.layer?.removeAnimation(forKey: "slide") }
    override func hoverChanged() { layer?.backgroundColor = hovering ? Style.hover.cgColor : nil }
    /// Arc's press: 95% about the center in 0.13 s.
    private func press(_ down: Bool) {
        guard let l = image.layer else { return }
        let c = CGPoint(x: l.bounds.width * (0.5 - l.anchorPoint.x), y: l.bounds.height * (0.5 - l.anchorPoint.y)), k: CGFloat = down ? 0.95 : 1
        let a = CABasicAnimation(keyPath: "transform")
        a.fromValue = l.presentation()?.transform ?? l.transform
        a.duration = 0.13; a.timingFunction = CAMediaTimingFunction(controlPoints: 0.215, 0.61, 0.355, 1)
        l.transform = CATransform3DTranslate(CATransform3DScale(CATransform3DMakeTranslation(c.x, c.y, 0), k, k, 1), -c.x, -c.y, 0)
        l.add(a, forKey: "press")
    }
    override func hitTest(_ p: NSPoint) -> NSView? { frame.contains(p) ? self : nil }
    override func mouseDown(with e: NSEvent) { press(true) }
    override func mouseUp(with e: NSEvent) { press(false); if bounds.contains(convert(e.locationInWindow, from: nil)) { click(space) } }
    override func menu(for e: NSEvent) -> NSMenu? { menuFor(space) }
    override func accessibilityPerformPress() -> Bool { click(space); return true }
}

/// Name and icon of a space. Changes show right away.
final class SpaceEditor: NSViewController, NSTextFieldDelegate {
    private let space: Space, changed: () -> Void
    private let field = NSTextField()
    private var choices: [IconButton] = []
    init(_ space: Space, changed: @escaping () -> Void) { self.space = space; self.changed = changed; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let cell: CGFloat = 32, columns = 8, rows = (SpaceIcon.names.count + columns - 1) / columns
        let v = FlippedView(frame: NSRect(x: 0, y: 0, width: 24 + cell * CGFloat(columns), height: 60 + cell * CGFloat(rows)))
        field.frame = NSRect(x: 12, y: 12, width: v.bounds.width - 24, height: 24)
        field.stringValue = space.name; field.placeholderString = "Space Name"; field.bezelStyle = .roundedBezel; field.font = .systemFont(ofSize: 13)
        field.cell?.usesSingleLineMode = true; field.cell?.isScrollable = true
        field.delegate = self; field.setAccessibilityLabel("Space Name")
        v.addSubview(field)
        for (i, n) in SpaceIcon.names.enumerated() {
            let b = IconButton("circle", n.replacingOccurrences(of: "-", with: " ").capitalized) { [unowned self] in space.icon = n; mark(); changed() }
            b.image.image = SpaceIcon.image(n)
            b.frame = NSRect(x: 12 + CGFloat(i % columns) * cell + 2, y: 48 + CGFloat(i / columns) * cell + 2, width: 28, height: 28)
            choices.append(b); v.addSubview(b)
        }
        view = v; mark()
    }
    private func mark() {
        for (b, n) in zip(choices, SpaceIcon.names) {
            b.layer?.borderWidth = n == space.icon ? 1.5 : 0; b.layer?.borderColor = Style.bright.cgColor
            b.setAccessibilityValue(n == space.icon ? "Selected" : nil)
        }
    }
    override func viewDidAppear() { super.viewDidAppear(); view.window?.makeFirstResponder(field); field.currentEditor()?.selectAll(nil) }
    func controlTextDidChange(_ n: Notification) {
        let s = field.stringValue.trimmingCharacters(in: .whitespaces)
        if !s.isEmpty { space.name = s; changed() }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy s: Selector) -> Bool {
        guard s == #selector(insertNewline(_:)) || s == #selector(cancelOperation(_:)) else { return false }
        view.window?.close(); return true
    }
}
