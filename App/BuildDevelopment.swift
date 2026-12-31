// Produce a development-only icon layer and plist in the build tree.
// Never modify the original artwork, executable name, or bundle identifier.
import AppKit

enum DevelopmentError: Error { case metadata, artwork }

let fm = FileManager.default
let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let root = URL(fileURLWithPath: fm.currentDirectoryPath)
let source = root.appendingPathComponent("App/Brand/Nearwing.icon")
let target = out.appendingPathComponent("Nearwing.icon")
let template = try Data(contentsOf: root.appendingPathComponent("App/Info.plist"))
guard var info = try PropertyListSerialization.propertyList(from: template, format: nil) as? [String: Any],
      let build = info["CFBundleVersion"] as? String, build.wholeMatch(of: /[1-9][0-9]*/) != nil,
      let version = info["CFBundleShortVersionString"] as? String,
      version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil else { throw DevelopmentError.metadata }
info["CFBundleName"] = "Nearwing B\(build)"
info["CFBundleDisplayName"] = "邻翼远程 B\(build) · Nearwing \(version)"
info["NearwingDevelopment"] = true
try fm.createDirectory(at: out, withIntermediateDirectories: true)
let metadata = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
try metadata.write(to: out.appendingPathComponent("Info.plist"), options: .atomic)

let assets = target.appendingPathComponent("Assets")
try fm.createDirectory(at: assets, withIntermediateDirectories: true)
for name in ["Exchange.svg", "Desktop.svg", "Laptop.svg"] {
    let data = try Data(contentsOf: source.appendingPathComponent("Assets/" + name))
    try data.write(to: assets.appendingPathComponent(name), options: .atomic)
}
let sourceJSON = try Data(contentsOf: source.appendingPathComponent("icon.json"))
guard var catalog = try JSONSerialization.jsonObject(with: sourceJSON) as? [String: Any],
      var groups = catalog["groups"] as? [[String: Any]],
      let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024,
          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: image)
else { throw DevelopmentError.artwork }
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
let rect = NSRect(x: 540, y: 622, width: 420, height: 300)
let capsule = NSBezierPath(roundedRect: rect, xRadius: 100, yRadius: 100)
NSColor(srgbRed: 1, green: 0.74, blue: 0.13, alpha: 1).setFill()
capsule.fill()
let ink = NSColor(srgbRed: 0.04, green: 0.12, blue: 0.24, alpha: 1)
var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: ink]
let title = build as NSString
for size in stride(from: 252, through: 24, by: -4) {
    attributes[.font] = NSFont.monospacedDigitSystemFont(ofSize: CGFloat(size), weight: .black)
    if title.size(withAttributes: attributes).width <= rect.width - 48 { break }
}
let size = title.size(withAttributes: attributes)
title.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2 + 4),
           withAttributes: attributes)
NSGraphicsContext.restoreGraphicsState()
guard let png = image.representation(using: .png, properties: [:]) else { throw DevelopmentError.artwork }
try png.write(to: assets.appendingPathComponent("Build.png"), options: .atomic)
groups.insert(["name": "Build", "layers": [["name": "Build", "image-name": "Build.png"]]], at: 0)
catalog["groups"] = groups
try JSONSerialization.data(withJSONObject: catalog, options: [.sortedKeys, .prettyPrinted])
    .write(to: target.appendingPathComponent("icon.json"), options: .atomic)
