// Build-time artwork for the Finder drag-to-install window. No Finder automation.
import AppKit

let canvas = NSSize(width: 680, height: 404)

@MainActor
func paint() {
    let base = NSRect(origin: .zero, size: canvas)
    let top = NSColor(srgbRed: 0.966, green: 0.98, blue: 1, alpha: 1)
    let bottom = NSColor(srgbRed: 0.78, green: 0.969, blue: 0.949, alpha: 1)
    NSGradient(starting: bottom, ending: top)?.draw(in: base, angle: 90)
    let accent = NSColor(srgbRed: 0.07, green: 0.41, blue: 0.84, alpha: 1)
    let ink = NSColor(srgbRed: 0.06, green: 0.125, blue: 0.24, alpha: 1)
    let secondary = NSColor(srgbRed: 0.235, green: 0.329, blue: 0.472, alpha: 1)
    for x: CGFloat in [0, 680] {
        for radius: CGFloat in [72, 96, 120, 144, 168] {
            let y: CGFloat = x == 0 ? 16 : 388
            let circle = NSBezierPath(
                ovalIn: NSRect(
                    x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
            circle.lineWidth = 1
            accent.withAlphaComponent(0.085).setStroke()
            circle.stroke()
        }
    }
    func line(_ text: String, _ center: CGFloat, _ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor) {
        let word = NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color,
            ])
        let bounds = word.size()
        word.draw(
            at: NSPoint(
                x: floor((canvas.width - bounds.width) / 2),
                y: floor(canvas.height - center - bounds.height / 2)))
    }
    line("安装邻翼远程 Nearwing", 53, 28, .bold, ink)
    line("将左侧的 Nearwing 拖到右侧的「应用程序」文件夹", 93, 16, .regular, secondary)
    let center = NSPoint(x: canvas.width / 2, y: canvas.height - 209)
    let arrow = NSBezierPath()
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.lineWidth = 5
    arrow.move(to: NSPoint(x: center.x - 29, y: center.y))
    arrow.line(to: NSPoint(x: center.x + 28, y: center.y))
    arrow.line(to: NSPoint(x: center.x + 12, y: center.y + 15))
    arrow.move(to: NSPoint(x: center.x + 28, y: center.y))
    arrow.line(to: NSPoint(x: center.x + 12, y: center.y - 15))
    accent.setStroke()
    arrow.stroke()
    let bar = NSBezierPath(roundedRect: NSRect(x: 112, y: 74, width: 456, height: 1), xRadius: 0.5, yRadius: 0.5)
    accent.withAlphaComponent(0.12).setFill()
    bar.fill()
    line("远处的电脑，近在手边。", 357, 15, .semibold, ink)
}

var images: [NSBitmapImageRep] = []
for scale in 1...2 {
    guard
        let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(canvas.width) * scale, pixelsHigh: Int(canvas.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0),
        let context = NSGraphicsContext(bitmapImageRep: image)
    else { throw CocoaError(.fileWriteUnknown) }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    paint()
    NSGraphicsContext.restoreGraphicsState()
    image.size = canvas
    images.append(image)
}
guard let tiff = NSBitmapImageRep.tiffRepresentationOfImageReps(in: images, using: .lzw, factor: 1),
    NSBitmapImageRep.imageReps(with: tiff).count == 2
else { throw CocoaError(.fileWriteUnknown) }
try tiff.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)
