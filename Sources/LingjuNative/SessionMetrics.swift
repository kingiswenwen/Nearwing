import Foundation

enum TransportKind: String, Codable, Sendable {
    case tcp = "TCP"
    case udp = "UDP"
    case ipv6 = "IPv6"
    case relay = "Relay"
}

/// Only consecutive frames with comparable millisecond timestamps are
/// counted. An idle desktop, changed display, skipped surface or decoder
/// resync is not evidence of transport jitter. Keep no per-frame log.
struct SubmissionCadence: Equatable, Sendable {
    private(set) var checked = 0
    private(set) var long = 0
    private(set) var maxMS: Int?

    mutating func observe(_ seconds: TimeInterval) {
        guard seconds.isFinite, seconds >= 0, seconds < 86_400 else { return }
        checked += 1
        if seconds >= 0.05 { long += 1 }
        let duration = Int((seconds * 1000).rounded())
        if maxMS == nil || duration > (maxMS ?? 0) { maxMS = duration }
    }
    var label: String {
        guard let maxMS, checked > 0 else { return "—" }
        return "\(long) / \(checked) 次 · 最长 \(maxMS) ms"
    }
}

struct ConnectionSnapshot: Sendable {
    let route, monitor, resolution: String
    let linkMS, consentMS, pictureMS: Int?
    let rtt, median, p95, rate: Int?
    let videoBytes: UInt64?
    let fps: Double?
    let rttSamples, submitted, skipped, recoveries, seconds: Int
    let approved: Bool
    let cadence: SubmissionCadence
    var displayFlushes = 0
    var soundStatus = SessionSoundStatus.off
    var soundPackets = 0
    var soundProgress = SoundProgress()
    static let soundLabels = ["系统声音", "收包 / 解码 / 渲染", "非静音渲染 / 解码峰值"]
    var soundValues: [String] {
        let counts = "\(soundPackets) / \(soundProgress.decoded) / \(soundProgress.rendered) 包"
        let signal = "\(soundProgress.withSignal) 包 / \(soundProgress.peakLabel)"
        return [soundStatus.label, counts, signal]
    }
    var frameLabel: String { fps.map { String(format: "%.1f FPS", $0) } ?? "—" }
    var rateLabel: String {
        guard let rate else { return "—" }
        return rate >= 1000 ? String(format: "%.2f Mbps", Double(rate) / 1000) : "\(rate) kbps"
    }
    var totalLabel: String {
        videoBytes.map { ByteCountFormatter.string(fromByteCount: Int64(clamping: $0), countStyle: .file) } ?? "—"
    }
    var elapsed: String {
        guard approved else { return "—" }
        return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
    }
    static func ms(_ value: Int?) -> String { value.map { "\($0) ms" } ?? "—" }
    var lines: [(String, String)] {
        [
            ("连接路径", route),
            ("会话时长", elapsed),
            ("当前显示器", monitor),
            ("分辨率与编码", resolution),
            ("往返时间 RTT", Self.ms(rtt)),
            ("提交帧率", frameLabel),
            ("视频码率", rateLabel),
            ("视频接收量", totalLabel),
            ("建连与身份校验", Self.ms(linkMS)),
            ("等待确认或验证", Self.ms(consentMS)),
            ("获准到首帧", Self.ms(pictureMS)),
            ("RTT 中位数 / P95", "\(Self.ms(median)) / \(Self.ms(p95))"),
            ("有效往返样本", "\(rttSamples)"),
            ("提交 / 未提交", "\(submitted) / \(skipped) 帧"),
            ("等待关键帧", "\(recoveries) 次"),
            ("清理显示队列", "\(displayFlushes) 次"),
            ("连续画面间隔 ≥ 50 ms", cadence.label),
        ] + Array(zip(Self.soundLabels, soundValues))
    }
    var text: String {
        ([Identity.name + " · 会话诊断"] + lines.map { $0.0 + "　" + $0.1 } + [
            "RTT 仅为会话消息往返耗时。流量仅统计接收的视频消息。",
            "长间隔只统计源时间戳递增 1–40 ms 的连续提交，不区分网络与本机耗时。",
            "显示拥堵时可清理排队画面。提交数不代表屏幕实际显示帧数。",
            "声音按本次连接累计。单包峰值 ≥ −60 dBFS 计为非静音，渲染不代表扬声器实际发声。",
        ]).joined(
            separator: "\n")
    }
}

/// Numeric metrics and fixed protocol labels only. The diagnostic snapshot
/// cannot hold arbitrary labels, peer IDs, server names, or input contents.
struct SessionMetrics {
    let start: TimeInterval
    private var challenge: TimeInterval?
    private var authorized: TimeInterval?
    private var firstPicture: TimeInterval?
    private var direct: Bool?
    private var path: TransportKind?
    private var pathNote: String?
    private let peerFamily: PeerFamily?
    private let privateOnly: Bool
    // The numeric tuple stays constant across most frames. Format text
    // only when a snapshot is requested, not 60 times per second.
    private var video: (width: Int, height: Int, codec: MovieCodec)?
    private var resolution: String {
        guard let video else { return "等待画面" }
        return "\(video.width) × \(video.height) · \(video.codec.title)"
    }
    private var monitor = "—"
    private var shown = 0, skipped = 0, recoveries = 0
    private var waitingSync = false
    private var intervalFrames = 0
    private var previousPresentation: (pts: Int64, local: TimeInterval)?
    private var cadence = SubmissionCadence()
    private var fps: Double?
    private var measured: TimeInterval?
    private var lastPacket: TimeInterval?
    private var rate: Int?
    private var total: UInt64?
    private var rtt: Int?
    private var sequence: UInt64 = 0
    private var history: [(TimeInterval, Int)] = []

    init(start: TimeInterval = ProcessInfo.processInfo.systemUptime, peerFamily: PeerFamily? = nil, privateOnly: Bool = false) {
        self.start = start
        self.peerFamily = peerFamily
        self.privateOnly = privateOnly
    }
    mutating func waiting(at now: TimeInterval) {
        if challenge == nil && authorized == nil { challenge = now }
    }
    mutating func approve(direct: Bool, at now: TimeInterval) {
        guard authorized == nil else { return }
        self.direct = direct
        authorized = now
    }
    mutating func switchDisplay(index: Int, count: Int) {
        monitor = (0..<count).contains(index) ? "\(index+1) / \(count)" : "—"
        video = nil
        previousPresentation = nil
        fps = nil
        intervalFrames = 0
        waitingSync = false
    }
    mutating func recovering() {
        previousPresentation = nil
        if !waitingSync { recoveries += 1 }
        waitingSync = true
        fps = nil
    }
    @discardableResult
    mutating func picture(
        width: Int, height: Int, codec: MovieCodec, at now: TimeInterval, submitted: Bool, sourcePTS: Int64? = nil
    )
        -> Bool
    {
        guard authorized != nil else { return false }
        guard submitted else {
            previousPresentation = nil
            skipped += 1
            return false
        }
        if firstPicture == nil { firstPicture = now }
        shown += 1
        intervalFrames += 1
        waitingSync = false
        let unchanged = video?.width == width && video?.height == height && video?.codec == codec
        if let pts = sourcePTS, pts >= 0, now.isFinite {
            if unchanged, let previous = previousPresentation, pts > previous.pts, pts - previous.pts <= 40 {
                cadence.observe(now - previous.local)
            }
            previousPresentation = (pts, now)
        } else {
            previousPresentation = nil
        }
        if unchanged { return false }
        video = (width, height, codec)
        return true
    }
    mutating func measure(_ sample: LinkSample, at now: TimeInterval) {
        guard let authorized, now >= authorized else { return }
        lastPacket = now
        let interval = now - (measured ?? authorized)
        if interval >= 0.25 {
            fps =
                (firstPicture != nil && !waitingSync && video != nil)
                ? Double(intervalFrames) / interval : nil
            intervalFrames = 0
            measured = now
        }
        switch (direct, sample.transport) {
        case (true, .tcp), (true, .udp), (true, .ipv6), (false, .relay): path = sample.transport
        default: break
        }
        if let cause = sample.routeCause, let ms = sample.directMs, peerFamily == nil {
            if direct == true && cause == .direct {
                pathNote = "打洞成功 · \(ms) ms"
            } else if direct == false && cause != .direct {
                pathNote = cause == .forced || cause == .assigned
                    ? cause.title : "\(cause.title) · \(ms) ms 转中转"
            }
        }
        rate = sample.videoKbps
        if let value = sample.videoBytes { total = max(total ?? 0, value) }
        rtt = sample.rttMs
        if let value = sample.rttMs, let reply = sample.reply, reply > sequence {
            sequence = reply
            history.append((now, value))
            if history.count > 60 { history.removeFirst(history.count - 60) }
        }
    }
    func snapshot(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ConnectionSnapshot {
        let route: String
        if let peerFamily, direct == true {
            route = (privateOnly ? "私网 · " : "地址直连 · ") + peerFamily.label + " TCP"
        } else if let direct {
            route = direct ? ("P2P 直连" + (path.map { " · " + $0.rawValue } ?? "")) : "中转"
        } else {
            route = "待确认"
        }
        let summary = pathNote.map { route + " · " + $0 } ?? route
        let samples = history.filter { now - $0.0 < 60 && $0.0 <= now }.map { $0.1 }.sorted()
        func percentile(_ fraction: Double) -> Int? {
            guard !samples.isEmpty else { return nil }
            return samples[Int(ceil(fraction * Double(samples.count))) - 1]
        }
        func duration(_ first: TimeInterval?, _ second: TimeInterval?) -> Int? {
            guard let first, let second, second >= first else { return nil }
            return Int(((second - first) * 1000).rounded())
        }
        let live = lastPacket.map { now >= $0 && now - $0 <= 3 } ?? false
        return ConnectionSnapshot(
            route: summary, monitor: monitor, resolution: resolution,
            linkMS: duration(start, challenge), consentMS: duration(challenge, authorized),
            pictureMS: duration(authorized, firstPicture),
            rtt: live ? rtt : nil, median: percentile(0.5), p95: percentile(0.95), rate: live ? rate : nil,
            videoBytes: total,
            fps: live ? fps : nil, rttSamples: samples.count, submitted: shown, skipped: skipped,
            recoveries: recoveries,
            seconds: max(0, Int(now - (authorized ?? now))), approved: authorized != nil, cadence: cadence)
    }
}
