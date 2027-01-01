// Draws AppIcon.icns. Only needed when the icon changes; the result is tracked.
//
//   make icon

import AppKit

/// All drawing is in a 1024-point square, on Apple's icon grid: the tile is 824
/// points wide with the rest left clear for the shadow.
func drawIcon() {
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824),
                            xRadius: 185, yRadius: 185)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.shadowBlurRadius = 20
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.set()
    NSColor.black.setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: NSColor(srgbRed: 0.16, green: 0.20, blue: 0.42, alpha: 1),
               ending: NSColor(srgbRed: 0.25, green: 0.56, blue: 0.95, alpha: 1))!
        .draw(in: tile, angle: 60)

    // The trackpad.
    let pad = NSBezierPath(roundedRect: NSRect(x: 210, y: 280, width: 450, height: 330),
                           xRadius: 50, yRadius: 50)
    NSColor.white.withAlphaComponent(0.20).setFill()
    pad.fill()
    NSColor.white.withAlphaComponent(0.85).setStroke()
    pad.lineWidth = 24
    pad.stroke()

    // The drag, which starts on the pad and does not stop at its edge.
    let line = NSBezierPath()
    line.move(to: NSPoint(x: 350, y: 390))
    line.line(to: NSPoint(x: 775, y: 707))
    line.lineWidth = 52
    line.lineCapStyle = .round
    NSColor.white.setStroke()
    line.stroke()
    let head = NSBezierPath()
    head.move(to: NSPoint(x: 625, y: 735))
    head.line(to: NSPoint(x: 800, y: 726))
    head.line(to: NSPoint(x: 760, y: 555))
    head.lineWidth = 52
    head.lineCapStyle = .round
    head.lineJoinStyle = .round
    head.stroke()

    NSColor.white.setFill()
    NSBezierPath(ovalIn: NSRect(x: 290, y: 330, width: 120, height: 120)).fill()
}

func png(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(pixels) / 1024)
    transform.concat()
    drawIcon()
    return rep.representation(using: .png, properties: [:])!
}

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try! png(pixels: size).write(to: folder.appendingPathComponent("icon_\(size)x\(size).png"))
    try! png(pixels: size * 2).write(to: folder.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
