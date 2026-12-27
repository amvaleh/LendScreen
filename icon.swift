// Draws the app icon: swift icon.swift <output.iconset>
import AppKit
let out = CommandLine.arguments[1]
try! FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let t = NSAffineTransform(); t.scale(by: CGFloat(px) / 1024); t.concat()
    let bg = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGradient(starting: NSColor(srgbRed: 0.10, green: 0.16, blue: 0.30, alpha: 1), ending: NSColor(srgbRed: 0.13, green: 0.42, blue: 0.62, alpha: 1))!.draw(in: bg, angle: 90)
    func screen(_ r: NSRect, _ c: NSColor) {
        c.setFill()
        NSBezierPath(roundedRect: r, xRadius: 36, yRadius: 36).fill()
        NSBezierPath(rect: NSRect(x: r.midX - 34, y: r.minY - 62, width: 68, height: 64)).fill()
        NSBezierPath(roundedRect: NSRect(x: r.midX - 95, y: r.minY - 82, width: 190, height: 30), xRadius: 15, yRadius: 15).fill()
    }
    screen(NSRect(x: 210, y: 520, width: 390, height: 250), NSColor(white: 1, alpha: 0.45))
    screen(NSRect(x: 400, y: 350, width: 420, height: 280), .white)
    NSColor(srgbRed: 1, green: 0.70, blue: 0.25, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 450, y: 410, width: 210, height: 150), xRadius: 20, yRadius: 20).fill()
    return rep.representation(using: .png, properties: [:])!
}
for s in [16, 32, 128, 256, 512] {
    try! draw(s).write(to: URL(fileURLWithPath: "\(out)/icon_\(s)x\(s).png"))
    try! draw(s * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(s)x\(s)@2x.png"))
}
