import CoreVideo
import Foundation

/// A network check can only generate a calibration pattern. It has no
/// ScreenCaptureKit stream, microphone, system input or pasteboard.
@MainActor final class PeerTestImage: HostCapture {
    private let idTest: Bool
    init(idTest: Bool = false) { self.idTest = idTest }

    static func screen(uuid: String, idTest: Bool = false) -> HostDisplay {
        let pixels = CGSize(width: 1280, height: 720)
        return HostDisplay(id: 0, uuid: uuid, name: idTest ? "ID 测试图" : "直连测试图", bounds: .init(origin: .zero, size: pixels), pixels: pixels)
    }
    private let slot = LatestImage()
    private(set) var failed = false
    private var stopped = false
    var pendingImage: Bool { slot.hasPicture }
    func watchFrames(_ handler: @escaping @Sendable () -> Void) -> Bool {
        slot.watch(handler)
        return true
    }
    func begin(screen: HostDisplay, grant: HostGrant) async throws {
        guard !stopped, screen.id == 0, screen == Self.screen(uuid: screen.uuid, idTest: idTest),
            idTest ? !grant.offer.automatic : (grant.offer.direct && grant.offer.automatic), !grant.input, !grant.clipboard, !grant.audio
        else { throw HostIssue.interrupted }
        let size = CGSize(width: grant.width, height: grant.height)
        let kind: CalibrationBoard.NetworkTest = idTest ? .directory : .address
        let image = try await Task.detached(priority: .userInitiated) {
            var output: CVPixelBuffer?
            guard
                CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, nil, &output)
                    == 0,
                let output
            else { throw HostIssue.noFrames }
            let board = CalibrationBoard(dimensions: size)
            try board.paint(output, time: 0, networkTest: kind)
            return FinishedImage(pixel: output)
        }.value
        guard !stopped, !Task.isCancelled else { throw CancellationError() }
        slot.put(image.pixel)
    }
    func pausePictures(_ paused: Bool) { slot.pauseForPrompt(paused) }
    func take(refresh: Bool) -> FinishedImage? { slot.takeForSharing(refresh: refresh) }
    func stop() {
        stopped = true
        slot.stop()
    }
}
