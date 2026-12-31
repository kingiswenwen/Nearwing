import CoreMedia
import Foundation
import Testing

@testable import LingjuNative

struct IncomingVideoTests {
    private let prefix = Data([0, 0, 0, 1])

    private func wire(_ codec: MovieCodec, _ bytes: Data, key: Bool = false) throws -> Data {
        try DeskPacket.video(codec: codec, display: 1, pts: 101, key: key, data: bytes).videoMessage()
    }

    private func read(_ data: Data) throws -> IncomingVideo {
        try autoreleasepool { try IncomingVideo.read(data.count) { data.copyBytes(to: $0) } }
    }

    @Test(arguments: [MovieCodec.h264, .hevc])
    func completeSamplesUseTheOriginalReadBufferAndExcludeAllFraming(_ codec: MovieCodec) throws {
        let sets = codec == .h264 ? [7, 8] : [32, 33, 34]
        let keys = sets.map { Data([UInt8(codec == .h264 ? $0 : $0 << 1), 1, 44, 0, 0, 3, 1]) }
        let large = Data(repeating: 0x58, count: 245_000)
        let slices = [Data([codec == .h264 ? 0x65 : 38, 1]) + large, Data([2, 3, 4, 5, 6])]
        let message = try wire(codec, (keys + slices).reduce(Data()) { $0 + prefix + $1 })
        var readBase = 0
        let sample = try autoreleasepool {
            try IncomingVideo.read(message.count) { raw in
                readBase = Int(bitPattern: raw.baseAddress)
                return message.copyBytes(to: raw)
            }
        }
        guard case .sample(let pts, let headers, let block) = sample else {
            Issue.record("Canonical video went through a copying path")
            return
        }
        #expect(pts == 101 && headers.codec == codec)
        #expect(headers.sync) // The wire flag deliberately says false.
        #expect(headers.ids.compactMap { headers.parameters[$0] } == keys)
        let expected = VideoUnits.lengthPrefixed(slices)
        var pointer: UnsafeMutablePointer<CChar>?
        var contiguous = 0
        let rc = CMBlockBufferGetDataPointer(
            block, atOffset: 0, lengthAtOffsetOut: &contiguous, totalLengthOut: nil, dataPointerOut: &pointer)
        try #require(rc == noErr && contiguous == expected.count)
        let ptr = try #require(pointer)
        let start = Int(bitPattern: ptr)
        #expect(start > readBase && start + contiguous < readBase + message.count)
        #expect(CMBlockBufferGetDataLength(block) == expected.count)
        let copy = withExtendedLifetime(block) { Data(bytes: ptr, count: contiguous) }
        #expect(copy == expected)
    }

    @Test func noPartiallyRewrittenFallbackAndNoTrustInAdvertisedKeyframes() throws {
        let slice = Data([0x41, 33, 123, 56])
        let second = Data([0x06, 1, 2])
        let packet = try read(wire(.h264, prefix + slice, key: true))
        guard case .sample(_, let headers, let block) = packet else {
            Issue.record("Missing native sample")
            return
        }
        #expect(!headers.sync)
        #expect(throws: MediaFailure.self) { try FrameDecoder().decode(pts: 0, headers: headers, block: block) }
        let saved = prefix + slice
        let unusual: [Data] = [
            VideoUnits.lengthPrefixed([slice, second]),
            saved + Data([0, 0, 1]) + second,
            saved + prefix + Data([0x67, 0x44]) + prefix + second,
            saved + Data([0, 0, 0]) + prefix + second,
        ]
        for payload in unusual {
            let message = try wire(.h264, payload)
            guard case .general(let back) = try read(message) else {
                Issue.record("Unusual layouts must still be readable")
                continue
            }
            #expect(try back == DeskPacket.unpack(message))
        }
        let vp9 = DeskPacket.video(codec: .vp9, display: 0, pts: 99, key: true, data: slice)
        guard case .general(let general) = try read(vp9.encoded()) else {
            Issue.record("Software frame sent to hardware")
            return
        }
        #expect(general == [vp9])
    }

    @Test func malformedAndShortFramesFailWithoutBorrowingAnyBytes() throws {
        for size in [0, -1, 8_388_609] {
            #expect(throws: MediaFailure.self) {
                try IncomingVideo.read(size) { _ in Issue.record("Read attempted for invalid size"); return 0 }
            }
        }
        #expect(throws: MediaFailure.self) { try IncomingVideo.read(9) { _ in 8 } }
        #expect(throws: ViewerError.ended) { try IncomingVideo.read(32) { _ in throw ViewerError.ended } }
        let many = Data(Array(repeating: [UInt8(0), 0, 0, 1, 0x61], count: 257).joined())
        let bigSPS = Data([0x67]) + Data(repeating: 2, count: 65_535)
        let invalid: [Data] = [
            prefix, prefix + Data([0x80]), prefix + Data([7, 22]), prefix + prefix + Data([2, 3]),
            prefix + bigSPS + prefix + Data([5, 9]), many,
        ]
        for bytes in invalid {
            let message = try wire(.h264, bytes)
            #expect(throws: MediaFailure.self) { try read(message) }
        }
        let shortHeader = try wire(.hevc, prefix + Data([0x26]))
        #expect(throws: MediaFailure.self) { try read(shortHeader) }
        for length in 1...12 {
            let truncated = try wire(.h264, prefix + Data([1, 2])).prefix(length)
            #expect(throws: MediaFailure.self) { try read(truncated) }
        }
    }

    @Test(arguments: [MovieCodec.h264, .hevc])
    func nativeAndReferenceDecodeAgreeAcrossRecovery(_ codec: MovieCodec) throws {
        let encoder = try FrameEncoder(width: 320, height: 180, fps: 60, kbps: 1800, codec: codec)
        let board = CalibrationBoard(dimensions: CGSize(width: 320, height: 180))
        let direct = FrameDecoder()
        let ordinary = FrameDecoder()
        for i in 0..<32 {
            try autoreleasepool {
                let pixel = try encoder.buffer()
                try board.paint(pixel, time: Double(i) / 60)
                if i == 17 { direct.reset(); ordinary.reset() }
                let packet = try encoder.compress(pixel, pts: Int64(i * 1000 / 60), forceKeyframe: i == 17)
                let sample = try read(packet.videoMessage())
                guard case .sample(let pts, let headers, let block) = sample else {
                    Issue.record("Expected a native sample")
                    return
                }
                #expect(pts == Int64(i * 1000 / 60))
                let a = try direct.decode(pts: pts, headers: headers, block: block)
                let b = try ordinary.decode(packet)
                try #require(CVPixelBufferGetWidth(a) == 320 && CVPixelBufferGetHeight(a) == 180)
                try #require(CVPixelBufferLockBaseAddress(a, .readOnly) == 0)
                defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
                try #require(CVPixelBufferLockBaseAddress(b, .readOnly) == 0)
                defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
                let left = try #require(CVPixelBufferGetBaseAddress(a))
                let right = try #require(CVPixelBufferGetBaseAddress(b))
                let equal = (0..<180).allSatisfy { row in
                    memcmp(left + row * CVPixelBufferGetBytesPerRow(a),
                           right + row * CVPixelBufferGetBytesPerRow(b), 320 * 4) == 0
                }
                #expect(equal)
            }
        }
    }
}
