import AppKit
import CoreImage

/// The light behind a selected favorite: its own icon, blurred until only the colors are left. Measured from Arc's.
enum Glow {
    private static let context = CIContext()          // blurs in linear light, which keeps white bright
    static func image(for icon: NSImage, size: NSSize) -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!, side = 64
        func canvas(_ w: Int, _ h: Int) -> CGContext? { CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) }
        guard let g = canvas(side, side) else { return nil }
        NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(cgContext: g, flipped: false)
        icon.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        guard let drawn = g.makeImage(), let from = g.data?.bindMemory(to: UInt8.self, capacity: side * side * 4) else { return nil }
        // Leave out empty margins, so an icon drawn small in its square still fills the tile.
        var x0 = side, y0 = side, x1 = 0, y1 = 0
        for y in 0..<side { for x in 0..<side where from[(y * side + x) * 4 + 3] > 25 { x0 = min(x0, x); y0 = min(y0, y); x1 = max(x1, x + 1); y1 = max(y1, y + 1) } }
        guard x1 > x0, let cut = drawn.cropping(to: CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)) else { return nil }

        let w = Int(size.width.rounded()), h = Int(size.height.rounded()), area = CGRect(x: 0, y: 0, width: w, height: h)
        let blurred = CIImage(cgImage: cut).transformed(by: CGAffineTransform(scaleX: area.width / CGFloat(cut.width), y: area.height / CGFloat(cut.height)))
            .clampedToExtent().applyingGaussianBlur(sigma: 12).cropped(to: area)
        guard let soft = context.createCGImage(blurred, from: area, format: .RGBA8, colorSpace: space), let out = canvas(w, h) else { return nil }
        out.draw(soft, in: area)
        guard let px = out.data?.bindMemory(to: UInt8.self, capacity: w * h * 4) else { return nil }
        // Thin icons cover little of the tile: strengthen their color, and let gray show through the rest.
        var sum = 0.0
        for i in stride(from: 0, to: w * h * 4, by: 4) {
            let a = Double(px[i + 3]) / 255, k = min(1, a * 2)
            for c in 0..<3 { let v = (a > 0 ? min(255, Double(px[i + c]) / a) : 0) * k + 143 * (1 - k); px[i + c] = UInt8(v); sum += v * [0.299, 0.587, 0.114][c] }
            px[i + 3] = 255
        }
        // A black icon would make the tile darker than its neighbors, so lift it to a light gray.
        let light = sum / Double(w * h)
        if light < 107 { let k = (107 - light) / (255 - light); for i in 0..<w * h * 4 where i % 4 != 3 { px[i] = UInt8(Double(px[i]) * (1 - k) + 255 * k) } }
        return out.makeImage()
    }
}
