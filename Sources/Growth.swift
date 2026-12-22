import AppKit

/// Opens a window by growing it slightly about its middle. macOS scales the finished window, shadow and all, so the page never lays out again.
/// The calls are private; without them the window just appears.
final class Growth: NSObject {
    private typealias Connection = @convention(c) () -> Int32
    private typealias Set = @convention(c) (Int32, UInt32, CGAffineTransform) -> Int32
    private typealias Get = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGAffineTransform>) -> Int32
    private static func find<T>(_ name: String, _: T.Type) -> T? { dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: T.self) } }
    private static let connection = find("CGSMainConnectionID", Connection.self)?() ?? 0
    private static let set = find("CGSSetWindowTransform", Set.self), get = find("CGSGetWindowTransform", Get.self)

    private weak var window: NSWindow?
    private let id: UInt32
    private var link: CADisplayLink?, start: CFTimeInterval?, waited = 0

    /// Call once the window is on screen.
    init?(_ window: NSWindow) {
        self.window = window; id = UInt32(max(0, window.windowNumber))
        super.init()
        guard Growth.set != nil, Growth.get != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let screen = window.screen ?? NSScreen.main else { return nil }
        window.alphaValue = 0
        link = screen.displayLink(target: self, selector: #selector(step))
        link?.add(to: .main, forMode: .common)          // keeps this object alive until it's done
    }

    @objc private func step(_ link: CADisplayLink) {
        guard let window, window.isVisible else { return link.invalidate() }
        // The window server measures from the top left of the first screen.
        let f = window.frame, top = NSScreen.screens[0].frame.maxY, rest = CGPoint(x: f.minX, y: top - f.maxY)
        func place(_ p: CGPoint, _ s: CGFloat) { _ = Growth.set?(Growth.connection, id, CGAffineTransform(a: 1 / s, b: 0, c: 0, d: 1 / s, tx: -p.x / s, ty: -p.y / s)) }
        func finish() { place(rest, 1); window.alphaValue = 1; link.invalidate() }
        guard let start else {
            // Until macOS has put the window in its place, scaling would shift it.
            var now = CGAffineTransform.identity
            _ = Growth.get?(Growth.connection, id, &now)
            waited += 1
            if abs(now.tx + rest.x) < 1, abs(now.ty + rest.y) < 1 { start = CACurrentMediaTime() } else if waited > 30 { window.alphaValue = 1; link.invalidate() }
            return
        }
        // Arc's "firmSlow" spring: 0.35 s, damping 0.9.
        let t = CACurrentMediaTime() - start, w = 2 * Double.pi / 0.35, z = 0.9, d = w * (1 - z * z).squareRoot()
        if t > 0.6 { return finish() }
        let p = CGFloat(1 - exp(-z * w * t) * (cos(d * t) + z * w / d * sin(d * t)))
        let s = 0.94 + 0.06 * p
        place(CGPoint(x: rest.x + f.width * (1 - s) / 2, y: rest.y + f.height * (1 - s) / 2), s)
        window.alphaValue = min(1, max(0, p / 0.35))
    }
}
