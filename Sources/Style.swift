import AppKit

/// Sizes and colors measured from Arc 1.177 (dark, first space).
enum Style {
    static let minSidebar: Double = 200, maxSidebar: Double = 420
    static let rowY: CGFloat = 24, lightsInset: CGFloat = 20      // middle of the top row, and of the first traffic light
    static let pad: CGFloat = 8, gutter: CGFloat = 10, contentRadius: CGFloat = 6
    static let rowPitch: CGFloat = 41, rowHeight: CGFloat = 36, rowRadius: CGFloat = 12, dividerRow: CGFloat = 17
    static let titleX: CGFloat = 43                                // where names start in the list; Arc has 44
    static let title = NSColor(white: 0.85, alpha: 1), dim = NSColor(white: 0.59, alpha: 1), bright = NSColor(white: 0.94, alpha: 1)
    static let address = NSColor(white: 1, alpha: 0.6)
    static func fill(_ a: CGFloat) -> NSColor { NSColor(displayP3Red: 0.98, green: 0.984, blue: 1, alpha: a) }
    static let current = fill(0.2), hover = fill(0.1), field = fill(0.1), fieldHover = fill(0.15)
    static let emptyPage = NSColor(white: 0.5, alpha: 0.08)
    static let separator = NSColor(white: 1, alpha: 0.15)
}

func symbol(_ name: String, _ size: CGFloat, _ weight: NSFont.Weight = .medium) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: size, weight: weight))
}

/// Stands in for a missing site icon. The symbol sits off-center in its own box, so this centers what's actually drawn: 15 pt in 16.
let globe: NSImage = {
    let box = NSSize(width: 16, height: 16), scale: CGFloat = 8
    guard let s = symbol("globe", 13, .regular),
          let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(s.size.width * scale), pixelsHigh: Int(s.size.height * scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    else { return NSImage(size: box) }
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: r)
    s.draw(in: NSRect(x: 0, y: 0, width: r.pixelsWide, height: r.pixelsHigh))
    NSGraphicsContext.restoreGraphicsState()
    var ink = NSRect.null
    for y in 0..<r.pixelsHigh { for x in 0..<r.pixelsWide where (r.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.3 { ink = ink.union(NSRect(x: x, y: r.pixelsHigh - 1 - y, width: 1, height: 1)) } }
    let k = 15 * scale / max(ink.width, ink.height, 1)         // drawn size over the symbol's own size
    let i = NSImage(size: box, flipped: false) { _ in
        s.draw(in: NSRect(x: 8 - ink.midX / scale * k, y: 8 - ink.midY / scale * k, width: s.size.width * k, height: s.size.height * k)); return true
    }
    i.isTemplate = true
    return i
}()

func label(_ text: String, _ font: NSFont, _ color: NSColor) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = font; l.textColor = color; l.lineBreakMode = .byTruncatingTail; l.cell?.usesSingleLineMode = true
    return l
}

class FlippedView: NSView { override var isFlipped: Bool { true } }

/// A view with a rounded background that reacts to the pointer.
class HoverView: FlippedView {
    var hovering = false { didSet { if hovering != oldValue { hoverChanged() } } }
    func hoverChanged() {}
    override var mouseDownCanMoveWindow: Bool { false }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, window is NSPanel ? .activeInKeyWindow : .activeInActiveApp, .inVisibleRect], owner: self))
        if let p = window?.mouseLocationOutsideOfEventStream { hovering = window!.isKeyWindow && visibleRect.contains(convert(p, from: nil)) }
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
}

final class IconButton: HoverView {
    let image = NSImageView(); var action: () -> Void
    var enabled = true { didSet { image.contentTintColor = enabled ? Style.title : Style.title.withAlphaComponent(0.3); setAccessibilityEnabled(enabled) } }
    init(_ name: String, _ help: String, size: CGFloat = 14, action: @escaping () -> Void) {
        self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: 28, height: 28))
        wantsLayer = true; layer?.cornerRadius = 6; layer?.cornerCurve = .continuous
        image.image = symbol(name, size); image.contentTintColor = Style.title; image.imageScaling = .scaleNone
        addSubview(image); toolTip = help
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel(help)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() { super.layout(); image.frame = bounds }
    var rest: NSColor? { didSet { hoverChanged() } }        // background without the pointer on it
    override func hoverChanged() { layer?.backgroundColor = hovering && enabled ? (rest == nil ? Style.hover : Style.current).cgColor : rest?.cgColor }
    override func hitTest(_ p: NSPoint) -> NSView? { !isHidden && frame.contains(p) ? self : nil }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if enabled && bounds.contains(convert(event.locationInWindow, from: nil)) { action() } }
    override func accessibilityPerformPress() -> Bool { if enabled { action() }; return enabled }
}
