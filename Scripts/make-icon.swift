// Renders the app icon: swift Scripts/make-icon.swift App/Assets.xcassets/AppIcon.appiconset
import AppKit

let out = CommandLine.arguments[1]

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    // macOS icon grid: 824/1024 body, corner radius ~ 185/1024.
    let body = NSRect(x: s * 100 / 1024, y: s * 100 / 1024, width: s * 824 / 1024, height: s * 824 / 1024)
    let radius = s * 185 / 1024
    let squircle = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)

    // Drop shadow
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    NSColor.black.setFill()
    squircle.fill()
    cg.restoreGState()

    // Background: deep indigo → violet → cyan glow
    cg.saveGState()
    squircle.addClip()
    NSGradient(colorsAndLocations:
        (NSColor(red: 0.10, green: 0.09, blue: 0.30, alpha: 1), 0.0),
        (NSColor(red: 0.33, green: 0.20, blue: 0.78, alpha: 1), 0.55),
        (NSColor(red: 0.20, green: 0.62, blue: 0.98, alpha: 1), 1.0))!.draw(in: body, angle: 60)
    // Warm glow behind the bolt
    let glowCenter = NSPoint(x: body.midX, y: body.midY)
    NSGradient(colors: [NSColor(red: 1.0, green: 0.72, blue: 0.25, alpha: 0.55), NSColor(red: 1.0, green: 0.5, blue: 0.2, alpha: 0)])!
        .draw(fromCenter: glowCenter, radius: 0, toCenter: glowCenter, radius: s * 0.36, options: [])
    // Motion arcs (the "kick")
    for (i, r) in [0.30, 0.355].enumerated() {
        let arc = NSBezierPath()
        arc.appendArc(withCenter: glowCenter, radius: s * r, startAngle: 200, endAngle: 250)
        arc.lineWidth = s * (0.022 - Double(i) * 0.006)
        arc.lineCapStyle = .round
        NSColor.white.withAlphaComponent(0.55 - Double(i) * 0.2).setStroke()
        arc.stroke()
        let arc2 = NSBezierPath()
        arc2.appendArc(withCenter: glowCenter, radius: s * r, startAngle: 20, endAngle: 70)
        arc2.lineWidth = arc.lineWidth
        arc2.lineCapStyle = .round
        arc2.stroke()
    }
    cg.restoreGState()

    // Glass disc
    let discR = s * 0.25
    let disc = NSBezierPath(ovalIn: NSRect(x: glowCenter.x - discR, y: glowCenter.y - discR, width: discR * 2, height: discR * 2))
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -s * 0.01), blur: s * 0.035, color: NSColor.black.withAlphaComponent(0.3).cgColor)
    NSColor.white.withAlphaComponent(0.16).setFill()
    disc.fill()
    cg.restoreGState()
    cg.saveGState()
    disc.addClip()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.45), NSColor.white.withAlphaComponent(0.05)])!
        .draw(in: disc.bounds, angle: -90)
    cg.restoreGState()
    disc.lineWidth = s * 0.008
    NSColor.white.withAlphaComponent(0.6).setStroke()
    disc.stroke()

    // Bolt with warm gradient
    let cfg = NSImage.SymbolConfiguration(pointSize: s * 0.30, weight: .heavy)
    if let sym = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
        let sz = sym.size
        let r = NSRect(x: glowCenter.x - sz.width / 2, y: glowCenter.y - sz.height / 2, width: sz.width, height: sz.height)
        let tinted = NSImage(size: sz, flipped: false) { rect in
            sym.draw(in: rect)
            NSGradient(colors: [NSColor(red: 1.0, green: 0.95, blue: 0.55, alpha: 1), NSColor(red: 1.0, green: 0.62, blue: 0.15, alpha: 1)])!
                .draw(in: rect, angle: -90)
            return true
        }
        // keep the gradient only where the symbol is
        let masked = NSImage(size: sz, flipped: false) { rect in
            sym.draw(in: rect)
            tinted.draw(in: rect, from: .zero, operation: .sourceIn, fraction: 1)
            return true
        }
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: -s * 0.006), blur: s * 0.02, color: NSColor(red: 0.6, green: 0.25, blue: 0.0, alpha: 0.6).cgColor)
        masked.draw(in: r)
        cg.restoreGState()
    }

    // Top sheen on the squircle
    cg.saveGState()
    squircle.addClip()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2), angle: -90)
    cg.restoreGState()
    squircle.lineWidth = s * 0.004
    NSColor.white.withAlphaComponent(0.25).setStroke()
    squircle.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

var images: [[String: String]] = []
for pt in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"
        try! render(pt * scale).write(to: URL(fileURLWithPath: "\(out)/\(name)"))
        images.append(["idiom": "mac", "size": "\(pt)x\(pt)", "scale": "\(scale)x", "filename": name])
    }
}
let json = try! JSONSerialization.data(withJSONObject: ["images": images, "info": ["author": "xcode", "version": 1]], options: [.prettyPrinted, .sortedKeys])
try! json.write(to: URL(fileURLWithPath: "\(out)/Contents.json"))
