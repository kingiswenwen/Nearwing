import Foundation
import ServiceManagement

enum LoginItemState: Equatable { case disabled, enabled, approval, unavailable }

@MainActor
protocol HostLoginItem {
    var state: LoginItemState { get }
    func change(_ enabled: Bool) async throws
    func manage()
}

/// The macOS login item is separate from the user's grant to share the desktop.
/// Register only on a deliberate local click. No privileged install or daemon.
@MainActor
final class MacLoginItem: HostLoginItem {
    var state: LoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .requiresApproval: .approval
        case .notRegistered: .disabled
        default: .unavailable
        }
    }
    func change(_ enabled: Bool) async throws {
        if enabled { try SMAppService.mainApp.register() } else { try await SMAppService.mainApp.unregister() }
    }
    func manage() { SMAppService.openSystemSettingsLoginItems() }
}

struct HostSelfCheck: Sendable {
    let codecs: [MovieCodec]
    let size: CGSize
    let released: Bool

    /// This path has no dependency on a running host, screen capture, an input
    /// sink, credentials, or a network transport.
    static func run() async throws -> Self {
        let size = CGSize(width: 640, height: 360)
        let screen = HostDisplay(
            id: 0, uuid: UUID().uuidString, name: "测试图",
            bounds: CGRect(origin: .zero, size: size), pixels: size)
        let generator = try FrameEncoder(width: 640, height: 360, fps: 30, kbps: 1200, codec: .h264)
        let image = FinishedImage(pixel: try generator.buffer())
        try CalibrationBoard(dimensions: size).paint(image.pixel, time: 0)
        var passed: [MovieCodec] = []
        var state = HostInputState()
        for codec in [MovieCodec.h264, .hevc] {
            try Task.checkCancellation()
            let request = HostOffer(
                token: 1, peer: "本机", input: true, automatic: false, direct: false,
                codec: codec, fps: 30, quality: .balanced)
            let grant = HostGrant(offer: request, width: 640, height: 360, input: true)
            let encoder = HostEncoder(grant: grant, maxKbps: 1400)
            let picture = try await encoder.encode(image, pts: 0, refresh: true, quality: .balanced)
            let data = try HostCommand.video(picture, token: grant.frameToken).dropFirst(13)
            let packets = try DeskPacket.unpack(data)
            guard packets.count == 1, let packet = packets.first else { throw MediaFailure.invalidPacket }
            let decoded = FinishedImage(pixel: try FrameDecoder().decode(packet))
            guard decoded.size == size else { throw MediaFailure.invalidDimensions }
            let events = state.translate(.pointer(mask: 9, x: 320, y: 180, flags: 0), screen: screen, grant: grant)
            guard events == [.mouse(mask: 9, point: .init(x: 320, y: 180), flags: 0)], state.release().count == 1
            else { throw ViewerError.protocolViolation }
            passed.append(codec)
        }
        return Self(codecs: passed, size: size, released: state.release().isEmpty)
    }
}
