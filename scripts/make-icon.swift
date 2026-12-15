// Draws the app icon. Usage: make-icon OUTPUT.iconset
import AppKit

let out = CommandLine.arguments[1]
try! FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let t = NSAffineTransform(); t.scale(by: CGFloat(px) / 1024); t.concat()
    func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r)
    }
    NSGradient(starting: NSColor(red: 0.16, green: 0.55, blue: 0.95, alpha: 1),
               ending: NSColor(red: 0.05, green: 0.27, blue: 0.66, alpha: 1))!.draw(in: box(100, 100, 824, 824, 185), angle: -90)
    // Connector with its two contacts, then the body of the drive.
    NSColor(white: 0.86, alpha: 1).setFill(); box(412, 640, 200, 180, 14).fill()
    NSColor(red: 0.07, green: 0.31, blue: 0.70, alpha: 1).setFill()
    box(452, 720, 40, 46, 6).fill(); box(532, 720, 40, 46, 6).fill()
    NSColor.white.setFill(); box(352, 200, 320, 460, 56).fill()
    // Four panes.
    NSColor(red: 0.10, green: 0.42, blue: 0.85, alpha: 1).setFill()
    for (x, y) in [(422, 440), (520, 440), (422, 342), (520, 342)] as [(CGFloat, CGFloat)] { box(x, y, 82, 82, 8).fill() }
    return rep.representation(using: .png, properties: [:])!
}
for size in [16, 32, 128, 256, 512] {
    try! draw(size).write(to: URL(fileURLWithPath: "\(out)/icon_\(size)x\(size).png"))
    try! draw(size * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(size)x\(size)@2x.png"))
}
