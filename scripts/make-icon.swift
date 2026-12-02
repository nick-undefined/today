// Renders Today's app icon (macOS squircle: dawn sky in bands with the sun rising) into an .iconset, then iconutil makes the .icns.
// Usage: swift scripts/make-icon.swift <output.iconset>
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset")
try? FileManager.default.removeItem(at: out)
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let s = CGFloat(px) / 1024
    ctx.scaleBy(x: s, y: s)

    // macOS icon grid: 824pt body centred on a 1024 canvas.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)

    // Drop shadow under the tile.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    NSColor.black.setFill()
    shape.fill()
    ctx.restoreGState()

    func rgb(_ hex: Int, _ a: CGFloat = 1) -> NSColor {
        NSColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: a)
    }

    ctx.saveGState()
    shape.addClip()

    // Dawn sky in bands, night at the top warming towards the horizon. Each band has a gentle gradient.
    let bands: [(top: CGFloat, bottom: CGFloat, from: Int, to: Int)] = [
        (924, 655, 0x332E8C, 0x5146BE),   // night indigo
        (655, 494, 0x7E4DBA, 0xB45AB6),   // violet
        (494, 351, 0xD95C86, 0xF26C6A),   // rose
        (351, 100, 0xFF8452, 0xFFA15C),   // amber
    ]
    for band in bands {
        NSGradient(colors: [rgb(band.from), rgb(band.to)])!
            // Overlap the next band by a few points so no anti-aliased seam shows between them.
            .draw(in: CGRect(x: 100, y: band.bottom - 3, width: 824, height: band.top - band.bottom + 3), angle: -90)
    }

    // A few fading stars in the night band.
    for (x, y, r, a) in [(250.0, 840.0, 7.0, 0.85), (380, 770, 5, 0.6), (690, 860, 6, 0.75), (800, 745, 4, 0.5), (560, 812, 4, 0.55)] {
        rgb(0xFFFFFF, a).setFill()
        NSBezierPath(ovalIn: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)).fill()
    }

    // Sun rising: a soft glow, then the disc.
    let sunCenter = CGPoint(x: 512, y: 333)
    let sunR: CGFloat = 150
    NSGradient(colors: [rgb(0xFFE27A, 0.55), rgb(0xFFE27A, 0)])!
        .draw(fromCenter: sunCenter, radius: 0, toCenter: sunCenter, radius: 330, options: [])
    let sun = NSBezierPath(ovalIn: CGRect(x: sunCenter.x - sunR, y: sunCenter.y - sunR, width: sunR * 2, height: sunR * 2))
    ctx.saveGState()
    sun.addClip()
    NSGradient(colors: [rgb(0xFFF6C4), rgb(0xFFD24F)])!.draw(in: sun.bounds, angle: -90)
    ctx.restoreGState()

    // Horizon in front, hiding the bottom of the sun.
    NSGradient(colors: [rgb(0xFFC48C), rgb(0xFFAE6E)])!
        .draw(in: CGRect(x: 100, y: 100, width: 824, height: 161), angle: -90)
    rgb(0xFFFFFF, 0.35).setFill()
    NSBezierPath(rect: CGRect(x: 100, y: 257, width: 824, height: 4)).fill()

    // Soft sheen across the top, like other macOS icons.
    NSGradient(colors: [rgb(0xFFFFFF, 0.14), rgb(0xFFFFFF, 0)])!
        .draw(in: CGRect(x: 100, y: 640, width: 824, height: 284), angle: -90)
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try render(size).write(to: out.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(size * 2).write(to: out.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
print("Wrote \(out.path)")
