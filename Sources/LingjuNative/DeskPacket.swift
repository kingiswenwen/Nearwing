import CLingju
import Foundation

enum MediaFailure: Error, LocalizedError {
    case invalidPacket, malformedVideo, needsKeyframe, invalidDimensions, codec(String, Int32)
    var errorDescription: String? {
        switch self {
        case .invalidPacket: "消息格式或长度不正确。"
        case .malformedVideo: "视频数据不完整。"
        case .needsKeyframe: "等待新的关键帧。"
        case .invalidDimensions: "画面尺寸超出限制。"
        case .codec(let stage, let code): "\(stage)失败（\(code)）。"
        }
    }
}

enum MovieCodec: UInt8, Sendable {
    case h264 = 1, hevc = 2, vp8 = 7, vp9 = 8, av1 = 9
    var title: String {
        switch self {
        case .h264: "H.264"
        case .hevc: "H.265"
        case .vp8: "VP8"
        case .vp9: "VP9"
        case .av1: "AV1"
        }
    }
}

/// The large middle region retains the encoder's original immutable bytes.
/// Prefix and suffix contain only the bounded transport/protobuf framing.
struct VideoParts: Sendable {
    let prefix: Data
    let payload: Data
    let suffix: Data
    var count: Int { prefix.count + payload.count + suffix.count }

    func joined() -> Data {
        var data = Data(capacity: count)
        data.append(prefix)
        data.append(payload)
        data.append(suffix)
        return data
    }
}

enum DeskPacket: Equatable, Sendable {
    case video(codec: MovieCodec, display: Int32, pts: Int64, key: Bool, data: Data)
    case pointer(mask: Int32, x: Int32, y: Int32)
    case text(String)
    case backspace, enter

    // Copy only compressed bytes across the ABI. Never keep a Rust pointer.
    private static func transform(_ header: LJPacket, bytes: Data, visit: (LJPacket, Data) -> Void) throws {
        typealias Consumer = (LJPacket, Data) -> Void
        let ok = withoutActuallyEscaping(visit) { consume in
            var callback = consume
            return withUnsafeMutablePointer(to: &callback) { context in
                bytes.withUnsafeBytes { raw in
                    var packet = header
                    packet.data = raw.bindMemory(to: UInt8.self).baseAddress
                    packet.count = raw.count
                    return lj_wire_transform(packet, context) { opaque, value in
                        guard let opaque else { return }
                        let copy = value.data.map { Data(bytes: $0, count: value.count) } ?? Data()
                        opaque.assumingMemoryBound(to: Consumer.self).pointee(value, copy)
                    }
                }
            }
        }
        guard ok else { throw MediaFailure.invalidPacket }
    }

    // Fast path for a single local VideoToolbox access unit. Rust returns
    // just the small protobuf fields. The caller can reserve an IPC prefix
    // without materializing a second complete copy of the frame.
    func videoMessage() throws -> Data { try videoParts().joined() }

    func videoParts(leading: (Int) -> Data = { _ in Data() }) throws -> VideoParts {
        guard case .video(let codec, let screen, let pts, let key, let payload) = self,
            codec == .h264 || codec == .hevc
        else { throw MediaFailure.invalidPacket }
        var layout = lj_video_layout(codec.rawValue, screen, pts, key ? 1 : 0, payload.count)
        let head = Int(layout.prefix_len)
        let tail = Int(layout.suffix_len)
        guard (1...MemoryLayout.size(ofValue: layout.prefix)).contains(head),
            tail <= MemoryLayout.size(ofValue: layout.suffix),
            !payload.isEmpty, payload.count <= 8_388_608 - head - tail
        else { throw MediaFailure.invalidPacket }
        var prefix = leading(head + payload.count + tail)
        withUnsafeBytes(of: &layout.prefix) { prefix.append(contentsOf: $0.prefix(head)) }
        let suffix = withUnsafeBytes(of: &layout.suffix) { Data($0.prefix(tail)) }
        return VideoParts(prefix: prefix, payload: payload, suffix: suffix)
    }

    func encoded() throws -> Data {
        var header = LJPacket()
        var bytes = Data()
        switch self {
        case let .video(codec, display, time, keyframe, payload):
            header.kind = codec.rawValue
            header.display = display
            header.pts = time
            header.key = keyframe ? 1 : 0
            bytes = payload
        case let .pointer(mask, x, y):
            header.kind = 3
            header.mask = mask
            header.x = x
            header.y = y
        case .text(let s):
            header.kind = 4
            bytes = Data(s.utf8)
        case .backspace: header.kind = 5
        case .enter: header.kind = 6
        }
        var output: Data?
        try Self.transform(header, bytes: bytes) { head, data in
            if head.kind == 0 { output = data }
        }
        guard let output else { throw MediaFailure.invalidPacket }
        return output
    }

    /// Rust verifies the canonical wire layout and returns only numbers. A
    /// range belongs to this exact buffer, including when it is a Data slice.
    struct SingleVideo {
        let codec: MovieCodec
        let display: Int32
        let pts: Int64
        let key: Bool
        let payload: Range<Int>
    }

    static func singleVideo(_ bytes: UnsafeRawBufferPointer) throws -> SingleVideo? {
        guard bytes.first == 0x32 else { return nil }
        let span = lj_video_span(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
        guard span.length != 0 else { return nil }
        guard let codec = MovieCodec(rawValue: span.kind), codec == .h264 || codec == .hevc,
            span.offset > 0, span.length > 0, span.offset <= bytes.count,
            span.length <= bytes.count - span.offset else { throw MediaFailure.invalidPacket }
        return SingleVideo(codec: codec, display: span.display, pts: span.pts, key: span.key != 0,
                           payload: span.offset..<(span.offset + span.length))
    }

    static func unpack(_ message: Data) throws -> [DeskPacket] {
        if let picture = try message.withUnsafeBytes(singleVideo) {
            let start = message.startIndex + picture.payload.lowerBound
            return [.video(codec: picture.codec, display: picture.display, pts: picture.pts, key: picture.key,
                           data: message[start..<(start + picture.payload.count)])]
        }
        var result = [DeskPacket]()
        try transform(LJPacket(), bytes: message) { head, data in
            if let codec = MovieCodec(rawValue: head.kind) {
                result.append(.video(codec: codec, display: head.display, pts: head.pts,
                                     key: head.key != 0, data: data))
                return
            }
            switch head.kind {
            case 3: result.append(.pointer(mask: head.mask, x: head.x, y: head.y))
            case 4: result.append(.text(String(decoding: data, as: UTF8.self)))
            case 5: result.append(.backspace)
            case 6: result.append(.enter)
            default: break
            }
        }
        guard !result.isEmpty else { throw MediaFailure.invalidPacket }
        return result
    }
}
