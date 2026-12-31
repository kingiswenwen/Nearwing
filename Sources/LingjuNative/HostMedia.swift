import AppKit
import ColorSync
@preconcurrency import ScreenCaptureKit

enum HostResolution: String, CaseIterable, Codable, Sendable {
    case automatic, p720, p1080, p1440, native
    var title: String {
        switch self {
        case .automatic: "自动"
        case .p720: "最高 720p"
        case .p1080: "最高 1080p"
        case .p1440: "最高 1440p"
        case .native: "原始像素（最高 4K）"
        }
    }
}

struct HostDisplay: Equatable, Sendable {
    let id: CGDirectDisplayID
    let uuid: String
    let name: String
    let bounds: CGRect
    let pixels: CGSize

    @MainActor static func available() -> [Self] {
        NSScreen.screens.compactMap { screen in
            guard let value = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let id = value.uint32Value
            guard let uid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                let uuid = CFUUIDCreateString(nil, uid) as String?
            else { return nil }
            let bounds = CGDisplayBounds(id)
            let size = screen.convertRectToBacking(screen.frame).size
            guard !bounds.isEmpty, size.width >= 2, size.height >= 2 else { return nil }
            return Self(id: id, uuid: uuid, name: screen.localizedName, bounds: bounds, pixels: size)
        }
    }

    func output(_ limit: HostResolution, quality: ClientSettings.Quality) throws -> CGSize {
        let height: CGFloat
        switch limit {
        case .automatic:
            switch quality {
            case .sharp: height = 2160
            case .balanced: height = 1440
            case .smooth: height = 1080
            case .economy: height = 720
            }
        case .p720: height = 720
        case .p1080: height = 1080
        case .p1440: height = 1440
        case .native: height = 2160
        }
        guard pixels.width.isFinite && pixels.height.isFinite, min(pixels.width, pixels.height) >= 2
        else { throw HostIssue.displayUnavailable }
        let long = max(pixels.width, pixels.height)
        let short = min(pixels.width, pixels.height)
        let ratio = min(1, height / short, height * 16 / 9 / long)
        let w = floor(pixels.width * ratio / 2) * 2
        let h = floor(pixels.height * ratio / 2) * 2
        guard w >= 2 && h >= 2 else { throw HostIssue.displayUnavailable }
        return CGSize(width: w, height: h)
    }

    func map(x: Int, y: Int, grant: HostGrant) -> CGPoint? {
        guard (0..<grant.width).contains(x), (0..<grant.height).contains(y), !bounds.isEmpty else { return nil }
        return CGPoint(
            x: bounds.minX + CGFloat(x) * bounds.width / CGFloat(grant.width),
            y: bounds.minY + CGFloat(y) * bounds.height / CGFloat(grant.height))
    }
}

/// Start with one approved display. Sound always needs a separate explicit grant.
@MainActor
protocol HostCapture: AnyObject {
    func begin(screen: HostDisplay, grant: HostGrant) async throws
    func take(refresh: Bool) -> FinishedImage?
    func pausePictures(_ paused: Bool)
    var pendingImage: Bool { get }
    var initialPixelFormat: OSType? { get }
    func watchFrames(_ handler: @escaping @Sendable () -> Void) -> Bool
    func startSound() async throws
    func stopSound()
    func takeSound() -> [Data]
    var soundFailed: Bool { get }
    func stop()
    var failed: Bool { get }
}

extension HostCapture {
    // Pull sources have no mailbox. Preserve their sampling contract.
    var pendingImage: Bool { true }
    var initialPixelFormat: OSType? { nil }
    func watchFrames(_ handler: @escaping @Sendable () -> Void) -> Bool { false }
    func startSound() async throws { throw AudioIssue.unavailable }
    func stopSound() {}
    func takeSound() -> [Data] { [] }
    var soundFailed: Bool { false }
}

@MainActor
final class MacDisplayCapture: NSObject, HostCapture, SCStreamDelegate {
    private let output = CaptureOutput()
    private var stream: SCStream?
    private var packed = false
    var initialPixelFormat: OSType? { kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange }
    private var sound: SharedSystemOutput?
    private var permitted: HostGrant?
    var soundFailed: Bool { sound?.pending.failed == true }
    private var stopped = false
    private(set) var failed = false

    var manualScreen = false
    var temporaryStandby = false
    var selectedFilter: SCContentFilter?
    var selectionStopped: (() -> Void)?
    func begin(screen: HostDisplay, grant: HostGrant) async throws {
        guard !stopped, stream == nil, !Task.isCancelled else { throw HostIssue.interrupted }
        do {
            if let filter = selectedFilter {
                selectedFilter = nil
                guard #available(macOS 15.2, *), manualScreen, grant.offer.automatic == temporaryStandby,
                      filter.style == .display, filter.includedDisplays.map(\.displayID) == [screen.id],
                      HostDisplay.available().contains(screen) else { throw HostIssue.noScreenAccess }
                // The picker supplied this exact filter. Do not rebuild it
                // from an ID, enumerate other content or broaden on failure.
                try await start(filter, grant)
                return
            }
            guard !temporaryStandby, CGPreflightScreenCaptureAccess() || (manualScreen && !grant.offer.automatic)
            else { throw HostIssue.noScreenAccess }
            try await beginAuthorized(screen: screen, grant: grant)
        } catch let error as SCStreamError where error.code == .userDeclined {
            throw HostIssue.noScreenAccess
        }
    }

    private func beginAuthorized(screen: HostDisplay, grant: HostGrant) async throws {
        // Always re-enumerate after local approval. A preflight or previous
        // display list cannot itself authorize a stream.
        let available = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !stopped, !Task.isCancelled,
            let display = available.displays.first(where: { $0.displayID == screen.id }),
            HostDisplay.available().contains(screen)
        else { throw HostIssue.displayUnavailable }
        // Prevent settings, inbound prompts and remote viewer windows feeding back.
        let ownApp = available.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: ownApp, exceptingWindows: [])
        do {
            try await start(filter, grant)
        } catch {
            // Only retry an unsupported or failed stream start, using the same
            // approved display and exclusion filter. Never retry a denial.
            guard !stopped, !Task.isCancelled, Self.canRetryPacked(error), CGPreflightScreenCaptureAccess(),
                HostDisplay.available().contains(screen)
            else { throw error }
            packed = true
            failed = false
            _ = output.frames.take()
            try await start(filter, grant)
        }
    }

    static func canRetryPacked(_ error: Error) -> Bool {
        guard let capture = error as? SCStreamError else { return false }
        if #available(macOS 27.0, *), capture.code == .notSupported { return true }
        return capture.code == .failedToStart
    }

    private func start(_ filter: SCContentFilter, _ grant: HostGrant) async throws {
        // Use the original approved filter for both outputs. Start silently,
        // even when both sides have granted audio. Only the first successful
        // frame receipt may trigger startSound() on this stream.
        permitted = grant.audio && grant.offer.audio ? grant : nil
        let config = Self.configuration(grant, sound: false, packed: packed)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(
            output, type: .screen,
            sampleHandlerQueue: DispatchQueue(label: "Lingju.sharing.capture", qos: VideoWork.priority(fps: grant.offer.fps)))
        self.stream = stream
        do {
            try await stream.startCapture()
            guard !stopped, !Task.isCancelled else {
                try? await stream.stopCapture()
                throw CancellationError()
            }
        } catch {
            if self.stream === stream { self.stream = nil }
            try? stream.removeStreamOutput(output, type: .screen)
            throw error
        }
    }

    static func configuration(_ grant: HostGrant, sound: Bool, packed: Bool = false) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = grant.width
        config.height = grant.height
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.queueDepth = 3
        config.pixelFormat = packed ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        if !packed {
            config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            config.colorSpaceName = CGColorSpace.itur_709
        }
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(grant.offer.fps))
        config.showsCursor = true
        config.capturesAudio = sound && grant.audio && grant.offer.audio
        if #available(macOS 15.0, *) { config.captureMicrophone = false }
        config.excludesCurrentProcessAudio = true
        if config.capturesAudio {
            config.sampleRate = 48000
            config.channelCount = 2
        }
        return config
    }

    func startSound() async throws {
        guard let grant = permitted, let stream, !stopped, !Task.isCancelled, sound == nil else {
            throw AudioIssue.unavailable
        }
        let audio = try SharedSystemOutput(encoder: SystemOpusEncoder())
        try stream.addStreamOutput(
            audio, type: .audio,
            sampleHandlerQueue: DispatchQueue(label: "Lingju.sharing.system-sound", qos: .userInitiated))
        sound = audio
        try await stream.updateConfiguration(Self.configuration(grant, sound: true, packed: packed))
        guard !stopped, sound === audio, !Task.isCancelled else {
            if !stopped {
                stream.updateConfiguration(
                    Self.configuration(grant, sound: false, packed: packed), completionHandler: nil)
            }
            throw CancellationError()
        }
    }
    func takeSound() -> [Data] { sound?.pending.take() ?? [] }
    func stopSound() {
        let grant = permitted
        permitted = nil
        guard let audio = sound else { return }
        sound = nil
        audio.pending.stop()
        if let stream {
            try? stream.removeStreamOutput(audio, type: .audio)
            if let grant, !stopped {
                stream.updateConfiguration(
                    Self.configuration(grant, sound: false, packed: packed), completionHandler: nil)
            }
        }
    }
    func watchFrames(_ handler: @escaping @Sendable () -> Void) -> Bool {
        output.frames.watch(handler)
        return true
    }
    var pendingImage: Bool { output.frames.hasPicture }
    func take(refresh: Bool) -> FinishedImage? { output.frames.takeForSharing(refresh: refresh) }
    func pausePictures(_ paused: Bool) { output.frames.pauseForPrompt(paused) }

    func stop() {
        guard !stopped else { return }
        stopped = true
        selectionStopped = nil
        selectedFilter = nil
        stopSound()
        output.frames.stop()
        stream?.stopCapture(completionHandler: { _ in })
        stream = nil
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let identifier = ObjectIdentifier(stream)
        Task { @MainActor [weak self] in
            guard let self, let current = self.stream, ObjectIdentifier(current) == identifier else { return }
            self.failed = true
            self.selectionStopped?()
        }
    }
}

/// Anchor short timer or encoder slips to the original cadence. Recover at
/// most half a period on the next frame. A missed period starts a fresh grid.
struct HostFramePacer {
    let period: Duration
    private(set) var next: ContinuousClock.Instant?
    private var previous: ContinuousClock.Instant?
    private var sourceClock = false
    init(fps: Int) { period = .nanoseconds(1_000_000_000 / Int64(min(120, max(1, fps)))) }
    // ScreenCaptureKit already applies minimumFrameInterval. Let a callback
    // wake us up to one slot early without moving the grid forward.
    // Keep at least half a period between consecutive encoding starts.
    // Even if callbacks arrive in a burst, the average rate stays bounded.
    func deadline(eventDriven: Bool) -> ContinuousClock.Instant? {
        guard eventDriven, let next, let previous else { return next }
        let credit = sourceClock ? period : period / 2
        return max(next.advanced(by: credit * -1), previous.advanced(by: period / 2))
    }
    mutating func accepted(at instant: ContinuousClock.Instant, arrivedAt: ContinuousClock.Instant? = nil) {
        previous = instant
        let credit = sourceClock ? period : period / 2
        sourceClock = arrivedAt != nil
        guard let scheduled = next, instant >= scheduled.advanced(by: credit * -1),
            scheduled.duration(to: instant) < period
        else {
            // A slow first read must not add the same delay to every future
            // callback. Ignore a stale surface reused only for a refresh.
            let start: ContinuousClock.Instant
            if let ready = arrivedAt, ready <= instant, ready.duration(to: instant) < period {
                start = ready
            } else {
                start = instant
            }
            next = start.advanced(by: period)
            return
        }
        let ideal = scheduled.advanced(by: period)
        next = arrivedAt == nil ? max(ideal, instant.advanced(by: period / 2)) : ideal
    }
}

protocol HostVideoEncoding: Actor {
    func prepare(layout: OSType?, quality: ClientSettings.Quality) throws
    func encode(_ image: FinishedImage, pts: Int64, refresh: Bool, quality: ClientSettings.Quality) async throws
        -> DeskPacket
}

/// A very large sync frame or scene cut can dominate a narrow relay even
/// with sensible average bitrate. A fresh encoder has no accumulated rate
/// credit. Reconsider one unusually large unsent frame at most every 5 s.
struct RelayBurstGuard {
    private var lastAttempt: Int64?
    private let threshold: Int?

    init(direct: Bool, kbps: Int) {
        // 400 ms worth of the selected video budget. Ignore small bursts.
        threshold = !direct && kbps > 0 ? max(32 * 1024, min(kbps, Int(Int32.max)) * 50) : nil
    }

    mutating func reserve(size: Int, at pts: Int64) -> Bool {
        guard let threshold, size > threshold, pts >= 0,
            lastAttempt.map({ pts >= $0 && pts - $0 >= 5000 }) ?? true
        else { return false }
        lastAttempt = pts
        return true
    }
}

/// Keep one encoder per active grant. Resetting it forces the next frame to
/// include decoding parameters. No decompressor runs on the sharing side.
actor HostEncoder: HostVideoEncoding {
    // VideoToolbox completion may block. Isolate each active encoder from
    // Swift's cooperative pool without creating another worker in standby.
    private nonisolated let lane: DispatchSerialQueue
    nonisolated var unownedExecutor: UnownedSerialExecutor { lane.asUnownedSerialExecutor() }
    private var encoder: FrameEncoder?
    private let grant: HostGrant
    private let maxKbps: Int
    private let h264LowLatency: Bool
    private let tuning: EncodingTuning
    private var lastQuality: ClientSettings.Quality?
    private var burstGuard: RelayBurstGuard

    init(
        grant: HostGrant, maxKbps: Int, qualityPreference: ClientSettings.Quality = .balanced,
        h264LowLatency: Bool = true
    ) {
        lane = DispatchSerialQueue(
            label: "Lingju.video.encode", qos: VideoWork.priority(fps: grant.offer.fps), autoreleaseFrequency: .workItem)
        self.h264LowLatency = h264LowLatency
        self.grant = grant
        self.maxKbps = maxKbps
        self.burstGuard = RelayBurstGuard(direct: grant.offer.direct, kbps: maxKbps)
        self.tuning = .choice(grant.offer.codec, quality: qualityPreference)
    }

    static func bitrate(width: Int, height: Int, fps: Int, quality: ClientSettings.Quality, limit: Int) -> Int {
        let multiplier: Double
        switch quality {
        case .sharp: multiplier = 0.17
        case .balanced: multiplier = 0.11
        case .smooth: multiplier = 0.07
        case .economy: multiplier = 0.045
        }
        let requested = max(
            400, Int(Double(width * height * fps) * multiplier / 1000))
        return limit > 0 ? min(requested, limit) : requested
    }

    // Prepare in parallel with approved stream startup. Re-check the first
    // actual pixel format: ScreenCaptureKit may have fallen back to BGRA.
    func prepare(layout: OSType?, quality: ClientSettings.Quality) throws {
        guard let layout else { return }
        if encoder?.pixelFormat != layout || lastQuality != quality { encoder = nil }
        if encoder == nil {
            let rate = Self.bitrate(
                width: grant.width, height: grant.height, fps: grant.offer.fps, quality: quality, limit: maxKbps)
            encoder = try FrameEncoder(
                width: grant.width, height: grant.height, fps: grant.offer.fps, kbps: rate,
                codec: grant.offer.codec, tuning: quality == .sharp ? .standard : tuning, pixelFormat: layout,
                h264LowLatency: h264LowLatency, limitedRelay: !grant.offer.direct && maxKbps > 0)
            lastQuality = quality
        }
    }

    func encode(_ image: FinishedImage, pts: Int64, refresh: Bool, quality: ClientSettings.Quality) throws
        -> DeskPacket
    {
        try autoreleasepool {
            let layout = CVPixelBufferGetPixelFormatType(image.pixel)
            var fresh = encoder?.pixelFormat != layout || lastQuality != quality
            try prepare(layout: layout, quality: quality)
            let packet = try FrameEncoder.recoveringSession { rebuild in
                if rebuild {
                    fresh = true
                    encoder = nil
                    try prepare(layout: layout, quality: quality)
                }
                guard let encoder else { throw MediaFailure.invalidPacket }
                let encoded = try encoder.compress(image.pixel, pts: pts, forceKeyframe: refresh || rebuild)
                if rebuild || refresh {
                    guard case .video(_, _, _, true, _) = encoded else { throw MediaFailure.needsKeyframe }
                }
                return encoded
            }
            guard case .video(let codec, _, let time, let sync, let data) = packet else {
                throw MediaFailure.invalidPacket
            }
            if !fresh && !refresh && burstGuard.reserve(size: data.count, at: pts) {
                // Release the old hardware session before preparing another.
                // No dependent frame has been dropped on the wire: only a
                // fully independent replacement is allowed to supersede it.
                encoder = nil
                do {
                    try prepare(layout: layout, quality: quality)
                    if let encoder,
                        case .video(let replacement, _, let stamp, true, let bytes) =
                            try encoder.compress(image.pixel, pts: pts, forceKeyframe: true),
                        replacement == codec, stamp == time, !bytes.isEmpty, bytes.count < data.count {
                        return .video(codec: codec, display: Int32(grant.index), pts: stamp, key: true, data: bytes)
                    }
                } catch {
                    // The original packet is still valid for the receiver.
                }
                // If this attempt failed the next session starts with a key,
                // never a prediction from a replacement the viewer did not get.
                encoder = nil
            }
            return .video(codec: codec, display: Int32(grant.index), pts: time, key: sync, data: data)
        }
    }
}

extension HostOptions {
    var displayIDs: [String] { (displayUUID.map { [$0] } ?? []) + (additionalDisplays ?? []) }

    func validateDisplays() throws {
        let identifiers = displayIDs
        guard identifiers.count <= 32, displayUUID != nil || identifiers.isEmpty,
            allowsDesktop || identifiers.isEmpty,
            Set(identifiers.compactMap(UUID.init(uuidString:))).count == identifiers.count
        else { throw HostIssue.invalidIdentity }
    }

    /// Persist an explicit allow-list, never "all current and future screens".
    func screens(in available: [HostDisplay]) throws -> [HostDisplay] {
        try validateDisplays()
        guard allowsDesktop else { return [] }
        guard let first = available.first else { throw HostIssue.displayUnavailable }
        if displayIDs.isEmpty { return [first] }
        return try displayIDs.map { id in
            let matches = available.filter { $0.uuid == id }
            guard matches.count == 1, let screen = matches.first else { throw HostIssue.displayUnavailable }
            return screen
        }
    }
}
