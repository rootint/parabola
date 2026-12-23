import AppKit
import CoreImage

/// The window's glass, made from the wallpaper once and then pinned to the desktop as the window moves.
/// NSVisualEffectView looks the same but blurs again on every frame, which took ten times the power of the page itself while scrolling.
final class Glass: NSView {
    private let shade: CGFloat
    private var watching: [NSObjectProtocol] = [], picture: CGImage?

    /// `shade` is how much black lies on top.
    init(shade: CGFloat) {
        self.shade = shade
        super.init(frame: .zero)
        wantsLayer = true; layerContentsRedrawPolicy = .never
        layer?.isOpaque = true; layer?.contentsGravity = .resize; layer?.backgroundColor = Wallpaper.plain(shade)
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { watching.forEach { NotificationCenter.default.removeObserver($0); NSWorkspace.shared.notificationCenter.removeObserver($0) } }
    override func hitTest(_ p: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        watching.forEach { NotificationCenter.default.removeObserver($0); NSWorkspace.shared.notificationCenter.removeObserver($0) }; watching = []
        guard let window else { return }
        func on(_ c: NotificationCenter, _ n: Notification.Name, _ o: Any?, _ f: @escaping (Glass) -> Void) { watching.append(c.addObserver(forName: n, object: o, queue: .main) { [weak self] _ in self.map(f) }) }
        on(.default, NSWindow.didMoveNotification, window) { $0.place() }
        for n in [NSWindow.didChangeScreenNotification, NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification] { on(.default, n, window) { $0.refreshSoon() } }
        on(.default, NSApplication.didChangeScreenParametersNotification, nil) { $0.refreshSoon() }
        // Nothing announces a new wallpaper, but changing it means leaving Parabola or its space.
        on(.default, NSApplication.didBecomeActiveNotification, nil) { $0.refreshSoon() }
        let w = NSWorkspace.shared.notificationCenter
        on(w, NSWorkspace.activeSpaceDidChangeNotification, nil) { $0.refreshSoon() }
        on(w, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, nil) { $0.refreshSoon() }
        refresh()
    }

    /// macOS can announce a changed screen 100 times a second, such as while its brightness adjusts, and each look at the wallpaper
    /// waits several milliseconds for another process. So many announcements lead to one look.
    private func refreshSoon() {
        guard !due else { return }
        due = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.due = false; self?.refresh() }
    }
    private var due = false

    func refresh() {
        // In full screen there is no desktop behind the window.
        guard let window, let screen = window.screen ?? NSScreen.main, !window.styleMask.contains(.fullScreen), !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency else { return show(nil) }
        Wallpaper.shared.glass(for: screen, shade: shade) { [weak self] in self?.show($0) }
    }
    private func show(_ i: CGImage?) {
        guard i !== picture else { return place() }
        picture = i
        CATransaction.begin(); CATransaction.setDisableActions(true); layer?.contents = i; CATransaction.commit()
        place()
    }
    override func layout() { super.layout(); place() }
    /// Shows the part of the desktop that's behind the window.
    private func place() {
        guard picture != nil, let window, let s = (window.screen ?? NSScreen.main)?.frame, s.width > 0 else { return }
        let f = window.convertToScreen(convert(bounds, to: nil))
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer?.contentsRect = CGRect(x: (f.minX - s.minX) / s.width, y: (f.minY - s.minY) / s.height, width: f.width / s.width, height: f.height / s.height)
        CATransaction.commit()
    }
}

/// Turns the wallpaper into glass, with the same steps and values as macOS's dark "HUD" material.
final class Wallpaper {
    static let shared = Wallpaper()
    var file: (NSScreen) -> URL? = { NSWorkspace.shared.desktopImageURL(for: $0) }
    private let queue = DispatchQueue(label: "wallpaper", qos: .userInitiated)
    private var made: [String: CGImage] = [:], waiting: [String: [(CGImage?) -> Void]] = [:]
    private static let gray: CGFloat = 0.16, cover: CGFloat = 0.4, floor: CGFloat = 0.08, saturation: CGFloat = 1.6, blur: CGFloat = 30

    /// What the glass looks like with nothing behind it.
    static func plain(_ shade: CGFloat) -> CGColor { CGColor(gray: max(gray * cover, floor) * (1 - shade), alpha: 1) }

    func glass(for screen: NSScreen, shade: CGFloat, _ done: @escaping (CGImage?) -> Void) {
        guard let url = file(screen) else { return done(nil) }
        let size = screen.frame.size, options = NSWorkspace.shared.desktopImageOptions(for: screen) ?? [:], space = screen.colorSpace?.cgColorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let scaling = (options[.imageScaling] as? NSNumber).flatMap { NSImageScaling(rawValue: $0.uintValue) } ?? .scaleProportionallyUpOrDown
        let clips = (options[.allowClipping] as? NSNumber)?.boolValue ?? true, around = (options[.fillColor] as? NSColor)?.cgColor ?? .black
        let changed = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path) \(changed) \(size) \(scaling.rawValue) \(clips) \(shade)"
        if let i = made[key] { return done(i) }
        waiting[key, default: []].append(done)
        guard waiting[key]!.count == 1 else { return }
        queue.async {
            let i = Wallpaper.make(url, size, scaling, clips, around, space, shade)
            DispatchQueue.main.async { [self] in
                if made.count > 6 { made = [:] }        // old wallpapers and screens
                if let i { made[key] = i }
                waiting.removeValue(forKey: key)?.forEach { $0(i) }
            }
        }
    }

    private static func make(_ url: URL, _ screen: CGSize, _ scaling: NSImageScaling, _ clips: Bool, _ around: CGColor, _ space: CGColorSpace, _ shade: CGFloat) -> CGImage? {
        // A quarter of the size is plenty: after the blur there's no detail left.
        let k: CGFloat = 0.25, w = Int((screen.width * k).rounded()), h = Int((screen.height * k).rounded()), area = CGRect(x: 0, y: 0, width: w, height: h)
        let small = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 1000] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), small) else { return nil }
        func canvas() -> CGContext? { CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) }
        guard let c = canvas() else { return nil }
        c.interpolationQuality = .high; c.setFillColor(around); c.fill(area)
        var to = area
        if scaling != .scaleAxesIndependently {
            let x = area.width / CGFloat(image.width), y = area.height / CGFloat(image.height), s = clips ? max(x, y) : min(x, y)
            to = CGRect(x: area.midX - CGFloat(image.width) * s / 2, y: area.midY - CGFloat(image.height) * s / 2, width: CGFloat(image.width) * s, height: CGFloat(image.height) * s)
        }
        c.draw(image, in: to)
        guard let sharp = c.makeImage() else { return nil }
        // Without color management, as macOS does it.
        let raw = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        let soft = CIImage(cgImage: sharp, options: [.colorSpace: NSNull()]).clampedToExtent().applyingGaussianBlur(sigma: Double(blur * k)).cropped(to: area)
        guard let out = canvas(), let px = out.data?.bindMemory(to: UInt8.self, capacity: w * h * 4) else { return nil }
        raw.render(soft, toBitmap: px, rowBytes: w * 4, bounds: area, format: .RGBA8, colorSpace: nil)
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let r = CGFloat(px[i]) / 255, g = CGFloat(px[i + 1]) / 255, b = CGFloat(px[i + 2]) / 255, light = 0.2126 * r + 0.7152 * g + 0.0722 * b
            for (n, v) in [r, g, b].enumerated() {
                let vivid = min(1, max(0, light + (v - light) * saturation))
                px[i + n] = UInt8((max(vivid * (1 - cover) + gray * cover, floor) * (1 - shade) * 255).rounded())
            }
            px[i + 3] = 255
        }
        return out.makeImage()
    }
}
