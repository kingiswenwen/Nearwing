import Foundation
import VideoToolbox

struct BenchScenario: Sendable, Equatable {
    let width, height, fps, frames: Int
    var preferSpeed = false
    var h264LowLatency = true
    var budgetMS: Double { 1000 / Double(max(fps, 1)) }
    func validate() throws {
        guard (64...3840).contains(width), (64...2160).contains(height),
            width.isMultiple(of: 2), height.isMultiple(of: 2), (1...120).contains(fps), (1...3600).contains(frames)
        else { throw MediaFailure.invalidDimensions }
    }
}

struct FrameCost: Sendable {
    let p50, p95, p99, maximum: Double
    let overBudget: Int
    init(samples: [Double], budget: Double) throws {
        guard !samples.isEmpty, budget.isFinite, budget > 0, samples.allSatisfy({ $0.isFinite && $0 >= 0 }) else {
            throw MediaFailure.malformedVideo
        }
        let sorted = samples.sorted()
        p50 = sorted[(sorted.count - 1) / 2]
        p95 = sorted[Int(ceil(0.95 * Double(sorted.count))) - 1]
        p99 = sorted[Int(ceil(0.99 * Double(sorted.count))) - 1]
        maximum = sorted[sorted.count - 1]
        overBudget = sorted.reduce(0) { $0 + ($1 > budget ? 1 : 0) }
    }
}

struct BenchSample: Sendable {
    let codec: MovieCodec
    let scenario: BenchScenario
    let videoBytes: Int
    let costs: FrameCost
    let nativePixels: Bool
    var p50: Double { costs.p50 }
    var p95: Double { costs.p95 }
    var p99: Double { costs.p99 }
    var maximum: Double { costs.maximum }
    var overBudget: Int { costs.overBudget }
    let encodeHardware, decodeHardware: Bool?
    let peak: UInt64?
    let speedSelected: Bool
    let h264LowLatencySelected: Bool
    var encoderMode: String { h264LowLatencySelected ? "H.264 低延迟" : (speedSelected ? "速度优先" : "标准") }
    var budgetMS: Double { scenario.budgetMS }
    var frames: Int { scenario.frames }
    var pixelCount: Int { scenario.width * scenario.height }
    var kbps: Double { Double(videoBytes) * 8 * Double(scenario.fps) / Double(frames) / 1000 }
    var rate: String { kbps >= 1000 ? String(format: "%.2f Mbps", kbps / 1000) : String(format: "%.0f kbps", kbps) }
    var result: String { overBudget == 0 ? "全部达标" : "超预算 \(overBudget) 帧" }
    var acceleration: String { Self.acceleration(encodeHardware) + " / " + Self.acceleration(decodeHardware) }
    static func acceleration(_ value: Bool?) -> String {
        switch value {
        case .some(true): "硬件"
        case .some(false): "软件"
        case .none: "未知"
        }
    }
    var summary: String {
        "\(codec.title)　\(scenario.width) × \(scenario.height)　目标 \(scenario.fps) FPS　样本 \(frames) 帧\n"
            + "编码 / 解码　\(acceleration)　测试码率　\(rate)　\(encoderMode)\n"
            + String(format: "处理耗时中位数 %.2f ms　P95 %.2f ms　帧预算 %.2f ms", p50, p95, budgetMS)
            + String(format: "\nP99 %.2f ms　最慢 %.2f ms　超预算 %d / %d 帧　", p99, maximum, overBudget, frames)
            + (nativePixels ? "NV12" : "BGRA 兼容模式")
    }
}

enum BenchEngine {
    /// The shared video pipeline times only encoding, RustDesk serialization,
    /// parsing and decoding. Never classify this as a network latency test.
    static func measure(
        codec: MovieCodec, scenario: BenchScenario,
        progress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> BenchSample {
        try Task.checkCancellation()
        try scenario.validate()
        guard codec == .h264 || codec == .hevc else { throw MediaFailure.malformedVideo }
        let size = CGSize(width: scenario.width, height: scenario.height)
        let tuning = EncodingTuning.choice(codec, quality: scenario.preferSpeed ? .smooth : .balanced)
        let engine = BenchPipeline()
        do { try await engine.prepare(codec, scenario, tuning, planar: true) } catch {
            try Task.checkCancellation()
            try await engine.prepare(codec, scenario, tuning, planar: false)
        }
        let warmup = 5
        var timings = [Double]()
        timings.reserveCapacity(scenario.frames)
        var total = 0
        var peak: UInt64?
        for index in 0..<(scenario.frames + warmup) {
            try Task.checkCancellation()
            let output = try await engine.render(index, scenario: scenario)
            guard output.elapsed.isFinite, output.bytes > 0, output.frame.size == size else {
                throw MediaFailure.malformedVideo
            }
            if case .observed(let bytes) = MemoryReading.current { peak = max(peak ?? 0, bytes) }
            if index >= warmup {
                total += output.bytes
                timings.append(output.elapsed)
                if timings.count.isMultiple(of: 5) || timings.count == scenario.frames { progress?(timings.count) }
            }
        }
        try Task.checkCancellation()
        let hardware = await engine.acceleration()
        let costs = try FrameCost(samples: timings, budget: scenario.budgetMS)
        return BenchSample(
            codec: codec, scenario: scenario, videoBytes: total, costs: costs, nativePixels: hardware.native,
            encodeHardware: hardware.encoder, decodeHardware: hardware.decoder, peak: peak,
            speedSelected: hardware.speed, h264LowLatencySelected: hardware.lowLatency)
    }
}

/// The same moving full-size chart for synchronous and independent capture.
/// Each factory is confined to the task that constructed it.
final class ChartFactory {
    private var pool: CVPixelBufferPool?
    private var chart: CVPixelBuffer?
    private var conversion: VTPixelTransferSession?
    private let rate: Int
    init(width: Int, height: Int, fps: Int, format: OSType) throws {
        guard (1...120).contains(fps),
            [kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange].contains(format)
        else { throw MediaFailure.invalidDimensions }
        self.rate = fps
        var attrs: [CFString: Any] = [
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess else {
            throw MediaFailure.malformedVideo
        }
        if format != kCVPixelFormatType_32BGRA {
            attrs[kCVPixelBufferPixelFormatTypeKey] = kCVPixelFormatType_32BGRA
            guard
                CVPixelBufferCreate(
                    nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &chart)
                    == kCVReturnSuccess,
                VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &conversion) == noErr,
                let conversion,
                VTSessionSetProperty(
                    conversion, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                    value: kCVImageBufferYCbCrMatrix_ITU_R_709_2) == noErr
            else { throw MediaFailure.malformedVideo }
        }
    }
    func paint(_ made: Int) throws -> CVPixelBuffer {
        guard let pool else { throw MediaFailure.malformedVideo }
        var image: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &image) == kCVReturnSuccess, let pixels = image
        else { throw MediaFailure.malformedVideo }
        try CalibrationBoard(dimensions: FinishedImage(pixel: pixels).size).paint(
            chart ?? pixels, time: Double(made) / Double(rate))
        if let conversion, let chart {
            CVBufferSetAttachment(
                pixels, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
            guard VTPixelTransferSessionTransferImage(conversion, from: chart, to: pixels) == noErr else {
                throw MediaFailure.malformedVideo
            }
        }
        return pixels
    }
}

/// Preparation is outside the timed interval, as with a ready system capture.
/// Keep all media object creation and CPU rasterization off the AppKit actor.
private actor BenchPipeline {
    private var source: ChartFactory?
    private var encoder: FrameEncoder?
    private var decoder: FrameDecoder?
    private var nativePixels = false

    func prepare(_ codec: MovieCodec, _ scenario: BenchScenario, _ tuning: EncodingTuning, planar: Bool) throws {
        let format = planar ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let w = scenario.width
        let h = scenario.height
        let fps = scenario.fps
        let source = try ChartFactory(width: w, height: h, fps: fps, format: format)
        let kbps = HostEncoder.bitrate(width: w, height: h, fps: fps, quality: .balanced, limit: 0)
        let encoder = try FrameEncoder(
            width: w, height: h, fps: fps, kbps: kbps, codec: codec, tuning: tuning, pixelFormat: format,
            h264LowLatency: scenario.h264LowLatency)
        self.source = source
        self.encoder = encoder
        self.decoder = FrameDecoder(nativeOutput: planar)
    }
    func render(_ index: Int, scenario: BenchScenario) throws -> MediaResult {
        guard let source, let encoder, let decoder else { throw MediaFailure.malformedVideo }
        return try autoreleasepool {
            let pixel = try source.paint(index)
            let start = DispatchTime.now().uptimeNanoseconds
            let pts = Int64(index * 1000 / scenario.fps)
            let (output, bytes) = try decoder.loopback(encoder.compress(pixel, pts: pts))
            let delta = DispatchTime.now().uptimeNanoseconds - start
            nativePixels =
                CVPixelBufferGetPixelFormatType(output) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                && encoder.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            return MediaResult(
                frame: FinishedImage(pixel: output, sourcePTS: pts), bytes: bytes, elapsed: Double(delta) / 1e6)
        }
    }
    func acceleration() -> (encoder: Bool?, decoder: Bool?, speed: Bool, native: Bool, lowLatency: Bool) {
        (
            encoder?.hardware, decoder?.hardware, encoder?.speedSelected == true, nativePixels,
            encoder?.h264LowLatencySelected == true
        )
    }
}
