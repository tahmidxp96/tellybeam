import AppKit
// Draws the app icon: swift tools/icon.swift AppIcon.icns
// A TV with a sunset on it, and the Mac's pointer arriving from outside the screen.
func c(_ h: Int, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a) }
func rr(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r) }
func draw(_ px: Int) -> NSBitmapImageRep {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let g = NSGraphicsContext.current!.cgContext; g.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
    func shadow(_ y: CGFloat, _ blur: CGFloat, _ a: CGFloat) { g.setShadow(offset: CGSize(width: 0, height: -y * CGFloat(px) / 1024), blur: blur * CGFloat(px) / 1024, color: c(0x061043, a).cgColor) }
    let tile = rr(100, 100, 824, 824, 186)
    g.saveGState(); shadow(10, 22, 0.35); c(0x1f5fe0).setFill(); tile.fill(); g.restoreGState()
    NSGradient(colors: [c(0x1744c2), c(0x2f78ff), c(0x62a5ff)])!.draw(in: tile, angle: 90)
    // the TV
    g.saveGState(); shadow(22, 46, 0.45); c(0x0c1230).setFill(); rr(196, 330, 632, 404, 62).fill(); g.restoreGState()
    c(0x0c1230).setFill(); rr(372, 252, 280, 40, 20).fill()
    let glass = rr(228, 362, 568, 340, 34)
    NSGradient(colorsAndLocations: (c(0xb0439a), 0), (c(0xff5f57), 0.42), (c(0xffb45e), 1))!.draw(in: glass, angle: 90)
    g.saveGState(); glass.addClip()
    c(0xfff0c4).setFill(); NSBezierPath(ovalIn: NSRect(x: 312, y: 512, width: 128, height: 128)).fill()
    let hill = NSBezierPath(); hill.move(to: NSPoint(x: 220, y: 350)); hill.line(to: NSPoint(x: 220, y: 470))
    hill.curve(to: NSPoint(x: 800, y: 500), controlPoint1: NSPoint(x: 420, y: 560), controlPoint2: NSPoint(x: 560, y: 380)); hill.line(to: NSPoint(x: 800, y: 350)); hill.close()
    c(0x5a2a86).setFill(); hill.fill(); g.restoreGState()
    // the pointer, over the TV's edge
    let p = NSBezierPath(), o = NSPoint(x: 520, y: 580), k: CGFloat = 1.42
    for (i, q) in [(0, 0), (0, -252), (58, -198), (98, -290), (146, -270), (107, -180), (186, -180)].enumerated() {
        let t = NSPoint(x: o.x + CGFloat(q.0) * k, y: o.y + CGFloat(q.1) * k); i == 0 ? p.move(to: t) : p.line(to: t)
    }
    p.close(); p.lineJoinStyle = .round; p.lineWidth = 34
    g.saveGState(); shadow(16, 34, 0.5); NSColor.white.set(); g.beginTransparencyLayer(auxiliaryInfo: nil); p.stroke(); p.fill(); g.endTransparencyLayer(); g.restoreGState()
    return rep
}
let out = CommandLine.arguments[1], dir = NSTemporaryDirectory() + "tb-\(getpid()).iconset"
try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
for s in [16, 32, 128, 256, 512] { for x in [1, 2] {
    try! draw(s * x).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(dir)/icon_\(s)x\(s)\(x == 2 ? "@2x" : "").png"))
} }
let t = Process(); t.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil"); t.arguments = ["-c", "icns", dir, "-o", out]; try! t.run(); t.waitUntilExit()
