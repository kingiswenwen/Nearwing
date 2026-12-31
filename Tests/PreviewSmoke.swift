import AVFoundation
import AppKit
import Darwin

/// Exercise the same AppKit controller as ⌘T. Only the synthetic interactive
/// chart is selected. The panel never takes focus or receives user events.
@main @MainActor
enum PreviewSmoke {
    enum Failure: Error { case setup, interrupted, badFrame, lateOutput }

    final class Samples {
        var times = [Double]()
        var peak: UInt64 = 0
        var bytes = 0
        var planar = 0
        var badFrame = false

        func append(_ result: MediaResult, limit: Int) {
            guard times.count < limit else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if let last = times.last, now - last >= 0.050 {
                print(String(format: "preview long interval frame=%d gap=%.2fms encodeToDecode=%.2fms",
                             times.count + 1, (now-last)*1000, result.elapsed))
            }
            times.append(now)
            if result.frame.size != CGSize(width: 1920, height: 1080) || result.bytes <= 0 { badFrame = true }
            if CVPixelBufferGetPixelFormatType(result.frame.pixel)
                == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            {
                planar += 1
            }
            bytes += result.bytes
            if times.count == 1 || times.count.isMultiple(of: 6) || times.count == limit {
                if case .observed(let value) = MemoryReading.current { peak = max(value, peak) }
            }
        }
    }

    static func run(_ codec: MovieCodec, frames: Int) async throws -> Bool {
        var settings = try ClientSettings.defaults()
        settings.display.codec = codec == .hevc ? .h265 : .h264
        settings.display.maxFPS = 60
        let preview = PreviewWindowController(settings: settings)
        guard let window = preview.window else { throw Failure.setup }
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.orderBack(nil)
        window.display()
        defer { preview.close() }
        let samples = Samples()
        preview.observeSubmission = { samples.append($0, limit: frames) }
        preview.setSize(index: 1)
        let start = ProcessInfo.processInfo.systemUptime
        preview.startBoard()
        while samples.times.count < frames {
            guard preview.running, ProcessInfo.processInfo.systemUptime - start < 10 + Double(frames) / 15
            else { throw Failure.interrupted }
            try await Task.sleep(for: .milliseconds(40))
        }
        preview.stop()
        try await Task.sleep(for: .milliseconds(100))
        guard !preview.running && preview.pictureSize == .zero else { throw Failure.lateOutput }
        let labels = window.contentView?.subviews.compactMap { $0 as? NSTextField } ?? []
        guard
            labels.contains(where: { field in
                !field.isHidden && field.stringValue.contains(codec.title)
                    && field.stringValue.contains("最长间隔") && field.stringValue.contains("50 ms")
            })
        else { throw Failure.badFrame }
        guard !samples.badFrame, samples.peak > 0, let first = samples.times.first, let last = samples.times.last,
            last > first
        else { throw Failure.badFrame }
        let gaps = zip(samples.times.dropFirst(), samples.times).map { ($0 - $1) * 1000 }
        let stats = try FrameCost(samples: gaps, budget: 1000 / 60)
        let fps = Double(frames - 1) / (last - first)
        let worst = (300..<frames).map { 300 / (samples.times[$0] - samples.times[$0 - 300]) }.min() ?? 0
        let over50 = gaps.filter { $0 >= 50 }.count
        let double = gaps.filter { $0 >= 1000.0 / 30 }.count
        print(
            String(
                format:
                    "preview %@ 1920x1080 frames=%d first=%.2fms fps=%.2f worst5s=%.2f p95=%.2f p99=%.2f max=%.2f double=%d over50=%d peak=%.2fMiB NV12=%d Mbps=%.3f",
                codec.title, frames, (first - start) * 1000, fps, worst, stats.p95, stats.p99, stats.maximum,
                double, over50,
                Double(samples.peak) / 1_048_576, samples.planar,
                Double(samples.bytes * 8 * 60) / Double(frames) / 1e6))
        return (59.5...61).contains(fps) && worst >= 58 && stats.p99 < 1000 / 30 && over50 == 0
    }

    static func main() async {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let frames = Int(CommandLine.arguments.dropFirst().first ?? "") ?? 900
        guard (301...18000).contains(frames) else { exit(2) }
        do {
            var passed = true
            for codec in [MovieCodec.h264, .hevc] {
                if try await run(codec, frames: frames) == false { passed = false }
            }
            if !passed {
                print("The preview missed the 1080p60 frame budget.")
                exit(1)
            }
        } catch {
            print("Preview verification failed", error)
            exit(1)
        }
    }
}
