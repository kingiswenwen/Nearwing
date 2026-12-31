import CLingju
import Foundation
import VideoToolbox

private func requireStatus(_ status: OSStatus, _ operation: String) throws {
    if status != noErr { throw MediaFailure.codec(operation, status) }
}

// VideoToolbox may invoke its completion on a private queue. The caller drains
// only its current frame, on a serial media worker, never the AppKit thread.
private final class VideoResult<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    private var status: OSStatus = noErr

    func deliver(_ output: T?, _ code: OSStatus) {
        lock.withLock {
            value = output
            status = code
        }
    }

    func take(_ operation: String) throws -> T {
        try lock.withLock {
            try requireStatus(status, operation)
            guard let value else { throw MediaFailure.needsKeyframe }
            return value
        }
    }
}

private func accelerated(_ session: VTSession, _ key: CFString) -> Bool? {
    var raw: UnsafeRawPointer?
    guard VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: &raw) == noErr, let raw else {
        return nil
    }
    // VTSessionCopyProperty returns a retained CF object via an untyped out parameter.
    let value = Unmanaged<CFTypeRef>.fromOpaque(raw).takeRetainedValue()
    return (value as? NSNumber)?.boolValue
}

enum EncodingTuning: Equatable, Sendable {
    case standard, speed
    #if LINGJU_ENCODER_COMPARISON
        case experimentalLowLatency
    #endif
    static func choice(_ codec: MovieCodec, quality: ClientSettings.Quality) -> Self {
        codec == .hevc && quality == .smooth ? .speed : .standard
    }
}

/// Keep the accelerated preset local to the frame sizes and cadence we test.
/// A property can be accepted at configuration time but rejected at prepare.
/// Retry in a fresh session so unsupported settings cannot leak into fallback.
enum H264Realtime {
    static func eligible(width: Int, height: Int, fps: Int, codec: MovieCodec, enabled: Bool) -> Bool {
        guard #available(macOS 15, *), enabled, codec == .h264, fps == 60 else { return false }
        return (720...1080).contains(min(width, height)) && max(width, height) <= 1920
    }

    static func prepare<T>(requested: Bool, create: (Bool) throws -> T) throws -> (value: T, optimized: Bool) {
        if requested, let preferred = try? create(true) { return (preferred, true) }
        return (try create(false), false)
    }

    @available(macOS 15, *)
    static func tune(_ encoder: VTCompressionSession) throws {
        // The three options were compared together on SDR desktop video.
        // Bound excess detail in high-bitrate, almost static images, use
        // the simpler H.264 entropy mode and ask for no future-frame analysis.
        try requireStatus(
            VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: 12 as NSNumber),
            "设置 H.264 量化范围")
        try requireStatus(
            VTSessionSetProperty(
                encoder, key: kVTCompressionPropertyKey_H264EntropyMode,
                value: kVTH264EntropyMode_CAVLC), "设置 H.264 熵编码")
        try requireStatus(
            VTSessionSetProperty(
                encoder, key: kVTCompressionPropertyKey_SuggestedLookAheadFrameCount,
                value: 0 as NSNumber), "设置 H.264 前看帧数")
    }
}

/// On a reliable, explicitly rate-limited relay a periodic sync frame can
/// consume almost a second of bandwidth. Keep recovery requests immediate,
/// but spread periodic frames out and bound excess detail at low bit budgets.
struct RelayEncoding: Equatable {
    let keyInterval: Int
    let minimumQP: Int?

    init(width: Int, height: Int, fps: Int, kbps: Int, codec: MovieCodec) {
        // Relays preserve packet order on a reliable stream. The receiver
        // requests a new sync frame immediately after a decoder reset. Keep
        // a periodic safety refresh, but avoid a large burst every second.
        keyInterval = min(1800, fps * 30)
        let bitsPerPixelSecond = Double(kbps) * 1000 / Double(width * height)
        guard bitsPerPixelSecond > 0 && bitsPerPixelSecond < 2 else {
            minimumQP = nil
            return
        }
        let baseline = codec == .hevc ? 25 : 26
        let correction = Int(3 * log2(0.5 / bitsPerPixelSecond))
        minimumQP = min(30, max(20, baseline + correction))
    }
}

final class FrameEncoder {
    let speedSelected: Bool
    let h264LowLatencySelected: Bool
    let pixelFormat: OSType
    private let session: VTCompressionSession
    var hardware: Bool? { accelerated(session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder) }
    private let codec: MovieCodec
    private let fps: Int32
    private let width: Int
    private let height: Int

    init(
        width: Int, height: Int, fps: Int, kbps: Int, codec: MovieCodec, tuning: EncodingTuning = .standard,
        pixelFormat: OSType = kCVPixelFormatType_32BGRA, h264LowLatency: Bool = true, limitedRelay: Bool = false
    ) throws {
        guard codec == .h264 || codec == .hevc else { throw MediaFailure.malformedVideo }
        guard
            pixelFormat == kCVPixelFormatType_32BGRA
                || pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            (2...8192).contains(width), (2...8192).contains(height), width * height <= 33_554_432,
            width.isMultiple(of: 2), height.isMultiple(of: 2), (1...120).contains(fps),
            (0...Int(Int32.max)).contains(kbps)
        else { throw MediaFailure.invalidDimensions }
        self.pixelFormat = pixelFormat
        self.width = width
        self.height = height
        self.codec = codec
        self.fps = Int32(fps)
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        let preferred =
            tuning == .standard
            && H264Realtime.eligible(
                width: width, height: height, fps: fps, codec: codec, enabled: h264LowLatency)
        let relay = limitedRelay && kbps > 0
            ? RelayEncoding(width: width, height: height, fps: fps, kbps: kbps, codec: codec) : nil
        let result = try H264Realtime.prepare(requested: preferred) { optimized in
            var specification: CFDictionary?
            #if LINGJU_ENCODER_COMPARISON
                if tuning == .experimentalLowLatency {
                    specification =
                        [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
                }
            #endif
            if optimized {
                specification =
                    [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
            }
            var encoder: VTCompressionSession?
            try requireStatus(
                VTCompressionSessionCreate(
                    allocator: nil, width: Int32(width), height: Int32(height),
                    codecType: codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC,
                    encoderSpecification: specification, imageBufferAttributes: attrs as CFDictionary,
                    compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &encoder
                ), "创建编码器")
            guard let encoder else { throw MediaFailure.malformedVideo }
            var prepared = false
            defer { if !prepared { VTCompressionSessionInvalidate(encoder) } }
            var properties: [CFString: Any] = [
                kVTCompressionPropertyKey_RealTime: true,
                kVTCompressionPropertyKey_AllowFrameReordering: false,
                kVTCompressionPropertyKey_ExpectedFrameRate: fps,
                // Direct profiles retain the original 120-frame bound. An
                // explicit recovery always forces the very next picture.
                kVTCompressionPropertyKey_MaxKeyFrameInterval: relay?.keyInterval ?? (optimized ? 2 * fps : fps),
                kVTCompressionPropertyKey_ProfileLevel: codec == .h264
                    ? kVTProfileLevel_H264_High_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel,
            ]
            if pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
                properties[kVTCompressionPropertyKey_YCbCrMatrix] = kCVImageBufferYCbCrMatrix_ITU_R_709_2
                properties[kVTCompressionPropertyKey_ColorPrimaries] = kCVImageBufferColorPrimaries_ITU_R_709_2
                properties[kVTCompressionPropertyKey_TransferFunction] = kCVImageBufferTransferFunction_ITU_R_709_2
            }
            if kbps > 0 { properties[kVTCompressionPropertyKey_AverageBitRate] = kbps * 1000 }
            try requireStatus(
                VTSessionSetProperties(encoder, propertyDictionary: properties as CFDictionary), "配置编码器")
            if #available(macOS 15, *), optimized { try H264Realtime.tune(encoder) }
            if #available(macOS 15, *), let qp = relay?.minimumQP {
                // Some hardware lacks this hint. In that case the transport
                // still limits the number and size of outstanding pictures.
                _ = VTSessionSetProperty(
                    encoder, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: qp as NSNumber)
            }
            var speedSelected = false
            if tuning == .speed {
                // An optional tuning hint must never turn an otherwise compatible
                // hardware encoder into a failed connection.
                speedSelected =
                    VTSessionSetProperty(
                        encoder, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                        value: kCFBooleanTrue) == noErr
            }
            try requireStatus(VTCompressionSessionPrepareToEncodeFrames(encoder), "准备编码")
            prepared = true
            return (encoder, speedSelected)
        }
        session = result.value.0
        speedSelected = result.value.1
        h264LowLatencySelected = result.optimized
    }

    deinit { VTCompressionSessionInvalidate(session) }

    func buffer() throws -> CVPixelBuffer {
        guard let pool = VTCompressionSessionGetPixelBufferPool(session) else { throw MediaFailure.malformedVideo }
        var pixel: CVPixelBuffer?
        try requireStatus(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel), "申请视频缓冲")
        guard let pixel else { throw MediaFailure.malformedVideo }
        return pixel
    }

    /// Retry only an interrupted hardware submission, before any wire
    /// message exists. Never loop on an unavailable device, an authorization
    /// failure or a malformed frame. The replacement must emit a sync picture.
    static func recoveringSession<T>(_ submit: (Bool) throws -> T) throws -> T {
        do {
            return try submit(false)
        } catch MediaFailure.codec(_, let status)
            where status == kVTInvalidSessionErr || status == kVTSessionMalfunctionErr
                || status == kVTVideoEncoderMalfunctionErr || status == kVTVideoEncoderNotAvailableNowErr
        {
            // The encoder could no longer finish this picture.
        } catch MediaFailure.needsKeyframe {
            // The encoder did not return a sample.
        }
        return try submit(true)
    }

    func compress(_ pixel: CVPixelBuffer, pts: Int64, forceKeyframe: Bool = false) throws -> DeskPacket {
        guard CVPixelBufferGetWidth(pixel) == width, CVPixelBufferGetHeight(pixel) == height,
            CVPixelBufferGetPixelFormatType(pixel) == pixelFormat
        else {
            throw MediaFailure.invalidDimensions
        }
        let result = VideoResult<CMSampleBuffer>()
        let options: CFDictionary? =
            forceKeyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let time = CMTime(value: pts, timescale: 1000)
        try requireStatus(
            VTCompressionSessionEncodeFrame(
                session, imageBuffer: pixel, presentationTimeStamp: time,
                duration: CMTime(value: 1, timescale: fps), frameProperties: options, infoFlagsOut: nil
            ) { status, _, sample in result.deliver(sample, status) }, "编码视频")
        try requireStatus(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: time), "读取编码帧")
        return try VideoUnits.pack(result.take("完成编码"), codec: codec, pts: pts)
    }
}

final class FrameDecoder {
    /// A first capability query initializes VideoToolbox on the reader queue
    /// while the connection is being established. No session or
    /// frame buffers are created here, and the codec still comes from the stream.
    static func primeForDesktop() {
        _ = VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)
    }

    // The live renderer consumes the native video planes. CPU tests and the
    // optional software decoder still request packed BGRA.
    private let nativeOutput: Bool
    init(nativeOutput: Bool = false) { self.nativeOutput = nativeOutput }
    private var codec: MovieCodec?
    private var parameters = [Int: Data]()
    private var description: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    var hardware: Bool? {
        if let session {
            return accelerated(session, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder)
        }
        return software != nil ? false : nil
    }
    private var software: OpaquePointer?
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero

    deinit { reset() }

    private func discardSession() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        description = nil
    }

    func reset() {
        discardSession()
        if let software { lj_decoder_destroy(software) }
        software = nil
        pool = nil
        poolSize = .zero
        parameters.removeAll()
        codec = nil
    }

    func decode(_ packet: DeskPacket) throws -> CVPixelBuffer {
        guard case .video(let type, _, let time, _, let data) = packet else { throw MediaFailure.invalidPacket }
        if codec != type {
            reset()
            codec = type
        }
        if type != .h264 && type != .hevc {
            if software == nil { software = lj_decoder_create(type.rawValue) }
            guard let software else { throw MediaFailure.malformedVideo }
            var width: UInt32 = 0
            var height: UInt32 = 0
            let decoded = data.withUnsafeBytes {
                lj_decoder_decode(software, $0.bindMemory(to: UInt8.self).baseAddress, $0.count, &width, &height)
            }
            guard decoded else { throw MediaFailure.needsKeyframe }
            let size = CGSize(width: Int(width), height: Int(height))
            if size != poolSize || pool == nil {
                let attributes: [CFString: Any] = [
                    kCVPixelBufferWidthKey: Int(width), kCVPixelBufferHeightKey: Int(height),
                    kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
                ]
                var newPool: CVPixelBufferPool?
                try requireStatus(
                    CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &newPool), "创建画面缓冲池")
                pool = newPool
                poolSize = size
            }
            guard let pool else { throw MediaFailure.invalidDimensions }
            var buffer: CVPixelBuffer?
            try requireStatus(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer), "申请画面缓冲")
            guard let image = buffer else { throw MediaFailure.invalidDimensions }
            try requireStatus(CVPixelBufferLockBaseAddress(image, []), "锁定画面缓冲")
            defer { CVPixelBufferUnlockBaseAddress(image, []) }
            guard let base = CVPixelBufferGetBaseAddress(image),
                lj_decoder_copy(
                    software, base.assumingMemoryBound(to: UInt8.self),
                    CVPixelBufferGetBytesPerRow(image), CVPixelBufferGetDataSize(image))
            else { throw MediaFailure.malformedVideo }
            return image
        }
        var headers = VideoUnits.Headers(type)
        var slices = [Data]()
        for unit in try VideoUnits.split(data) {
            let parameter = try unit.withUnsafeBytes { try headers.isParameter($0) }
            if !parameter { slices.append(unit) }
        }
        return try decode(pts: time, headers: headers, block: VideoUnits.decoderBlock(slices))
    }

    func decode(pts time: Int64, headers: VideoUnits.Headers, block: CMBlockBuffer) throws -> CVPixelBuffer {
        let type = headers.codec
        if codec != type {
            reset()
            codec = type
        }
        var newParameters = parameters
        for (id, data) in headers.parameters { newParameters[id] = data }
        if newParameters != parameters || session == nil {
            let ids = headers.ids
            let ordered = ids.compactMap { newParameters[$0] }
            guard headers.sync, ordered.count == ids.count else { throw MediaFailure.needsKeyframe }
            let format = try VideoUnits.format(codec: type, parameters: ordered)
            var decoder: VTDecompressionSession?
            func configure(_ type: OSType) -> OSStatus {
                let attributes: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: type,
                    kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
                ]
                return VTDecompressionSessionCreate(
                    allocator: nil, formatDescription: format, decoderSpecification: nil,
                    imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
                    decompressionSessionOut: &decoder)
            }
            if !nativeOutput || configure(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) != noErr
                || decoder == nil
            {
                try requireStatus(configure(kCVPixelFormatType_32BGRA), "创建解码器")
            }
            if let session { VTDecompressionSessionInvalidate(session) }
            session = decoder
            parameters = newParameters
            description = format
        }
        guard let session, let description else { throw MediaFailure.needsKeyframe }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMTime(value: time, timescale: 1000),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        var size = CMBlockBufferGetDataLength(block)
        try requireStatus(
            CMSampleBufferCreateReady(
                allocator: nil, dataBuffer: block, formatDescription: description, sampleCount: 1,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                sampleSizeArray: &size, sampleBufferOut: &sample), "封装解码帧")
        guard let sample else { throw MediaFailure.malformedVideo }
        return try decoding(sync: headers.sync) {
            let result = VideoResult<CVPixelBuffer>()
            try requireStatus(
                VTDecompressionSessionDecodeFrame(
                    session, sampleBuffer: sample, flags: [],
                    infoFlagsOut: nil
                ) { status, _, image, _, _ in
                    result.deliver(image, status)
                }, "解码视频")
            return try result.take("完成解码")
        }
    }

    /// A missing reference cannot be repaired by later predicted pictures.
    /// Forget the broken session, retain only the parameter sets, and use
    /// the viewer's existing, bounded refresh and control-pause policy.
    func decoding(sync: Bool, _ run: () throws -> CVPixelBuffer) throws -> CVPixelBuffer {
        do {
            return try run()
        } catch MediaFailure.codec(let stage, let status) {
            switch status {
            case kVTInvalidSessionErr, kVTSessionMalfunctionErr, kVTVideoDecoderMalfunctionErr,
                kVTVideoDecoderRemovedErr, kVTVideoDecoderNotAvailableNowErr:
                break
            case kVTVideoDecoderReferenceMissingErr, kVTVideoDecoderBadDataErr:
                guard !sync else { throw MediaFailure.codec(stage, status) }
            default: throw MediaFailure.codec(stage, status)
            }
        } catch MediaFailure.needsKeyframe {
            // A successful callback with no image also lost its reference.
        }
        discardSession()
        throw MediaFailure.needsKeyframe
    }
}
