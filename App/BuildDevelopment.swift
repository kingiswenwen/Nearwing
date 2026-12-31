// Only the development name and marker differ from the release metadata.
import Foundation

enum DevelopmentError: Error { case metadata }

let fm = FileManager.default
let out = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let root = URL(fileURLWithPath: fm.currentDirectoryPath)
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
