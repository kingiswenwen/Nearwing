// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Lingju",
    platforms: [.macOS(.v14)],
    targets: [
        .systemLibrary(name: "CLingju", path: "Core/include"),
        .target(name: "LingjuNative", dependencies: ["CLingju"], resources: [.process("Resources")]),
        .testTarget(name: "LingjuNativeTests", dependencies: ["LingjuNative", "CLingju"])
    ]
)
