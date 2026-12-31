import AppKit
import Testing

@testable import LingjuNative

struct RenderTimelineTests {
    @MainActor @Test func offlinePreviewUsesTheLocalPreferenceOnlyAt60FPS() async throws {
        _ = NSApplication.shared
        var settings = try ClientSettings.defaults()
        settings.display.smoothPlayback = true
        settings.display.maxFPS = 30
        let panel = PreviewWindowController(settings: settings)
        defer { panel.close() }
        #expect(!panel.smoothPlayback)
        panel.startFullHD()
        #expect(panel.smoothPlayback)
        panel.stop()
        settings.display.smoothPlayback = false
        settings.display.maxFPS = 60
        let immediate = PreviewWindowController(settings: settings)
        defer { immediate.close() }
        #expect(!immediate.smoothPlayback)
        let media = LocalMedia(codec: .h264, fps: 60, kbps: 1000)
        let board = CalibrationBoard(dimensions: CGSize(width: 320, height: 180))
        let sample = try await media.render(board: board, source: nil, pts: 121)
        #expect(sample.frame.sourcePTS == 121)
    }

    @Test func firstPicturesAndDiscontinuitiesAreImmediate() {
        var clock = RenderTimeline()
        for i in 0..<4 {
            let value = clock.target(pts: Int64(i * 1000 / 60), now: 23 + Double(i) / 60)
            #expect(value == nil)
        }
        let now = 23 + Double(4) / 60
        let planned = clock.target(pts: 66, now: now)
        #expect(abs((planned ?? 0) - now - 0.002) < 0.000_01)
        let afterPause = clock.target(pts: 83, now: now + 0.080)
        #expect(afterPause == nil)
        let burst = clock.target(pts: 100, now: now + 0.081)
        #expect(burst == nil)
        clock.reset()
        let fresh = clock.target(pts: 116, now: now + 0.097)
        #expect(fresh == nil)
    }

    @Test func smoothingNeverAddsAFullDelayStepAfterAKeyframeOrPause() {
        var cadence = RenderTimeline()
        var index = 0
        for _ in 0..<20 {
            var previous = 0.0
            for i in 0..<48 {
                let now = Double(index) / 60
                let deadline = cadence.target(pts: Int64(index * 1000 / 60), now: now)
                if i < 4 { #expect(deadline == nil) }
                let due = deadline ?? now
                if i > 0 { #expect(due - previous <= 1.0 / 60 + 0.002_001) }
                if i >= 9 { #expect(abs(due - now - 0.012) < 0.000_001) }
                previous = due
                index += 1
            }
            // One unproduced source frame used to reinsert a 12 ms step.
            index += 1
        }
    }

    @Test func remoteTimestampsCannotHoldAFrameOrForceSchedulingForSlowerSources() {
        var clock = RenderTimeline()
        let values: [Int64?] = [0, Int64.min, Int64.max, -1, nil, 0, 0, 0, 0, 33, 66, 99, 132, 165, 198, 231]
        for (i, value) in values.enumerated() {
            let next = clock.target(pts: value, now: Double(i) / 60)
            #expect(next == nil)
        }
        let invalidNow = clock.target(pts: 1000, now: .infinity)
        #expect(invalidNow == nil)
        for i in 0..<120 {
            let next = clock.target(pts: Int64(i * 33), now: Double(i) / 30)
            #expect(next == nil)
        }
    }

    @Test func anEarlyArrivalCanNeverQueueAnExtraFrameOfDelay() {
        var clock = RenderTimeline()
        var planned = 0
        let pattern = [0.0, 0.0021, -0.0016, 0.0036, 0.0002, -0.001, 0.0006, 0.0044, -0.0033]
        var prior: Double?
        var longest = 0.0
        for i in 0..<600 {
            let now = Double(i) / 60 + pattern[i % pattern.count]
            if let target = clock.target(pts: Int64(i * 1000 / 60), now: now) {
                #expect(target > now && target <= now + 0.014)
                if let prior {
                    #expect(target > prior)
                    longest = max(longest, target - prior)
                }
                prior = target
                planned += 1
            }
        }
        #expect(planned == 596 && longest < 0.019)
    }

    @MainActor @Test func olderPreferencesRemainImmediateUntilExplicitlyChanged() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(file: folder.appendingPathComponent("settings.json"))
        var original = try ClientSettings.defaults()
        #expect(original.display.smoothPlayback == false)
        original.display.smoothPlayback = nil
        try store.save(original)
        let config = try SettingsWindowController(store: store)
        defer { config.close() }
        config.select(.display)
        let draft = try config.draft()
        #expect(!draft.display.prefersSmoothPlayback && draft.display.smoothPlayback == nil)
        #expect(try SettingsJSON.encode(draft) == SettingsJSON.encode(original))
        config.prepare60FPS()
        let recommended = try config.draft()
        #expect(recommended.display.maxFPS == 60 && recommended.display.prefersSmoothPlayback)
        #expect(SettingsDiff.describe(from: draft, to: recommended).contains("平滑显示"))
        #expect(try store.load() == original)
        try config.persist()
        #expect(try store.load() == recommended && store.previous() == nil)
    }

    @MainActor @Test func smoothPlaybackIsLocalToThisViewerAndCanBeToggledDuringTheSession() throws {
        _ = NSApplication.shared
        var settings = try ClientSettings.defaults()
        settings.server = ServerProfile(
            idServer: "trial.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        settings.display.maxFPS = 60
        let desk = try Device(id: "519832640", alias: "测试")
        let initial = try ViewerRequest(desk, settings)
        settings.display.smoothPlayback = true
        let selected = try ViewerRequest(desk, settings)
        #expect(try SettingsJSON.encode(initial) == SettingsJSON.encode(selected))
        let panel = SessionWindowController(session: try NativeSession(settings: settings))
        defer { panel.close() }
        try panel.update(.waiting)
        try panel.update(.approved(direct: true))
        try panel.update(
            .capabilities(
                .init(
                    epoch: 1, keyboard: false, clipboard: false, current: 0,
                    screens: [.init(index: 0, width: 1920, height: 1080)])))
        #expect(panel.smoothPlayback)
        panel.toggleSmoothPlayback()
        #expect(!panel.smoothPlayback && !panel.controlling)
        #expect(settings.display.prefersSmoothPlayback)
        panel.toggleSmoothPlayback()
        #expect(panel.smoothPlayback && !panel.controlling)
        settings.display.maxFPS = 30
        let slow = SessionWindowController(session: try NativeSession(settings: settings))
        defer { slow.close() }
        slow.toggleSmoothPlayback()
        #expect(!slow.smoothPlayback)
    }
}

extension RenderTimelineTests {
    @Test func missingWindowOrPressureCannotLeaveTimedFramesQueued() throws {
        var cadence = DisplaySchedule()
        for n in 0..<90 {
            let result = cadence.next(
                pts: Int64(n * 1000 / 60), now: Double(n) / 60, enabled: true, visible: false, ready: true)
            #expect(result == .immediate)
        }
        #expect(cadence.scheduled == 0)
        for n in 90..<100 {
            _ = cadence.next(
                pts: Int64(n * 1000 / 60), now: Double(n) / 60, enabled: true, visible: true, ready: true)
        }
        #expect(cadence.scheduled == 6)
        let busy = cadence.next(pts: 1667, now: 1.667, enabled: true, visible: true, ready: false)
        let again = cadence.next(pts: 1667, now: 1.668, enabled: true, visible: true, ready: false)
        #expect(busy == .discardPending && again == .wait)
        #expect(cadence.backoffs == 1)
        for n in 101..<159 {
            let result = cadence.next(
                pts: Int64(n * 1000 / 60), now: Double(n) / 60, enabled: true, visible: true, ready: true)
            #expect(result == .immediate)
        }
        for n in 161..<176 {
            _ = cadence.next(
                pts: Int64(n * 1000 / 60), now: Double(n) / 60, enabled: true, visible: true, ready: true)
        }
        #expect(cadence.scheduled > 6)
        let hide = cadence.next(pts: 2933, now: 2.933, enabled: true, visible: false, ready: true)
        #expect(hide == .immediate)
        let busyWhenImmediate = cadence.next(pts: 2950, now: 2.950, enabled: false, visible: true, ready: false)
        #expect(busyWhenImmediate == .wait)
        cadence.detach()
        let first = cadence.next(pts: 2967, now: 2.967, enabled: true, visible: true, ready: true)
        #expect(first == .immediate)
    }

    @MainActor @Test func hiddenVideoUsesImmediateSubmissionEvenWhenSmoothingIsSelected() async throws {
        _ = NSApplication.shared
        let surface = VideoSurface(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        defer { surface.clear() }
        let media = LocalMedia(codec: .h264, fps: 60, kbps: 1400)
        let board = CalibrationBoard(dimensions: CGSize(width: 320, height: 180))
        let result = try await media.render(board: board, source: nil, pts: 0)
        for i in 0..<32 {
            let image = FinishedImage(pixel: result.frame.pixel, sourcePTS: Int64(i * 1000 / 60))
            let accepted = try await FramePresentation.submit(waitForCapacity: {
                try await surface.waitForCapacity()
            }) {
                try surface.present(image, smooth: true)
            }
            #expect(accepted)
            try await Task.sleep(for: .milliseconds(16))
        }
        #expect(surface.schedule.scheduled == 0)
        #expect(surface.schedule.backoffs == 0)
    }
}

extension RenderTimelineTests {
    @Test func aPersistentImmediateQueueCanRecoverWithoutAnyScheduledDeadline() {
        var display = DisplaySchedule()
        for i in 0..<12 {
            let value = display.next(
                pts: Int64(i * 16), now: Double(i) / 60, enabled: false, visible: false, ready: true)
            #expect(value == .immediate)
        }
        let blocked = display.next(pts: 200, now: 0.20, enabled: false, visible: false, ready: false)
        #expect(blocked == .wait && display.backoffs == 0)
        display.recoverCapacity(now: 0.208)
        #expect(display.backoffs == 1 && display.scheduled == 0)
        let stillBusy = display.next(pts: 200, now: 0.208, enabled: false, visible: false, ready: false)
        #expect(stillBusy == .wait)
        let recovered = display.next(pts: 200, now: 0.209, enabled: false, visible: false, ready: true)
        #expect(recovered == .immediate)
        for i in 13...72 {
            let value = display.next(
                pts: Int64(i * 1000 / 60), now: Double(i) / 60, enabled: true, visible: true, ready: true)
            #expect(value == .immediate)
        }
        for i in 73...98 {
            _ = display.next(pts: Int64(i * 1000 / 60), now: Double(i) / 60,
                             enabled: true, visible: true, ready: true)
        }
        #expect(display.scheduled > 0 && display.backoffs == 1)
    }
}
