@preconcurrency import AVFAudio
import Darwin
import Foundation

// Accelerated, generated silence. Neither endpoint opens an audio device.
// Calls the production encoder, one-batch mailbox and decoder.
@main struct SoundSmoke {
    static func run(_ target: Int) throws {
        guard (100...360000).contains(target) else { throw AudioIssue.format }
        let encoder = try SystemOpusEncoder()
        let decoder = try SystemOpusDecoder()
        let mailbox = AudioMailbox()
        let backlog = SoundBacklog()
        var samples = target * 480
        var packets = 0
        var frames = 0
        var bytes = 0
        var turn = 0
        var peak: UInt64 = 0
        let pattern = [511, 93, 480, 240, 485, 111, 960, 1024]
        guard let pcm = AVAudioPCMBuffer(pcmFormat: encoder.format, frameCapacity: 1024),
            let channels = pcm.floatChannelData
        else { throw AudioIssue.unavailable }
        for n in 0..<2 { channels[n].initialize(repeating: 0, count: 1024) }
        while samples > 0 {
            try autoreleasepool {
                let n = min(pattern[turn % pattern.count], samples)
                turn += 1
                pcm.frameLength = UInt32(n)
                try encoder.append(pcm) { mailbox.push($0) }
                samples -= n
                for packet in mailbox.take() {
                    guard backlog.reserve() else { throw AudioIssue.unavailable }
                    let out = try decoder.decode(packet)
                    let magnitude = try SoundProgress.magnitude(out)
                    guard backlog.decoded(peak: magnitude) else { throw AudioIssue.unavailable }
                    // Model the render callback without creating an output node.
                    backlog.complete(peak: magnitude)
                    guard (1...1276).contains(packet.count), packets == 0 || out.frameLength == 480,
                        let data = out.floatChannelData
                    else { throw AudioIssue.invalidPacket }
                    for ch in 0..<2 {
                        let wave = UnsafeBufferPointer(start: data[ch], count: Int(out.frameLength))
                        guard wave.allSatisfy({ abs($0) < 0.001 }) else { throw AudioIssue.invalidPacket }
                    }
                    packets += 1
                    frames += Int(out.frameLength)
                    bytes += packet.count
                    if packets % 1000 == 0 || packets == target, case .observed(let size) = MemoryReading.current {
                        peak = max(size, peak)
                        if packets % 10000 == 0 || packets == target {
                            print(
                                String(
                                    format: "Opus packets=%d footprint=%.2f MiB peak=%.2f MiB", packets,
                                    Double(size) / 1_048_576, Double(peak) / 1_048_576))
                        }
                    }
                }
            }
        }
        mailbox.stop()
        let result = backlog.snapshot
        guard result.decoded == target, result.rendered == target, result.withSignal == 0,
            result.peak < SoundProgress.signalThreshold else { throw AudioIssue.invalidPacket }
        print("Simulated render callbacks=\(result.rendered) withSignal=\(result.withSignal) peak=\(result.peakLabel)")
        let priming = 480 * target - frames
        guard packets == target, (0..<480).contains(priming), !mailbox.failed, mailbox.take().isEmpty else {
            throw AudioIssue.invalidPacket
        }
        print(
            "Silence smoke OK: \(packets) Opus packets, \(bytes) bytes, \(frames) decoded frames, startup difference \(priming) frames"
        )
    }
    static func main() {
        do { try run(Int(CommandLine.arguments.dropFirst().first ?? "") ?? 30000) } catch {
            print("Silence smoke failed: \(error)")
            exit(1)
        }
    }
}
