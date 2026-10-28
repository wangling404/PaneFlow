import AppKit

// Original vector artwork. All coordinates are authored in a 1024-point canvas.
// No Apple / Finder artwork or SF Symbol is embedded in this app icon.
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
func color(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 255)/255, green: CGFloat((hex >> 8) & 255)/255, blue: CGFloat(hex & 255)/255, alpha: alpha)
}
func rounded(_ rect: NSRect, _ radius: CGFloat) -> NSBezierPath { NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius) }
func gradient(_ path: NSBezierPath, _ top: Int, _ bottom: Int, _ angle: CGFloat = -90) {
    NSGradient(starting: color(top), ending: color(bottom))!.draw(in: path, angle: angle)
}
func shadow(_ blur: CGFloat, _ y: CGFloat, _ alpha: CGFloat) {
    let s = NSShadow(); s.shadowBlurRadius = blur; s.shadowOffset = NSSize(width: 0, height: y); s.shadowColor = color(0x073A86, alpha); s.set()
}
func draw() {
    let base = rounded(NSRect(x: 92, y: 92, width: 840, height: 840), 188)
    NSGraphicsContext.saveGraphicsState(); shadow(26, -12, 0.20)
    gradient(base, 0x68D4FF, 0x0864EF); NSGraphicsContext.restoreGraphicsState()
    NSGraphicsContext.saveGraphicsState(); base.addClip()
    let glow = NSBezierPath(ovalIn: NSRect(x: 52, y: 630, width: 900, height: 520))
    NSGradient(starting: color(0xFFFFFF, 0.46), ending: color(0xFFFFFF, 0))!.draw(in: glow, angle: -90)
    NSGraphicsContext.restoreGraphicsState()
    color(0xFFFFFF, 0.35).setStroke(); base.lineWidth = 2; base.stroke()

    // The rear folder lip gives a small amount of depth without tiny ornament.
    let rear = rounded(NSRect(x: 233, y: 300, width: 576, height: 413), 49)
    NSGraphicsContext.saveGraphicsState(); shadow(18, -12, 0.16)
    gradient(rear, 0xCAFAFF, 0x68BAFA); NSGraphicsContext.restoreGraphicsState()
    let tab = rounded(NSRect(x: 233, y: 635, width: 224, height: 104), 31)
    gradient(tab, 0xE8FCFF, 0xB6E6FF)

    // A quiet, dimensional white folder. The pair of blue openings is the mark.
    let front = NSBezierPath()
    front.move(to: NSPoint(x: 215, y: 654))
    front.curve(to: NSPoint(x: 253, y: 692), controlPoint1: NSPoint(x: 215, y: 678), controlPoint2: NSPoint(x: 229, y: 692))
    front.line(to: NSPoint(x: 413, y: 692))
    front.curve(to: NSPoint(x: 447, y: 676), controlPoint1: NSPoint(x: 429, y: 692), controlPoint2: NSPoint(x: 437, y: 684))
    front.line(to: NSPoint(x: 470, y: 652))
    front.line(to: NSPoint(x: 771, y: 652))
    front.curve(to: NSPoint(x: 809, y: 614), controlPoint1: NSPoint(x: 795, y: 652), controlPoint2: NSPoint(x: 809, y: 638))
    front.line(to: NSPoint(x: 809, y: 326))
    front.curve(to: NSPoint(x: 763, y: 280), controlPoint1: NSPoint(x: 809, y: 298), controlPoint2: NSPoint(x: 791, y: 280))
    front.line(to: NSPoint(x: 261, y: 280))
    front.curve(to: NSPoint(x: 215, y: 326), controlPoint1: NSPoint(x: 233, y: 280), controlPoint2: NSPoint(x: 215, y: 298))
    front.close()
    NSGraphicsContext.saveGraphicsState(); shadow(22, -17, 0.23)
    gradient(front, 0xFFFFFF, 0xD6EAFF); NSGraphicsContext.restoreGraphicsState()
    color(0xFFFFFF, 0.85).setStroke(); front.lineWidth = 3; front.stroke()

    let left = rounded(NSRect(x: 269, y: 338, width: 199, height: 253), 25)
    let right = rounded(NSRect(x: 493, y: 338, width: 258, height: 253), 25)
    gradient(left, 0x79DFFF, 0x278FF2)
    gradient(right, 0x4DBBFF, 0x086DF1)
    for pane in [left, right] {
        color(0xFFFFFF, 0.40).setStroke(); pane.lineWidth = 2; pane.stroke()
    }
    // Broad highlights retain the layered material at small Dock sizes.
    let light = rounded(NSRect(x: 284, y: 549, width: 169, height: 27), 13)
    color(0xFFFFFF, 0.16).setFill(); light.fill()
    let sheen = rounded(NSRect(x: 508, y: 549, width: 228, height: 27), 13)
    color(0xFFFFFF, 0.13).setFill(); sheen.fill()
}
func render(_ pixels: Int, _ path: URL) throws {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: 1024, height: 1024)
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.clear.setFill(); NSRect(x: 0,y: 0,width: 1024,height: 1024).fill(using: .copy)
    draw(); NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: path)
}
let iconset = root.appendingPathComponent("AppIcon.iconset", isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16,32,128,256,512] {
    try render(size, iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(size*2, iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
try render(1024, root.appendingPathComponent("AppIcon-1024.png"))
print(root.path)
