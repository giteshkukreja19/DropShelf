import AppKit
import Foundation

// Draw at the Finder layout's logical 640 × 440 size. Finder supplies the real
// app and Applications icons; this image contains no baked-in icon copies.
let args = CommandLine.arguments
guard args.count == 3, args[1].range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil else {
    fatalError("Usage: render-installer-background.swift <version> <output.png>")
}
let w = 640, h = 440
guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
    bytesPerRow: 0, bitsPerPixel: 0), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
    fatalError("Could not allocate background")
}
func color(_ rgb: UInt32) -> NSColor {
    NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
}
func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> NSRect {
    NSRect(x: x, y: CGFloat(h) - y - height, width: width, height: height)
}
func fill(_ rgb: UInt32, _ r: NSRect, radius: CGFloat = 0) {
    color(rgb).setFill()
    NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill()
}
func text(_ string: String, y: CGFloat, size: CGFloat, weight: NSFont.Weight, rgb: UInt32) {
    let style = NSMutableParagraphStyle(); style.alignment = .center
    (string as NSString).draw(in: rect(16, y, 608, size * 1.6), withAttributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color(rgb),
        .paragraphStyle: style
    ])
}
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
fill(0x181B20, rect(0, 0, 640, 440))
text("DropShelf", y: 31, size: 32, weight: .semibold, rgb: 0xF3F5F8)
text("Your files, always within reach.", y: 79, size: 15, weight: .regular, rgb: 0xADB5C2)
// Neutral mid-gray provides a readable backing for Finder's light or dark icon labels.
fill(0x767676, rect(48, 126, 544, 181), radius: 17)
let arrow = NSBezierPath(); arrow.lineWidth = 3; arrow.lineCapStyle = .round; arrow.lineJoinStyle = .round
arrow.move(to: NSPoint(x: 285, y: 225)); arrow.line(to: NSPoint(x: 354, y: 225))
arrow.move(to: NSPoint(x: 340, y: 238)); arrow.line(to: NSPoint(x: 354, y: 225)); arrow.line(to: NSPoint(x: 340, y: 212))
color(0xE3E8EF).setStroke(); arrow.stroke()
text("Drag DropShelf into Applications to install.", y: 331, size: 17, weight: .medium, rgb: 0xF3F5F8)
text("Version \(args[1])  ·  Built for macOS", y: 382, size: 13, weight: .regular, rgb: 0xADB5C2)
NSGraphicsContext.restoreGraphicsState()
guard let data = bitmap.representation(using: .png, properties: [:]) else { fatalError("Could not encode PNG") }
try data.write(to: URL(fileURLWithPath: args[2]), options: .atomic)
