import AppKit
import CoreVideo
import Testing
@testable import LingjuNative

struct MediaTests {
    @Test func protobufCarriesOnlySupportedPayloads() throws {
        for packet in [DeskPacket.text("本地输入 🖥️"), .pointer(mask: 9, x: 33, y: 12), .backspace, .enter,
                       .video(codec: .h264, display: 1, pts: 17, key: true, data: Data([1,2,3]))] {
            let data = try packet.encoded()
            #expect(try DeskPacket.unpack(data) == [packet])
            #expect(throws: MediaFailure.self) { try DeskPacket.unpack(data.dropLast()) }
        }
        #expect(throws: MediaFailure.self) { try DeskPacket.text("").encoded() }
        #expect(throws: MediaFailure.self) { try DeskPacket.unpack(Data()) }
        #expect(throws: MediaFailure.self) { try DeskPacket.unpack(Data([0x32, 0])) }
    }

    @Test func nalBoundariesAndInvalidSizes() throws {
        let packets = [Data([0x67, 12, 0x80]), Data([0x68, 88]), Data([0x65, 1, 8, 9])]
        let annex = Data([0,0,0,1,0x67,12,0x80,0,0,1,0x68,88,0,0,1,0x65,1,8,9])
        #expect(try VideoUnits.split(annex) == packets)
        #expect(try VideoUnits.split(VideoUnits.lengthPrefixed(packets)) == packets)
        for bad in [Data(), Data([0,0,1]), Data([0,0,0,0]), Data([0,0,0,5,7]), Data([255,255,255,255,7])] {
            #expect(throws: MediaFailure.self) { try VideoUnits.split(bad) }
        }
    }

    @Test(arguments: [MovieCodec.h264, MovieCodec.hevc])
    func realVideoRoundTrip(_ codec: MovieCodec) throws {
        let encoder = try FrameEncoder(width: 320, height: 180, fps: 30, kbps: 1500, codec: codec)
        let decoder = FrameDecoder()
        for index in 0..<4 {
            let input = try encoder.buffer()
            CVPixelBufferLockBaseAddress(input, [])
            let base = try #require(CVPixelBufferGetBaseAddress(input))
            let rowBytes = CVPixelBufferGetBytesPerRow(input)
            for y in 0..<180 {
                let line = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt32.self)
                for x in 0..<320 {
                    line[x] = (x < 160) == index.isMultiple(of: 2) ? 0xffff0000 : 0xff0000ff
                }
            }
            CVPixelBufferUnlockBaseAddress(input, [])
            let packet = try encoder.compress(input, pts: Int64(index * 33))
            let wire = try packet.encoded()
            let payload = try #require(try DeskPacket.unpack(wire).first)
            #expect(payload == packet)
            guard case .video(let received, _, let pts, let key, let bytes) = payload else {
                Issue.record("Expected a video message")
                return
            }
            #expect(received == codec)
            #expect(pts == Int64(index * 33))
            if index == 0 { #expect(key) }
            #expect(!bytes.isEmpty)
            let frame = try decoder.decode(payload)
            #expect(CVPixelBufferGetWidth(frame) == 320)
            #expect(CVPixelBufferGetHeight(frame) == 180)
            CVPixelBufferLockBaseAddress(frame, .readOnly)
            let decoded = try #require(CVPixelBufferGetBaseAddress(frame))
            let center = decoded.advanced(by: CVPixelBufferGetBytesPerRow(frame) * 90 + 80 * 4)
                                  .assumingMemoryBound(to: UInt8.self)
            if index.isMultiple(of: 2) {
                #expect(center[2] > 180 && center[0] < 60)
            } else {
                #expect(center[0] > 180 && center[2] < 60)
            }
            CVPixelBufferUnlockBaseAddress(frame, .readOnly)
        }
    }
}

extension MediaTests {
    // Single red 64x48 keyframes, encoded locally with FFmpeg libvpx/libaom;
    // the two samples of each newer codec are I420 and I444 respectively.
    @Test func softwareCodecsThroughRustDeskEnvelopes() throws {
        let frames: [(MovieCodec, String)] = [
            (.vp8, "kAMAnQEqQAAwAABHCIWFiJmEiAICAnWqA/gD+gIHO4YdMbPFmQD+/W7z/+Rv4+dG/8jj//xKnuOJ4//8RoA="),
            (.vp9, "gkmDQgAD8AL2ADgkHBhKAAAwYAAAE7//+HMQAAj////3FNv////+rHWAAA=="),
            (.vp9, "okmDQgAAfgBewAcEg4MJQAAGYAAAXkf//w5iAf////3FNj3////qx1hdAA=="),
            (.av1, "EgAKCgAAAAKv959fMAgyFBAAwAAAAoAAAAoFeVJuQ9k6RgIo"),
            (.av1, "EgAKCiAAAAKv959fMEAyFRAAwAAAAoAAAAoFeVH7AHemVYjQIA==")
        ]
        let decoder = FrameDecoder()
        for (codec, sample) in frames {
            let data = try #require(Data(base64Encoded: sample))
            let packet = DeskPacket.video(codec: codec, display: 0, pts: 0, key: true, data: data)
            let encoded = try packet.encoded()
            let decoded = try #require(try DeskPacket.unpack(encoded).first)
            #expect(decoded == packet)
            let image = try decoder.decode(decoded)
            #expect(CVPixelBufferGetWidth(image) == 64)
            #expect(CVPixelBufferGetHeight(image) == 48)
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let base = try #require(CVPixelBufferGetBaseAddress(image))
            let bgra = base.assumingMemoryBound(to: UInt8.self)
            #expect(bgra[2] > 220 && bgra[0] < 32 && bgra[1] < 32 && bgra[3] == 255)
        }
        decoder.reset()
        #expect(throws: MediaFailure.self) {
            try decoder.decode(.video(codec: .vp9, display: 0, pts: 0, key: true, data: Data([1, 2])))
        }
    }
}
