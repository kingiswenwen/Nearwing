// Build-time identity exports from the same SVG layers as the macOS icon.
import AppKit

enum ArtworkError: Error { case invalidAsset, missingResolution, render }

let args = CommandLine.arguments
guard args.count == 4, let catalog = Bundle(path: args[1]),
    let tile = catalog.image(forResource: "Nearwing")
else { throw ArtworkError.invalidAsset }
let source = URL(fileURLWithPath: args[2], isDirectory: true)
let destination = URL(fileURLWithPath: args[3], isDirectory: true)
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
let wordmark = try String(
    contentsOf: source.appendingPathComponent("Nearwing-Wordmark.svg"), encoding: .utf8)

let chinese = try String(
    contentsOf: source.appendingPathComponent("Nearwing-Chinese.svg"), encoding: .utf8)

func geometry(_ layer: String) throws -> String {
    let url = source.appendingPathComponent("Nearwing.icon/Assets/\(layer).svg")
    let text = try String(contentsOf: url, encoding: .utf8)
    let paths = text.matches(of: /<path d="([^"]+)"/)
    guard paths.count == 1, let path = paths.first else { throw ArtworkError.invalidAsset }
    return String(path.1)
}

let desktop = try geometry("Desktop")
let laptop = try geometry("Laptop")
let exchange = try geometry("Exchange")
// A single exterior contour keeps the overlap solid in macOS template images.
// The two arrows cut through the silhouette using the even-odd fill rule.
let silhouette =
    "M613 189Q702 189 702 278V433H788Q867 433 867 512V746H892Q920 746 914 769Q899 822 840 822H441Q382 822 367 769Q361 746 389 746H414V585H341V641H351Q379 641 379 672Q379 703 351 703H203Q172 703 172 672Q172 641 203 641H255V585H211Q122 585 122 496V278Q122 189 211 189Z"

func vector(width: Int, height: Int, _ paths: String) -> String {
    """
    <svg xmlns="http://www.w3.org/2000/svg" width="\(width)" height="\(height)" viewBox="0 0 \(width) \(height)">
    \(paths)
    </svg>
    """
}

struct Ink {
    let desktop, laptop, exchange, letters: String
    static let day = Ink(
        desktop: "#00BAAB", laptop: "#176DF1", exchange: "#FFFFFF", letters: "#102F4B")
    static let night = Ink(
        desktop: "#43E3CD", laptop: "#66B4FF", exchange: "#112B43", letters: "#FFFFFF")
    static func solid(_ value: String, letters: String? = nil) -> Self {
        Ink(desktop: value, laptop: value, exchange: value, letters: letters ?? value)
    }
}

@MainActor
func mark(_ style: Ink) -> String {
    let paths: String
    if style.desktop == style.laptop {
        paths = #"<path fill-rule="evenodd" fill="\#(style.desktop)" d="\#(silhouette)\#(exchange)"/>"#
    } else {
        paths = [(desktop, style.desktop), (laptop, style.laptop), (exchange, style.exchange)]
            .map { #"<path fill="\#($0.1)" d="\#($0.0)"/>"# }.joined(separator: "\n")
    }
    return #"<g transform="translate(-111 -101)">\#(paths)</g>"#
}

func lettering(_ svg: String, ink: Ink) throws -> String {
    guard let start = svg.range(of: "<g "), let end = svg.range(of: "</svg>") else {
        throw ArtworkError.invalidAsset
    }
    return svg[start.lowerBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "#102F4B", with: ink.letters)
}

@MainActor
func makePNG(_ name: String, width: Int, height: Int, paint: () throws -> Void) throws {
    guard
        let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let context = NSGraphicsContext(bitmapImageRep: image)
    else { throw ArtworkError.render }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    try paint()
    guard let data = image.representation(using: .png, properties: [:]) else {
        throw ArtworkError.render
    }
    try data.write(to: destination.appendingPathComponent(name + ".png"), options: .atomic)
}

@MainActor @discardableResult
func exportVector(_ title: String, _ svg: String, width: Int) throws -> NSImage {
    let bytes = Data(svg.utf8)
    try bytes.write(to: destination.appendingPathComponent(title + ".svg"), options: .atomic)
    guard let graphic = NSImage(data: bytes) else { throw ArtworkError.invalidAsset }
    graphic.cacheMode = .never
    let height = Int((Double(width) * graphic.size.height / graphic.size.width).rounded())
    try makePNG(title, width: width, height: height) {
        graphic.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
    }
    return graphic
}

guard tile.representations.contains(where: { $0.pixelsWide >= 1024 }) else {
    throw ArtworkError.missingResolution
}
try makePNG("Nearwing-AppIcon", width: 1024, height: 1024) {
    tile.draw(in: NSRect(x: 0, y: 0, width: 1024, height: 1024))
}
for (variant, ink) in [
    ("", Ink.day), ("-Dark", Ink.night), ("-Ink", Ink.solid("#122D45", letters: "#14141A")),
    ("-White", Ink.solid("#FFFFFF")),
] {
    let symbol = mark(ink)
    let zh = try lettering(chinese, ink: ink)
    let en = try lettering(wordmark, ink: ink)
    let horizontal = """
        <g transform="translate(0 0) scale(.154)">\(symbol)</g><g transform="translate(140 10)">\(zh)</g>
        """
    let bilingual = """
        <g transform="translate(0 0) scale(.245)">\(symbol)</g><g transform="translate(220 25) scale(.86)">\(zh)</g><g transform="translate(222 129) scale(.32)">\(en)</g>
        """
    for (name, width, height, body) in [
        ("Mark", 808, 808, symbol), ("Chinese", 428, 102, zh),
        ("Logo", 570, 124, horizontal), ("Bilingual", 600, 198, bilingual),
    ] {
        try exportVector(
            "Nearwing-" + name + variant, vector(width: width, height: height, body), width: 4 * width)
    }
}
try exportVector("Nearwing-Wordmark", wordmark, width: 1953)
try exportVector(
    "Nearwing-Wordmark-White", wordmark.replacingOccurrences(of: "#102F4B", with: "#FFFFFF"),
    width: 1953)

func color(_ v: Int) -> NSColor {
    NSColor(
        srgbRed: CGFloat((v >> 16) & 255) / 255, green: CGFloat((v >> 8) & 255) / 255,
        blue: CGFloat(v & 255) / 255, alpha: 1)
}
func label(
    _ value: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ weight: NSFont.Weight,
    _ ink: NSColor, _ kern: CGFloat = 0
) {
    let text = NSAttributedString(
        string: value,
        attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: ink, .kern: kern,
        ])
    text.draw(at: NSPoint(x: x, y: y - text.size().height / 2))
}
func bar(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ ink: NSColor) {
    ink.setFill()
    NSRect(x: x, y: y, width: w, height: h).fill()
}
@MainActor func asset(_ name: String) throws -> NSImage {
    let url = destination.appendingPathComponent("Nearwing-" + name + ".svg")
    guard let image = NSImage(contentsOf: url) else { throw ArtworkError.invalidAsset }
    image.cacheMode = .never
    return image
}
@MainActor func place(_ name: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat) throws {
    let im = try asset(name)
    im.draw(in: NSRect(x: x, y: y, width: width, height: width * im.size.height / im.size.width))
}
try makePNG("Nearwing-Identity", width: 2240, height: 1260) {
    let cg = NSGraphicsContext.current!.cgContext
    cg.scaleBy(x: 2, y: 2)
    let top = NSRect(x: 0, y: 160, width: 1120, height: 470)
    NSGradient(colors: [color(0xF5FAFF), color(0xE6F5FF), color(0xBAF8EB)])!.draw(in: top, angle: 9)
    NSGraphicsContext.saveGraphicsState()
    NSBezierPath(rect: top).addClip()
    NSGradient(
        starting: color(0x86C9FF).withAlphaComponent(0.61),
        ending: color(0x91D1FF).withAlphaComponent(0))!.draw(
            fromCenter: NSPoint(x: 780, y: 175), radius: 5, toCenter: NSPoint(x: 780, y: 175),
            radius: 435, options: .drawsBeforeStartingLocation)
    for i in 0..<2 {
        let line = NSBezierPath()
        let d = CGFloat(i) * 48
        line.move(to: NSPoint(x: 420 + d, y: 120))
        line.curve(
            to: NSPoint(x: 1190, y: 575 + d), controlPoint1: NSPoint(x: 647 + d, y: 208),
            controlPoint2: NSPoint(x: 1090, y: 238 + d))
        line.line(to: NSPoint(x: 1190, y: 120))
        line.close()
        color(0xFFFFFF).withAlphaComponent(0.2).setFill()
        line.fill()
    }
    let shadow = NSShadow()
    shadow.shadowColor = color(0x076880).withAlphaComponent(0.20)
    shadow.shadowOffset = NSSize(width: 0, height: -16)
    shadow.shadowBlurRadius = 24
    shadow.set()
    tile.draw(in: NSRect(x: 621, y: 177, width: 436, height: 436))
    NSGraphicsContext.restoreGraphicsState()
    try place("Chinese", 92, 420, 410)
    try place("Wordmark", 93, 339, 250)
    label("远处的电脑，近在手边。", 93, 266, 23, .medium, color(0x41627B), 1)
    bar(0, 0, 560, 160, color(0xFFFFFF))
    bar(560, 0, 560, 160, color(0x112B43))
    try place("Logo", 103, 42, 354)
    try place("Logo-Dark", 663, 42, 354)
}
try makePNG("Nearwing-Sizes", width: 1920, height: 540) {
    NSGraphicsContext.current!.cgContext.scaleBy(x: 2, y: 2)
    for row in 0...1 {
        let y = CGFloat(135 * row)
        bar(0, y, 960, 135, color(row == 1 ? 0xF6FBFE : 0x112B43))
        for (x, s) in [(75, 112), (200, 80), (300, 48), (381, 32), (446, 16)] {
            let size = CGFloat(s)
            tile.draw(
                in: NSRect(x: CGFloat(x) - size / 2, y: y + 68 - size / 2, width: size, height: size))
        }
        let mark = try asset(row == 1 ? "Mark-Ink" : "Mark-White")
        for (x, s) in [(580, 72), (699, 48), (790, 32), (872, 18)] {
            let size = CGFloat(s)
            mark.draw(
                in: NSRect(x: CGFloat(x) - size / 2, y: y + 68 - size / 2, width: size, height: size))
        }
        bar(503, y + 26, 1, 83, color(0x848699).withAlphaComponent(0.35))
    }
}
