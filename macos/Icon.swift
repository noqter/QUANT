// Build the macOS icon from the original transparent QUANT glyph.
import AppKit
import Foundation

guard CommandLine.arguments.count == 3, let logo = NSImage(contentsOfFile: CommandLine.arguments[1]) else { exit(1) }
let folder = URL(fileURLWithPath: CommandLine.arguments[2])
for base in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let size = CGFloat(base * scale)
        let pixels = Int(size)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let ctx = NSGraphicsContext(bitmapImageRep: rep) else { exit(1) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        let outer = NSRect(x: size * 0.092, y: size * 0.092, width: size * 0.816, height: size * 0.816)
        let bg = NSBezierPath(roundedRect: outer, xRadius: size * 0.19, yRadius: size * 0.19)
        let shadow = NSShadow()
        shadow.shadowBlurRadius = size * 0.025
        shadow.shadowOffset = .init(width: 0, height: -size * 0.016)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.27)
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        NSColor.black.setFill()
        bg.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSGradient(starting: NSColor(srgbRed: 0.18, green: 0.19, blue: 0.205, alpha: 1),
                   ending: NSColor(srgbRed: 0.035, green: 0.036, blue: 0.045, alpha: 1))?.draw(in: bg, angle: -90)
        NSColor.white.withAlphaComponent(0.17).setStroke()
        bg.lineWidth = size * 0.003
        bg.stroke()
        logo.draw(in: NSRect(x: size * 0.231, y: size * 0.231, width: size * 0.538, height: size * 0.538))
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 1 ? "" : "@2x"
        try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("icon_\(base)x\(base)\(suffix).png"))
    }
}
