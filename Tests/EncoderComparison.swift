import CoreVideo
import Darwin
import Foundation
import VideoToolbox

enum ABError: Error { case pixel, codec }
struct Score {
    var square = 0.0
    var count = 0
    var psnr: Double { 10 * log10(255.0 * 255 * Double(max(1, count)) / max(0.00001, square)) }
    mutating func compare(_ input: CVPixelBuffer, _ output: CVPixelBuffer, step: Int) throws {
        let w = CVPixelBufferGetWidth(input)
        let h = CVPixelBufferGetHeight(input)
        guard w == CVPixelBufferGetWidth(output), h == CVPixelBufferGetHeight(output),
            CVPixelBufferGetPixelFormatType(output) == kCVPixelFormatType_32BGRA
        else { throw ABError.pixel }
        guard CVPixelBufferLockBaseAddress(input, .readOnly) == 0 else { throw ABError.pixel }
        defer { CVPixelBufferUnlockBaseAddress(input, .readOnly) }
        guard CVPixelBufferLockBaseAddress(output, .readOnly) == 0 else { throw ABError.pixel }
        defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
        guard let a = CVPixelBufferGetBaseAddress(input)?.assumingMemoryBound(to: UInt8.self),
            let b = CVPixelBufferGetBaseAddress(output)?.assumingMemoryBound(to: UInt8.self)
        else { throw ABError.pixel }
        let s = CVPixelBufferGetBytesPerRow(input)
        let t = CVPixelBufferGetBytesPerRow(output)
        for y in stride(from: (step * 5) % 8, to: h, by: 8) {
            for x in stride(from: (step * 3) % 8, to: w, by: 8) {
                for channel in 0..<3 {
                    let d = Int(a[y * s + 4 * x + channel]) - Int(b[y * t + 4 * x + channel])
                    square += Double(d * d)
                    count += 1
                }
            }
        }
    }
}

@main struct CompareEncoder {
    static func run(_ scenario: (Int, Int, Int), codec: MovieCodec, round: Int, mode: Int, n: Int) throws {
        let (w, fps, kbps) = scenario
        let h = w * 9 / 16
        let encoder = try FrameEncoder(
            width: w, height: h, fps: fps, kbps: kbps, codec: codec,
            tuning: [EncodingTuning.standard, .experimentalLowLatency, .speed][mode])
        let decoder = FrameDecoder()
        let board = CalibrationBoard(dimensions: CGSize(width: w, height: h))
        var score = Score()
        var timings = [Double]()
        var bytes = 0
        var encode = [Double]()
        for frame in 0..<(n + 10) {
            try autoreleasepool {
                let input = try encoder.buffer()
                try board.paint(input, time: Double(frame) / Double(fps))
                let start = DispatchTime.now().uptimeNanoseconds
                let packet = try encoder.compress(input, pts: Int64(frame * 1000 / fps))
                let boundary = DispatchTime.now().uptimeNanoseconds
                let wire = try packet.encoded()
                guard let sample = try DeskPacket.unpack(wire).first else { throw ABError.codec }
                let output = try decoder.decode(sample)
                let end = DispatchTime.now().uptimeNanoseconds
                if frame >= 10 {
                    timings.append(Double(end - start) / 1_000_000)
                    encode.append(Double(boundary - start) / 1_000_000)
                    bytes += wire.count
                    try score.compare(input, output, step: frame)
                }
            }
        }
        timings.sort()
        encode.sort()
        print(
            [
                String(round), String(w), String(fps), codec.title, String(mode),
                String(format: "%.3f", timings[(n - 1) / 2]),
                String(format: "%.3f", timings[Int(ceil(Double(n) * 0.95)) - 1]),
                String(format: "%.3f", encode[(n - 1) / 2]),
                String(format: "%.1f", Double(bytes * 8 * fps) / Double(n) / 1000),
                String(format: "%.3f", score.psnr), encoder.hardware.map { $0 ? "HW" : "SW" } ?? "?",
                decoder.hardware.map { $0 ? "HW" : "SW" } ?? "?"
            ].joined(separator: ","))
    }
    static func main() {
        let n = Int(CommandLine.arguments.last ?? "") ?? 90
        guard (10...3600).contains(n) else { exit(2) }
        if CommandLine.arguments.contains("--avc") {
            for kbps in [4000, 8709, 13685, 21150] {
                do { try AVCComparison.run(n: n, kbps: kbps) } catch {
                    print("H.264 comparison failed", kbps, error.localizedDescription)
                    exit(1)
                }
            }
            return
        }
        if CommandLine.arguments.contains("--pixels") {
            for codec in [MovieCodec.h264, .hevc] {
                do { try PixelPairCheck.run(codec, n: n) } catch {
                    print("Pixel comparison failed", codec.title, error.localizedDescription)
                    exit(1)
                }
            }
            return
        }
        print("round,width,fps,codec,mode,p50_ms,p95_ms,encode_p50_ms,kbps,sampled_rgb_psnr_db,encoder,decoder")
        for round in 1...3 {
            for scenario in [(1280, 30, 3000), (1920, 30, 6000), (2560, 60, 14000)] {
                for codec in [MovieCodec.h264, .hevc] {
                    for order in 0..<3 {
                        let mode = (order + round - 1) % 3
                        do { try run(scenario, codec: codec, round: round, mode: mode, n: n) } catch {
                            print("unavailable", scenario.0, codec.title, mode, error.localizedDescription)
                        }
                        fflush(nil)
                    }
                }
            }
        }
    }
}

enum PixelPairCheck {
    // One freshly rendered input, identical image, timestamps, codec,
    // keyframe interval and bitrate; compare after both RGB round trips.
    static func run(_ codec: MovieCodec, n: Int) throws {
        let fps = 60
        let w = 1920
        let h = 1080
        let rate = Int(Double(w * h * fps) * 0.11 / 1000)
        let board = CalibrationBoard(dimensions: CGSize(width: w, height: h))
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let packed = try FrameEncoder(width: w, height: h, fps: fps, kbps: rate, codec: codec)
        let planar = try FrameEncoder(width: w, height: h, fps: fps, kbps: rate, codec: codec, pixelFormat: format)
        let decodedRGB = FrameDecoder()
        let decodedYUV = FrameDecoder(nativeOutput: true)
        var encodeTransfer: VTPixelTransferSession?
        var decodeTransfer: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &encodeTransfer) == noErr,
            let encodeTransfer,
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &decodeTransfer) == noErr,
            let decodeTransfer
        else { throw ABError.pixel }
        guard
            VTSessionSetProperty(
                encodeTransfer, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                value: kCVImageBufferYCbCrMatrix_ITU_R_709_2) == noErr
        else { throw ABError.pixel }
        var old = Score()
        var new = Score()
        var b0 = 0
        var b1 = 0
        var s0 = 0
        var s1 = 0
        let converted = try packed.buffer()
        for i in 0..<n {
            try autoreleasepool {
                let start = Int64(i * 1000 / fps)
                let source = try packed.buffer()
                try board.paint(source, time: Double(i) / Double(fps))
                let chroma = try planar.buffer()
                guard VTPixelTransferSessionTransferImage(encodeTransfer, from: source, to: chroma) == noErr else {
                    throw ABError.pixel
                }
                let legacy = try packed.compress(source, pts: start).encoded()
                let current = try planar.compress(chroma, pts: start).encoded()
                guard let a = try DeskPacket.unpack(legacy).first, let b = try DeskPacket.unpack(current).first
                else { throw ABError.codec }
                let oldPixels = try decodedRGB.decode(a)
                let newPixels = try decodedYUV.decode(b)
                guard CVPixelBufferGetPixelFormatType(newPixels) == format,
                    VTPixelTransferSessionTransferImage(decodeTransfer, from: newPixels, to: converted) == noErr
                else { throw ABError.pixel }
                try old.compare(source, oldPixels, step: i)
                try new.compare(source, converted, step: i)
                b0 += legacy.count
                b1 += current.count
                s0 = CVPixelBufferGetDataSize(source)
                s1 = CVPixelBufferGetDataSize(chroma)
            }
        }
        print(
            String(
                format:
                    "%@ frames=%d BGRA bytes/frame=%d RGB-PSNR=%.3f dB encodedBytes=%d NV12 bytes/frame=%d RGB-PSNR=%.3f dB encodedBytes=%d",
                codec.title, n, s0, old.psnr, b0, s1, new.psnr, b1))
        guard s1 < s0, old.count == new.count, new.psnr >= old.psnr - 0.5 else { throw ABError.pixel }
    }
}

/// Compare the shipped H.264 policy and compatibility mode on identical
/// NV12 pictures at the same bitrate and timestamps. Timing is measured
/// separately by the cross-process tests, never by this dual-encoder test.
enum AVCComparison {
    static func run(n: Int, kbps: Int) throws {
        let width = 1920, height = 1080, fps = 60
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let board = CalibrationBoard(dimensions: CGSize(width: width, height: height))
        func encoder(_ enabled: Bool) throws -> FrameEncoder {
            try FrameEncoder(
                width: width, height: height, fps: fps, kbps: kbps, codec: .h264,
                pixelFormat: format, h264LowLatency: enabled)
        }
        let encoders = try [encoder(false), encoder(true)]
        let decoders = [FrameDecoder(nativeOutput: true), FrameDecoder(nativeOutput: true)]
        var before: VTPixelTransferSession?
        var after: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &before) == noErr,
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &after) == noErr,
            let before, let after,
            VTSessionSetProperty(
                before, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix,
                value: kCVImageBufferYCbCrMatrix_ITU_R_709_2) == noErr
        else { throw ABError.pixel }
        func rgb() throws -> CVPixelBuffer {
            var pixel: CVPixelBuffer?
            let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
            guard
                CVPixelBufferCreate(
                    nil, width, height, kCVPixelFormatType_32BGRA,
                    attrs as CFDictionary, &pixel) == kCVReturnSuccess, let pixel
            else { throw ABError.pixel }
            return pixel
        }
        let source = try rgb(), output = try rgb()
        var scores = [Score(), Score()]
        var bytes = [0, 0], keys = [0, 0], largest = [0, 0]
        for i in 0..<n {
            try autoreleasepool {
                let input = try encoders[0].buffer()
                try board.paint(source, time: Double(i) / Double(fps))
                guard VTPixelTransferSessionTransferImage(before, from: source, to: input) == noErr
                else { throw ABError.pixel }
                for index in [i % 2, 1 - i % 2] {
                    let wire = try encoders[index].compress(input, pts: Int64(i * 1000 / fps)).videoMessage()
                    guard let packet = try DeskPacket.unpack(wire).first,
                        case .video(.h264, _, _, let key, _) = packet
                    else { throw ABError.codec }
                    let decoded = try decoders[index].decode(packet)
                    guard VTPixelTransferSessionTransferImage(after, from: decoded, to: output) == noErr
                    else { throw ABError.pixel }
                    bytes[index] += wire.count
                    if key { keys[index] += 1 }
                    largest[index] = max(largest[index], wire.count)
                    try scores[index].compare(source, output, step: i)
                }
            }
        }
        let mode = encoders[1].h264LowLatencySelected ? "optimized" : "fallback"
        print(
            String(
                format: "H.264 %@ frames=%d target=%d PSNR=%.3f/%.3f dB bytes=%d/%d keys=%d/%d maxBytes=%d/%d",
                mode, n, kbps, scores[0].psnr, scores[1].psnr, bytes[0], bytes[1],
                keys[0], keys[1], largest[0], largest[1]))
        guard keys.allSatisfy({ $0 > 0 }), scores[0].count == scores[1].count,
            scores[1].psnr >= scores[0].psnr - 0.5
        else { throw ABError.pixel }
    }
}
