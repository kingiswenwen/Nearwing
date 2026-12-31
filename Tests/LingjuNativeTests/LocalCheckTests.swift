import AppKit
import Testing

@testable import LingjuNative

struct LocalCheckTests {
    @Test func footprintOnlyDescribesTheCurrentAppAndKnownChildren() {
        guard case .observed(let bytes) = MemoryReading.current else {
            Issue.record("Missing app footprint")
            return
        }
        #expect(bytes > 0)
        #expect(MemoryReading.child(Process()) == .inactive)
        let sample = AppMemory(
            main: .observed(4 * 1_048_576), viewer: .unavailable, host: .observed(8 * 1_048_576),
            transfer: .inactive)
        #expect(sample.labels == ["4.0 MiB", "8.0 MiB", "未知", "未运行"])
        #expect(!sample.summary.contains("PID") && !sample.summary.contains("/Users/"))
    }
    @Test func codecMeasurementUsesTheTimedPipelineAfterWarmup() async throws {
        let scenario = BenchScenario(width: 320, height: 180, fps: 30, frames: 8)
        for codec in [MovieCodec.h264, .hevc] {
            let sample = try await BenchEngine.measure(codec: codec, scenario: scenario)
            #expect(sample.p50 > 0 && sample.p95 >= sample.p50)
            #expect(sample.codec == codec && sample.kbps > 0 && sample.frames == 8)
            #expect(sample.videoBytes > 0 && sample.pixelCount == 320 * 180)
            #expect(sample.budgetMS > 33 && sample.budgetMS < 34)
            #expect(!sample.summary.contains("example") && !sample.summary.contains("/Users/"))
        }
    }
    @Test func benchmarkCannotRunAnInvalidProfileOrContinueAfterCancellation() async throws {
        for scenario in [
            BenchScenario(width: 0, height: 0, fps: 60, frames: 5),
            BenchScenario(width: 127, height: 64, fps: 60, frames: 5),
            BenchScenario(width: 640, height: 360, fps: 0, frames: 5),
            BenchScenario(width: 640, height: 360, fps: 60, frames: 0)
        ] {
            await #expect(throws: MediaFailure.self) {
                try await BenchEngine.measure(codec: .h264, scenario: scenario)
            }
        }
        let task = Task {
            try await BenchEngine.measure(
                codec: .h264, scenario: .init(width: 1280, height: 720, fps: 60, frames: 60))
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
    @MainActor @Test func openingAndClosingBenchDoesNotStartASessionOrRetainATimer() async throws {
        _ = NSApplication.shared
        let panel = LocalCheckWindowController(memory: {
            AppMemory(main: .current, viewer: .inactive, host: .inactive, transfer: .inactive)
        })
        #expect(!panel.testing && panel.window?.isVisible == false)
        panel.beginQuickCheck()
        for _ in 0..<150 where panel.testing { try await Task.sleep(for: .milliseconds(15)) }
        #expect(panel.quickPassed && !panel.testing)
        panel.beginBenchmark()
        panel.close()
        #expect(!panel.testing && !panel.polling)
    }
}

extension LocalCheckTests {
    @Test func encoderTuningFollowsTheLocalPreferenceAndCodec() throws {
        for option in ClientSettings.Quality.allCases {
            #expect(EncodingTuning.choice(.h264, quality: option) == .standard)
            #expect(EncodingTuning.choice(.hevc, quality: option) == (option == .smooth ? .speed : .standard))
        }
        for mode in [EncodingTuning.standard, .speed] {
            let encoder = try FrameEncoder(width: 640, height: 360, fps: 30, kbps: 1800, codec: .hevc, tuning: mode)
            let pixels = try encoder.buffer()
            try CalibrationBoard(dimensions: CGSize(width: 640, height: 360)).paint(pixels, time: 0)
            let video = try encoder.compress(pixels, pts: 0)
            let frame = FinishedImage(pixel: try FrameDecoder().decode(video))
            #expect(frame.size == CGSize(width: 640, height: 360))
            if mode == .standard { #expect(!encoder.speedSelected) }
        }
    }
}

extension LocalCheckTests {
    @Test func oneLongFrameIsVisibleEvenWhenTheMedianAndP95MeetBudget() throws {
        let costs = Array(repeating: 9.5, count: 179) + [135.0]
        let stats = try FrameCost(samples: costs, budget: 1000 / 60)
        #expect(stats.p50 == 9.5 && stats.p95 == 9.5 && stats.p99 == 9.5)
        #expect(stats.maximum == 135 && stats.overBudget == 1)
        #expect(throws: MediaFailure.self) { try FrameCost(samples: [], budget: 10) }
        #expect(throws: MediaFailure.self) { try FrameCost(samples: [Double.nan], budget: 10) }
    }
    @Test func nativeMeasurementExercisesTheLivePixelLayoutAndCountsActualSamples() async throws {
        let test = BenchScenario(width: 640, height: 360, fps: 60, frames: 12)
        for codec in [MovieCodec.h264, .hevc] {
            let sample = try await BenchEngine.measure(codec: codec, scenario: test)
            #expect(sample.nativePixels)
            #expect(sample.maximum >= sample.p99 && sample.p99 >= sample.p95)
            #expect((0...12).contains(sample.overBudget))
            #expect(
                sample.summary.contains("NV12") && sample.summary.contains("超预算") && sample.summary.contains("最慢"))
        }
    }
}

extension LocalCheckTests {
    @Test func combinedFootprintUsesOnlyCompleteSnapshotsAndNeverSumsIndependentPeaks() {
        let mib: UInt64 = 1_048_576
        let first = AppMemory(main:.observed(18*mib),viewer:.observed(9*mib),host:.inactive,transfer:.inactive)
        let second = AppMemory(main:.observed(22*mib),viewer:.inactive,host:.observed(4*mib),transfer:.observed(2*mib))
        let partial = AppMemory(main:.observed(56*mib),viewer:.unavailable,host:.inactive,transfer:.inactive)
        let overflow = AppMemory(main:.observed(UInt64.max),viewer:.observed(1),host:.inactive,transfer:.inactive)
        var readings = MemorySamples()
        #expect(first.total == .observed(27*mib))
        #expect(second.total == .observed(28*mib))
        #expect(partial.total == .unavailable && overflow.total == .unavailable)
        readings.record(first)
        readings.record(second)
        readings.record(partial)
        readings.record(first)
        #expect(readings.peak == .observed(28*mib))
        #expect(first.summary.contains("27.0 MiB"))
        #expect(!partial.summary.contains("合计　56.0"))
    }
}
