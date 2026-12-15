import AppKit

// Finder draws the app and Applications icons over this background.
let directory = URL(fileURLWithPath: CommandLine.arguments[1])
let size = NSSize(width: 560, height: 300)
for scale in [1, 2] {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 560 * scale, pixelsHigh: 300 * scale,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let mint = NSColor(srgbRed: 0.86, green: 0.98, blue: 0.96, alpha: 1)
    NSGradient(starting: .white, ending: mint)!.draw(in: NSRect(origin: .zero, size: size), angle: 90)
    let title = "Drag MFlow to Applications"
    let style: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 21, weight: .semibold),
        .foregroundColor: NSColor(srgbRed: 0.05, green: 0.24, blue: 0.28, alpha: 1)
    ]
    title.draw(at: NSPoint(x: (size.width - title.size(withAttributes: style).width) / 2, y: 235),
               withAttributes: style)
    let arrow = NSBezierPath()
    arrow.lineWidth = 5
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to: NSPoint(x: 245, y: 142))
    arrow.line(to: NSPoint(x: 315, y: 142))
    arrow.move(to: NSPoint(x: 299, y: 158))
    arrow.line(to: NSPoint(x: 315, y: 142))
    arrow.line(to: NSPoint(x: 299, y: 126))
    NSColor(srgbRed: 0.04, green: 0.49, blue: 0.56, alpha: 1).setStroke()
    arrow.stroke()
    NSGraphicsContext.restoreGraphicsState()
    let name = scale == 1 ? "Install.png" : "Install@2x.png"
    try bitmap.representation(using: .png, properties: [:])!.write(to: directory.appendingPathComponent(name))
}
