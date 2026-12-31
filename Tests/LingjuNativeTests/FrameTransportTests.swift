import CoreVideo
import Darwin
import Foundation
import Testing

@testable import LingjuNative

struct FrameTransportTests {
    @Test func splitWriteKeepsOriginalCompressedStorageAndMatchesTheGeneratedWire() throws {
        let token: UInt64 = 0x01020304_11121314
        for codec in [MovieCodec.h264, .hevc] {
            let stored = Data(repeating: 0x81, count: 245_077)
            let payload = stored.dropFirst(19)
            let picture = DeskPacket.video(codec: codec, display: 2, pts: 143, key: true, data: payload)
            let frame = try HostCommand.videoParts(picture, token: token)
            let shared = payload.withUnsafeBytes { p in
                frame.payload.withUnsafeBytes { v in p.baseAddress == v.baseAddress && p.count == v.count }
            }
            #expect(shared)
            let canonical = try picture.encoded()
            let expected = try HostCommand.video(picture, token: token)
            #expect(expected.dropFirst(13) == canonical)
            #expect(expected.count == frame.count)
            var result = Data()
            var calls = 0
            try frame.writeAll { slices, count in
                calls += 1
                if calls == 1 { throw POSIXError(.EINTR) }
                // Stop inside the leading header, payload and trailing fields.
                var available = calls == 2 ? 1 : (calls == 3 ? 72 : 17_003)
                var taken = 0
                for i in 0..<Int(count) {
                    let part = slices[i]
                    let n = min(available, part.iov_len)
                    if n > 0 {
                        result.append(part.iov_base!.assumingMemoryBound(to: UInt8.self), count: n)
                        available -= n
                        taken += n
                    }
                }
                return taken
            }
            #expect(calls > 4 && result == expected)
        }
    }

    @Test func incompleteWritesNeverContinueAsAnUnrelatedMessage() throws {
        let item = DeskPacket.video(codec: .h264, display: 0, pts: 0, key: false, data: Data([1]))
        #expect(throws: ViewerError.protocolViolation) { try HostCommand.videoParts(item, token: 0) }
        let parts = try HostCommand.videoParts(item, token: 1)
        #expect(throws: POSIXError.self) { try parts.writeAll { _, _ in 0 } }
        #expect(throws: POSIXError.self) { try parts.writeAll { _, _ in parts.count + 1 } }
        #expect(throws: POSIXError.self) { try parts.writeAll { _, _ in throw POSIXError(.EPIPE) } }
        let pipe = Pipe()
        defer {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
        }
        try parts.write(to: pipe.fileHandleForWriting)
        let read = try SharedPipe.readExactly(
            parts.count, from: pipe.fileHandleForReading, onEOF: HostIssue.interrupted)
        #expect(read == parts.joined())
    }

    @Test func independentSourceChecksReadinessWithoutConsumingAFrame() throws {
        let channel = LatestImage()
        #expect(!channel.hasPicture)
        let encoder = try FrameEncoder(width: 320, height: 180, fps: 60, kbps: 500, codec: .h264)
        let frame = try encoder.buffer()
        channel.put(frame)
        #expect(channel.hasPicture)
        #expect(channel.hasPicture)
        let consumed = channel.take()
        #expect(consumed?.pixel === frame && !channel.hasPicture)
        channel.put(frame)
        channel.stop()
        channel.put(frame)
        #expect(!channel.hasPicture && channel.take() == nil)
    }
}

extension FrameTransportTests {
    @Test func sharingRetainsOneStaticPictureAndReleasesItOnArrivalBeforeTheNextRead() throws {
        func surface() throws -> CVPixelBuffer {
            var image: CVPixelBuffer?
            let rc = CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &image)
            try #require(rc == kCVReturnSuccess)
            return try #require(image)
        }

        let slot = LatestImage()
        weak var first: CVPixelBuffer?
        weak var second: CVPixelBuffer?
        #expect(slot.takeForSharing(refresh: true) == nil)
        try autoreleasepool {
            let pixels = try surface()
            first = pixels
            slot.put(pixels)
            #expect(slot.hasPicture)
            #expect(slot.takeForSharing(refresh: false)?.pixel === pixels)
            #expect(!slot.hasPicture && slot.takeForSharing(refresh: false) == nil)
            #expect(slot.takeForSharing(refresh: true)?.pixel === pixels)
        }
        #expect(first != nil)
        try autoreleasepool {
            let newer = try surface()
            second = newer
            slot.put(newer)
            #expect(first == nil)
            #expect(slot.hasPicture && slot.takeForSharing(refresh: true)?.pixel === newer)
        }
        #expect(second != nil && !slot.hasPicture)
        slot.stop()
        #expect(second == nil && slot.takeForSharing(refresh: true) == nil)
    }
}

extension FrameTransportTests {
    @Test func privatePromptCannotLeaveALateFrameForAStillRefresh() throws {
        let encoder = try FrameEncoder(width: 320, height: 180, fps: 60, kbps: 500, codec: .h264)
        let before = try encoder.buffer()
        let during = try encoder.buffer()
        let after = try encoder.buffer()
        let slot = LatestImage()
        slot.put(before, displayedAt: 1)
        #expect(slot.takeForSharing(refresh: false)?.pixel === before)
        slot.pauseForPrompt(true, at: 10)
        slot.put(during, displayedAt: 12)
        #expect(!slot.hasPicture && slot.takeForSharing(refresh: true) == nil)
        slot.pauseForPrompt(false, at: 20)
        slot.put(during, displayedAt: 19)
        slot.put(during, displayedAt: 20)
        #expect(!slot.hasPicture && slot.takeForSharing(refresh: true)?.pixel === before)
        slot.put(after, displayedAt: 21)
        slot.put(during, displayedAt: 15)
        #expect(slot.hasPicture && slot.takeForSharing(refresh: false)?.pixel === after)
        slot.stop()
        slot.pauseForPrompt(false)
        #expect(slot.takeForSharing(refresh: true) == nil)
    }
}
