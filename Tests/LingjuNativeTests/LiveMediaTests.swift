import AppKit
@preconcurrency import ScreenCaptureKit
import Testing
import VideoToolbox

@testable import LingjuNative

struct LiveMediaTests {
    private let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    private func grant(_ codec: MovieCodec) -> HostGrant {
        let request = HostOffer(
            token: 20, peer: "示例", input: false, automatic: false, direct: true, codec: codec, fps: 60,
            quality: .balanced)
        return HostGrant(offer: request, width: 640, height: 360, input: false)
    }
    @MainActor @Test func captureAvoidsBGRAAndMaintainsTheVideoRangeMatrix() {
        let options = MacDisplayCapture.configuration(grant(.h264), sound: false)
        #expect(options.pixelFormat == format)
        #expect(options.colorMatrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        #expect(options.minimumFrameInterval == CMTime(value: 1, timescale: 60))
        #expect(!options.capturesAudio && options.queueDepth <= 3)
        let fallback = MacDisplayCapture.configuration(grant(.h264), sound: false, packed: true)
        #expect(fallback.pixelFormat == kCVPixelFormatType_32BGRA)
    }

    private func sample(_ pixel: CVPixelBuffer, plane: Int, x: Int, y: Int) throws -> Int {
        guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == 0 else { throw MediaFailure.invalidDimensions }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        let data = try #require(CVPixelBufferGetBaseAddressOfPlane(pixel, plane))
        return Int(
            data.load(fromByteOffset: CVPixelBufferGetBytesPerRowOfPlane(pixel, plane) * y + x, as: UInt8.self))
    }
    // SDR BT.709 video-range bars: black, white, red and blue. Exercise both
    // chroma planes and the luma endpoints without opening an actual display.
    private func paintBars(_ pixel: CVPixelBuffer) throws {
        guard CVPixelBufferGetPixelFormatType(pixel) == format, CVPixelBufferLockBaseAddress(pixel, []) == 0 else {
            throw MediaFailure.invalidDimensions
        }
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        let y = try #require(CVPixelBufferGetBaseAddressOfPlane(pixel, 0))
        let uv = try #require(CVPixelBufferGetBaseAddressOfPlane(pixel, 1))
        let colors: [(UInt8, UInt8, UInt8)] = [(16, 128, 128), (235, 128, 128), (63, 102, 240), (32, 240, 118)]
        for row in 0..<360 {
            for (bar, c) in colors.enumerated() {
                memset(
                    y.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(pixel, 0) + bar * 160), Int32(c.0), 160)
                if row < 180 {
                    let dest = uv.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(pixel, 1) + bar * 160)
                        .assumingMemoryBound(to: UInt8.self)
                    for pos in stride(from: 0, to: 160, by: 2) {
                        dest[pos] = c.1
                        dest[pos + 1] = c.2
                    }
                }
            }
        }
    }
    @Test(arguments: [MovieCodec.h264, .hevc])
    func videoRangeAndColorSurviveForcedRefreshAndNativeDecode(_ codec: MovieCodec) throws {
        let encoder = try FrameEncoder(
            width: 640, height: 360, fps: 60, kbps: 3200, codec: codec, pixelFormat: format)
        let decoder = FrameDecoder(nativeOutput: true)
        let pixel = try encoder.buffer()
        try paintBars(pixel)
        for i in 0..<5 {
            let packet = try encoder.compress(pixel, pts: Int64(i * 1000 / 60), forceKeyframe: i == 3)
            guard case .video(_, _, let pts, let key, _) = packet else { throw MediaFailure.invalidPacket }
            #expect(pts == Int64(i * 1000 / 60))
            if i == 0 || i == 3 { #expect(key) }
            if i == 3 { decoder.reset() }
            let result = try decoder.decode(packet)
            try #require(CVPixelBufferGetPixelFormatType(result) == format)
            #expect(CVPixelBufferGetDataSize(result) < 640 * 360 * 3)
            for (bar, y) in [16, 235, 63, 32].enumerated() {
                #expect(try abs(sample(result, plane: 0, x: bar * 160 + 80, y: 80) - y) <= 5)
            }
            #expect(try abs(sample(result, plane: 1, x: 400, y: 40) - 102) <= 5)
            #expect(try abs(sample(result, plane: 1, x: 401, y: 40) - 240) <= 5)
            #expect(try abs(sample(result, plane: 1, x: 560, y: 40) - 240) <= 5)
            #expect(try abs(sample(result, plane: 1, x: 561, y: 40) - 118) <= 5)
        }
    }
    @Test func unsupportedPixelLayoutIsRejectedBeforeTheEncoderStarts() throws {
        #expect(throws: MediaFailure.self) {
            try FrameEncoder(
                width: 640, height: 360, fps: 60, kbps: 0, codec: .h264,
                pixelFormat: kCVPixelFormatType_OneComponent8)
        }
    }

    @Test(arguments: [MovieCodec.h264, .hevc])
    func liveEncoderChangesFormatAndQualityWithoutReusingOldReferences(_ codec: MovieCodec) async throws {
        let media = HostEncoder(grant: grant(codec), maxKbps: 3200)
        let nv = try FrameEncoder(width: 640, height: 360, fps: 60, kbps: 3200, codec: codec, pixelFormat: format)
            .buffer()
        let bgra = try FrameEncoder(width: 640, height: 360, fps: 60, kbps: 3200, codec: codec).buffer()
        try paintBars(nv)
        try CalibrationBoard(dimensions: .init(width: 640, height: 360)).paint(bgra, time: 0)
        for (i, pixel) in [nv, bgra, nv, nv, nv].enumerated() {
            let picture = try await media.encode(
                FinishedImage(pixel: pixel), pts: Int64(i * 17), refresh: i == 4,
                quality: i == 3 ? .sharp : .balanced)
            let wire = try HostCommand.video(picture, token: 1).dropFirst(13)
            let units = try DeskPacket.unpack(wire)
            guard let first = units.first, case .video(let type, _, _, let key, _) = first else {
                throw MediaFailure.malformedVideo
            }
            #expect(key && type == codec)
            let result = try FrameDecoder(nativeOutput: true).decode(first)
            #expect(CVPixelBufferGetWidth(result) == 640)
        }
    }
}

extension LiveMediaTests {
    @Test func busyTimerDoesNotSlowTheNegotiatedRateOrSendAnUnboundedBurst() throws {
        for fps in [30, 60, 120] {
            let base = ContinuousClock.now
            var pace = HostFramePacer(fps: fps)
            pace.accepted(at: base)
            var actual = base
            for n in 1...600 {
                let due = try #require(pace.next)
                let late = n % 17 == 0 ? pace.period / 2 : pace.period / 5
                actual = due.advanced(by: late)
                pace.accepted(at: actual)
                let deadline = try #require(pace.next)
                let interval = actual.duration(to: deadline)
                try #require(interval >= pace.period / 2 && interval <= pace.period)
            }
            let ideal = base.advanced(by: pace.period * 601)
            let next = try #require(pace.next)
            #expect(next == ideal)
            let afterPause = base.advanced(by: .seconds(100))
            pace.accepted(at: afterPause)
            #expect(pace.next == afterPause.advanced(by: pace.period))
        }
    }
}

extension LiveMediaTests {
    @Test func arbitrarySliceOffsetsAndMixedAnnexBoundariesKeepEveryByte() throws {
        let samples = [
            Data([0x67, 1, 2, 0, 0, 3, 1, 4]), Data([0x68, 20, 134]), Data([0x65, 53, 255, 4, 0, 0, 3, 2, 33])
        ]
        var full = Data([46, 13, 9, 8, 4, 2, 1])
        for (index, nal) in samples.enumerated() {
            full.append(contentsOf: index.isMultiple(of: 2) ? [0, 0, 0, 1] : [0, 0, 1])
            full.append(nal)
        }
        let slices = try VideoUnits.split(full.dropFirst(7))
        #expect(slices == samples)
        let expected = VideoUnits.lengthPrefixed(samples)
        let block = try VideoUnits.decoderBlock(slices)
        #expect(CMBlockBufferGetDataLength(block) == expected.count)
        var actual = Data(count: expected.count)
        let status = actual.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: raw.baseAddress!)
        }
        #expect(status == noErr && actual == expected)
        #expect(throws: MediaFailure.self) { try VideoUnits.decoderBlock([]) }
        #expect(throws: MediaFailure.self) { try VideoUnits.decoderBlock([Data()]) }
        #expect(throws: MediaFailure.self) { try VideoUnits.decoderBlock(Array(repeating: Data([9]), count: 257)) }
        #expect(throws: MediaFailure.self) {
            try VideoUnits.decoderBlock([Data(repeating: 1, count: 8 * 1024 * 1024 + 1)])
        }
    }

    @Test func invalidLengthsNeverCreateIncompleteAnnexFrames() throws {
        for invalid in [
            [0, 0, 0, 0], [0, 0, 0, 4, 1, 2], [0, 0, 0, 1, 0x67, 0], [0, 0, 0, 2, 0x65],
            [0xff, 0xff, 0xff, 0xff, 0x65]
        ] {
            let sample = try makeFragments(Data(invalid.map(UInt8.init)))
            #expect(throws: MediaFailure.self) { try VideoUnits.annexPayload(sample, codec: .h264) { Data() } }
        }
        for (codec, type) in [(MovieCodec.h264, UInt8(0x65)), (.hevc, UInt8(0x26))] {
            let block = try VideoUnits.decoderBlock([Data([type, 1, 2]), Data([0x02, 3, 4, 5])])
            let (data,key) = try VideoUnits.annexPayload(block, codec: codec) { Data() }
            #expect(key)
            #expect(data == Data([0, 0, 0, 1, type, 1, 2, 0, 0, 0, 1, 0x02, 3, 4, 5]))
        }
    }
}

extension LiveMediaTests {
    @MainActor @Test func startupFallbackIsNarrowAndNeverRetriesUserDenial() {
        #expect(MacDisplayCapture.canRetryPacked(SCStreamError(.failedToStart)))
        #expect(!MacDisplayCapture.canRetryPacked(SCStreamError(.userDeclined)))
        #expect(ScreenVerification.Result.failure(SCStreamError(.userDeclined)) == .denied)
        #expect(ScreenVerification.Result.failure(SCStreamError(.missingEntitlements)) == .unavailable(-3803))
        #expect(!MacDisplayCapture.canRetryPacked(SCStreamError(.missingEntitlements)))
        #expect(!MacDisplayCapture.canRetryPacked(HostIssue.noScreenAccess))
        #expect(!MacDisplayCapture.canRetryPacked(CancellationError()))
    }
    @Test func warmCaptureSurvivesAPixelFormatChangeAndKeepsTheFirstFrameDecodable() async throws {
        let media = HostEncoder(grant: grant(.hevc), maxKbps: 3200)
        try await media.prepare(layout: format, quality: .balanced)
        let pixel = try FrameEncoder(width: 640, height: 360, fps: 60, kbps: 3200, codec: .hevc).buffer()
        try CalibrationBoard(dimensions: .init(width: 640, height: 360)).paint(pixel, time: 0)
        let picture = try await media.encode(
            FinishedImage(pixel: pixel), pts: 0, refresh: false, quality: .balanced)
        let wire = try HostCommand.video(picture, token: 1).dropFirst(13)
        guard case .video(.hevc, _, 0, true, _) = try DeskPacket.unpack(wire).first else {
            Issue.record("Missing first frame")
            return
        }
    }
}

extension LiveMediaTests {
    @Test func aPacedSourceGetsPhaseSlackButCannotExceedTheRequestedRate() throws {
        for rate in [15, 30, 60, 120] {
            var pace = HostFramePacer(fps: rate)
            let base = ContinuousClock.now
            var current = base
            pace.accepted(at: base)
            for i in 1...240 {
                let due = try #require(pace.deadline(eventDriven: true))
                try #require(current.duration(to: due) >= pace.period / 2)
                let ideal = base.advanced(by: pace.period * i)
                try #require(due <= ideal && due.duration(to: ideal) <= pace.period / 2)
                try #require(pace.deadline(eventDriven: false) == ideal)
                current = due
                pace.accepted(at: current)
            }
            let after = base.advanced(by: .seconds(60))
            pace.accepted(at: after)
            #expect(pace.deadline(eventDriven: false) == after.advanced(by: pace.period))
        }
    }
}

extension LiveMediaTests {
    @Test func aLateFirstReadOrShortStallDoesNotLeaveEveryCaptureWaitingHalfAFrame() throws {
        let base = ContinuousClock.now
        for lag in [0, 2, 9, 12, 15] {
            var pace = HostFramePacer(fps: 60)
            for n in 0..<100 {
                let ready = base.advanced(by: pace.period * n)
                let deadline = pace.deadline(eventDriven: true) ?? ready
                let consume = max(deadline, ready.advanced(by: .milliseconds(n == 0 || n == 50 ? lag : 0)))
                if n > 1 && (n < 50 || n > 51) { try #require(consume == ready) }
                pace.accepted(at: consume, arrivedAt: ready)
            }
        }
    }
}

extension LiveMediaTests {
    @Test func independentSourceResumesAtItsOwnPhaseAfterOneLateCallback() throws {
        let base = ContinuousClock.now
        var pace = HostFramePacer(fps: 60)
        // A single late renderer tick can move the entire phase of a 60Hz
        // source forward. Every subsequent picture should still be current.
        let initial = base.advanced(by: .milliseconds(13))
        pace.accepted(at: initial, arrivedAt: initial)
        for n in 1...120 {
            let source = base.advanced(by: pace.period * n)
            let due = try #require(pace.deadline(eventDriven: true))
            let consumed = max(source, due)
            if n > 3 { try #require(consumed == source) }
            pace.accepted(at: consumed, arrivedAt: source)
        }
    }

    @Test func rapidCallbackFloodHasAtMostOneFrameOfCredit() {
        let base = ContinuousClock.now
        var pace = HostFramePacer(fps: 60)
        pace.accepted(at: base, arrivedAt: base)
        var last = base
        for n in 1...360 {
            let next = pace.deadline(eventDriven: true) ?? base
            if last.duration(to: next) < pace.period / 2 || base.duration(to: next) < pace.period * (n - 1) {
                Issue.record("The callback limiter accumulated a burst")
                return
            }
            pace.accepted(at: next, arrivedAt: next)
            last = next
        }
    }
    @MainActor @Test func activeVideoHintExpiresWithoutInhibitingSystemOrDisplaySleep() async throws {
        let activity = LiveVideoActivity(timeout: .milliseconds(120))
        #expect(!activity.active)
        #expect(!LiveVideoActivity.options.contains(.idleSystemSleepDisabled))
        #expect(!LiveVideoActivity.options.contains(.idleDisplaySleepDisabled))
        #expect(!LiveVideoActivity.options.contains(.latencyCritical))
        activity.touch()
        #expect(activity.active)
        activity.end()
        #expect(!activity.active)
        activity.touch()
        for _ in 0..<100 where activity.active { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!activity.active)
    }
}

extension LiveMediaTests {
    @Test func fastH264IsOptOutAndLimitedToVerifiedRatesAndSizes() {
        for (width, height, fps) in [(640, 360, 60), (1920, 1080, 30), (1920, 1080, 120), (2560, 1440, 60)] {
            #expect(!H264Realtime.eligible(width: width, height: height, fps: fps, codec: .h264, enabled: true))
        }
        #expect(!H264Realtime.eligible(width: 1920, height: 1080, fps: 60, codec: .hevc, enabled: true))
        #expect(!H264Realtime.eligible(width: 1920, height: 1080, fps: 60, codec: .h264, enabled: false))
        if #available(macOS 15, *) {
            for (w, h) in [(1280, 720), (1920, 1080), (1080, 1920), (1728, 1080)] {
                #expect(H264Realtime.eligible(width: w, height: h, fps: 60, codec: .h264, enabled: true))
            }
        } else {
            #expect(!H264Realtime.eligible(width: 1920, height: 1080, fps: 60, codec: .h264, enabled: true))
        }
    }

    @Test func unsupportedEncoderHintFallsBackOnceAndReportsTheActualMode() throws {
        var attempts = [Bool]()
        let compatible = try H264Realtime.prepare(requested: true) { tuned in
            attempts.append(tuned)
            if tuned { throw MediaFailure.codec("unsupported", -17691) }
            return 7
        }
        #expect(!compatible.optimized && compatible.value == 7 && attempts == [true, false])
        attempts = []
        let disabled = try H264Realtime.prepare(requested: false) { tuned in
            attempts.append(tuned)
            return 1
        }
        #expect(!disabled.optimized && attempts == [false])
        attempts = []
        let selected = try H264Realtime.prepare(requested: true) { tuned in
            attempts.append(tuned)
            return 2
        }
        #expect(selected.optimized && attempts == [true])
        attempts = []
        #expect(throws: MediaFailure.self) {
            try H264Realtime.prepare(requested: true) { tuned -> Int in
                attempts.append(tuned)
                throw MediaFailure.invalidDimensions
            }
        }
        #expect(attempts == [true, false])
    }

    @Test func sixtyHzH264RefreshDoesNotWaitForThePeriodicKey() throws {
        let fps = 60
        let board = try ChartFactory(width: 1280, height: 720, fps: fps, format: format)
        let encoder = try FrameEncoder(
            width: 1280, height: 720, fps: fps, kbps: 6082, codec: .h264,
            pixelFormat: format, h264LowLatency: true)
        let decoder = FrameDecoder(nativeOutput: true)
        let period = encoder.h264LowLatencySelected ? 120 : fps
        var keys = [Int]()
        for i in 0..<(period + 11) {
            try autoreleasepool {
                let packet = try encoder.compress(
                    board.paint(i), pts: Int64(i * 1000 / fps), forceKeyframe: i == 7)
                let command = try HostCommand.video(packet, token: 0x1234)
                guard let wire = try DeskPacket.unpack(command.dropFirst(13)).first,
                    case .video(.h264, 0, let time, let key, _) = wire,
                    time == Int64(i * 1000 / fps)
                else { throw MediaFailure.invalidPacket }
                if key {
                    keys.append(i)
                    decoder.reset()
                }
                let pixel = try decoder.decode(wire)
                if CVPixelBufferGetWidth(pixel) != 1280 { throw MediaFailure.invalidDimensions }
            }
        }
        #expect(keys.first == 0 && keys.contains(7))
        #expect(keys.contains { $0 > 7 && $0 <= 7 + period })
        if encoder.h264LowLatencySelected { #expect(encoder.hardware == true) }
        let compatible = try FrameEncoder(
            width: 1280, height: 720, fps: fps, kbps: 6082, codec: .h264,
            pixelFormat: format, h264LowLatency: false)
        #expect(!compatible.h264LowLatencySelected)
    }
}

extension LiveMediaTests {
    @Test func hardwareSamplesShareTheReceivedStorageAndKeepItAliveAfterTheRead() throws {
        for codec: MovieCodec in [.h264,.hevc] {
            var received = Data(repeating: 41,count: 23)
            let payload = Data(repeating: 0x65,count: 245020)
            let packet = DeskPacket.video(codec:codec,display:127,pts:9021,key:true,data:payload)
            let wire = try packet.videoMessage()
            received.append(wire)
            let message = received.dropFirst(23)
            let unpacked = try DeskPacket.unpack(message)
            #expect(unpacked == [packet])
            guard case .video(_,_,_,_,let part) = unpacked.first else { throw MediaFailure.invalidPacket }
            let shared = message.withUnsafeBytes { source in
                part.withUnsafeBytes { slice -> Bool in
                    guard let base = source.baseAddress, let p = slice.baseAddress else { return false }
                    let offset = base.distance(to:p)
                    return offset >= 0 && offset <= source.count - slice.count
                }
            }
            #expect(shared)
            received.removeAll()
            #expect(part == payload)
            let again = try #require(unpacked.first)
            #expect(try again.videoMessage() == wire)
        }
    }
}

extension LiveMediaTests {
    @Test func senderWritesStraightIntoOnePayloadEvenAcrossCoreMediaBlocks() throws {
        for codec in [MovieCodec.h264, .hevc] {
            let key: UInt8 = codec == .h264 ? 0x65 : 0x26
            for isSync in [false,true] {
                let units = [Data([2,1,2]),Data([isSync ? key : 2,9,9]),Data(repeating:3,count:231_024)]
                let source = VideoUnits.lengthPrefixed(units)
                let header = Data(repeating: 32,count: 320)
                let block = try makeFragments(source, cuts:[1,2,5,9,13,16,19])
                #expect(!CMBlockBufferIsRangeContiguous(block,atOffset:0,length:source.count))
                var requests = 0
                let output = try VideoUnits.annexPayload(block,codec:codec) {
                    requests += 1
                    return header
                }
                var expected = isSync ? header : Data()
                for unit in units {
                    expected.append(contentsOf:[0,0,0,1])
                    expected.append(unit)
                }
                #expect(output.key == isSync && requests == (isSync ? 1 : 0))
                #expect(output.payload == expected)
                var actual = Data(count:source.count)
                let status = actual.withUnsafeMutableBytes { raw in
                    CMBlockBufferCopyDataBytes(block,atOffset:0,dataLength:raw.count,destination:raw.baseAddress!)
                }
                #expect(status == noErr && actual == source)
            }
        }
    }

    @Test func senderCapsNALCountAndTotalSizeIncludingParameterSets() throws {
        let full = Array(repeating: Data([0x65,2]),count:256)
        let valid = try VideoUnits.decoderBlock(full)
        let single = try VideoUnits.annexPayload(valid,codec:.h264) { Data() }
        #expect(single.key && single.payload.count == 256*6)
        let tooMany = try makeFragments(VideoUnits.lengthPrefixed(full+[Data([0x65,3])]))
        #expect(throws: MediaFailure.self) {
            try VideoUnits.annexPayload(tooMany,codec:.h264) { Data() }
        }
        let bad = try makeFragments(Data([0,0,0,1,0x26]))
        #expect(throws: MediaFailure.self) { try VideoUnits.annexPayload(bad,codec:.hevc) { Data() } }
        #expect(throws: MediaFailure.self) { try VideoUnits.annexPayload(valid,codec:.vp8) { Data() } }
        #expect(throws: MediaFailure.self) {
            try VideoUnits.annexPayload(valid,codec:.h264) { Data(count: 8_388_608) }
        }
    }

    private func makeFragments(_ data:Data,cuts:[Int]=[]) throws -> CMBlockBuffer {
        var block: CMBlockBuffer?
        let result = CMBlockBufferCreateEmpty(allocator:nil, capacity:UInt32(cuts.count+1),
                                              flags:0,blockBufferOut:&block)
        try #require(result == noErr)
        let buffer = try #require(block)
        var previous = 0
        for end in cuts + [data.count] {
            let count = end - previous
            let status = CMBlockBufferAppendMemoryBlock(buffer,memoryBlock:nil,length:count,
                blockAllocator:kCFAllocatorDefault, customBlockSource:nil, offsetToData:0, dataLength:count,
                flags:kCMBlockBufferAssureMemoryNowFlag)
            try #require(status == noErr)
            previous = end
        }
        let rc = data.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(with:bytes.baseAddress!,blockBuffer:buffer,
                offsetIntoDestination:0,dataLength:data.count)
        }
        try #require(rc == noErr)
        return buffer
    }
}

extension LiveMediaTests {
    @Test func transientEncoderLossRetriesOnlyOnceWithoutHidingOtherFailures() throws {
        for status in [kVTInvalidSessionErr, kVTSessionMalfunctionErr, kVTVideoEncoderMalfunctionErr,
                       kVTVideoEncoderNotAvailableNowErr] {
            var attempts = [Bool]()
            let completed = try FrameEncoder.recoveringSession { rebuild in
                attempts.append(rebuild)
                guard rebuild else { throw MediaFailure.codec("interrupted", status) }
                return 7
            }
            #expect(completed == 7 && attempts == [false, true])
        }
        var noImage = [Bool]()
        let recovered = try FrameEncoder.recoveringSession { fresh in
            noImage.append(fresh)
            guard fresh else { throw MediaFailure.needsKeyframe }
            return true
        }
        #expect(recovered && noImage == [false, true])
        for (code, limit) in [(kVTVideoEncoderAuthorizationErr, 1), (kVTParameterErr, 1),
                              (kVTVideoEncoderMalfunctionErr, 2)] {
            var calls = 0
            do {
                try FrameEncoder.recoveringSession { _ -> Void in
                    calls += 1
                    throw MediaFailure.codec("persistent", code)
                }
                Issue.record("Persistent failure was ignored")
            } catch MediaFailure.codec(_, let actual) {
                #expect(actual == code && calls == limit)
            }
        }
    }

    @Test(arguments: [MovieCodec.h264, .hevc])
    func referenceFailurePausesPredictedFramesUntilARealSyncPicture(_ codec: MovieCodec) throws {
        let engine = try FrameEncoder(width: 320, height: 180, fps: 60, kbps: 1500, codec: codec)
        let chart = CalibrationBoard(dimensions: .init(width: 320, height: 180))
        let decoder = FrameDecoder(nativeOutput: true)
        func make(_ i: Int, force: Bool = false) throws -> DeskPacket {
            let image = try engine.buffer()
            try chart.paint(image, time: Double(i) / 60)
            return try engine.compress(image, pts: Int64(i * 1000 / 60), forceKeyframe: force)
        }
        _ = try decoder.loopback(make(0))
        for (i, code) in [kVTVideoDecoderReferenceMissingErr, kVTVideoDecoderBadDataErr,
                          kVTInvalidSessionErr, kVTVideoDecoderRemovedErr].enumerated() {
            do {
                _ = try decoder.decoding(sync: false) { throw MediaFailure.codec("lost", code) }
                Issue.record("Missing decoder reference was ignored")
            } catch MediaFailure.needsKeyframe {}
            #expect(decoder.hardware == nil)
            let next = try make(i * 2 + 1)
            guard case .video(_, _, _, false, _) = next else { throw MediaFailure.malformedVideo }
            do {
                _ = try decoder.loopback(next)
                Issue.record("Predicted picture used a discarded reference")
            } catch MediaFailure.needsKeyframe {}
            let repaired = try decoder.loopback(make(i * 2 + 2, force: true))
            #expect(CVPixelBufferGetWidth(repaired.pixel) == 320)
        }
        for code in [kVTVideoDecoderBadDataErr, kVTVideoDecoderReferenceMissingErr,
                     kVTVideoDecoderUnsupportedDataFormatErr, kVTVideoDecoderAuthorizationErr] {
            do {
                _ = try decoder.decoding(sync: true) { throw MediaFailure.codec("invalid", code) }
                Issue.record("Invalid sync picture accepted")
            } catch MediaFailure.codec(_, let actual) {
                #expect(actual == code)
            }
        }
    }
}
