import CoreGraphics
import CoreVideo
import Foundation

/// Only completed, immutable image buffers cross the serial media actor.
struct FinishedImage: @unchecked Sendable {
    let pixel: CVPixelBuffer
    let arrivedAt: ContinuousClock.Instant?
    let sourcePTS: Int64?
    init(pixel: CVPixelBuffer, arrivedAt: ContinuousClock.Instant? = nil, sourcePTS: Int64? = nil) {
        self.pixel = pixel
        self.arrivedAt = arrivedAt
        self.sourcePTS = sourcePTS
    }
    var size: CGSize {
        CGSize(width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel))
    }
}

struct MediaResult: Sendable {
    let frame: FinishedImage
    let bytes: Int
    let elapsed: Double
}

actor LocalMedia {
    // Keep blocking VideoToolbox calls off the cooperative thread pool.
    private nonisolated let lane: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { lane.asUnownedSerialExecutor() }
    private let codec: MovieCodec
    private let fps: Int
    private let kbps: Int
    private let tuning: EncodingTuning
    private let h264LowLatency: Bool
    private var encoder: FrameEncoder?
    private var dimensions = CGSize.zero
    private let decoder = FrameDecoder(nativeOutput: true)

    init(codec: MovieCodec, fps: Int, kbps: Int, tuning: EncodingTuning = .standard, h264LowLatency: Bool = true) {
        lane = DispatchSerialQueue(
            label: "Lingju.preview.video", qos: VideoWork.priority(fps: fps), autoreleaseFrequency: .workItem)
        self.h264LowLatency = h264LowLatency
        self.codec = codec
        self.fps = fps
        self.kbps = kbps
        self.tuning = tuning
    }

    func acceleration() -> (Bool?, Bool?, Bool) {
        (encoder?.hardware, decoder.hardware, encoder?.speedSelected ?? false)
    }

    func render(board: CalibrationBoard, source: FinishedImage?, pts: Int64) throws -> MediaResult {
        try autoreleasepool {
            try Task.checkCancellation()
            let size = source?.size ?? board.dimensions
            // Core Graphics draws directly into the encoder pool. An approved
            // window can instead supply native NV12 surfaces without conversion.
            let format = source.map { CVPixelBufferGetPixelFormatType($0.pixel) } ?? kCVPixelFormatType_32BGRA
            func rebuild() throws {
                encoder = nil
                decoder.reset()
                encoder = try FrameEncoder(
                    width: Int(size.width), height: Int(size.height),
                    fps: fps, kbps: kbps, codec: codec, tuning: tuning, pixelFormat: format,
                    h264LowLatency: h264LowLatency)
                dimensions = size
            }
            if encoder?.pixelFormat != format || size != dimensions { try rebuild() }
            let pixel: CVPixelBuffer
            if let source {
                pixel = source.pixel
            } else {
                guard let encoder else { throw MediaFailure.invalidDimensions }
                pixel = try encoder.buffer()
                try board.paint(pixel, time: Double(pts) / 1000)
            }
            try Task.checkCancellation()
            let start = DispatchTime.now().uptimeNanoseconds
            // The local preview has no remote host to answer a refresh.
            // If either session disappears, rebuild once on this same input.
            let output = try FrameEncoder.recoveringSession { fresh in
                if fresh { try rebuild() }
                guard let encoder else { throw MediaFailure.invalidDimensions }
                let packet = try encoder.compress(pixel, pts: pts, forceKeyframe: fresh)
                return try decoder.loopback(packet)
            }
            let duration = DispatchTime.now().uptimeNanoseconds - start
            return MediaResult(
                frame: FinishedImage(pixel: output.pixel, sourcePTS: pts), bytes: output.bytes,
                elapsed: Double(duration) / 1_000_000)
        }
    }
}

struct PictureGeometry {
    let source: CGSize
    let area: CGRect

    init(
        source: CGSize, bounds: CGRect, scale: ClientSettings.Scale = .fit,
        backing: CGFloat = 1, pan: CGPoint = .zero
    ) {
        self.source = source
        guard source.width > 0, source.height > 0, !bounds.isEmpty else {
            area = .zero
            return
        }
        let fit = min(bounds.width / source.width, bounds.height / source.height)
        let ratio = scale == .actual ? 1 / max(backing, 1) : fit
        let w = source.width * ratio
        let h = source.height * ratio
        func offset(_ distance: CGFloat, _ extra: CGFloat) -> CGFloat {
            guard scale == .actual, distance.isFinite, extra > 0 else { return 0 }
            return min(extra / 2, max(-extra / 2, distance))
        }
        area = CGRect(
            x: bounds.midX - w / 2 + offset(pan.x, w - bounds.width),
            y: bounds.midY - h / 2 + offset(pan.y, h - bounds.height), width: w, height: h)
    }

    func point(_ location: CGPoint, clamp: Bool = false) -> CGPoint? {
        guard !area.isEmpty, clamp || area.contains(location),
            location.x.isFinite, location.y.isFinite
        else { return nil }
        let x = floor((location.x - area.minX) * source.width / area.width)
        let y = floor((location.y - area.minY) * source.height / area.height)
        return CGPoint(x: max(0, min(x, source.width - 1)), y: max(0, min(y, source.height - 1)))
    }
}
