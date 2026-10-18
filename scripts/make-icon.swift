// Draws the Truesize icon (a cushioned treemap on a squircle) and writes <out>/Truesize.icns.
// Usage: swift scripts/make-icon.swift <out-dir>
import AppKit

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "assets")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let iconset = outDir.appendingPathComponent("Truesize.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func hsl(_ h: CGFloat, _ s: CGFloat, _ l: CGFloat) -> NSColor {
    let v = l + s * min(l, 1 - l)
    let sv = v == 0 ? 0 : 2 * (1 - l / v)
    return NSColor(hue: h / 360, saturation: sv, brightness: v, alpha: 1)
}

func draw(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))
    // macOS icon grid: 824/1024 body with a soft shadow
    let inset = s * 100 / 1024
    let body = CGRect(x: inset, y: inset * 1.1, width: s - inset * 2, height: s - inset * 2)
    let squircle = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    NSColor(white: 0.14, alpha: 1).setFill(); squircle.fill()
    ctx.restoreGState()
    NSGradient(colors: [NSColor(white: 0.22, alpha: 1), NSColor(white: 0.10, alpha: 1)])!.draw(in: squircle, angle: -90)
    squircle.addClip()
    // treemap tiles (fractions of the body), echoing the app's palette
    let tiles: [(CGRect, CGFloat)] = [
        (CGRect(x: 0.00, y: 0.00, width: 0.58, height: 1.00), 30),   // your files (amber)
        (CGRect(x: 0.58, y: 0.48, width: 0.42, height: 0.52), 214),  // build (blue)
        (CGRect(x: 0.58, y: 0.18, width: 0.24, height: 0.30), 172),  // caches (teal)
        (CGRect(x: 0.82, y: 0.18, width: 0.18, height: 0.30), 320),  // models
        (CGRect(x: 0.58, y: 0.00, width: 0.42, height: 0.18), 266),  // app data
    ]
    let pad = body.width * 0.075, gap = body.width * 0.022
    let area = body.insetBy(dx: pad, dy: pad)
    for (f, h) in tiles {
        var r = CGRect(x: area.minX + f.minX * area.width, y: area.minY + f.minY * area.height, width: f.width * area.width, height: f.height * area.height)
        r = r.insetBy(dx: gap / 2, dy: gap / 2)
        let p = NSBezierPath(roundedRect: r, xRadius: body.width * 0.045, yRadius: body.width * 0.045)
        hsl(h, 0.62, 0.52).setFill(); p.fill()
        NSGraphicsContext.saveGraphicsState(); p.addClip()
        let g = NSGradient(colors: [NSColor.white.withAlphaComponent(0.38), NSColor.white.withAlphaComponent(0)])!
        g.draw(fromCenter: CGPoint(x: r.minX + r.width * 0.3, y: r.maxY - r.height * 0.22), radius: 0,
               toCenter: CGPoint(x: r.minX + r.width * 0.3, y: r.maxY - r.height * 0.22), radius: max(r.width, r.height) * 0.8, options: [])
        let d = NSGradient(colors: [NSColor.black.withAlphaComponent(0.25), NSColor.black.withAlphaComponent(0)])!
        d.draw(fromCenter: CGPoint(x: r.maxX - r.width * 0.2, y: r.minY), radius: 0,
               toCenter: CGPoint(x: r.maxX - r.width * 0.2, y: r.minY), radius: max(r.width, r.height) * 0.75, options: [])
        NSGraphicsContext.restoreGraphicsState()
    }
    // a white "selection" ring on the build tile
    let sel = CGRect(x: area.minX + 0.58 * area.width, y: area.minY + 0.48 * area.height, width: 0.42 * area.width, height: 0.52 * area.height).insetBy(dx: gap / 2, dy: gap / 2)
    let ring = NSBezierPath(roundedRect: sel.insetBy(dx: s * 0.006, dy: s * 0.006), xRadius: body.width * 0.04, yRadius: body.width * 0.04)
    ring.lineWidth = max(1, s * 0.012); NSColor.white.withAlphaComponent(0.95).setStroke(); ring.stroke()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    let data = draw(px).representation(using: .png, properties: [:])!
    try! data.write(to: iconset.appendingPathComponent("icon_\(name).png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", outDir.appendingPathComponent("Truesize.icns").path]
try! p.run(); p.waitUntilExit()
try? FileManager.default.copyItem(at: iconset.appendingPathComponent("icon_512x512@2x.png"), to: outDir.appendingPathComponent("icon-1024.png"))
try? FileManager.default.removeItem(at: iconset)
print("icon written to \(outDir.path)/Truesize.icns")
