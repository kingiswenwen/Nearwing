import AppKit

/// Test process only. Its stdin and stdout are anonymous pipes to a Rust test
/// peer. This runner never launches the production connector or a network task.
@main
struct BridgeSmoke {
    @MainActor
    static func main() async {
        do { try await check() }
        catch {
            FileHandle.standardError.write(Data("Bridge test failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func require(_ condition: Bool, line: Int = #line) throws {
        guard condition else {
            FileHandle.standardError.write(Data("Unexpected bridge result on line \(line)\n".utf8))
            throw ViewerError.protocolViolation
        }
    }

    @MainActor
    static func check() async throws {
        if CommandLine.arguments.count == 4 { try await HostBridgeSmoke.run(); return }
        guard CommandLine.arguments.count == 3 else { throw ViewerError.protocolViolation }
        let files = CommandLine.arguments.last == "files"
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let defaults = try Data(contentsOf: URL(fileURLWithPath: "../../Sources/LingjuNative/Resources/Defaults.json"))
        var settings = try ClientSettings.parse(defaults)
        settings.server = .init(idServer: "id.example.test", relayServer: "",
                                publicKey: CommandLine.arguments[1])
        settings.access.input = true
        settings.access.clipboard = true
        settings.access.files = true
        let device = try Device(id: "123456789", alias: "离线示例")
        let request = try ViewerRequest(device, settings, control: !files, clipboard: !files,
                                        files: files, usePassword: !files)
        let output = FileHandle.standardOutput
        try output.write(contentsOf: request.initialFrame())
        let reader = ViewerReader(output: .standardInput, files: files, usePassword: request.usePassword)
        let writer = CommandWriter(output)
        let desktop = files ? nil : SessionWindowController(session: try NativeSession(settings: settings))
        let panel = files ? TransferWindowController(alias: device.alias) : nil
        defer { desktop?.close(); panel?.close() }
        var stage = 0
        var epoch: UInt64 = 0
        while true {
            let event = try await reader.next()
            if case .credential(let second) = event {
                try require(!files && stage == (second ? 2 : 1))
                try CredentialFrame.withBytes(second ? "123456" : "synthetic fixture", second: second) {
                    try output.write(contentsOf: $0)
                }
                stage += 1
                continue
            }
            try await desktop?.consume(event)
            try panel?.update(event)
            switch event {
            case .waiting:
                try require(stage == 0)
                stage = 1
            case .approved(let direct):
                try require(stage == (files ? 1 : 3) && direct != files)
                stage = 4
            case .files(let notice):
                guard case .list = notice.state, let current = notice.epoch else { throw ViewerError.protocolViolation }
                try require(files && current > epoch && panel?.entryCount == 1)
                epoch = current
                if stage == 4 {
                    try writer.send(.init(kind: .files, epoch: epoch, action: .reload))
                    stage = 5
                } else {
                    try require(stage == 5)
                    writer.finish()
                    return
                }
            case .capabilities(let scope):
                try require(!files && scope.epoch > epoch)
                epoch = scope.epoch
                if stage == 4 {
                    try require(scope.keyboard && scope.clipboard && scope.screens.count == 2)
                    stage = 5
                } else {
                    try require(stage == 9 && !scope.keyboard && !scope.clipboard)
                    try require(desktop?.controlling == false)
                    writer.finish()
                    return
                }
            case .picture(let frame, let codec):
                try require(stage == 5 && codec == .vp9 && frame.size == CGSize(width: 64, height: 48))
                stage = 6
            case .cursor(let value):
                try require(stage == 6 && value == CGPoint(x: 0.5, y: 0.5))
                stage = 7
            case .clipboard(let text, let generation):
                try require(stage == 7 && generation == epoch && text == "示例文本")
                try writer.send(.init(kind: .quality, epoch: epoch, quality: .sharp))
                try writer.send(.init(kind: .key, epoch: epoch, code: 55, down: true))
                try writer.send(.init(kind: .release, epoch: epoch))
                try writer.send(.init(kind: .pointer, epoch: epoch, mask: 0, x: 32, y: 24,
                                      width: 64, height: 48, modifiers: 0))
                try writer.send(.init(kind: .text, epoch: epoch, text: "测试"))
                stage = 8
            case .statistics(let sample):
                if stage == 8 && sample.rttMs != nil {
                    try writer.send(.init(kind: .refresh, epoch: epoch))
                    stage = 9
                }
            default: throw ViewerError.protocolViolation
            }
        }
    }
}
