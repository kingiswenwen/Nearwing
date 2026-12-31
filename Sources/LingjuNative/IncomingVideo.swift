import CoreMedia
import CoreVideo
import Foundation

/// Owned by one reader, never shared with AppKit. A canonical frame is read
/// straight into the block used by VideoToolbox, including large refreshes.
enum IncomingVideo {
    case sample(pts: Int64, headers: VideoUnits.Headers, block: CMBlockBuffer)
    case general([DeskPacket])

    static func read(_ count: Int, fill: (UnsafeMutableRawBufferPointer) throws -> Int) throws -> Self {
        guard (1...8_388_608).contains(count) else { throw MediaFailure.invalidPacket }
        let owner = try VideoUnits.storage(count: count)
        var contiguous = 0
        var address: UnsafeMutablePointer<CChar>?
        let rc = CMBlockBufferGetDataPointer(
            owner, atOffset: 0, lengthAtOffsetOut: &contiguous, totalLengthOut: nil, dataPointerOut: &address)
        guard rc == noErr, let address, contiguous == count else { throw MediaFailure.codec("读取码流缓冲", rc) }
        return try withExtendedLifetime(owner) {
            let buffer = UnsafeMutableRawBufferPointer(start: address, count: count)
            guard try fill(buffer) == count else { throw MediaFailure.invalidPacket }
            if let single = try DeskPacket.singleVideo(UnsafeRawBufferPointer(buffer)),
                let sample = try prepare(single, buffer: buffer, owner: owner)
            {
                return sample
            }
            // Other codecs, multi-frame messages and noncanonical layouts
            // still go through the ordinary reader. Retain the Core Media
            // allocation until the last Data slice (if any) is gone.
            let message = Data(
                bytesNoCopy: address, count: count,
                deallocator: .custom { _, _ in withExtendedLifetime(owner) {} })
            return .general(try DeskPacket.unpack(message))
        }
    }

    private static func prepare(
        _ video: DeskPacket.SingleVideo, buffer: UnsafeMutableRawBufferPointer, owner: CMBlockBuffer
    ) throws -> Self? {
        let raw = UnsafeRawBufferPointer(rebasing: buffer[video.payload])
        guard raw.starts(with: [0, 0, 0, 1]) else { return nil }
        let units = try VideoUnits.annexRanges(raw)
        var headers = VideoUnits.Headers(video.codec)
        var cursor = 0
        var firstSlice: Int?
        for (index, range) in units.enumerated() {
            // Only an exact four-byte prefix may become a length in place.
            // Validate the entire packet before modifying even one byte.
            guard range.lowerBound == cursor + 4 else { return nil }
            if try headers.isParameter(UnsafeRawBufferPointer(rebasing: raw[range])) {
                guard firstSlice == nil else { return nil }
            } else if firstSlice == nil { firstSlice = index }
            cursor = range.upperBound
        }
        guard let firstSlice else { throw MediaFailure.malformedVideo }
        let start = video.payload.lowerBound + units[firstSlice].lowerBound - 4
        let size = video.payload.upperBound - start
        for range in units[firstSlice...] {
            buffer.storeBytes(
                of: UInt32(range.count).bigEndian, toByteOffset: video.payload.lowerBound + range.lowerBound - 4,
                as: UInt32.self)
        }
        // Trim the wire prefix, parameter sets and trailing protobuf fields.
        // The reference retains its backing storage without copying the frame.
        var block: CMBlockBuffer?
        let rc = CMBlockBufferCreateWithBufferReference(
            allocator: nil, referenceBuffer: owner, offsetToData: start, dataLength: size, flags: 0,
            blockBufferOut: &block)
        guard rc == noErr, let block else { throw MediaFailure.codec("选取解码数据", rc) }
        return .sample(pts: video.pts, headers: headers, block: block)
    }
}

extension FrameDecoder {
    /// Exercise the real RustDesk envelope and receiver on a locally encoded
    /// picture. The preview has no need for an intermediate joined Data.
    func loopback(_ packet: DeskPacket) throws -> (pixel: CVPixelBuffer, bytes: Int) {
        let parts = try packet.videoParts()
        let video = try IncomingVideo.read(parts.count) { destination in
            var offset = 0
            for part in [parts.prefix, parts.payload, parts.suffix] where !part.isEmpty {
                offset += part.copyBytes(to: UnsafeMutableRawBufferPointer(rebasing: destination[offset...]))
            }
            return offset
        }
        switch video {
        case .sample(let pts, let headers, let block):
            return (try decode(pts: pts, headers: headers, block: block), parts.count)
        case .general(let packets):
            guard packets.count == 1, let frame = packets.first else { throw MediaFailure.invalidPacket }
            return (try decode(frame), parts.count)
        }
    }
}
