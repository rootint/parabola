// Run in this folder: swift make-icon.swift   Draws logo.svg on a white tile and writes ../Resources/AppIcon.icns.
import AppKit
import SwiftUI
let logo = NSImage(contentsOfFile: "logo.svg")!, set = FileManager.default.temporaryDirectory.appending(path: "AppIcon-\(UUID()).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] { for scale in [1, 2] {
    let px = points * scale, k = CGFloat(px) / 1024
    let r = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: r)
    let c = NSGraphicsContext.current!.cgContext; c.interpolationQuality = .high
    // Apple's icon grid: an 824-point tile in a 1024-point square, with a soft shadow.
    let tile = CGRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k)
    c.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 20 * k, color: CGColor(gray: 0, alpha: 0.3))
    c.addPath(RoundedRectangle(cornerRadius: 185 * k, style: .continuous).path(in: tile).cgPath); c.setFillColor(CGColor(gray: 1, alpha: 1)); c.fillPath()
    c.setShadow(offset: .zero, blur: 0, color: nil)
    let s = 500 * k; logo.draw(in: CGRect(x: 512 * k - s / 2, y: 512 * k - s / 2, width: s, height: s))
    try r.representation(using: .png, properties: [:])!.write(to: set.appending(path: "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"))
} }
let p = Process(); p.executableURL = URL(filePath: "/usr/bin/iconutil"); p.arguments = ["-c", "icns", "-o", "../Resources/AppIcon.icns", set.path]
try p.run(); p.waitUntilExit(); print(p.terminationStatus == 0 ? "ok" : "failed", set.path)
