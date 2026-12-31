@preconcurrency import AVFAudio
import AppKit
import CryptoKit
import Darwin
import VideoToolbox

// This file belongs exclusively to the offline test executable. The release
// app has neither a test role nor a way to bypass macOS access settings.
private final class BridgeVault: HostSecrets {
    var entries = [String: Data]()
    // Mimic the independent storage and fresh copies returned by SecItem.
    // Sharing the caller's Data can mask an issue-time key mismatch.
    func load(_ key: String, interactive: Bool) throws -> Data? {
        entries[key]?.withUnsafeBytes { Data($0) }
    }
    func save(_ value: Data, key: String) throws {
        entries[key] = value.withUnsafeBytes { Data($0) }
    }
    func remove(_ key: String) throws { entries.removeValue(forKey: key) }
}

@MainActor
private final class BridgeChannel: HostTransport {
    let reader = HostReader(file: .standardInput, fps: captureRate)
    var frames = 0
    var memory = FootprintTrace(role: "host")
    var sentCadence = PictureCadence(stage: "sent")
    let timing: FrameIntervals
    var visitsEnded = 0
    var disconnected: Bool { visitsEnded > 0 }
    var savedDigests = [String?]()
    var clipboardOff = false
    var soundBatches = 0
    var muted = false
    var failed = false

    init(_ settings: ClientSettings, _ record: HostRecord, timing: FrameIntervals) throws {
        self.timing = timing
        var bytes = try HostBootstrap(settings: settings, record: record).initialFrame(record)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        try FileHandle.standardOutput.write(contentsOf: bytes)
        memory.sample(0)
    }
    func next() async throws -> HostNotice {
        let event = try await reader.next()
        if event.kind == .sent {
            frames += 1
            timing.ack(frames)
            sentCadence.observe(frames)
            memory.sample(frames)
        }
        if event.kind == .audioSent { soundBatches += 1 }
        if event.kind == .audioOff { muted = true }
        if event.kind == .fileDone { savedDigests.append(event.sha256) }
        if event.kind == .clipboardOff { clipboardOff = true }
        if event.kind == .ended { visitsEnded += 1 }
        return event
    }
    func send(_ data: Data) {
        do { try FileHandle.standardOutput.write(contentsOf: data) } catch { failed = true }
    }
    func sendVideo(_ parts: VideoParts) {
        timing.writing(parts)
        do { try parts.write(to: .standardOutput) } catch { failed = true }
    }
    func stop() {}
}

private let recoverReference = CommandLine.arguments.dropFirst(2).first == "repair60"
private let frameCount =
    recoverReference
    ? 2
    : min(
    18_000, max(2, Int(ProcessInfo.processInfo.environment["LINGJU_HOST_FRAMES"] ?? "") ?? 2))
private let keyTrace = ProcessInfo.processInfo.environment["LINGJU_KEY_TRACE"] == "1"
private let automatic60 = CommandLine.arguments.dropFirst(2).first == "auto60"
private let captureRate =
    (automatic60 || recoverReference)
    ? 60 :
    frameCount > 2 ? (Int(ProcessInfo.processInfo.environment["LINGJU_HOST_FPS"] ?? "30") ?? 30) : 30
private let captureWidth =
    (automatic60 || recoverReference)
    ? 1920
    :
    frameCount > 2 ? (Int(ProcessInfo.processInfo.environment["LINGJU_HOST_WIDTH"] ?? "1280") ?? 1280) : 640
private let independentDisplay =
    frameCount > 2 && ProcessInfo.processInfo.environment["LINGJU_DISPLAY_CLOCK"] == "1"
private let size = CGSize(width: captureWidth, height: captureWidth * 9 / 16)

/// Sample paired timestamps from the two test processes on their common
/// monotonic clock. Only the low 32 bits of microseconds leave each process.
/// No change to the video protocol, media bytes, identities or release app.
private struct PictureTimes {
    private var times = [UInt32]()
    mutating func observe(_ index: Int, at time: Double, stage: String) {
        guard frameCount >= 301 else { return }
        if index.isMultiple(of: 13) { times.append(UInt32(truncatingIfNeeded: UInt64(time * 1_000_000))) }
        guard index == frameCount else { return }
        let body = times.map(String.init).joined(separator: " ")
        FileHandle.standardError.write(Data("timing \(stage) \(body)\n".utf8))
    }
}

/// Report actual arrival intervals. These are not input-to-display timings.
private struct PictureCadence {
    var stage = "received"
    var times = PictureTimes()
    var last: Double?
    var samples = [Double]()
    mutating func observe(_ count: Int) {
        guard frameCount > 2 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if stage == "received" { times.observe(count, at: now, stage: "shown") }
        if let last {
            let gap = (now - last) * 1000
            samples.append(gap)
            if gap >= 50 {
                let entry = String(format: "slow %@ frame=%d interval=%.2fms\n", stage, count, gap)
                FileHandle.standardError.write(Data(entry.utf8))
            }
        }
        last = now
        guard count == frameCount, !samples.isEmpty else { return }
        let span = min(samples.count, captureRate * 5)
        var window = samples.prefix(span).reduce(0, +)
        var worstWindow = window
        for i in span..<samples.count {
            window += samples[i] - samples[i - span]
            worstWindow = max(worstWindow, window)
        }
        if keyTrace && stage == "received" {
            let list = samples.indices.filter { samples[$0] >= 2000 / Double(captureRate) }.map { String($0 + 2) }
                .joined(separator: ",")
            FileHandle.standardError.write(Data("longFrames \(list)\n".utf8))
        }
        samples.sort()
        let average = samples.reduce(0, +) / Double(samples.count)
        let line = String(
            format: "native %@ %d×%d target=%d measured=%.2f fps interval p50=%.2fms p95=%.2fms max=%.2fms\n",
            stage, captureWidth, captureWidth * 9 / 16, captureRate, 1000 / average,
            samples[(samples.count - 1) / 2],
            samples[Int(ceil(Double(samples.count) * 0.95)) - 1], samples.last ?? 0)
        FileHandle.standardError.write(Data(line.utf8))
        let p99 = samples[Int(ceil(Double(samples.count) * 0.99)) - 1]
        let slow = samples.filter { $0 >= 1000.0 * 2 / Double(captureRate) }.count
        let severe = samples.filter { $0 >= 50 }.count
        let stalls = samples.filter { $0 >= 100 }.count
        let cut = String(
            format: "cadence %@ intervals=%d p99=%.2fms double=%d over50=%d over100=%d\n", stage, samples.count,
            p99, slow, severe, stalls)
        FileHandle.standardError.write(Data(cut.utf8))
        let worst = String(
            format: "window %@ frames=%d lowest=%.2f fps\n", stage, span, 1000 * Double(span) / worstWindow)
        FileHandle.standardError.write(Data(worst.utf8))
    }
}
/// At most one scheduled or encoded picture plus one raw preparation.
/// Blocking the sender must not change which timestamps a receipt belongs to.
/// Wall times may overlap. They include scheduling and aren't GPU timings.
@MainActor private final class FrameIntervals {
    private var previous = 0.0
    private var times = PictureTimes()
    private var start = 0.0
    private var prepared: [(start: Double, pixels: Double)] = []
    private var sending: (start: Double, pixels: Double, submit: Double)?
    private var invalid = false
    private var overlap = 0
    private var cost = [[Double]](repeating: [], count: 4)
    private var longest = 0.0
    private var worst = ""
    func begin(at time: Double = ProcessInfo.processInfo.systemUptime) { start = time }
    func generated(at time: Double = ProcessInfo.processInfo.systemUptime) {
        guard frameCount > 2 else { return }
        guard prepared.count + (sending == nil ? 0 : 1) < 2 else {
            invalid = true
            return
        }
        prepared.append((start, time))
    }
    private var keySizes = [Int]()
    private var wireBytes = 0
    private var maxWireBytes = 0
    func writing(_ data: VideoParts) {
        guard frameCount > 2 else { return }
        let payload = data.count - 13
        guard payload > 0 else {
            invalid = true
            return
        }
        wireBytes += payload
        maxWireBytes = max(maxWireBytes, payload)
        if keyTrace {
            guard let packet = try? DeskPacket.unpack(data.joined().dropFirst(13)).first,
                case .video(_, _, _, let sync, let payload) = packet
            else {
                invalid = true
                return
            }
            keySizes.append(sync ? payload.count : 0)
        }
        guard sending == nil, !prepared.isEmpty else {
            invalid = true
            return
        }
        let stage = prepared.removeFirst()
        sending = (stage.start, stage.pixels, ProcessInfo.processInfo.systemUptime)
    }
    private func line(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
    func ack(_ index: Int) {
        guard frameCount > 2 else { return }
        let end = ProcessInfo.processInfo.systemUptime
        defer { previous = end }
        guard let (start, pixels, submit) = sending else {
            invalid = true
            return
        }
        sending = nil
        times.observe(index, at: pixels, stage: "ready")
        guard previous > 0 else { return }
        if start < previous { overlap += 1 }
        let stages = [max(0, start - previous), pixels - start, submit - pixels, end - submit].map { $0 * 1000 }
        for i in stages.indices { cost[i].append(stages[i]) }
        let total = (end - previous) * 1000
        if total > longest || total >= 50 {
            let description = String(
                format: "frame=%d gap=%.2f wake=%.2f draw=%.2f encodeToIPC=%.2f untilAck=%.2f ms", index, total,
                stages[0], stages[1], stages[2], stages[3])
            if total > longest {
                worst = description
                longest = total
            }
            if total >= 50 { line("slow stages " + description) }
        }
        if index == frameCount {
            line("video wireBytes=\(wireBytes) maxWireBytes=\(maxWireBytes)")
            if keyTrace {
                let entries = keySizes.indices.filter { keySizes[$0] > 0 }.map { "\($0+1):\(keySizes[$0])" }.joined(
                    separator: ",")
                line("keyFrames " + entries)
            }
            let q = cost.map { $0.sorted()[Int(ceil(Double($0.count) * 0.95)) - 1] }
            line(
                String(
                    format: "stage p95 wake=%.2f draw=%.2f encodeToIPC=%.2f untilAck=%.2f ms", q[0], q[1], q[2],
                    q[3]))
            line("largest stages " + worst)
            line("preparation overlapped prior delivery frames=\(overlap)")
        }
    }
    var complete: Bool {
        guard frameCount > 2 else { return true }
        return !invalid && prepared.isEmpty && sending == nil
            && cost.allSatisfy { $0.count == frameCount - 1 && $0.allSatisfy({ $0 >= 0 }) }
    }
}
private struct FootprintTrace {
    let role: String
    var peak = 0.0
    var since = ProcessInfo.processInfo.systemUptime
    mutating func sample(_ n: Int) {
        guard frameCount > 2, n <= 0 || n == frameCount || n.isMultiple(of: 30) else { return }
        var task = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: task) / MemoryLayout<integer_t>.size)
        let rc = withUnsafeMutablePointer(to: &task) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard rc == KERN_SUCCESS else { return }
        let mb = Double(task.phys_footprint) / 1_048_576
        peak = max(mb, peak)
        if n <= 0 || n == frameCount || n.isMultiple(of: 150) {
            let line = String(
                format: "native %@ frame=%d footprint=%.2fMiB peak=%.2fMiB elapsed=%.2fs\n", role, n, mb, peak,
                ProcessInfo.processInfo.systemUptime - since)
            FileHandle.standardError.write(Data(line.utf8))
        }
    }
}

@MainActor private struct DisplayTrace {
    var first = 0
    var last = 0
    var began = 0.0
    var age = [Double]()
    private(set) var longestSourceGap = 0.0
    private(set) var longestDrawing = 0.0
    private(set) var previousReady = 0.0
    private(set) var sourceStalls = 0
    mutating func consume(_ image: FinishedImage, timing: FrameIntervals) throws {
        guard let values = CVBufferCopyAttachment(image.pixel, "Lingju.fixtureTime" as CFString, nil) as? [Double],
            values.count == 3, Int(values[0]) > last
        else { throw HostIssue.noFrames }
        let gap = last == 0 ? 0 : (values[2] - previousReady) * 1000
        let draw = (values[2] - values[1]) * 1000
        let wait = (ProcessInfo.processInfo.systemUptime - values[2]) * 1000
        guard draw >= 0, gap >= 0, wait >= 0 else { throw HostIssue.noFrames }
        if gap >= 50 {
            // Compare with the corresponding receive interval. A discontinuity
            // may be a slow source, a late consumer, or a superseded picture.
            sourceStalls += 1
            let detail = String(
                format: "source gap selected=%d ready=%.2fms draw=%.2fms mailbox=%.2fms superseded=%d\n",
                age.count + 1, gap, draw, wait, Int(values[0]) - last - 1)
            FileHandle.standardError.write(Data(detail.utf8))
        }
        longestSourceGap = max(longestSourceGap, gap)
        longestDrawing = max(longestDrawing, draw)
        previousReady = values[2]
        last = Int(values[0])
        timing.begin(at: values[1])
        timing.generated(at: values[2])
        if first == 0 {
            first = last
            began = values[2]
        }
        age.append(wait)
        if age.count == frameCount {
            let source = String(
                format: "source timing selectedMax=%.2fms drawMax=%.2fms over50=%d\n",
                longestSourceGap, longestDrawing, sourceStalls)
            FileHandle.standardError.write(Data(source.utf8))
            let produced = last - first + 1
            age.sort()
            let line = String(
                format:
                    "independent produced=%d selected=%d superseded=%d first=%d sourceFPS=%.2f ageP95=%.2fms ageMax=%.2fms\n",
                produced, frameCount, produced - frameCount, first, Double(produced - 1) / (values[2] - began),
                age[Int(ceil(Double(age.count) * 0.95)) - 1], age.last ?? 0)
            FileHandle.standardError.write(Data(line.utf8))
        }
    }
}

@MainActor
private final class BridgeBoard: HostCapture {
    var failed = false
    var starts = 0
    var stopped = false
    var initialPixelFormat: OSType? {
        ProcessInfo.processInfo.environment["LINGJU_HOST_INPUT"] == "bgra"
            ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }
    private var factory: ChartFactory?
    private let latest = LatestImage()
    var pendingImage: Bool { !independentDisplay || latest.hasPicture }
    private var producer: Task<Void, Never>?
    private var clock = DisplayTrace()
    private var made = 0
    private(set) var pulls = 0
    func watchFrames(_ handler: @escaping @Sendable () -> Void) -> Bool {
        if independentDisplay {
            latest.watch(handler)
            return true
        }
        return frameCount == 2 && !recoverReference
    }
    private var generatedCadence = PictureCadence(stage: "generated")
    let timing = FrameIntervals()
    private var packets = [Data]()
    var soundStarts = 0
    var soundEnded = false
    func startSound() async throws {
        soundStarts += 1
        let encoder = try SystemOpusEncoder()
        guard let silence = AVAudioPCMBuffer(pcmFormat: encoder.format, frameCapacity: 960),
            let pcm = silence.floatChannelData
        else { throw AudioIssue.format }
        silence.frameLength = 960
        for n in 0..<2 { pcm[n].initialize(repeating: 0, count: 960) }
        try encoder.append(silence) { packets.append($0) }
    }
    func stopSound() {
        packets = []
        soundEnded = true
    }
    func takeSound() -> [Data] {
        defer { packets = [] }
        return packets
    }
    func begin(screen: HostDisplay, grant: HostGrant) async throws {
        starts += 1
        // Use the actual capture pixel format. The test chart is drawn from
        // scratch for every frame. Include transfer time and staging memory.
        let requested = ProcessInfo.processInfo.environment["LINGJU_HOST_INPUT"] ?? "native"
        guard requested == "native" || requested == "bgra" else { throw HostIssue.noFrames }
        let format =
            requested == "bgra"
            ? kCVPixelFormatType_32BGRA : MacDisplayCapture.configuration(grant, sound: false).pixelFormat
        if !independentDisplay {
            factory = try ChartFactory(width: grant.width, height: grant.height, fps: captureRate, format: format)
            return
        }
        let mailbox = latest
        producer = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let paint: (Int) throws -> CVPixelBuffer
                if ProcessInfo.processInfo.environment["LINGJU_SCROLL"] == "1" {
                    let source = try ScrollingFrames(
                        width: grant.width, height: grant.height, fps: captureRate, format: format)
                    paint = source.paint
                } else {
                    let source = try ChartFactory(
                        width: grant.width, height: grant.height, fps: captureRate, format: format)
                    paint = source.paint
                }
                let period = Duration.nanoseconds(1_000_000_000 / Int64(captureRate))
                var due = ContinuousClock.now
                var n = 0
                while !Task.isCancelled {
                    try await Task.sleep(until: due, tolerance: .microseconds(150), clock: .continuous)
                    try Task.checkCancellation()
                    n += 1
                    try autoreleasepool {
                        let began = ProcessInfo.processInfo.systemUptime
                        let pixel = try paint(n - 1)
                        let ready = ProcessInfo.processInfo.systemUptime
                        CVBufferSetAttachment(
                            pixel, "Lingju.fixtureTime" as CFString, [Double(n), began, ready] as CFArray,
                            .shouldNotPropagate)
                        mailbox.put(pixel)
                    }
                    let now = ContinuousClock.now
                    due = due.advanced(by: period)
                    if now > due.advanced(by: period) { due = now }
                }
            } catch {
                if !Task.isCancelled { await self?.markFailed() }
            }
        }
    }
    private func markFailed() { failed = true }
    func pausePictures(_ paused: Bool) { latest.pauseForPrompt(paused) }
    func take(refresh: Bool) -> FinishedImage? {
        pulls += 1
        guard made < (frameCount == 2 && !recoverReference ? 1 : frameCount) else {
            return refresh ? latest.takeForSharing(refresh: true) : nil
        }
        do {
            let result: FinishedImage
            if independentDisplay {
                guard let current = latest.takeForSharing(refresh: refresh) else { return nil }
                try clock.consume(current, timing: timing)
                result = current
            } else {
                guard let factory else { throw HostIssue.noFrames }
                timing.begin()
                latest.put(try factory.paint(made))
                guard let current = latest.takeForSharing(refresh: false) else { throw HostIssue.noFrames }
                result = current
                timing.generated()
            }
            made += 1
            generatedCadence.observe(made)
            return result
        } catch {
            failed = true
            return nil
        }
    }
    func stop() {
        producer?.cancel()
        producer = nil
        latest.stop()
        factory = nil
        stopped = true
    }
}

@MainActor private final class BridgeSink: HostInputSink {
    var recorded = [HostSystemEvent]()
    func submit(_ events: [HostSystemEvent]) { recorded += events }
}

@MainActor private final class TestBoard: LocalTextBoard, SyncTextBoard {
    private lazy var pasteboard = NSPasteboard.withUniqueName()
    private var board: MacTextBoard { MacTextBoard(pasteboard: pasteboard) }
    private var promised: String?
    var written: String?
    var revision: Int { board.revision }
    var remoteWrites = [String]()
    func release() { pasteboard.releaseGlobally() }
    func read() -> String? { try? board.read() }
    func write(_ value: String) throws {
        try board.write(value)
        written = value
    }
    func readForSync() throws -> SyncRead {
        do { return try board.readForSync() }
        catch TextExchangeIssue.notReady {
            // Reproduce the gap between pbcopy clearing and filling a board.
            // The next poll has to retry without a second change in revision.
            if let promised {
                self.promised = nil
                let current = revision
                guard pasteboard.setString(promised, forType: .string), revision == current else {
                    throw ViewerError.protocolViolation
                }
            }
            throw TextExchangeIssue.notReady
        }
    }
    func writeFromSync(_ value: String) throws -> Int {
        let verifiedRevision = try board.writeFromSync(value)
        guard read()?.utf8.elementsEqual(value.utf8) == true else { throw ViewerError.protocolViolation }
        remoteWrites.append(value)
        return verifiedRevision
    }
    func copy(_ value: String, delayed: Bool = false) {
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        promised = delayed ? value : nil
        if !delayed { precondition(pasteboard.setString(value, forType: .string)) }
    }
}

@MainActor
enum HostBridgeSmoke {
    private static var mode: String { CommandLine.arguments[2] }
    private static var still: Bool {
        frameCount == 2 && ["ask", "password"].contains(mode)
            && ProcessInfo.processInfo.environment["LINGJU_STILL"] == "1"
    }
    private static var checkTyping: Bool { mode == "ask" && frameCount == 2 && !still }
    private static let typing = "nearwing 123 test bookkeeper 001122"
    private static let pairedFiles = [
        "pairedDecline", "pairedExpire", "pairedCancel", "pairedReceiverCancel", "pairedUpload", "pairedDownload"
    ]
    private static var files: Bool { mode == "upload" || mode == "download" || pairedFiles.contains(mode) }
    // Real time in the test children, so neither Rust endpoint can bypass
    // the relay's idle cutoff by advancing a test clock.
    private static var slowDownload: Bool {
        mode == "download" && ProcessInfo.processInfo.environment["NEARWING_SLOW_FILES"] == "1"
    }
    private static var paired: Bool { mode.hasPrefix("paired") }
    private static var sync: Bool { ["syncAsk", "syncUnattended", "paired"].contains(mode) }
    private static var audioDenied: Bool { mode == "audioDeny" || mode == "pairedManual" }
    private static var audio: Bool { sync || audioDenied || ["audio", "audioHost"].contains(mode) }
    private static var hostSendsFirst: Bool { mode == "hostClipboard" || mode == "pairedManual" }
    private static var explicitManual: Bool { mode == "pairedExplicit" }
    private static var clipboard: Bool { sync || mode == "clipboard" || hostSendsFirst || explicitManual }
    private static let manualHost = "被控端 → 控制端\n邻翼🙂\tA\u{301}  "
    private static let manualViewer = "控制端 → 被控端\n第二行🦋\té  "
    private static let manualReceipt = "双向文本已核对"
    // Distinct endpoints and a non-ASCII suffix exercise both boundaries
    // of the 64 KiB payload, including trailing whitespace and a final LF.
    private static func fullText(_ prefix: String) -> String {
        let suffix = "\r\n尾行 👩🏽‍💻 e\u{301}\t  \n"
        return prefix + String(repeating: "x", count: 65_536 - prefix.utf8.count - suffix.utf8.count) + suffix
    }
    private static var fileBytes: Data { Data((0..<419_473).map { UInt8($0 % 251) }) }
    private static var fileDigest: String {
        SHA256.hash(data: fileBytes).map { String(format: "%02x", $0) }.joined()
    }
    private static let fileName = "样本-文档.txt"
    private static let demo = "Only-in-memory-fixture-274"
    private static func check(_ value: Bool, line: Int = #line) throws {
        guard value else {
            FileHandle.standardError.write(Data("Host bridge assertion failed on line \(line)\n".utf8))
            throw ViewerError.protocolViolation
        }
    }
    static func run() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let args = CommandLine.arguments
        let bytes = try Data(contentsOf: URL(fileURLWithPath: "../../Sources/LingjuNative/Resources/Defaults.json"))
        var settings = try ClientSettings.parse(bytes)
        settings.server = .init(idServer: "private.example.test", relayServer: "", publicKey: args[1])
        settings.access.input = true
        let auto = paired || hostSendsFirst || ["password", "upload", "syncUnattended"].contains(mode)
        settings.access.files = files || paired
        settings.access.clipboard = clipboard
        settings.access.autoClipboard = sync || hostSendsFirst || explicitManual
        settings.access.audio = audio
        settings.access.pairedAudio = paired && audio
        try check(
            (10...120).contains(captureRate) && (frameCount == 2 || [1280, 1920, 2560].contains(captureWidth)))
        settings.display.maxFPS = captureRate
        if let option = ProcessInfo.processInfo.environment["LINGJU_SMOOTH_PLAYBACK"] {
            try check(option == "0" || option == "1")
            settings.display.smoothPlayback = option == "1"
        }
        settings.display.codec = automatic60 ? .automatic : (auto ? .h265 : .h264)
        if mode == "issuePair" {
            // The anonymous fixture pipe is the only destination for this
            // temporary in-memory vault. Only the public code goes to the host.
            var info = stat()
            try check(fstat(STDOUT_FILENO, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO)
            let vault = BridgeVault()
            let pair = try ViewerPair(settings, id: args[3], secrets: vault)
            let code = try pair.issue()
            try check(code.utf8.count == 62 && vault.entries.count == 1)
            try check(try pair.issue() == code)
            var snapshot = try JSONEncoder().encode(vault.entries)
            defer { snapshot.resetBytes(in: 0..<snapshot.count) }
            try FileHandle.standardOutput.write(contentsOf: Data(code.utf8))
            try FileHandle.standardOutput.write(contentsOf: snapshot)
        } else if args[3] == "host" {
            try await host(settings, auto: auto)
        } else if files {
            try await fileViewer(settings, auto: auto, id: args[3])
        } else {
            try await viewer(settings, auto: auto, id: args[3])
        }
    }

    private static func host(_ settings: ClientSettings, auto: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HostStore(
            store: .init(file: root.appendingPathComponent("settings.json")), secrets: BridgeVault())
        try store.store.save(settings)
        var record = try HostRecord.create(for: settings, options: HostOptions())
        record.options.input = !files
        if mode == "download" { record.options.mode = .files }
        record.options.exchange = HostExchange(clipboard: clipboard, files: files || paired, audio: audio && !auto)
        if auto { try record.configure(mode: .unattended, secret: demo, confirmation: demo) }
        record.options.exchange?.unattendedAudio = auto && audio
        record.options.exchange?.autoClipboard = sync || hostSendsFirst
        let screen = HostDisplay(
            id: 42, uuid: UUID().uuidString, name: "测试", bounds: .init(x: -640, y: -90, width: 640, height: 360),
            pixels: size)
        let portrait = HostDisplay(
            id: 43, uuid: UUID().uuidString, name: "竖屏", bounds: CGRect(x: 640, y: 25, width: 360, height: 640),
            pixels: CGSize(width: 360, height: 640))
        let excluded = HostDisplay(
            id: 44, uuid: UUID().uuidString, name: "不共享", bounds: CGRect(x: 0, y: 0, width: 100, height: 100),
            pixels: CGSize(width: 100, height: 100))
        if mode == "screens" {
            record.options.displayUUID = screen.uuid
            record.options.additionalDisplays = [portrait.uuid]
        }
        let source = BridgeBoard()
        var sources = [BridgeBoard]()
        let sink = BridgeSink()
        let board = TestBoard()
        defer { if clipboard { board.release() } }
        if sync { board.copy("连接前的内容不能同步") }
        var channel: BridgeChannel?
        var authorizations = 0
        var textAuthorizations = 0
        let env = HostEnvironment(
            displays: { mode == "screens" ? [excluded, portrait, screen] : [screen] },
            screenAccess: { mode != "download" }, inputAccess: { mode != "download" }, authenticate: { authorizations += 1 },
            authenticateText: { textAuthorizations += 1 },
            connect: { config, grant in
                let result = try BridgeChannel(config, grant, timing: source.timing)
                channel = result
                return result
            },
            capture: {
                let board = sources.isEmpty ? source : BridgeBoard()
                sources.append(board)
                return board
            }, input: { sink }, clipboard: board)
        let service = HostCoordinator(storage: store, environment: env)
        if mode == "paired" {
            try store.commit(record, settings: settings)
            try FileHandle.standardOutput.write(contentsOf: Data(record.id.utf8))
            let code = try SharedPipe.readExactly(62, from: .standardInput, onEOF: ViewerError.ended)
            let key = try ViewerPair.parse(String(decoding: code, as: UTF8.self), for: record.id)
            try await service.updateTrust(key, for: record, settings: settings)
            guard let saved = try store.record(for: settings, interactive: false),
                  saved.trustedViewer == key, saved.generation != record.generation, authorizations == 1
            else { throw HostIssue.invalidIdentity }
            record = saved
        }
        service.showFiles = { _ in files || paired }
        service.filesVisible = { true }
        service.sessionVisible = { true }
        let panel = paired ? HostSessionPanel() : nil
        let pasteboard = paired ? NSPasteboard.withUniqueName() : nil
        defer { panel?.close(); pasteboard?.releaseGlobally() }
        if let pasteboard {
            pasteboard.clearContents()
            try check(pasteboard.setString("等待手动取回", forType: .string))
        }
        var notices = 0
        var observedSingleStop = false
        var observedBothStops = false
        service.onChange = { [weak service] in
            if channel?.visitsEnded == 3, let service, let request = service.session {
                panel?.refresh(request, host: service)
            }
            // Observe active grants before disconnect clears both features.
            guard sync, channel?.visitsEnded == 0, let service, let grant = service.active,
                  grant.input else { return }
            let noText = !grant.clipboard && !grant.autoClipboard && !service.syncingClipboard
            if paired ? (!grant.audio && service.syncingClipboard) : (grant.audio && noText) {
                observedSingleStop = true
            }
            if noText && !grant.audio && source.soundEnded { observedBothStops = true }
        }
        service.showSession = { r in
            notices += 1
            let basic = paired && (3...4).contains(notices)
            let manual = paired && notices > 4
            return r.automatic == auto && r.input && r.audio == (audio && !basic && !manual) && r.fps == captureRate
                && r.clipboard == (clipboard && !basic) && r.autoClipboard == (sync && !basic && !manual)
        }
        defer { service.stop() }
        try await service.enable(record: record, settings: settings)
        guard let channel else { throw ViewerError.unavailable }
        if files {
            try await fileHost(mode, service: service, channel: channel, root: root)
            try check(source.starts == 0 && notices == 0 && sink.recorded.isEmpty)
            return
        }
        let initialApprovals = authorizations
        let visits = paired ? 4 : 1
        var accepted = false
        var copied = false
        var manualSent = false
        var manualReplied = false
        var stoppedSync = false
        for _ in 0..<((still ? 3800 : 2000) + frameCount * 30) {
            if !service.running || channel.failed { throw HostIssue.interrupted }
            if !auto && !accepted && service.pending != nil {
                try check(source.starts == 0 && sink.recorded.isEmpty)
                try service.allow(input: true, audio: audio && mode != "audioDeny")
                accepted = true
            }
            if mode == "audioHost" && channel.soundBatches > 0 && service.active?.audio == true { service.mute() }
            if paired && channel.visitsEnded == 3 {
                if service.textAvailable, let panel, let pasteboard {
                    try check(!manualReplied && service.active?.paired == true && !service.syncingClipboard)
                    try await replyFromPanel(panel, host: service, pasteboard: pasteboard)
                    manualReplied = true
                }
            } else if paired && notices > 4 {
                if !manualSent && service.mayExchange && sink.recorded.last == .text("双向测试") {
                    try check(service.active?.paired == true && !service.textAvailable && !service.syncingClipboard)
                    board.copy(manualHost)
                    manualSent = try await service.exchangeText(sending: true, board: board) { _ in false }
                    try check(manualSent && textAuthorizations == 0)
                } else if manualSent && service.textAvailable {
                    try check(board.written == nil && service.mayExchange && !service.syncingClipboard)
                    let received = try await service.exchangeText(sending: false, board: board) { _ in false }
                    try check(received && !service.textAvailable && board.read()?.utf8.elementsEqual(manualViewer.utf8) == true)
                    // Keep the viewer connected until the host has actually
                    // copied and checked the return value in its own board.
                    board.copy(manualReceipt)
                    try check(try await service.exchangeText(sending: true, board: board) { _ in false })
                }
            } else if sync {
                // The entire path uses private AppKit boards and silent Opus.
                // Reply only after the host has received and applied the first
                // copy, and the two sound packets have left the transport.
                if !copied && !board.remoteWrites.isEmpty && channel.soundBatches == 1 {
                    try check(service.syncingClipboard && board.remoteWrites == ["来自控制端的文本"])
                    try check(service.clipboardActivity == .received("来自控制端的文本".utf8.count))
                    board.copy("来自被控端的文本", delayed: true)
                    copied = true
                }
                if paired && service.active?.audio == true && sink.recorded.last == .text("停止声音") {
                    try check(copied && service.syncingClipboard)
                    service.mute()
                    try check(service.syncingClipboard && service.active?.audio == false)
                }
                if auto && !stoppedSync && sink.recorded.last == .text("停止同步") {
                    try check(copied && service.syncingClipboard)
                    service.stopClipboardSync()
                    stoppedSync = true
                }
            } else if hostSendsFirst {
                // Wait for the viewer's first picture and input, never for
                // a clipboard offer from the viewer.
                if !copied && service.mayExchange && sink.recorded.last == .text("双向测试") {
                    try check(!service.textAvailable && !service.syncingClipboard)
                    board.copy(manualHost)
                    try await service.exchangeText(sending: true, board: board) { count in
                        count == manualHost.count
                    }
                    copied = true
                }
            } else if service.textAvailable && clipboard {
                let declined = try await service.exchangeText(sending: false, board: board) { _ in false }
                try check(!declined && service.textAvailable && board.written == nil)
                try check(try await service.exchangeText(sending: false, board: board) { _ in true })
                try check(!service.textAvailable && board.read()?.utf8.elementsEqual(manualViewer.utf8) == true)
                board.copy(manualHost)
                let cancelled = try await service.exchangeText(sending: true, board: board) { _ in false }
                try check(!cancelled)
                try check(try await service.exchangeText(sending: true, board: board) { _ in true })
            }
            if channel.visitsEnded == visits { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        if mode == "screens" {
            try check(sources.count == 3 && sources.allSatisfy { $0.stopped && $0.starts == 1 })
            try check(
                channel.frames == 4 && channel.disconnected
                    && sink.recorded == [
                        .key(code: 55, down: true, flags: 8, repeatKey: false),
                        .key(code: 55, down: false, flags: 0, repeatKey: false),
                        .mouse(mask: 0, point: CGPoint(x: 820, y: 345), flags: 0), .text("已返回")
                    ])
            return
        }
        if audio {
            let denied = mode == "audioDeny"
            try check(
                source.soundStarts == (denied ? 0 : 1) && source.soundEnded
                    && channel.soundBatches == (denied ? 0 : 1) && channel.muted != denied)
        } else {
            try check(source.soundStarts == 0 && channel.soundBatches == 0)
        }
        try check(accepted != auto && notices == 2 * visits && channel.frames >= frameCount * visits)
        try check(channel.visitsEnded == visits && authorizations == initialApprovals)
        if hostSendsFirst {
            try check(copied && textAuthorizations == 1 && board.written == nil && board.remoteWrites.isEmpty)
        }
        if paired {
            try check(service.running && service.registered && service.pending == nil)
            try check(sources.count == visits && sources.allSatisfy { $0.starts == 1 && $0.stopped })
            try check(manualSent && manualReplied && textAuthorizations == 0)
            try check(sources.dropFirst().allSatisfy { $0.soundStarts == 0 })
        }
        if frameCount > 2 {
            try await Task.sleep(for: .milliseconds(500))
            channel.memory.sample(-1)
        }
        try check(source.starts == 1 && source.stopped && service.active == nil && source.timing.complete)
        if still {
            try check(channel.frames == 2 && source.pulls <= 6)
            FileHandle.standardError.write(
                Data(
                    "Stationary host: \(source.pulls) mailbox reads, \(channel.frames) pictures with one explicit refresh.\n"
                        .utf8))
        }
        var expected: [HostSystemEvent] = [
            .key(code: 55, down: true, flags: 8, repeatKey: false),
            .key(code: 55, down: false, flags: 0, repeatKey: false),
            .mouse(mask: 0, point: CGPoint(x: -320, y: 90), flags: 0), .text("双向测试")
        ]
        let basicEvents = expected
        if sync {
            try check(copied && stoppedSync == auto && channel.clipboardOff && !service.syncingClipboard)
            try check(observedSingleStop && observedBothStops)
            try check(board.remoteWrites == ["来自控制端的文本"] && board.written == (paired ? manualViewer : nil))
            if paired { expected.append(.text("停止声音")) }
            if auto { expected.append(.text("停止同步")) }
            expected.append(.text("仍可控制"))
        }
        if checkTyping {
            let start = CGPoint(x: -480, y: 90)
            // RustDesk positions the cursor before each button transition.
            for mask in [0, 9, 1, 10] { expected.append(.mouse(mask: mask, point: start, flags: 0)) }
            expected += typing.map { .text(String($0)) }
            expected += [
                .text("Nearwing B45 test 123"), .text("邻翼🙂连续输入"),
                .key(code: 55, down: true, flags: 8, repeatKey: false),
                .key(code: 0, down: true, flags: 8, repeatKey: false),
                .key(code: 0, down: false, flags: 8, repeatKey: false),
                .key(code: 8, down: true, flags: 8, repeatKey: false),
                .key(code: 8, down: false, flags: 8, repeatKey: false),
                .key(code: 9, down: true, flags: 8, repeatKey: false),
                .key(code: 9, down: false, flags: 8, repeatKey: false),
                .key(code: 55, down: false, flags: 0, repeatKey: false),
                .key(code: 0, down: true, flags: 0, repeatKey: false),
                .key(code: 0, down: true, flags: 0, repeatKey: true),
                .key(code: 0, down: false, flags: 0, repeatKey: false),
                .mouse(mask: 0, point: start, flags: 0), .mouse(mask: 9, point: start, flags: 0),
                .mouse(mask: 1, point: CGPoint(x: -400, y: 90), flags: 0),
                .mouse(mask: 1, point: CGPoint(x: -320, y: 90), flags: 0),
                .mouse(mask: 1, point: CGPoint(x: -160, y: 90), flags: 0),
                .mouse(mask: 10, point: CGPoint(x: -160, y: 90), flags: 0)
            ]
        }
        if paired {
            for _ in 1..<visits { expected += basicEvents }
            for visit in pairedFiles {
                try await fileHost(visit, service: service, channel: channel, root: root)
                try check(service.running && service.registered && service.active == nil)
                try check(sources.count == visits && notices == 2 * visits && authorizations == initialApprovals)
            }
        }
        try check(sink.recorded == expected)
    }

    private static func replyFromPanel(_ panel: HostSessionPanel, host: HostCoordinator,
                                       pasteboard: NSPasteboard) async throws {
        let buttons = panel.window?.contentView?.subviews.compactMap { $0 as? NSButton } ?? []
        guard let receive = buttons.first(where: { $0.accessibilityIdentifier() == "host-receive-text" }),
              let send = buttons.first(where: { $0.accessibilityIdentifier() == "host-send-text" })
        else { throw ViewerError.unavailable }
        var actions: [Bool] = []
        panel.exchange = { actions.append($0) }
        defer { panel.exchange = nil }
        let board = MacTextBoard(pasteboard: pasteboard)
        try check(!receive.isHidden && receive.isEnabled && receive.title.contains("新文本"))
        try check(pasteboard.string(forType: .string) == "等待手动取回")
        receive.performClick(nil)
        try check(actions == [false])
        try check(try await host.exchangeText(sending: false, board: board) { _ in false })
        try check(!host.textAvailable && !receive.isEnabled)
        try check(pasteboard.data(forType: .string) == Data(fullText(manualViewer).utf8))

        pasteboard.clearContents()
        try check(pasteboard.setString(fullText(manualHost), forType: .string))
        try check(!send.isHidden && send.isEnabled)
        send.performClick(nil)
        try check(actions == [false, true])
        try check(try await host.exchangeText(sending: true, board: board) { _ in false })
    }

    // Send the entire sequence before the refresh that produces the second frame.
    private static func sendTyping(_ writer: CommandWriter, epoch: UInt64) throws {
        func pointer(_ mask: Int, _ x: Int) throws {
            try writer.send(.init(kind: .pointer, epoch: epoch, mask: mask, x: x, y: 180,
                                  width: 640, height: 360, modifiers: 0))
        }
        try pointer(9, 160)
        try pointer(10, 160)
        for character in typing {
            try writer.send(.init(kind: .text, epoch: epoch, text: String(character)))
        }
        try writer.send(.init(kind: .text, epoch: epoch, text: "Nearwing B45 test 123"))
        try writer.send(.init(kind: .text, epoch: epoch, text: "邻翼🙂连续输入"))
        // Hold Command across A, C and V, then release it and repeat plain A.
        for (code, down) in [
            (55, true), (0, true), (0, false), (8, true), (8, false), (9, true), (9, false),
            (55, false), (0, true), (0, true), (0, false)
        ] {
            try writer.send(.init(kind: .key, epoch: epoch, code: code, down: down))
        }
        try pointer(9, 160)
        try pointer(0, 240)
        try pointer(0, 320)
        try pointer(10, 480)
    }

    private static func viewer(_ settings: ClientSettings, auto: Bool, id: String) async throws {
        var memory = FootprintTrace(role: "viewer")
        try await readDesktop(settings, auto: auto, id: id, memory: &memory)
        if frameCount > 2 {
            try await Task.sleep(for: .milliseconds(500))
            memory.sample(-1)
        }
    }

    // Relaunch each visitor from the same simulated Keychain and bookmark.
    private static func favoriteRequest(
        _ device: Device, settings: ClientSettings, store: SettingsStore, vault: BridgeVault
    ) throws -> ViewerRequest {
        let header = try SharedPipe.readExactly(4, from: .standardInput, onEOF: ViewerError.ended)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        try check((1...1024).contains(length))
        var snapshot = try SharedPipe.readExactly(length, from: .standardInput, onEOF: ViewerError.ended)
        defer { snapshot.resetBytes(in: 0..<snapshot.count) }
        vault.entries = try JSONDecoder().decode([String: Data].self, from: snapshot)
        try store.save(settings)
        let book = DeviceBook(store: store, server: settings.server)
        try book.add(device)
        guard let favorite = try book.list().first, favorite == device,
              let shortcut = try ViewerPair.shortcut(favorite, settings: store.load(), files: files, secrets: vault)
        else { throw ViewerError.pairingUnavailable }
        if explicitManual {
            let choice = AuthenticationPrompt.attachDesktopChoice(
                to: WorkspaceAlert(), access: settings.access, pairedDevice: favorite)
            try check(shortcut.autoClipboard && choice.method.indexOfSelectedItem == 2)
            try check(choice.clipboard.indexOfSelectedItem == 2)
            choice.clipboard.selectItem(at: 1)
            return try choice.request(favorite, settings: settings, control: true)
        }
        return shortcut
    }

    private static func readDesktop(
        _ settings: ClientSettings, auto: Bool, id: String, memory: inout FootprintTrace
    ) async throws {
        let device = try Device(id: id, alias: "测试接收端")
        let vault = BridgeVault()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { if paired { try? FileManager.default.removeItem(at: root) } }
        let store = SettingsStore(file: root.appendingPathComponent("settings.json"))
        let request: ViewerRequest
        if hostSendsFirst && !paired {
            // Both profiles allow automatic sync. The explicit manual
            // selection for this visit must narrow the negotiated scope.
            let choice = AuthenticationPrompt.attachDesktopChoice(to: WorkspaceAlert(), access: settings.access)
            choice.method.selectItem(at: 1)
            choice.syncChoice()
            choice.clipboard.selectItem(at: 1)
            request = try choice.request(device, settings: settings, control: true)
        } else if paired {
            request = try favoriteRequest(device, settings: settings, store: store, vault: vault)
        } else {
            request = try ViewerRequest(device, settings, control: true, clipboard: clipboard, usePassword: auto, audio: audio)
        }
        let output = FileHandle.standardOutput
        try output.write(contentsOf: request.initialFrame())
        let reader = ViewerReader(output: .standardInput, usePassword: auto, audio: audio, fps: request.fps, trusted: request.trusted)
        let writer = CommandWriter(output)
        let desktop = SessionWindowController(session: try NativeSession(settings: settings))
        let board = TestBoard()
        defer { if clipboard { board.release() } }
        if sync { board.copy("连接前的内容不能同步") }
        let pasteboard = explicitManual ? NSPasteboard.withUniqueName() : nil
        defer { pasteboard?.releaseGlobally() }
        let manualBoard: any LocalTextBoard & SyncTextBoard
        if let pasteboard { manualBoard = MacTextBoard(pasteboard: pasteboard) }
        else { manualBoard = board }
        var watcher: ClipboardSync?
        let readback = try LayerReadback.start(desktop)
        defer {
            watcher?.stop()
            readback?.stop()
            desktop.close()
        }
        var epoch: UInt64 = 0
        var pictures = 0
        var staticStart: Double?
        var confirmedStatic = false
        var requestedReference = false
        var stats = 0
        var largestIdle = 0
        var matched = false
        var cadence = PictureCadence()
        var gotClipboard = false
        var awaitingReceipt = false
        func sendManual() throws {
            let content = explicitManual ? fullText(manualViewer) : manualViewer
            if let pasteboard {
                pasteboard.clearContents()
                try check(pasteboard.setString(content, forType: .string))
            } else { board.copy(content) }
            var deliveries = 0
            func attempt(_ accept: Bool) throws -> Bool {
                try ViewerTextOffer.send(from: manualBoard, authorized: {
                    desktop.scope?.epoch == epoch && desktop.scope?.clipboard == true
                }, confirm: { count in accept && count == content.count }) { value in
                    try check(value.utf8.elementsEqual(content.utf8))
                    deliveries += 1
                    try writer.send(.init(kind: .clipboard, epoch: epoch, text: value))
                }
            }
            try check(!attempt(false) && deliveries == 0)
            try check(attempt(true) && deliveries == 1)
        }
        var revoked = false
        var decoder: SystemOpusDecoder?
        var gotAudio = 0
        var muted = false
        var currentScreen = 0
        memory.sample(0)
        while true {
            let event = try await reader.next()
            if case .deviceProof(let binding) = event {
                try check(paired)
                let proof = try ViewerPair.proof(
                    binding, for: request, alias: device.alias, settings: settings, store: store, secrets: vault)
                try CredentialFrame.withBytes(proof.base64EncodedString(), second: false) {
                    try output.write(contentsOf: $0)
                }
                continue
            }
            if case .credential(let second) = event {
                try check(auto && !second && !paired)
                try CredentialFrame.withBytes(demo, second: false) { try output.write(contentsOf: $0) }
                continue
            }
            // The fixture never constructs a speaker or records from an audio device.
            switch event {
            case .audioFormat:
                try check(audio && !audioDenied && decoder == nil && !muted && epoch > 0)
                decoder = try SystemOpusDecoder()
                continue
            case .audio(let packet):
                guard let decoder else { throw AudioIssue.format }
                let output = try decoder.decode(packet)
                try check(audio && pictures > 0 && output.frameLength > 0 && !muted)
                gotAudio += 1
                if gotAudio == 2 && mode == "audio" { try writer.send(.init(kind: .mute, epoch: epoch)) }
                continue
            case .audioOff:
                try check(
                    audio && !muted && (audioDenied ? (gotAudio == 0 && decoder == nil) : gotAudio == 2))
                muted = true
                if mode == "paired" {
                    try check(gotClipboard && !revoked && desktop.scope?.autoClipboard == true)
                    try writer.send(.init(kind: .text, epoch: epoch, text: "停止同步"))
                } else if pictures > 0 {
                    try writer.send(.init(kind: .refresh, epoch: epoch))
                }
                continue
            default: break
            }
            try readback?.track(event)
            try await desktop.consume(event)
            readback?.commit()
            switch event {
            case .recovering:
                try check(recoverReference && !requestedReference && epoch > 0 && pictures == 0)
                try check(desktop.diagnostics.recoveries == 1 && desktop.diagnostics.submitted == 0)
                requestedReference = true
                // The offline viewer owns its private writer in place of an
                // installed process. Request an actual encrypted refresh.
                try writer.send(.init(kind: .refresh, epoch: epoch))
            case .approved(let direct): try check(direct != auto)
            case .capabilities(let scope):
                try check(scope.keyboard && scope.screens.count == (mode == "screens" ? 2 : 1))
                if sync && gotClipboard {
                    try check(!revoked && scope.epoch > epoch && !scope.clipboard && scope.autoClipboard != true)
                    revoked = true
                    watcher?.stop()
                    board.copy("停止后不能发送")
                    watcher?.flush()
                    // Neither a queued copy nor a new copy can cross after
                    // revocation. Input and video must remain available.
                    try writer.send(.init(kind: .clipboard, epoch: epoch, text: "过期"))
                    try writer.send(.init(kind: .clipboard, epoch: scope.epoch, text: "已撤销"))
                    try writer.send(.init(kind: .text, epoch: scope.epoch, text: "仍可控制"))
                    try writer.send(.init(kind: muted ? .refresh : .mute, epoch: scope.epoch))
                } else {
                    try check(scope.clipboard == clipboard && (scope.autoClipboard == true) == sync)
                }
                currentScreen = scope.current
                epoch = scope.epoch
            case .clipboard(let value, let e):
                try check(e == epoch && !gotClipboard)
                if sync {
                    gotClipboard = true
                    try check(gotAudio == 2 && !muted)
                    watcher?.receive(value)
                    watcher?.flush()
                    try check(board.remoteWrites == ["来自被控端的文本"])
                    if auto {
                        try writer.send(.init(kind: .text, epoch: epoch, text: paired ? "停止声音" : "停止同步"))
                    } else {
                        try writer.send(.init(kind: .stopClipboard, epoch: epoch))
                    }
                    continue
                }
                let offer = ViewerTextOffer(value, epoch: e, now: 0)
                let expected = explicitManual ? fullText(manualHost) : (awaitingReceipt ? manualReceipt : manualHost)
                try check(value.utf8.elementsEqual(expected.utf8))
                if mode == "pairedManual" { try check(muted && gotAudio == 0) }
                func receive(accept: Bool) throws -> Bool {
                    try offer.copy(to: manualBoard, epoch: epoch, now: { 1 }, authorized: {
                        desktop.scope?.epoch == e && desktop.scope?.clipboard == true
                    }, confirm: { count in accept && count == value.count })
                }
                let before = manualBoard.revision
                try check(!receive(accept: false) && manualBoard.revision == before)
                try check(receive(accept: true) && manualBoard.read()?.utf8.elementsEqual(expected.utf8) == true)
                if let pasteboard {
                    try check(pasteboard.data(forType: .string) == Data(expected.utf8))
                } else {
                    try check(board.remoteWrites.isEmpty && board.revision == before + 1)
                }
                try check(!receive(accept: true))
                if mode == "pairedManual" && !awaitingReceipt {
                    try sendManual()
                    awaitingReceipt = true
                    continue
                }
                gotClipboard = true
                if pictures >= frameCount {
                    writer.finish()
                    return
                }
                try writer.send(.init(kind: .refresh, epoch: epoch))
            case .picture(let frame, let codec):
                if mode == "screens" {
                    pictures += 1
                    let portrait = pictures == 2
                    try check(currentScreen == (portrait ? 1 : 0))
                    try check(frame.size == (portrait ? CGSize(width: 360, height: 640) : size))
                    switch pictures {
                    case 1:
                        try writer.send(.init(kind: .key, epoch: epoch, code: 55, down: true))
                        try writer.send(.init(kind: .switch, epoch: epoch, index: 1))
                    case 2:
                        try writer.send(
                            .init(
                                kind: .pointer, epoch: epoch, mask: 0, x: 180, y: 320, width: 360, height: 640,
                                modifiers: 0))
                        try writer.send(.init(kind: .switch, epoch: epoch, index: 0))
                    case 3:
                        try writer.send(.init(kind: .text, epoch: epoch, text: "已返回"))
                        try writer.send(.init(kind: .refresh, epoch: epoch))
                    default:
                        writer.finish()
                        return
                    }
                    continue
                }
                try check(epoch > 0 && frame.size == size && codec == ((auto || automatic60) ? .hevc : .h264))
                pictures += 1
                cadence.observe(pictures)
                memory.sample(pictures)
                if pictures >= frameCount && (!clipboard || gotClipboard) && (!audio || muted) && (!sync || revoked) {
                    if frameCount > 2 {
                        let final = desktop.diagnostics
                        try await readback?.finish(submitted: final.submitted, smooth: desktop.smoothPlayback)
                        FileHandle.standardError.write(
                            Data(
                                ("submission accepted=\(final.submitted) skipped=\(final.skipped) recovered=\(final.recoveries) decoded=\(pictures)\n"
                                 + "renderer queue flushes=\(final.displayFlushes)\n").utf8))
                        try check(final.submitted + final.skipped == pictures && final.recoveries == 0)
                    }
                    try check(!still || confirmedStatic)
                    if recoverReference {
                        try check(requestedReference && desktop.diagnostics.recoveries == 1)
                        try check(desktop.diagnostics.submitted == 2 && desktop.diagnostics.skipped == 0)
                    }
                    writer.finish()
                    return
                }
                guard pictures == 1 else { continue }
                try writer.send(.init(kind: .key, epoch: epoch, code: 55, down: true))
                try writer.send(.init(kind: .release, epoch: epoch))
                try writer.send(
                    .init(
                        kind: .pointer, epoch: epoch, mask: 0, x: 320, y: 180, width: 640, height: 360, modifiers: 0
                    ))
                try writer.send(.init(kind: .text, epoch: epoch, text: "双向测试"))
                if checkTyping { try sendTyping(writer, epoch: epoch) }
                if sync {
                    watcher = ClipboardSync(
                        board: board, permission: { .ready },
                        send: { [epoch] value in
                            try writer.send(.init(kind: .clipboard, epoch: epoch, text: value))
                        }, revoke: {})
                    try check(watcher != nil)
                    board.copy("来自控制端的文本", delayed: true)
                    watcher?.flush()
                    try check(watcher?.activity == .reading)
                } else if hostSendsFirst {
                    continue
                } else if clipboard {
                    try sendManual()
                } else if still {
                    staticStart = ProcessInfo.processInfo.systemUptime
                } else if (!audio || muted) && !independentDisplay {
                    try writer.send(.init(kind: .refresh, epoch: epoch))
                }
            case .statistics(let sample):
                if let start = staticStart, still, !confirmedStatic {
                    stats += 1
                    if let reply = sample.reply, reply > 0, sample.rttMs != nil { matched = true }
                    largestIdle = max(largestIdle, sample.idleMs ?? 30000)
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    if elapsed >= 12 {
                        try check(stats >= 10 && pictures == 1 && largestIdle < 8000 && matched)
                        let trace = String(
                            format:
                                "Stationary viewer: %.2fs, %d samples, longest peer silence %dms, matched replies.\n",
                            elapsed, stats, largestIdle)
                        FileHandle.standardError.write(Data(trace.utf8))
                        confirmedStatic = true
                        try writer.send(.init(kind: .refresh, epoch: epoch))
                    }
                }
            case .waiting: break
            default: throw ViewerError.protocolViolation
            }
        }
    }
}

extension HostBridgeSmoke {
    private static func checkVisibleFile(_ url: URL) throws {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isHiddenKey, .fileSizeKey])
        let visible = try FileManager.default.contentsOfDirectory(
            at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        try check(info.isRegularFile == true && info.isHidden == false && info.fileSize == fileBytes.count)
        try check(visible.contains { $0.lastPathComponent == url.lastPathComponent })
    }

    private static func fileHost(
        _ visit: String, service: HostCoordinator, channel: BridgeChannel, root: URL
    ) async throws {
        let local = root.appendingPathComponent(fileName)
        let downloading = visit == "download" || visit == "pairedDownload"
        // The last paired visitor retrieves the file saved by the previous visitor.
        if visit == "download" { try fileBytes.write(to: local) }
        let previous = channel.visitsEnded
        let receipts = channel.savedDigests.count
        let deadline = ContinuousClock.now.advanced(by: .seconds(slowDownload ? 90 : 12))
        var decided = false
        var accepted = false
        while channel.visitsEnded == previous && ContinuousClock.now < deadline {
            if !service.running || channel.failed { throw HostIssue.interrupted }
            if let state = service.file {
                try check(service.active == nil && service.pending == nil && !service.syncingClipboard)
                if state.stage == .requested {
                    try check(!decided && service.awaitingApproval)
                    decided = true
                    if slowDownload {
                        // Simulate choosing one file in the host picker. Approval
                        // must still be bound to the original request and route.
                        try check(!state.direct)
                        try await Task.sleep(for: .seconds(35))
                        try check(service.file?.token == state.token && service.file?.stage == .requested)
                    }
                    if visit == "pairedDecline" {
                        service.decline()
                    } else if visit == "pairedExpire" {
                        service.expireApproval(token: state.token, now: .now.advanced(by: .seconds(61)))
                    } else {
                        try service.offerFile(downloading ? local : nil, token: state.token)
                    }
                }
                if state.stage == .destination, let job = state.job {
                    try check(state.name == fileName && !FileManager.default.fileExists(atPath: local.path))
                    if visit == "pairedReceiverCancel" {
                        try check(decided && !accepted)
                        service.disconnect()
                    } else if visit != "pairedCancel" {
                        try check(decided && !accepted)
                        try service.acceptFile(root, token: state.token, job: job)
                        accepted = true
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        try check(decided && channel.visitsEnded == previous + 1)
        let stopped = [
            "pairedDecline": "拒绝", "pairedExpire": "过期",
            "pairedCancel": "发送方已取消", "pairedReceiverCancel": "接收方已取消"
        ]
        if let expected = stopped[visit] {
            try check(service.detail.contains(expected))
            try check(!accepted && channel.savedDigests.count == receipts && !FileManager.default.fileExists(atPath: local.path))
            let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
            try check(!names.contains { $0.hasPrefix(".lingju-") })
        } else {
            try check(accepted != downloading && channel.savedDigests.count == receipts + 1)
            if !downloading { try checkVisibleFile(local) }
            let received = try Data(contentsOf: local)
            try check(received == fileBytes && channel.savedDigests[receipts] == fileDigest)
        }
    }

    static func fileViewer(_ settings: ClientSettings, auto: Bool, id: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent(fileName)
        let uploading = ["upload", "pairedUpload", "pairedCancel", "pairedReceiverCancel"].contains(mode)
        if uploading { try fileBytes.write(to: path) }
        let device = try Device(id: id, alias: "示例")
        let vault = BridgeVault()
        let store = SettingsStore(file: root.appendingPathComponent("settings.json"))
        let viewer = try paired ? favoriteRequest(device, settings: settings, store: store, vault: vault)
            : ViewerRequest(device, settings, files: true, usePassword: auto)
        try check(viewer.files && viewer.trusted == paired && viewer.usePassword == auto)
        let output = FileHandle.standardOutput
        try output.write(contentsOf: viewer.initialFrame())
        let reader = ViewerReader(output: .standardInput, files: true, usePassword: auto, trusted: viewer.trusted)
        let writer = CommandWriter(output)
        let ui = TransferWindowController(alias: "本机")
        defer { ui.close() }
        var signed = false
        var epoch: UInt64 = 0
        var cancelled = false
        while true {
            let event: ViewerEvent
            do { event = try await reader.next() }
            catch ViewerError.approvalDeclined {
                try check(mode == "pairedDecline" && signed && epoch == 0)
                writer.finish()
                return
            } catch ViewerError.approvalExpired {
                try check(mode == "pairedExpire" && signed && epoch == 0)
                writer.finish()
                return
            }
            if case .deviceProof(let binding) = event {
                try check(paired && !signed)
                let proof = try ViewerPair.proof(
                    binding, for: viewer, alias: device.alias, settings: settings, store: store, secrets: vault)
                try CredentialFrame.withBytes(proof.base64EncodedString(), second: false) {
                    try output.write(contentsOf: $0)
                }
                signed = true
                continue
            }
            if case .credential(let second) = event {
                try check(auto && !paired && !second)
                try CredentialFrame.withBytes(demo, second: false) { try output.write(contentsOf: $0) }
                continue
            }
            try ui.update(event)
            switch event {
            case .waiting: break
            case .approved(let direct):
                try check(signed == paired && mode != "pairedDecline" && mode != "pairedExpire" && (!slowDownload || !direct))
            case .files(let notice):
                switch notice.state {
                case .list:
                    try check(notice.direction == (uploading ? .upload : .download) && notice.entries?.count == (uploading ? 0 : 1))
                    guard let next = notice.epoch, next > epoch else { throw ViewerError.protocolViolation }
                    epoch = next
                    // Wait independently after login, before asking for any data.
                    if slowDownload { try await Task.sleep(for: .seconds(35)) }
                    try writer.send(
                        .init(
                            kind: .files, epoch: epoch, index: uploading ? nil : 0,
                            action: uploading ? .upload : .download, path: path.path))
                case .done:
                    try check(mode != "pairedCancel" && mode != "pairedReceiverCancel" && signed == paired)
                    if !uploading { try checkVisibleFile(path) }
                    let content = try Data(contentsOf: path)
                    try check(content == fileBytes && notice.sha256 == fileDigest)
                    writer.finish()
                    return
                case .progress:
                    if mode == "pairedCancel" {
                        try check(!cancelled && notice.completed == 0 && epoch > 0)
                        try writer.send(.init(kind: .files, epoch: epoch, action: .cancel))
                        cancelled = true
                    }
                case .cancelled:
                    try check(mode == "pairedCancel" && cancelled && signed)
                    try check(ui.statusText.contains("发送方已取消"))
                    writer.finish()
                    return
                case .peerCancelled:
                    try check(mode == "pairedReceiverCancel" && !cancelled && signed && epoch > 0)
                    try check(ui.statusText.contains("接收方已取消"))
                    writer.finish()
                    return
                default: throw ViewerError.protocolViolation
                }
            default: throw ViewerError.protocolViolation
            }
        }
    }
}
