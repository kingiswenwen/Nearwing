@preconcurrency import AVFAudio
import Accelerate
import AudioToolbox
import Foundation
@preconcurrency import ScreenCaptureKit

enum AudioIssue: Error, LocalizedError {
    case unavailable, format, invalidPacket
    var errorDescription: String? {
        switch self {
        case .unavailable: "系统声音暂不可用，画面连接可继续。"
        case .format: "此设备不支持本次声音格式。"
        case .invalidPacket: "声音数据无效，已停止接收。"
        }
    }
}

/// Approval, the first packet and the first rendered buffer are separate events.
/// Rendering does not tell us whether the physical speaker is audible.
enum SessionSoundStatus: CaseIterable {
    case off, requested, approved, receiving, rendering, denied, stopped, unavailable

    var acceptsPackets: Bool { self == .approved || self == .receiving || self == .rendering }
    var canStop: Bool { self == .requested || acceptsPackets }
    var label: String {
        switch self {
        case .off: "声音未请求"
        case .requested: "已请求声音"
        case .approved: "等待声音"
        case .receiving: "接收系统声音"
        case .rendering: "系统声音播放中"
        case .denied: "声音未获准"
        case .stopped: "声音已停止"
        case .unavailable: "声音播放失败"
        }
    }
    var buttonTitle: String {
        if self == .requested { return "声音请求中 · 取消" }
        return label + (canStop ? " · 停止" : "…")
    }
    var help: String {
        switch self {
        case .off:
            "请在「设置 → 访问权限」开启「系统音频」。断开后点「重新连接…」，勾选「本次请求系统声音」。如需配对快连时也请求声音，请开启「配对连接请求声音」。"
        case .requested:
            "正在等待对方允许共享系统声音。点击取消声音请求，保留画面和键鼠。"
        case .approved, .receiving, .rendering:
            "点「诊断」查看收包、渲染和非静音统计。点此停止本次系统声音，保留画面和键鼠。"
        case .denied:
            "对方未允许共享声音。请对方在被控设置中开启「系统声音」，无人值守时须事先确认。重新连接时再次请求声音。"
        case .stopped:
            "本次连接的声音已停止。如需再次收听，请重新连接并请求声音。"
        case .unavailable:
            "系统声音播放失败。请检查本机的声音输出设备，再重新连接。"
        }
    }
    var menuTitle: String {
        switch self {
        case .requested: "取消声音请求"
        case .approved, .receiving, .rendering: "停止接收声音"
        default: label
        }
    }
    mutating func peerStopped() {
        if canStop { self = self == .requested ? .denied : .stopped }
    }
    mutating func didRender() {
        if self == .receiving { self = .rendering }
    }
}

private enum SystemSound {
    static let frames = 480
    static let maxBytes = 1276
    static func formats() throws -> (AVAudioFormat, AVAudioFormat) {
        var desc = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: 480, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0,
            mReserved: 0)
        guard let pcm = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2),
            let opus = AVAudioFormat(streamDescription: &desc)
        else { throw AudioIssue.format }
        return (pcm, opus)
    }
}

/// AVAudioConverter pulls its input synchronously. Provide this packet once.
private final class SingleAudioInput: @unchecked Sendable {
    private var buffer: AVAudioBuffer?
    init(_ buffer: AVAudioBuffer) { self.buffer = buffer }
    func supply(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        guard let buffer else {
            status.pointee = .noDataNow
            return nil
        }
        status.pointee = .haveData
        self.buffer = nil
        return buffer
    }
}

/// One per consented stream. Called solely on the ScreenCaptureKit audio queue.
final class SystemOpusEncoder {
    let format: AVAudioFormat
    private let converter: AVAudioConverter
    private let pcm: AVAudioPCMBuffer
    private let packets: AVAudioCompressedBuffer
    private var filled = 0

    init() throws {
        let (format, opus) = try SystemSound.formats()
        guard let encoder = AVAudioConverter(from: format, to: opus),
            let samples = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)
        else { throw AudioIssue.unavailable }
        self.format = format
        converter = encoder
        converter.primeMethod = .none
        pcm = samples
        samples.frameLength = 480
        packets = AVAudioCompressedBuffer(
            format: opus, packetCapacity: 1, maximumPacketSize: max(1276, encoder.maximumOutputPacketSize))
    }
    func append(_ buffer: AVAudioPCMBuffer, emit: (Data) -> Void) throws {
        guard buffer.format.sampleRate == 48000, buffer.format.channelCount == 2,
            buffer.format.commonFormat == .pcmFormatFloat32,
            let channels = buffer.floatChannelData, let output = pcm.floatChannelData,
            (1...8192).contains(Int(buffer.frameLength))
        else { throw AudioIssue.format }
        var position = 0
        while position < Int(buffer.frameLength) {
            let n = min(SystemSound.frames - filled, Int(buffer.frameLength) - position)
            for side in 0..<2 {
                if buffer.format.isInterleaved {
                    for i in 0..<n { output[side][filled + i] = channels[0][(position + i) * 2 + side] }
                } else {
                    output[side].advanced(by: filled).update(from: channels[side].advanced(by: position), count: n)
                }
            }
            position += n
            filled += n
            if filled == SystemSound.frames {
                filled = 0
                let next = SingleAudioInput(pcm)
                var error: NSError?
                packets.packetCount = 0
                packets.byteLength = 0
                let status = converter.convert(to: packets, error: &error) { _, flag in next.supply(flag) }
                guard status != .error, error == nil else { throw AudioIssue.unavailable }
                if packets.packetCount == 0 && status == .inputRanDry { continue }
                guard packets.packetCount == 1, (1...SystemSound.maxBytes).contains(Int(packets.byteLength)) else {
                    throw AudioIssue.invalidPacket
                }
                emit(Data(bytes: packets.data, count: Int(packets.byteLength)))
            }
        }
    }
}

final class SystemOpusDecoder {
    let format: AVAudioFormat
    private let converter: AVAudioConverter
    private let packet: AVAudioCompressedBuffer
    init() throws {
        let (pcm, opus) = try SystemSound.formats()
        guard let decoder = AVAudioConverter(from: opus, to: pcm) else { throw AudioIssue.unavailable }
        format = pcm
        converter = decoder
        converter.primeMethod = .none
        packet = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: SystemSound.maxBytes)
    }
    func decode(_ bytes: Data) throws -> AVAudioPCMBuffer {
        // The negotiated stream carries exactly one 10 ms Opus frame per packet.
        // Reject other packet durations before handing bytes to the system decoder.
        guard (1...SystemSound.maxBytes).contains(bytes.count), let header = bytes.first,
            header & 3 == 0, [0, 4, 8, 12, 14, 18, 22, 26, 30].contains(header >> 3)
        else { throw AudioIssue.invalidPacket }
        bytes.copyBytes(to: packet.data.assumingMemoryBound(to: UInt8.self), count: bytes.count)
        packet.byteLength = UInt32(bytes.count)
        packet.packetCount = 1
        packet.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0, mVariableFramesInPacket: 480, mDataByteSize: UInt32(bytes.count))
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480) else {
            throw AudioIssue.unavailable
        }
        let data = SingleAudioInput(packet)
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, flag in data.supply(flag) }
        guard status != .error, error == nil, output.frameLength > 0, output.frameLength <= 480 else {
            throw AudioIssue.invalidPacket
        }
        return output
    }
}

final class AudioMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var packets = [Data]()
    private var stopped = false
    private var failure = false
    var failed: Bool { lock.withLock { failure } }
    var accepting: Bool { lock.withLock { !stopped } }
    func fail() {
        lock.withLock {
            failure = true
            stopped = true
            packets = []
        }
    }
    func push(_ data: Data) {
        guard (1...1276).contains(data.count) else { return }
        lock.withLock {
            guard !stopped else { return }
            if packets.count == 6 { packets.removeFirst() }
            packets.append(data)
        }
    }
    func take() -> [Data] {
        lock.withLock {
            defer { packets = [] }
            return packets
        }
    }
    func stop() {
        lock.withLock {
            stopped = true
            packets = []
        }
    }
}

final class SharedSystemOutput: NSObject, SCStreamOutput {
    let pending = AudioMailbox()
    private let encoder: SystemOpusEncoder
    init(encoder: SystemOpusEncoder) { self.encoder = encoder }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard pending.accepting, type == .audio, sample.isValid, sample.dataReadiness == .ready else { return }
        consume(sample)
    }
    func consume(_ sample: CMSampleBuffer) {
        autoreleasepool {
            guard let desc = sample.formatDescription,
                let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee,
                asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate == 48000, asbd.mChannelsPerFrame == 2,
                asbd.mBitsPerChannel == 32, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                (1...8192).contains(sample.numSamples),
                let format = AVAudioFormat(cmAudioFormatDescription: desc) as AVAudioFormat?,
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(sample.numSamples))
            else {
                pending.fail()
                return
            }
            buffer.frameLength = UInt32(sample.numSamples)
            guard
                CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    sample, at: 0, frameCount: Int32(sample.numSamples),
                    into: buffer.mutableAudioBufferList) == noErr
            else {
                pending.fail()
                return
            }
            do { try encoder.append(buffer) { self.pending.push($0) } } catch { pending.fail() }
        }
    }
}

/// Cumulative for one connection. A decoded peak can be present even when
/// the output node fails to start. Count signal only on rendered buffers.
struct SoundProgress: Sendable {
    static let signalThreshold: Float = 0.001  // −60 dBFS
    fileprivate(set) var decoded = 0
    fileprivate(set) var rendered = 0
    fileprivate(set) var withSignal = 0
    fileprivate(set) var peak: Float = 0

    /// SystemOpusDecoder produces non-interleaved Float32 stereo. Use only
    /// valid frames (the first packet may be short), discarding the samples.
    static func magnitude(_ pcm: AVAudioPCMBuffer) throws -> Float {
        guard let channels = pcm.floatChannelData, !pcm.format.isInterleaved,
              pcm.format.channelCount == 2, pcm.frameLength > 0 else { throw AudioIssue.format }
        var peak: Float = 0
        for side in 0..<2 {
            var value: Float = 0
            vDSP_maxmgv(channels[side], 1, &value, vDSP_Length(pcm.frameLength))
            guard value.isFinite else { throw AudioIssue.invalidPacket }
            peak = max(peak, value)
        }
        return peak
    }

    var peakLabel: String {
        guard decoded > 0 else { return "—" }
        guard peak >= Self.signalThreshold else { return "< −60 dBFS" }
        return String(format: "%.1f dBFS", 20 * log10(Double(peak)))
    }
}

/// Counts packets awaiting decoding as well as buffers already scheduled.
/// A busy or missing output device must never hold up the desktop reader.
final class SoundBacklog: @unchecked Sendable {
    private let lock = NSLock()
    private var accepting = true
    private var count = 0
    private var progress = SoundProgress()
    var snapshot: SoundProgress { lock.withLock { progress } }
    var running: Bool { lock.withLock { accepting } }
    func reserve() -> Bool {
        lock.withLock {
            guard accepting, count < 8 else { return false }
            count += 1
            return true
        }
    }
    func decoded(peak: Float) -> Bool {
        lock.withLock {
            guard accepting else { return false }
            progress.decoded += 1
            progress.peak = max(peak, progress.peak)
            return true
        }
    }
    /// A stopped player can still return discarded buffers. Only publish the
    /// first completion while accepting, without dispatching per-packet UI work.
    @discardableResult func complete(peak: Float = 0) -> Bool {
        lock.withLock {
            guard count > 0 else { return false }
            count -= 1
            guard accepting else { return false }
            progress.rendered += 1
            if peak >= SoundProgress.signalThreshold { progress.withSignal += 1 }
            return progress.rendered == 1
        }
    }
    func finish() -> Bool {
        lock.withLock {
            defer { accepting = false }
            return accepting
        }
    }
}

/// Audio objects exist only on this queue, and are created on the first valid
/// packet after approval and a visible frame. Never opens an input audio node.
final class MacSoundPlayback: @unchecked Sendable {
    private let pending = SoundBacklog()
    var progress: SoundProgress { pending.snapshot }
    private let queue = DispatchQueue(label: "Lingju.sound.playback", qos: .userInitiated)
    private var engine: AVAudioEngine?
    private var decoder: SystemOpusDecoder?
    private var player: AVAudioPlayerNode?
    private let onFirstRender: @Sendable @MainActor () -> Void
    private let onFailure: @Sendable @MainActor () -> Void
    init(onFirstRender: @escaping @Sendable @MainActor () -> Void,
         onFailure: @escaping @Sendable @MainActor () -> Void) {
        self.onFirstRender = onFirstRender
        self.onFailure = onFailure
    }
    func append(_ packet: Data) {
        guard pending.reserve() else { return }
        queue.async { [self] in
            guard pending.running else { return }
            do {
                let codec = try decoder ?? SystemOpusDecoder()
                decoder = codec
                let pcm = try codec.decode(packet)
                let peak = try SoundProgress.magnitude(pcm)
                guard pending.decoded(peak: peak) else { return }
                let starting = engine == nil
                if starting {
                    let mixer = AVAudioEngine()
                    let node = AVAudioPlayerNode()
                    mixer.attach(node)
                    mixer.connect(node, to: mixer.mainMixerNode, format: codec.format)
                    let output = mixer.outputNode.outputFormat(forBus: 0)
                    guard output.channelCount > 0, output.sampleRate > 0 else { throw AudioIssue.unavailable }
                    try mixer.start()
                    guard pending.running else {
                        mixer.stop()
                        return
                    }
                    engine = mixer
                    player = node
                }
                guard let player, engine?.isRunning == true else { throw AudioIssue.unavailable }
                // Retire a slot when rendered, before hardware latency. Waiting
                // for Bluetooth playback can otherwise fill the entire 80 ms queue.
                player.scheduleBuffer(pcm, completionCallbackType: .dataRendered) { [pending, onFirstRender] _ in
                    if pending.complete(peak: peak) { Task { @MainActor in onFirstRender() } }
                }
                if starting && pending.running {
                    // Packets arrive in short batches. Schedule the first frame
                    // after a 30 ms cushion, including for single-packet sounds.
                    let start = AVAudioTime(hostTime: mach_absolute_time() &+ AVAudioTime.hostTime(forSeconds: 0.030))
                    if #available(macOS 27.0, *) { try player.playAudio(at: start) }
                    else { player.play(at: start) }
                }
            } catch {
                if pending.finish() {
                    close()
                    Task { @MainActor [onFailure] in onFailure() }
                }
            }
        }
    }
    func stop() {
        if pending.finish() { queue.async { [self] in close() } }
    }
    private func close() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        decoder = nil
    }
}
