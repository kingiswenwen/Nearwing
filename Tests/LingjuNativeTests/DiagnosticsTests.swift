import AppKit
import Testing

@testable import LingjuNative

struct DiagnosticsTests {
    @Test func thirtySimulatedMinutesOfMotionAndStillnessKeepOneRollingRTTWindow() {
        var metrics = SessionMetrics(start: 0)
        var input = LiveInputPolicy()
        metrics.approve(direct: false, at: 0)
        // Thirty seconds of typing/scrolling and thirty seconds of a still
        // desktop each minute. Heartbeat replies continue while video idles.
        for second in 0..<1_800 {
            let moving = second % 60 < 30
            if moving {
                for frame in 0..<30 {
                    let at = Double(second) + Double(frame) / 30
                    metrics.picture(width: 1920, height: 1080, codec: .hevc, at: at, submitted: true,
                                    sourcePTS: Int64(second * 1000 + frame * 1000 / 30))
                    input.picture()
                }
            }
            input.heartbeat(idleMS: moving ? 30 : 1_000)
            metrics.measure(.init(videoKbps: moving ? 1_800 : 0, rttMs: second < 1_740 ? 120 : 30,
                                  reply: UInt64(second + 1), transport: .relay), at: Double(second + 1))
        }
        let final = metrics.snapshot(at: 1_800)
        #expect(final.elapsed == "00:30:00" && final.route == "中转")
        #expect(final.submitted == 27_000 && final.cadence.checked == 26_970 && final.cadence.long == 0)
        #expect(final.rttSamples == 60 && final.p95 == 30 && final.fps == 0)
        #expect(input.ready && !input.stalled)
        input.heartbeat(idleMS: 8_000)
        input.heartbeat(idleMS: 1)
        #expect(!input.ready)
        input.picture()
        #expect(input.ready)
    }

    @Test func updateFormatOnlyWhenAnApprovedFrameChangesIt() {
        var metrics = SessionMetrics(start: 0)
        let unapproved = metrics.picture(width: 640, height: 360, codec: .h264, at: 0, submitted: true)
        #expect(!unapproved)
        metrics.approve(direct: true, at: 1)
        let initial = metrics.picture(width: 640, height: 360, codec: .h264, at: 2, submitted: true)
        #expect(initial)
        let repeatFrame = metrics.picture(width: 640, height: 360, codec: .h264, at: 3, submitted: true)
        #expect(!repeatFrame)
        let skipped = metrics.picture(width: 640, height: 360, codec: .hevc, at: 4, submitted: false)
        #expect(!skipped)
        #expect(metrics.snapshot(at: 4).resolution == "640 × 360 · H.264")
        let codecChange = metrics.picture(width: 640, height: 360, codec: .hevc, at: 5, submitted: true)
        #expect(codecChange)
        let sizeChange = metrics.picture(width: 360, height: 640, codec: .hevc, at: 6, submitted: true)
        #expect(sizeChange)
        metrics.switchDisplay(index: 1, count: 2)
        #expect(metrics.snapshot(at: 7).resolution == "等待画面")
        let afterSwitch = metrics.picture(width: 360, height: 640, codec: .hevc, at: 8, submitted: true)
        #expect(afterSwitch)
        let report = metrics.snapshot(at: 9)
        #expect(report.submitted == 5 && report.skipped == 1)
    }

    @Test func networkRttDoesNotIncludeConsentOrFirstFrameTime() throws {
        var model = SessionMetrics(start: 10)
        #expect(model.snapshot(at: 10).route == "待确认")
        model.waiting(at: 10.2)
        model.approve(direct: true, at: 13.2)
        model.picture(width: 1920, height: 1080, codec: .hevc, at: 13.25, submitted: true)
        model.measure(
            try LinkSample.parse(
                Data(#"{"videoKbps":2000,"rttMs":16,"videoBytes":123456,"reply":1,"transport":"UDP"}"#.utf8)),
            at: 14.2)
        let report = model.snapshot(at: 14.5)
        #expect(report.route.contains("UDP") && report.route.contains("直连"))
        #expect(report.linkMS == 200 && report.consentMS == 3000 && report.pictureMS == 50)
        #expect(report.rtt == 16 && report.videoBytes == 123456)
        #expect(report.submitted == 1 && report.skipped == 0)
        #expect(report.resolution.contains("1920") && report.resolution.contains("H.265"))
        let stale = model.snapshot(at: 19.5)
        #expect(stale.rtt == nil && stale.rate == nil)
        #expect(stale.videoBytes == 123456)
    }

    @Test func repeatProbesDoNotBiasTheWindowAndOldDataDoesNotSurviveSwitches() throws {
        var metrics = SessionMetrics(start: 0)
        metrics.approve(direct: false, at: 0)
        for i in 1...80 {
            let sample = LinkSample(
                videoKbps: i, rttMs: i, videoBytes: UInt64(i * 1000), reply: UInt64(i), transport: .relay)
            metrics.measure(sample, at: Double(i))
            metrics.measure(sample, at: Double(i) + 0.1)
        }
        let stats = metrics.snapshot(at: 80.2)
        #expect(stats.rttSamples == 60 && stats.median == 50 && stats.p95 == 77)
        #expect(stats.route == "中转")
        metrics.picture(width: 1280, height: 720, codec: .h264, at: 80.3, submitted: false)
        metrics.picture(width: 1280, height: 720, codec: .h264, at: 80.4, submitted: true)
        #expect(metrics.snapshot(at: 80.5).skipped == 1)
        metrics.switchDisplay(index: 1, count: 2)
        let updated = metrics.snapshot(at: 80.6)
        #expect(updated.resolution == "等待画面" && updated.monitor == "2 / 2")
        #expect(updated.pictureMS == 80400)
    }

    @Test func reportsAreBoundedAndDoNotTrustUnrecognizedTransportNames() throws {
        let raw = Data(#"{"videoKbps":1,"rttMs":5,"transport":"https://secret.example.test/"}"#.utf8)
        #expect(throws: ViewerError.protocolViolation) { try LinkSample.parse(raw) }
        var metrics = SessionMetrics(start: 30)
        metrics.approve(direct: true, at: 31)
        metrics.measure(
            LinkSample(videoKbps: 20, rttMs: nil, videoBytes: 3000, reply: 0, transport: .relay), at: 32)
        let report = metrics.snapshot(at: 32)
        #expect(report.route == "P2P 直连")
        #expect(
            !report.text.contains("example") && !report.text.contains("/Users/") && report.text.utf8.count < 2048)
        #expect(report.pictureMS == nil && report.consentMS == nil)
    }
}

extension DiagnosticsTests {
    @MainActor @Test func liveConnectionPanelUsesOnlyTheCurrentSessionAndReleasesOnClose() throws {
        _ = NSApplication.shared
        let window = SessionWindowController(session: try NativeSession())
        defer { window.close() }
        try window.update(.waiting)
        try window.update(.approved(direct: true))
        let profile = ViewerCapabilities(
            epoch: 2, keyboard: false, clipboard: false, current: 0,
            screens: [.init(index: 0, width: 640, height: 360)])
        try window.update(.capabilities(profile))
        try window.update(
            .statistics(.init(videoKbps: 1200, rttMs: 28, videoBytes: 20340, reply: 1, transport: .tcp)))
        let report = window.diagnostics
        #expect(report.route == "P2P 直连 · TCP" && report.monitor == "1 / 1")
        #expect(report.rtt == 28 && report.videoBytes == 20340)
        let panel = ConnectionPanel()
        panel.render(report, ended: false)
        #expect(panel.window?.isVisible == false && panel.summary == report.text)
        panel.close()
        #expect(panel.summary.isEmpty)
    }
}

extension DiagnosticsTests {
    @Test func onlyComparableSourceIntervalsCountTowardLiveLongFrameDiagnostics() {
        var model = SessionMetrics(start:0)
        func frame(_ pts:Int64?,_ now:Double, codec:MovieCodec = .h264, sent:Bool = true) {
            model.picture(width:1920,height:1080,codec:codec,at:now,submitted:sent,sourcePTS:pts)
        }
        frame(10,0.01)
        model.approve(direct:true,at:1)
        frame(16,1.0)
        frame(33,1.017)
        frame(50,1.080)
        frame(2050,3.080)
        frame(2066,3.096)
        let report = model.snapshot(at:3.11)
        #expect(report.cadence.checked == 3 && report.cadence.long == 1)
        #expect(report.cadence.maxMS == 63)
        #expect(report.text.contains("50 ms") && !report.text.contains("2066"))
        model.switchDisplay(index:1,count:2)
        frame(2083,4.0)
        model.recovering()
        frame(2100,5.0)
        frame(2117,6.0,codec:.hevc)
        frame(2133,6.03,codec:.hevc,sent:false)
        frame(2149,6.2,codec:.hevc)
        #expect(model.snapshot(at:7).cadence == report.cadence)
    }

    @Test func missingRepeatedAndReversedTimestampsCannotCreateStutterEvents() {
        var model = SessionMetrics(start:0)
        model.approve(direct:false,at:1)
        let timestamps: [Int64?] = [nil,nil,0,0,0,Int64.max,Int64.min,99,99,-1,nil]
        for (i,t) in timestamps.enumerated() {
            model.picture(width:640,height:480,codec:.h264,at:Double(i)+1,submitted:true,sourcePTS:t)
        }
        let sample = model.snapshot(at:12).cadence
        #expect(sample.checked == 0 && sample.long == 0 && sample.label == "—" && sample.maxMS == nil)
    }
}

extension DiagnosticsTests {
    @MainActor @Test func rendererQueueCounterIsSeparateFromSkippedAndDecodedFrames() throws {
        _ = NSApplication.shared
        var session = SessionMetrics(start: 0)
        session.approve(direct: true, at: 1)
        session.picture(width: 1920, height: 1080, codec: .h264, at: 1.1, submitted: true)
        session.picture(width: 1920, height: 1080, codec: .h264, at: 1.2, submitted: false)
        var report = session.snapshot(at: 2)
        report.displayFlushes = 3
        let panel = ConnectionPanel()
        defer { panel.close() }
        panel.render(report, ended: true)
        #expect(panel.summary.contains("清理显示队列　3 次"))
        #expect(report.submitted == 1 && report.skipped == 1 && report.recoveries == 0)
        #expect(report.text.utf8.count < 2048)
        #expect(SessionMetrics().snapshot().displayFlushes == 0)
        let root = try #require(panel.window?.contentView)
        let labels = root.subviews.compactMap { $0 as? NSTextField }
        #expect(labels.contains { $0.stringValue == "清理显示队列" })
        #expect(labels.allSatisfy { root.bounds.contains($0.frame) })
    }
}
