import CoreMedia
import Foundation

/// RustDesk hardware encoders can supply Annex B access units. VideoToolbox
/// consumes four-byte lengths and an out-of-band format description.
enum VideoUnits {
    private static let prefix = Data([0, 0, 0, 1])
    private static let limit = 256

    static func split(_ data: Data) throws -> [Data] {
        if data.starts(with: prefix) { return try annexUnits(data) }
        if let units = try? readLengths(data) { return units }
        guard data.starts(with: [0, 0, 1]) else { throw MediaFailure.malformedVideo }
        return try annexUnits(data)
    }

    private static func readLengths(_ data: Data) throws -> [Data] {
        var offset = data.startIndex
        var units = [Data]()
        while offset < data.endIndex {
            guard data.endIndex - offset >= 4, units.count < limit else { throw MediaFailure.malformedVideo }
            let length = data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard length > 0, length <= data.endIndex - offset else { throw MediaFailure.malformedVideo }
            units.append(data[offset..<(offset + length)])
            offset += length
        }
        guard !units.isEmpty else { throw MediaFailure.malformedVideo }
        return units
    }

    private static func annexUnits(_ data: Data) throws -> [Data] {
        let ranges = try data.withUnsafeBytes(annexRanges)
        return ranges.map { data[(data.startIndex + $0.lowerBound)..<(data.startIndex + $0.upperBound)] }
    }

    /// Locate start codes once, without creating a Data object for each NAL.
    /// Search for runs of zeroes in native code so large keyframes don't need
    /// a per-byte Swift loop. Both three- and four-byte prefixes are accepted.
    static func annexRanges(_ bytes: UnsafeRawBufferPointer) throws -> [Range<Int>] {
        guard let base = bytes.baseAddress else { throw MediaFailure.malformedVideo }
        var units = [Range<Int>]()
        var start: Int?
        var i = 0
        while i < bytes.count, let zero = memchr(base.advanced(by: i), 0, bytes.count - i) {
            let first = base.distance(to: UnsafeRawPointer(zero))
            i = first + 1
            while i < bytes.count && bytes[i] == 0 { i += 1 }
            if i - first >= 2, i < bytes.count, bytes[i] == 1 {
                if let start {
                    guard first > start, units.count < limit - 1 else { throw MediaFailure.malformedVideo }
                    units.append(start..<first)
                }
                start = i + 1
            }
            i += 1
        }
        guard let start, start < bytes.count else { throw MediaFailure.malformedVideo }
        units.append(start..<bytes.count)
        return units
    }

    /// The packet's key flag is metadata from the peer. Determine decoder
    /// recovery and parameter changes from the bitstream on both read paths.
    struct Headers {
        let codec: MovieCodec
        var ids: [Int] { codec == .h264 ? [7, 8] : [32, 33, 34] }
        private(set) var parameters = [Int: Data]()
        private(set) var sync = false

        init(_ codec: MovieCodec) { self.codec = codec }

        mutating func isParameter(_ unit: UnsafeRawBufferPointer) throws -> Bool {
            guard let first = unit.first, first & 0x80 == 0, unit.count >= (codec == .h264 ? 1 : 2) else {
                throw MediaFailure.malformedVideo
            }
            let id = Int(codec == .h264 ? first & 31 : (first >> 1) & 63)
            if ids.contains(id) {
                guard unit.count <= 65_535 else { throw MediaFailure.malformedVideo }
                // Parameter sets can outlive the sample. Copy just those bytes.
                parameters[id] = Data(unit)
                return true
            }
            if codec == .h264 ? id == 5 : (16...21).contains(id) { sync = true }
            return false
        }
    }

    static func storage(count: Int) throws -> CMBlockBuffer {
        var block: CMBlockBuffer?
        let rc = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: count, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block)
        guard rc == noErr, let block else { throw MediaFailure.codec("申请码流缓冲", rc) }
        return block
    }

    static func lengthPrefixed(_ units: [Data]) -> Data {
        var data = Data()
        for unit in units {
            var size = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &size) { data.append(contentsOf: $0) }
            data.append(unit)
        }
        return data
    }

    // Write slices straight into the storage owned by Core Media. No second
    // contiguous frame or pointer to a Swift allocation survives this call.
    static func decoderBlock(_ units: [Data]) throws -> CMBlockBuffer {
        guard (1...limit).contains(units.count) else { throw MediaFailure.malformedVideo }
        var total = 0
        for unit in units {
            guard !unit.isEmpty, unit.count <= 8 * 1024 * 1024 - total else { throw MediaFailure.malformedVideo }
            total += unit.count
        }
        let block = try storage(count: total + units.count * 4)
        var offset = 0
        for unit in units {
            var size = UInt32(unit.count).bigEndian
            let header = CMBlockBufferReplaceDataBytes(
                with: &size, blockBuffer: block, offsetIntoDestination: offset, dataLength: 4)
            guard header == noErr else { throw MediaFailure.codec("写入码流长度", header) }
            offset += 4
            let status = unit.withUnsafeBytes { raw in
                CMBlockBufferReplaceDataBytes(
                    with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: offset, dataLength: raw.count
                )
            }
            guard status == noErr else { throw MediaFailure.codec("写入码流", status) }
            offset += unit.count
        }
        return block
    }

    /// Inspect only the 4-byte length and first NAL byte. A VideoToolbox
    /// sample may span multiple CMBlockBuffers, even inside a length field.
    /// Allocate the final Annex B buffer once, including any parameter sets.
    static func annexPayload(
        _ block: CMBlockBuffer, codec: MovieCodec, parameters: () throws -> Data
    ) throws -> (payload: Data, key: Bool) {
        let size = CMBlockBufferGetDataLength(block)
        guard (5...8_388_608).contains(size), codec == .h264 || codec == .hevc else {
            throw MediaFailure.malformedVideo
        }
        return try withUnsafeTemporaryAllocation(of: UInt32.self, capacity: limit) { offsets in
            var count = 0
            var key = false
            try withUnsafeTemporaryAllocation(byteCount: 5, alignment: 4) { header in
                var position = 0
                while position < size {
                    guard count < limit, size - position >= 5 else { throw MediaFailure.malformedVideo }
                    let read = CMBlockBufferCopyDataBytes(
                        block, atOffset: position, dataLength: 5, destination: header.baseAddress!)
                    guard read == noErr else { throw MediaFailure.codec("读取编码头", read) }
                    let length = Int(UInt32(bigEndian: header.loadUnaligned(as: UInt32.self)))
                    guard length >= (codec == .h264 ? 1 : 2), length <= size - position - 4 else {
                        throw MediaFailure.malformedVideo
                    }
                    let b = header[4]
                    if codec == .h264 ? b & 31 == 5 : (16...21).contains((b >> 1) & 63) { key = true }
                    offsets[count] = UInt32(position)
                    position += length + 4
                    count += 1
                }
            }
            let head = key ? try parameters() : Data()
            guard head.count <= 8_388_608 - size else { throw MediaFailure.malformedVideo }
            var payload = Data(count: head.count + size)
            try payload.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                if !head.isEmpty { head.copyBytes(to: raw) }
                let destination = raw.baseAddress!.advanced(by: head.count)
                let status = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: destination)
                guard status == noErr else { throw MediaFailure.codec("读取编码数据", status) }
                for i in 0..<count {
                    raw.storeBytes(of: UInt32(1).bigEndian, toByteOffset: head.count + Int(offsets[i]), as: UInt32.self)
                }
            }
            return (payload, key)
        }
    }

    static func pack(_ sample: CMSampleBuffer, codec: MovieCodec, pts: Int64) throws -> DeskPacket {
        guard let format = sample.formatDescription, let buffer = sample.dataBuffer else {
            throw MediaFailure.malformedVideo
        }
        let output = try annexPayload(buffer, codec: codec) {
            try parameterSets(format, codec: codec)
        }
        return .video(codec: codec, display: 0, pts: pts, key: output.key, data: output.payload)
    }

    private static func parameterSets(_ format: CMFormatDescription, codec: MovieCodec) throws -> Data {
        var payload = Data(capacity: 128)
        for index in 0..<(codec == .h264 ? 2 : 3) {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            var length: Int32 = 0
            let status =
                codec == .h264
                ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index,
                    parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: &length)
                : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    format, parameterSetIndex: index,
                    parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: &length)
            guard status == noErr, length == 4, let ptr, (1...65535).contains(size) else {
                throw MediaFailure.malformedVideo
            }
            payload.append(prefix)
            payload.append(ptr, count: size)
        }
        return payload
    }

    static func format(codec: MovieCodec, parameters: [Data]) throws -> CMVideoFormatDescription {
        let storage = parameters.map { $0 as NSData }
        let pointers = storage.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
        let sizes = storage.map { $0.length }
        var format: CMFormatDescription?
        let status = withExtendedLifetime(storage) {
            if codec == .h264 {
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: nil, parameterSetCount: sizes.count, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            }
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: sizes.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
        }
        guard status == noErr, let format else { throw MediaFailure.codec("解析视频参数", status) }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        guard dimensions.width > 0, dimensions.height > 0,
            Int64(dimensions.width) * Int64(dimensions.height) <= 33_554_432
        else {
            throw MediaFailure.invalidDimensions
        }
        return format
    }
}
