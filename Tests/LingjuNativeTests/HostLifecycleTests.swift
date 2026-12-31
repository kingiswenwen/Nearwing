import AppKit
import Foundation
import LocalAuthentication
import Testing
@preconcurrency import ScreenCaptureKit

@testable import LingjuNative

private final class TestVault: HostSecrets {
    var data: [String: Data] = [:]
    var locked = false
    var interactiveReads = 0
    func load(_ key: String, interactive: Bool) throws -> Data? {
        if interactive { interactiveReads += 1 }
        if locked { throw HostIssue.keychainLocked }
        return data[key]
    }
    func save(_ value: Data, key: String) throws { data[key] = value }
    func remove(_ key: String) throws { data.removeValue(forKey: key) }
}

@MainActor private final class DemoTransport: HostTransport {
    var sent: [Data] = []
    var stopped = false
    private var waiting: CheckedContinuation<HostNotice, Error>?
    private var backlog = [HostNotice]()
    func next() async throws -> HostNotice {
        if stopped { throw HostIssue.interrupted }
        if !backlog.isEmpty { return backlog.removeFirst() }
        return try await withCheckedThrowingContinuation { waiting = $0 }
    }
    func push(_ raw: String) throws {
        let notice = try HostNotice.parse(Data(raw.utf8))
        if let waiting {
            self.waiting = nil
            waiting.resume(returning: notice)
        } else {
            backlog.append(notice)
        }
    }
    func send(_ data: Data) { sent.append(data) }
    func stop() {
        stopped = true
        waiting?.resume(throwing: CancellationError())
        waiting = nil
    }
}
@MainActor private final class SyntheticSource: HostCapture {
    var began = 0
    private(set) var soundStarted = false
    private(set) var soundStopped = false
    func startSound() async throws { soundStarted = true }
    func stopSound() { soundStopped = true }
    var stopped = false
    var failed = false
    var frame: FinishedImage?
    var pendingImage: Bool { frame != nil }
    var pulls = 0
    var notify: (@Sendable () -> Void)?
    func watchFrames(_ callback: @escaping @Sendable () -> Void) -> Bool {
        notify = callback
        return true
    }
    func begin(screen: HostDisplay, grant: HostGrant) async throws {
        began += 1
        let encoder = try FrameEncoder(width: grant.width, height: grant.height, fps: 30, kbps: 800, codec: .h264)
        let pixels = try encoder.buffer()
        try CalibrationBoard(dimensions: screen.pixels).paint(pixels, time: 0)
        frame = FinishedImage(pixel: pixels)
    }
    private var still: FinishedImage?
    private(set) var paused = false
    func pausePictures(_ paused: Bool) {
        self.paused = paused
        if !paused { frame = nil }
    }
    func take(refresh: Bool) -> FinishedImage? {
        pulls += 1
        guard !paused else { return nil }
        guard let frame else { return refresh ? still : nil }
        still = frame
        self.frame = nil
        return frame
    }
    func stop() {
        stopped = true
        still = nil
        frame = nil
    }
}
@MainActor private final class TestInput: HostInputSink {
    var received = [HostSystemEvent]()
    func submit(_ events: [HostSystemEvent]) throws { received.append(contentsOf: events) }
}

@MainActor private final class Rig {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let screen = HostDisplay(
        id: 9, uuid: UUID().uuidString, name: "测试屏幕", bounds: CGRect(x: -640, y: 0, width: 640, height: 360),
        pixels: CGSize(width: 640, height: 360))
    var feed = DemoTransport()
    var video = SyntheticSource()
    var testEncoder: PausedEncoder?
    let sink = TestInput()
    let syncBoard = SyntheticSyncBoard()
    var allowScreen = true
    var allowInput = true
    var bindingAvailable = true
    var visible = true
    var owner = true
    var verified = 0
    var directStarts = 0
    var textAuth = 0
    var duringTextAuth: (@MainActor () async throws -> Void)?
    var starts = 0
    var launchedTrust: Data?
    var screens = true
    var replacement: HostDisplay?
    var settings: ClientSettings
    let vault = TestVault()
    let profile: HostStore
    var host: HostCoordinator!

    init(audit: PermissionRecheck? = nil) throws {
        settings = try ClientSettings.defaults()
        settings.server = ServerProfile(
            idServer: "desk.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        profile = HostStore(
            store: SettingsStore(file: folder.appendingPathComponent("settings.json")), secrets: vault)
        try profile.store.save(settings)
        host = HostCoordinator(
            storage: profile,
            environment: HostEnvironment(
                displays: { [unowned self] in self.screens ? [self.replacement ?? self.screen] : [] },
                screenAccess: { [unowned self] in self.allowScreen },
                inputAccess: { [unowned self] in self.allowInput },
                recheck: audit,
                authenticate: { [unowned self] in
                    self.verified += 1
                    if !self.owner { throw HostIssue.cancelled }
                },
                authenticateText: { [unowned self] in
                    self.textAuth += 1
                    try await self.duringTextAuth?()
                    if !self.owner { throw HostIssue.cancelled }
                },
                connect: { [unowned self] _, record in
                    self.starts += 1
                    self.launchedTrust = record.trustedViewer
                    return self.feed
                },
                listen: { [unowned self] _, _, _ in
                    self.directStarts += 1
                    return self.feed
                },
                interfaceAvailable: { [unowned self] _ in self.bindingAvailable },
                capture: { [unowned self] in self.video },
                encoder: { [unowned self] grant, display in
                    if let testEncoder = self.testEncoder { return testEncoder }
                    return HostEncoder(
                        grant: grant, maxKbps: display.maxKbps, qualityPreference: display.quality,
                        h264LowLatency: display.prefersH264LowLatency)
                },
                input: { [unowned self] in self.sink }, clipboard: syncBoard))
        host.showSession = { [unowned self] _ in self.visible }
    }
    func start(_ auto: Bool, resume: Bool = false, exchange: HostExchange = .init()) async throws {
        var record = try HostRecord.create(for: settings)
        record.options.exchange = exchange
        record.options.input = true
        record.options.resume = resume
        if auto {
            let p = HostPassword.generate()
            try record.configure(mode: .unattended, secret: p, confirmation: p)
        }
        try await host.enable(record: record, settings: settings)
    }
    func offer(_ auto: Bool) throws {
        try feed.push(#"{"kind":"registered"}"#)
        try feed.push(
            #"{"kind":"offer","token":31,"input":true,"direct":true,"peer":"示例","automatic":\#(auto),"fps":30,"codec":"h264","quality":"balanced"}"#
        )
    }
    func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<250 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(8))
        }
        throw HostIssue.interrupted
    }
    func cleanup() {
        host.stop()
        try? FileManager.default.removeItem(at: folder)
    }
}

@MainActor struct HostLifecycleTests {
    @Test func updateRestartWaitsForStandbyAndDirectListenersWithoutStoppingEither() async throws {
        _ = NSApplication.shared
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        let home = try HomeWindowController(store: r.profile.store)
        defer { home.close() }
        let shell = HostShell(home: home, host: r.host)
        // Keep the fixture entirely offscreen, without creating a menu bar
        // item, opening windows, touching the Keychain or launching a helper.
        r.host.onChange = nil
        r.host.showSession = { _ in true }
        r.host.sessionVisible = { true }
        #expect(!shell.blocksUpdateRestart)
        let picker = TestDisplayPicker()
        audit.screen.choose(using: picker)
        #expect(shell.blocksUpdateRestart)
        picker.deliver?(.chosen(r.screen))
        #expect(shell.blocksUpdateRestart)
        audit.screen.cancelPicker()
        #expect(!shell.blocksUpdateRestart)

        try await r.start(false)
        #expect(shell.blocksUpdateRestart && r.host.running && !r.feed.stopped)
        try r.offer(false)
        try await r.wait { r.host.awaitingApproval }
        #expect(shell.blocksUpdateRestart && r.host.awaitingApproval && r.feed.sent.isEmpty)
        r.host.suspend()
        #expect(shell.blocksUpdateRestart && r.host.canRetryStandby && !r.host.running)
        r.host.stop()
        #expect(!shell.blocksUpdateRestart)

        r.feed = DemoTransport()
        let endpoint = try PeerEndpoint(.listen, address: "::1", port: "49322", family: .ipv6)
        let password = HostPassword.generate()
        let record = try HostRecord.forDirectAccess(password, confirm: password)
        try await r.host.enable(record: record, settings: r.settings, listener: endpoint, testMinutes: 1)
        #expect(shell.blocksUpdateRestart && r.host.listener == endpoint && !r.feed.stopped)
        r.host.stop()
        #expect(!shell.blocksUpdateRestart && r.video.began == 0 && r.sink.received.isEmpty)
    }

    @Test func updateRestartProtectsEphemeralDraftsAndConfirmation() async throws {
        _ = NSApplication.shared
        let r = try Rig()
        defer { r.cleanup() }
        let home = try HomeWindowController(store: r.profile.store)
        let owner = try #require(home.window)
        owner.alphaValue = 0
        owner.animationBehavior = .none
        owner.orderBack(nil)
        defer { home.close() }
        let sheet = WorkspaceStyle.alert("folder")
        sheet.window.alphaValue = 0
        sheet.window.animationBehavior = .none
        sheet.addButton(withTitle: "取消")
        #expect(!home.blocksUpdateRestart)
        sheet.beginSheetModal(for: owner) { _ in }
        try #require(owner.attachedSheet === sheet.window)
        #expect(home.blocksUpdateRestart && owner.attachedSheet === sheet.window)
        owner.endSheet(sheet.window, returnCode: .cancel)
        for _ in 0..<100 where owner.attachedSheet != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!home.blocksUpdateRestart)
        let peer = try PeerWindowController(host: r.host, interfaces: { _ in [] }, displays: { [] })
        defer { peer.close() }
        #expect(!peer.blocksUpdateRestart)
        let address = try #require(peer.window?.contentView?.subviews.compactMap { $0 as? NSTextField }
            .first { $0.accessibilityLabel() == "对方域名或地址" })
        address.stringValue = "desk.example.test"
        #expect(peer.blocksUpdateRestart)
        address.stringValue = ""
        #expect(!peer.blocksUpdateRestart && r.directStarts == 0)
        let host = try HostWindowController(host: r.host, login: ReadyLogin())
        defer { host.close() }
        #expect(!host.blocksUpdateRestart)
        try host.loadRecord(readIdentity: true)
        let reads = r.vault.interactiveReads
        #expect(!host.blocksUpdateRestart)
        let method = try #require(host.window?.contentView?.subviews.compactMap { $0 as? NSScrollView }
            .first?.documentView?.subviews.compactMap { $0 as? NSSegmentedControl }.first)
        method.selectedSegment = 1
        #expect(host.blocksUpdateRestart)
        method.selectedSegment = 0
        #expect(!host.blocksUpdateRestart && r.vault.interactiveReads == reads && !r.host.enabled)
    }

    @Test func ownerCanPairOnlyWhileStoppedAndRevokeWithoutResuming() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true, resume: true)
        let first = try #require(try r.profile.record(for: r.settings, interactive: false))
        let key = Data(1...32)
        await #expect(throws: HostIssue.busy) { try await r.host.updateTrust(key, for: first, settings: r.settings) }
        r.host.stop()
        r.owner = false
        await #expect(throws: HostIssue.cancelled) { try await r.host.updateTrust(key, for: first, settings: r.settings) }
        r.owner = true
        try await r.host.updateTrust(key, for: first, settings: r.settings)
        let paired = try #require(try r.profile.record(for: r.settings, interactive: false))
        #expect(paired.trustedViewer == key && !paired.options.resume)
        #expect(try r.profile.restored(r.settings) == nil)
        await #expect(throws: SettingsIssue.changedOnDisk) {
            try await r.host.updateTrust(nil, for: first, settings: r.settings)
        }
        try await r.host.updateTrust(nil, for: paired, settings: r.settings)
        let revoked = try #require(try r.profile.record(for: r.settings, interactive: false))
        #expect(revoked.trustedViewer == nil && !r.host.enabled && r.starts == 1)
    }

    @Test func oldSettingsCannotEraseANewPairOrRestoreRevokedTrust() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true)
        r.host.stop()
        let before = try #require(try r.profile.record(for: r.settings, interactive: false))
        let key = Data(1...32)
        try await r.host.updateTrust(key, for: before, settings: r.settings)
        await #expect(throws: SettingsIssue.changedOnDisk) {
            try await r.host.enable(record: before, settings: r.settings)
        }
        var draft = before
        try draft.configure(mode: .ask, secret: "", confirmation: "")
        await #expect(throws: SettingsIssue.changedOnDisk) {
            try await r.host.enable(record: draft, settings: r.settings, replacing: before.generation)
        }
        let paired = try #require(try r.profile.record(for: r.settings, interactive: false))
        #expect(paired.trustedViewer == key && !r.host.enabled)
        try await r.host.updateTrust(nil, for: paired, settings: r.settings)
        await #expect(throws: SettingsIssue.changedOnDisk) {
            try await r.host.enable(record: paired, settings: r.settings)
        }
        let revoked = try #require(try r.profile.record(for: r.settings, interactive: false))
        #expect(revoked.trustedViewer == nil && revoked.verifier != nil)
        var stale = revoked
        stale.trustedViewer = key
        await #expect(throws: SettingsIssue.changedOnDisk) {
            try await r.host.enable(record: stale, settings: r.settings)
        }
        try r.host.resetIdentity(settings: r.settings)
        await #expect(throws: SettingsIssue.changedOnDisk) {
            try await r.host.enable(record: paired, settings: r.settings)
        }
        #expect(r.vault.data.isEmpty && !r.host.enabled && r.starts == 1)
    }

    @Test func pairedStandbyRestoresTheSameViewerUntilRevocation() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true)
        r.host.stop()
        let first = try #require(try r.profile.record(for: r.settings, interactive: false))
        let key = Data(1...32)
        try await r.host.updateTrust(key, for: first, settings: r.settings)
        var paired = try #require(try r.profile.record(for: r.settings, interactive: false))
        paired.options.resume = true
        r.feed = DemoTransport()
        try await r.host.enable(record: paired, settings: r.settings)
        #expect(r.launchedTrust == key && r.host.hasTrustedViewer && r.host.resumeConfirmed)
        r.host.shutdown()
        r.launchedTrust = nil
        r.feed = DemoTransport()
        let restarted = HostCoordinator(storage: r.profile, environment: r.host.environment)
        defer { restarted.shutdown() }
        let approvals = r.verified
        try restarted.restore()
        #expect(restarted.running && restarted.deviceID == first.id && restarted.hasTrustedViewer)
        #expect(r.launchedTrust == key && r.verified == approvals && r.vault.interactiveReads == 0)
        restarted.stop()
        let latest = try #require(try r.profile.record(for: r.settings, interactive: false))
        try await restarted.updateTrust(nil, for: latest, settings: r.settings)
        try restarted.restore()
        #expect(!restarted.enabled)
        let revoked = try #require(try r.profile.record(for: r.settings, interactive: false))
        r.feed = DemoTransport()
        try await restarted.enable(record: revoked, settings: r.settings)
        #expect(restarted.running && !restarted.hasTrustedViewer && r.launchedTrust == nil)
        #expect(revoked.verifier != nil && revoked.salt == first.salt)
    }

    @Test(arguments: [HostMode.unattended, .ask, .files])
    func confirmedCredentialChangesCanStillClearCurrentTrust(mode: HostMode) async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true)
        r.host.stop()
        let first = try #require(try r.profile.record(for: r.settings, interactive: false))
        try await r.host.updateTrust(Data(1...32), for: first, settings: r.settings)
        var change = try #require(try r.profile.record(for: r.settings, interactive: false))
        let baseline = change.generation
        let replacement = mode == .unattended ? HostPassword.generate() : ""
        try change.configure(mode: mode, secret: replacement, confirmation: replacement)
        if mode == .files { change.options = HostOptions(mode: .files, exchange: HostExchange(files: true)) }
        r.feed = DemoTransport()
        try await r.host.enable(record: change, settings: r.settings, replacing: baseline)
        let stored = try #require(try r.profile.record(for: r.settings, interactive: false))
        #expect(stored.options.mode == mode && stored.trustedViewer == nil && !r.host.hasTrustedViewer)
        #expect((stored.verifier != nil) == (mode == .unattended))
    }

    @Test func noPermissionNoHostAndNoSystemChanges() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        r.allowScreen = false
        await #expect(throws: HostIssue.noScreenAccess) { try await r.start(true) }
        r.allowScreen = true
        r.allowInput = false
        await #expect(throws: HostIssue.noInputAccess) { try await r.start(true) }
        r.allowInput = true
        r.owner = false
        await #expect(throws: HostIssue.cancelled) { try await r.start(true, resume: true) }
        #expect(r.starts == 0 && !r.host.running && r.video.began == 0)
        #expect(try r.profile.restored(r.settings) == nil)
    }

    @Test func manualRequestsRemainIdleAndRejectWithoutCapture() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(false)
        try r.offer(false)
        try await r.wait { r.host.pending != nil }
        #expect(r.feed.sent.isEmpty && r.video.began == 0 && r.host.active == nil)
        r.host.decline()
        try await r.wait { r.feed.sent.count == 1 }
        try r.feed.push(#"{"kind":"ended","cooldown":false}"#)
        try await r.wait { r.host.pending == nil }
        #expect(r.video.began == 0 && r.sink.received.isEmpty)
        #expect(r.host.running)
    }

    @Test func automaticNeedsVisibleNoticeAndFirstFrameAndStopsOnPermissionRevocation() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true, resume: true)
        #expect(r.verified == 1 && r.video.began == 0)
        try r.offer(true)
        try await r.wait { r.feed.sent.count == 1 }
        #expect(r.video.began == 0)
        try r.feed.push(#"{"kind":"active","token":31,"input":true}"#)
        try await r.wait { r.feed.sent.count == 2 }
        #expect(r.video.began == 1 && r.feed.sent[1][4] == 0)
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        try r.feed.push(#"{"kind":"key","token":31,"code":55,"down":true,"press":false}"#)
        try await r.wait { r.sink.received.count == 1 }
        r.allowInput = false
        r.host.checkNow()
        #expect(!r.host.running && r.feed.stopped && r.video.stopped)
        #expect(r.sink.received.last == .key(code: 55, down: false, flags: 0, repeatKey: false))
        #expect(try r.profile.restored(r.settings) == nil)
    }

    @Test func invisibleOrRemovedDisplaysCannotBeShared() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true)
        r.visible = false
        try r.offer(true)
        try await r.wait { !r.host.running || !r.feed.sent.isEmpty }
        #expect(r.video.began == 0)
        r.screens = false
        r.host.checkNow()
        #expect(!r.host.running)
    }

    @Test func closeResumeSleepAndConfigChangeDoNotRestoreAnActiveGrant() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true, resume: true)
        let id = r.host.deviceID
        r.host.shutdown()
        #expect(r.feed.stopped)
        r.feed = DemoTransport()
        try r.host.restore()
        #expect(r.starts == 2 && r.verified == 1 && r.host.deviceID == id && r.host.active == nil)
        r.host.suspend()
        #expect(r.feed.stopped)
        r.feed = DemoTransport()
        try r.host.wake()
        #expect(r.starts == 3 && r.host.active == nil && r.video.began == 0)
        var newSettings = r.settings
        newSettings.server = nil
        try r.profile.store.save(newSettings)
        r.host.checkNow()
        #expect(!r.host.running && r.feed.stopped)
        try r.profile.store.save(r.settings)
        try r.host.restore()
        #expect(!r.host.running && r.starts == 3)
    }
}

extension HostLifecycleTests {
    @Test func cooldownEndsWithoutRestoringAnExpiredGrant() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true)
        try r.feed.push(#"{"kind":"registered"}"#)
        try r.feed.push(#"{"kind":"ended","cooldown":true}"#)
        try await r.wait { r.host.cooldown }
        try r.feed.push(#"{"kind":"resumed"}"#)
        try await r.wait { !r.host.cooldown }
        #expect(r.host.registered && r.host.running && r.host.active == nil && r.video.began == 0)
    }

    @Test func endingASessionWhileAFrameIsInFlightPreventsLateInput() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true)
        try r.offer(true)
        try await r.wait { r.feed.sent.count == 1 }
        try r.feed.push(#"{"kind":"active","token":31,"input":true}"#)
        try await r.wait { r.feed.sent.count == 2 }
        r.host.disconnect()
        #expect(r.video.stopped && r.host.active == nil && r.host.running)
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        try r.feed.push(#"{"kind":"key","token":31,"code":55,"down":true,"press":false}"#)
        try r.feed.push(#"{"kind":"ended","cooldown":false}"#)
        try await r.wait { r.host.status == "等待连接" }
        #expect(r.sink.received.isEmpty)
    }

    @Test func lossOfTheLocalConnectionIndicatorStopsFurtherInput() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        r.host.sessionVisible = { [weak r] in r?.visible == true }
        try await r.start(true)
        try r.offer(true)
        try await r.wait { r.feed.sent.count == 1 }
        try r.feed.push(#"{"kind":"active","token":31,"input":true}"#)
        try await r.wait { r.feed.sent.count == 2 }
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        r.visible = false
        try r.feed.push(#"{"kind":"key","token":31,"code":55,"down":true,"press":false}"#)
        try await r.wait { !r.host.running || !r.sink.received.isEmpty }
        #expect(r.sink.received.isEmpty && !r.host.running && r.video.stopped)
    }

    @Test func deniedInputInApprovalCanOnlyStartAReadOnlyStream() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(false)
        try r.offer(false)
        try await r.wait { r.host.pending != nil }
        try r.host.allow(input: false)
        try r.feed.push(#"{"kind":"active","token":31,"input":false}"#)
        try await r.wait { r.feed.sent.count == 2 }
        #expect(r.host.active?.input == false)
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        try r.feed.push(#"{"kind":"text","token":31,"text":"不得转发"}"#)
        try await r.wait { !r.host.running }
        #expect(r.sink.received.isEmpty)
    }
}

extension HostLifecycleTests {
    @Test func delayedKeychainAvailabilityNeverTriggersInteractiveAccessOrReusesAGrant() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true, resume: true)
        r.host.suspend()
        r.vault.locked = true
        r.feed = DemoTransport()
        try r.host.wake()
        #expect(r.host.enabled && !r.host.running && r.starts == 1)
        #expect(r.video.began == 0 && r.vault.interactiveReads == 0)
        r.vault.locked = false
        try r.host.wake()
        #expect(r.starts == 2 && r.host.running && r.host.active == nil)
        r.host.shutdown()
        r.feed = DemoTransport()
        r.vault.locked = true
        try r.host.restore()
        #expect(r.host.enabled && !r.host.running && r.vault.interactiveReads == 0)
        r.host.stop()
        r.vault.locked = false
        try r.host.wake()
        try r.host.restore()
        #expect(r.starts == 2 && !r.host.enabled && r.video.began == 0)
    }

    @Test func aDifferentKeychainGenerationCannotBeResumedAfterSleep() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true, resume: true)
        r.host.suspend()
        let replacement = try HostRecord.create(for: r.settings)
        try r.profile.commit(replacement, settings: r.settings)
        #expect(throws: HostIssue.invalidIdentity) { try r.host.wake() }
        #expect(!r.host.enabled && !r.host.running && r.starts == 1)
    }
}

@MainActor private final class MemoryClipboard: LocalTextBoard, SyncTextBoard {
    var reads = 0
    var writes = [String]()
    var readFailure: TextExchangeIssue?
    var writeFailure: TextExchangeIssue?
    var value = "来自本机"
    var revision = 0
    var onRead: (() -> Void)?
    func readForSync() throws -> SyncRead {
        onRead?()
        return try read().map(SyncRead.text) ?? .skipped(.nonText)
    }
    func writeFromSync(_ text: String) throws -> Int { try write(text); return revision }
    func read() throws -> String? {
        reads += 1
        if let readFailure { throw readFailure }
        return value
    }
    func write(_ text: String) throws {
        if let writeFailure { throw writeFailure }
        writes.append(text)
    }
}

extension HostLifecycleTests {
    @Test(arguments: [false, true])
    func pairedPanelReflectsEachStopWithoutEndingControl(local: Bool) async throws {
        _ = NSApplication.shared
        let rig = try Rig()
        let host = try #require(rig.host)
        let panel = HostSessionPanel()
        defer { rig.cleanup(); panel.close() }
        let root = try #require(panel.window?.contentView)
        let buttons = root.subviews.compactMap { $0 as? NSButton }
        let sync = try #require(buttons.first { $0.accessibilityIdentifier() == "host-stop-clipboard" })
        let sound = try #require(buttons.first { $0.accessibilityIdentifier() == "host-stop-audio" })
        func shows(_ value: String) -> Bool {
            root.subviews.compactMap { $0 as? NSTextField }.contains {
                !$0.isHidden && $0.stringValue == value && root.bounds.contains($0.frame)
            }
        }
        host.sessionVisible = { true }
        host.onChange = { [weak host] in
            guard let host, let request = host.session else { return }
            panel.refresh(request, host: host)
        }
        panel.stopSync = { [weak host] in host?.stopClipboardSync() }
        panel.mute = { [weak host] in host?.mute() }
        var record = try HostRecord.create(for: rig.settings)
        let password = HostPassword.generate()
        try record.configure(mode: .unattended, secret: password, confirmation: password)
        record.trustedViewer = Data(1...32)
        record.options.input = true
        record.options.exchange = .init(clipboard: true, autoClipboard: true, unattendedAudio: true)
        try rig.profile.commit(record, settings: rig.settings)
        try await host.enable(record: record, settings: rig.settings)
        try rig.feed.push(#"{"kind":"registered"}"#)
        try rig.feed.push(
            #"{"kind":"offer","token":54,"input":true,"clipboard":true,"autoClipboard":true,"audio":true,"direct":false,"peer":"示例","automatic":true,"fps":30,"codec":"h264","quality":"balanced"}"#)
        try await rig.wait { rig.feed.sent.count == 1 }
        try rig.feed.push(
            #"{"kind":"active","token":54,"input":true,"clipboard":true,"autoClipboard":true,"audio":true,"paired":true}"#)
        try await rig.wait { rig.feed.sent.count == 2 }
        try rig.feed.push(#"{"kind":"sent","token":54}"#)
        try await rig.wait { host.syncingClipboard && rig.video.soundStarted }
        #expect(!sync.isHidden && sync.isEnabled && !sound.isHidden && sound.isEnabled)
        #expect(!shows("系统声音已停止") && !shows("自动同步已停止"))
        if local {
            sync.performClick(nil)
            #expect(shows("自动同步已停止") && !host.syncingClipboard && !host.canStopClipboardSync)
            #expect(!sound.isHidden && sound.isEnabled && !rig.video.soundStopped)
            sound.performClick(nil)
            #expect(shows("系统声音已停止") && rig.video.soundStopped)
            #expect(rig.feed.sent.count == 4)
        }
        try rig.feed.push(#"{"kind":"audioOff","token":54}"#)
        try await rig.wait { host.active?.audio == false }
        if !local {
            #expect(shows("系统声音已停止") && rig.video.soundStopped)
            #expect(!sync.isHidden && sync.isEnabled && host.syncingClipboard)
        }
        try rig.feed.push(#"{"kind":"clipboardOff","token":54}"#)
        try await rig.wait { host.active?.clipboard == false }
        #expect(shows("系统声音已停止") && shows("自动同步已停止"))
        #expect(sync.isHidden && sound.isHidden && panel.canDecline)
        #expect(host.active?.input == true && !rig.video.stopped && !host.syncingClipboard)
        #expect(rig.feed.sent.count == (local ? 4 : 2))
        #expect(panel.window?.isVisible == false)
    }

    @Test(arguments: [false, true])
    func syncRequiresFirstFrameAndStopsInEitherDirection(automatic: Bool) async throws {
        let rig = try Rig()
        defer { rig.cleanup() }
        let board = rig.syncBoard
        rig.host.sessionVisible = { [weak rig] in rig?.visible == true }
        try await rig.start(automatic, exchange: .init(clipboard: true, autoClipboard: true))
        try rig.feed.push(#"{"kind":"registered"}"#)
        try rig.feed.push(
            #"{"kind":"offer","token":31,"input":true,"clipboard":true,"autoClipboard":true,"direct":true,"peer":"示例","automatic":\#(automatic),"fps":30,"codec":"h264","quality":"balanced"}"#
        )
        if !automatic {
            try await rig.wait { rig.host.pending != nil }
            try rig.host.allow(input: true)
        }
        try await rig.wait { rig.feed.sent.count == 1 }
        try rig.feed.push(#"{"kind":"active","token":31,"input":true,"clipboard":true,"autoClipboard":true}"#)
        try await rig.wait { rig.feed.sent.count == 2 }
        #expect(!rig.host.syncingClipboard)
        board.copy("首帧前")
        try rig.feed.push(#"{"kind":"sent","token":31}"#)
        try await rig.wait { rig.host.syncingClipboard }
        try rig.feed.push(#"{"kind":"clipboard","token":31,"text":"双向测试"}"#)
        try await rig.wait { !board.writes.isEmpty }
        #expect(board.writes == ["双向测试"] && board.reads == 0 && !rig.host.mayExchange)
        board.copy("来自被控端")
        let outbound = try HostCommand.clipboard(board.text, token: 31)
        try await rig.wait { rig.feed.sent.contains(outbound) }
        #expect(rig.feed.sent.count == 3 && rig.textAuth == 0)
        if automatic {
            rig.host.stopClipboardSync()
            rig.host.stopClipboardSync()
            #expect(!rig.host.syncingClipboard && rig.feed.sent.count == 4)
            try rig.feed.push(#"{"kind":"clipboard","token":31,"text":"在途文本"}"#)
        }
        try rig.feed.push(#"{"kind":"clipboardOff","token":31}"#)
        try await rig.wait { rig.host.active?.clipboard == false }
        #expect(!rig.host.syncingClipboard && rig.host.active?.input == true)
        #expect(board.writes == ["双向测试"])
        try rig.feed.push(#"{"kind":"ended"}"#)
        try await rig.wait { rig.host.active == nil }
        #expect(!rig.host.syncingClipboard && rig.host.running)
    }

    @Test func manualTextCancellationAndDenialAreDistinct() {
        for code in [LAError.Code.userCancel, .appCancel, .systemCancel, .userFallback] {
            #expect(HostEnvironment.textAuthenticationError(code) as? HostIssue == .cancelled)
        }
        let denied = HostEnvironment.textAuthenticationError(.authenticationFailed)
        #expect(denied as? TextExchangeIssue == .authorizationDenied)
        #expect(denied.localizedDescription.contains("拒绝"))
        #expect(HostIssue.cancelled.localizedDescription.contains("取消"))
    }

    @Test func manualTextNeedsThisVisitsVerifiedPairAndLiveGrant() async throws {
        let rig = try Rig()
        defer { rig.cleanup() }
        let board = MemoryClipboard()
        rig.host.sessionVisible = { [weak rig] in rig?.visible == true }
        try await rig.start(true, exchange: .init(clipboard: true))
        rig.host.stop()
        rig.feed = DemoTransport()
        let first = try #require(try rig.profile.record(for: rig.settings, interactive: false))
        try await rig.host.updateTrust(Data(1...32), for: first, settings: rig.settings)
        let saved = try #require(try rig.profile.record(for: rig.settings, interactive: false))
        try await rig.host.enable(record: saved, settings: rig.settings)
        try rig.feed.push(#"{"kind":"registered"}"#)
        rig.owner = false
        var prompts = 0
        for token in [31, 32] {
            let paired = token == 31
            if !paired { rig.video = SyntheticSource() }
            let before = rig.feed.sent.count
            try rig.feed.push(
                #"{"kind":"offer","token":\#(token),"input":true,"clipboard":true,"direct":true,"peer":"示例","automatic":true,"fps":30,"codec":"h264","quality":"balanced"}"#
            )
            try await rig.wait { rig.feed.sent.count == before + 1 }
            try rig.feed.push(
                #"{"kind":"active","token":\#(token),"input":true,"clipboard":true,"paired":\#(paired)}"#
            )
            try await rig.wait { rig.feed.sent.count == before + 2 }
            #expect(!rig.host.mayExchange)
            try rig.feed.push(#"{"kind":"sent","token":\#(token)}"#)
            try await rig.wait { rig.host.mayExchange }
            if paired {
                // Missing positive visibility is insufficient for a paired
                // send. Explicitly hiding the panel would end this visit.
                rig.host.sessionVisible = nil
                await #expect(throws: HostIssue.interrupted) {
                    try await rig.host.exchangeText(sending: true, board: board) { _ in true }
                }
                #expect(board.reads == 0)
                rig.host.sessionVisible = { [weak rig] in rig?.visible == true }
                board.value = " NWPAIR1.测试"
                await #expect(throws: TextExchangeIssue.invalid) {
                    try await rig.host.exchangeText(sending: true, board: board) { _ in true }
                }
                board.value = "被控端 → 控制端\n合成样本 🖥️\t行尾\r\n"
                board.onRead = { [weak board] in board?.revision += 1 }
                await #expect(throws: TextExchangeIssue.changed) {
                    try await rig.host.exchangeText(sending: true, board: board) { _ in true }
                }
                board.onRead = nil
                board.readFailure = .denied
                await #expect(throws: TextExchangeIssue.denied) {
                    try await rig.host.exchangeText(sending: true, board: board) { _ in true }
                }
                board.readFailure = nil
                let outbound = try HostCommand.clipboard(board.value, token: 31)
                #expect(!rig.feed.sent.contains(outbound))
                for _ in 0..<2 {
                    let sent = try await rig.host.exchangeText(sending: true, board: board) { _ in
                        prompts += 1
                        return false
                    }
                    #expect(sent)
                }
                #expect(rig.feed.sent.filter { $0 == outbound }.count == 2)
                try rig.feed.push(#"{"kind":"clipboard","token":31,"text":"控制端 → 被控端\n合成样本 🚲\t行尾\r\n"}"#)
                try await rig.wait { rig.host.textAvailable }
                board.writeFailure = .failed
                await #expect(throws: TextExchangeIssue.failed) {
                    try await rig.host.exchangeText(sending: false, board: board) { _ in
                        prompts += 1
                        return false
                    }
                }
                #expect(rig.host.textAvailable && board.writes.isEmpty)
                board.writeFailure = nil
                let copied = try await rig.host.exchangeText(sending: false, board: board) { _ in
                    prompts += 1
                    return false
                }
                #expect(copied && !rig.host.textAvailable && rig.textAuth == 0 && prompts == 0)
                #expect(board.writes.map { Data($0.utf8) } == [Data("控制端 → 被控端\n合成样本 🚲\t行尾\r\n".utf8)])
                try rig.feed.push(#"{"kind":"clipboardOff","token":31}"#)
                try await rig.wait { !rig.host.mayExchange }
                await #expect(throws: HostIssue.interrupted) {
                    try await rig.host.exchangeText(sending: true, board: board) { _ in true }
                }
            } else {
                let reads = board.reads
                await #expect(throws: HostIssue.cancelled) {
                    try await rig.host.exchangeText(sending: true, board: board) { _ in true }
                }
                #expect(board.reads == reads && rig.textAuth == 1)
            }
            try rig.feed.push(#"{"kind":"ended"}"#)
            try await rig.wait { rig.host.active == nil }
            #expect(!rig.host.mayExchange && rig.host.running)
        }
    }

    @Test func localConfirmationDropsRemoteTypingWithoutReplayingOrReportingItAsPosted() async throws {
        let rig = try Rig()
        defer { rig.cleanup() }
        var reports = [String]()
        rig.host.onInputStatus = { reports.append($0) }
        try await rig.start(false, exchange: .init(clipboard: true))
        try rig.feed.push(#"{"kind":"registered"}"#)
        try rig.feed.push(
            #"{"kind":"offer","token":31,"input":true,"clipboard":true,"direct":true,"peer":"示例","automatic":false,"fps":30,"codec":"h264","quality":"balanced"}"#
        )
        try await rig.wait { rig.host.pending != nil }
        try rig.host.allow(input: true)
        try rig.feed.push(#"{"kind":"active","token":31,"input":true,"clipboard":true}"#)
        try await rig.wait { rig.feed.sent.count == 2 }
        try rig.feed.push(#"{"kind":"sent","token":31}"#)
        try await rig.wait { rig.host.mayExchange }

        rig.duringTextAuth = { [unowned rig] in
            try rig.feed.push(#"{"kind":"text","token":31,"text":"跳过的样本"}"#)
            try await rig.wait { !reports.isEmpty }
            #expect(reports == ["本机确认期间已跳过文字"])
            #expect(rig.sink.received.isEmpty)
        }
        let sent = try await rig.host.exchangeText(sending: true, board: MemoryClipboard()) { _ in false }
        #expect(!sent && rig.host.mayExchange)
        try rig.feed.push(#"{"kind":"text","token":31,"text":"公司57"}"#)
        try await rig.wait { reports.count == 2 }
        #expect(rig.sink.received == [.text("公司57")])
        #expect(reports.last == "已向系统提交文字 · 8 字节")
    }

    @Test func unpairedIncomingClipboardStaysInMemoryAndEveryActionChecksTheLocalOwner() async throws {
        let rig = try Rig()
        defer { rig.cleanup() }
        let board = MemoryClipboard()
        try await rig.start(false, exchange: .init(clipboard: true))
        try rig.feed.push(#"{"kind":"registered"}"#)
        try rig.feed.push(
            #"{"kind":"offer","token":31,"input":true,"clipboard":true,"direct":true,"peer":"示例","automatic":false,"fps":30,"codec":"h264","quality":"balanced"}"#
        )
        try await rig.wait { rig.host.pending != nil }
        try rig.host.allow(input: true)
        try rig.feed.push(#"{"kind":"active","token":31,"input":true,"clipboard":true}"#)
        try await rig.wait { rig.feed.sent.count == 2 }
        try rig.feed.push(#"{"kind":"sent","token":31}"#)
        try rig.feed.push(#"{"kind":"clipboard","token":31,"text":"示例文本"}"#)
        try await rig.wait { rig.host.textAvailable }
        #expect(board.reads == 0 && board.writes.isEmpty && rig.textAuth == 0)
        rig.owner = false
        await #expect(throws: HostIssue.cancelled) {
            try await rig.host.exchangeText(sending: true, board: board) { _ in true }
        }
        #expect(board.reads == 0)
        rig.owner = true
        let copied = try await rig.host.exchangeText(sending: false, board: board) { _ in
            #expect(rig.video.paused)
            #expect(rig.host.textAvailable && !rig.host.mayExchange)
            return false
        }
        #expect(!copied && !rig.video.paused)
        #expect(board.writes.isEmpty && rig.host.textAvailable)
        try await rig.host.exchangeText(sending: false, board: board) { _ in true }
        #expect(board.writes == ["示例文本"] && !rig.host.textAvailable)
        try await rig.host.exchangeText(sending: true, board: board) { _ in true }
        let outbound = try HostCommand.clipboard(board.value, token: 31)
        #expect(rig.feed.sent.contains(outbound) && board.reads == 1 && rig.textAuth == 4)
        board.value = "合成样本 · 不应发出"
        board.readFailure = .denied
        await #expect(throws: TextExchangeIssue.denied) {
            try await rig.host.exchangeText(sending: true, board: board) { _ in true }
        }
        board.readFailure = nil
        let sent = try await rig.host.exchangeText(sending: true, board: board) { _ in false }
        #expect(!sent)
        await #expect(throws: TextExchangeIssue.changed) {
            try await rig.host.exchangeText(sending: true, board: board) { _ in
                board.revision += 1
                return true
            }
        }
        let cancelled = try HostCommand.clipboard(board.value, token: 31)
        #expect(!rig.feed.sent.contains(cancelled) && rig.host.mayExchange)
        try rig.feed.push(#"{"kind":"clipboard","token":31,"text":"应丢弃"}"#)
        try await rig.wait { rig.host.textAvailable }
        await #expect(throws: TextExchangeIssue.rejected) {
            try await rig.host.exchangeText(sending: false, board: board) { _ in throw TextExchangeIssue.rejected }
        }
        #expect(!rig.host.textAvailable && board.writes == ["示例文本"])
        try rig.feed.push(#"{"kind":"clipboard","token":31,"text":"再次发送"}"#)
        try await rig.wait { rig.host.textAvailable }
        try await rig.host.exchangeText(sending: false, board: board) { _ in true }
        #expect(!rig.host.textAvailable && board.writes == ["示例文本", "再次发送"])
        let before = rig.feed.sent.count
        await #expect(throws: HostIssue.interrupted) {
            try await rig.host.exchangeText(sending: true, board: board) { _ in
                rig.host.disconnect()
                return true
            }
        }
        #expect(rig.feed.sent.count == before + 1 && !rig.host.mayExchange)
    }
}

extension HostLifecycleTests {
    @Test func fileOnlyStandbyDoesNotRequireAScreenAndNeverAcceptsDesktopEvents() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        r.allowScreen = false
        r.allowInput = false
        r.screens = false
        var record = try HostRecord.create(for: r.settings)
        record.options.mode = .files
        record.options.exchange = HostExchange(files: true)
        let setup = try HostBootstrap(settings: r.settings, record: record)
        #expect(!setup.allowDesktop && !setup.allowInput && setup.allowFiles)
        r.host.showFiles = { _ in true }
        r.host.filesVisible = { true }
        try await r.host.enable(record: record, settings: r.settings)
        r.host.checkNow()
        try r.feed.push(#"{"kind":"registered"}"#)
        try r.feed.push(#"{"kind":"fileOffer","token":35,"peer":"测试","direct":true}"#)
        try await r.wait { r.host.file != nil }
        #expect(r.host.screenName == nil && r.host.file?.stage == .requested && r.feed.sent.isEmpty)
        r.host.decline()
        try r.feed.push(#"{"kind":"ended","cooldown":false}"#)
        try await r.wait { r.host.file == nil && r.host.status == "等待文件请求" }
        try r.offer(false)
        try await r.wait { !r.host.running }
        #expect(r.video.began == 0 && r.sink.received.isEmpty)
    }
    @Test func fileOnlyGrantsRefuseConflictingInput() throws {
        let r = try Rig()
        defer { r.cleanup() }
        var record = try HostRecord.create(for: r.settings)
        record.options.mode = .files
        record.options.exchange = HostExchange(files: true)
        record.options.input = true
        #expect(throws: HostIssue.invalidIdentity) { try HostBootstrap(settings: r.settings, record: record) }
    }
}

extension HostLifecycleTests {
    @Test func lateDisplayDuringLoginCannotSubstituteAConnectedMonitor() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true, resume: true)
        let id = r.host.deviceID
        r.host.shutdown()
        r.feed = DemoTransport()
        r.screens = false
        try r.host.restore()
        #expect(!r.host.running && r.host.enabled && r.host.waitingForDisplay)
        r.screens = true
        r.replacement = HostDisplay(
            id: r.screen.id, uuid: UUID().uuidString, name: r.screen.name, bounds: r.screen.bounds,
            pixels: r.screen.pixels)
        try r.host.wake()
        #expect(!r.host.running && r.starts == 1 && r.host.waitingForDisplay)
        r.replacement = nil
        try r.host.wake()
        #expect(r.host.running && r.host.deviceID == id && !r.host.waitingForDisplay)
        #expect(r.host.active == nil && r.video.began == 0 && r.vault.interactiveReads == 0)
    }

    @Test func sleepThenLockedKeychainThenSlowDisplayOnlyRestoresIdleState() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true)
        r.host.suspend()
        r.feed = DemoTransport()
        r.vault.locked = true
        r.screens = false
        try r.host.wake()
        #expect(!r.host.running && !r.host.waitingForDisplay)
        r.vault.locked = false
        try r.host.wake()
        #expect(!r.host.running && r.host.waitingForDisplay)
        r.screens = true
        try r.host.wake()
        #expect(r.host.running && r.starts == 2 && r.host.active == nil)
        #expect(r.verified == 1 && r.vault.interactiveReads == 0 && r.video.began == 0)
    }

    @Test func stoppingWhileWaitingOrRevokingTheMarkerPreventsAutomaticResume() async throws {
        for localStop in [true, false] {
            let r = try Rig()
            defer { r.cleanup() }
            try await r.start(true, resume: true)
            r.host.suspend()
            r.feed = DemoTransport()
            r.screens = false
            try r.host.wake()
            #expect(r.host.waitingForDisplay && !r.host.running)
            if localStop { r.host.stop() } else { try r.profile.stop() }
            r.screens = true
            if localStop {
                try r.host.wake()
            } else {
                #expect(throws: HostIssue.invalidIdentity) { try r.host.wake() }
            }
            try r.host.restore()
            #expect(!r.host.enabled && r.starts == 1 && r.video.began == 0)
        }
    }

    @Test func unexpectedResumeMarkerVersionCannotReopenAfterQuit() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true, resume: true)
        r.host.shutdown()
        var record = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: r.profile.marker)) as? [String: Any])
        record["version"] = 999
        try SettingsStore.write(JSONSerialization.data(withJSONObject: record), to: r.profile.marker)
        #expect(throws: SettingsIssue.version) { try r.profile.restored(r.settings) }
        #expect(throws: SettingsIssue.version) { try r.host.restore() }
        #expect(!r.host.enabled && r.starts == 1)
    }

    @Test func missingScreenWhileIdlePreservesOnlyAnExplicitRestoreChoice() async throws {
        for restore in [true, false] {
            let r = try Rig()
            defer { r.cleanup() }
            try await r.start(true, resume: restore)
            r.screens = false
            r.host.checkNow()
            #expect(!r.host.running && r.feed.stopped && r.host.waitingForDisplay == restore)
            r.feed = DemoTransport()
            r.screens = true
            try r.host.wake()
            #expect(r.host.running == restore && r.host.active == nil && r.video.began == 0)
        }
    }

    @Test func losingDisplayDuringSharingDoesNotRestoreTheSessionOrWaitSilently() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true, resume: true)
        try r.offer(true)
        try await r.wait { r.feed.sent.count == 1 }
        try r.feed.push(#"{"kind":"active","token":31,"input":true}"#)
        try await r.wait { r.feed.sent.count == 2 }
        r.screens = false
        r.host.checkNow()
        #expect(r.video.stopped && r.feed.stopped && !r.host.enabled)
        r.screens = true
        try r.host.wake()
        #expect(r.starts == 1 && !r.host.running)
    }
}

extension HostLifecycleTests {
    @Test func restoringRequiresCurrentPermissionsEvenWhenTheScreenHasNotReturned() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true, resume: true)
        r.host.suspend()
        r.screens = false
        r.allowScreen = false
        #expect(throws: HostIssue.noScreenAccess) { try r.host.wake() }
        #expect(!r.host.enabled && !r.host.waitingForDisplay)
        r.allowScreen = true
        r.screens = true
        try r.host.restore()
        #expect(!r.host.enabled && r.starts == 1)
    }
    @Test func lockedStartupCannotAdoptAReplacementGrantFromAnotherLaunch() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true, resume: true)
        r.host.shutdown()
        r.vault.locked = true
        try r.host.restore()
        r.vault.locked = false
        let read = try r.profile.record(for: r.settings, interactive: false)
        var record = try #require(read)
        record.generation = UUID()
        try r.profile.commit(record, settings: r.settings)
        #expect(throws: HostIssue.invalidIdentity) { try r.host.wake() }
        #expect(!r.host.enabled && r.starts == 1 && r.vault.interactiveReads == 0)
        #expect(try r.profile.restoreGeneration(r.settings) == record.generation)
    }

    @Test func revokingAnActiveRestoreIntentEndsStandbyWithoutReadingKeychain() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true, resume: true)
        r.vault.locked = true
        r.host.checkNow()
        #expect(r.host.running)
        try r.profile.stop()
        r.host.checkNow()
        #expect(!r.host.enabled && r.feed.stopped && r.starts == 1)
    }
}

extension HostLifecycleTests {
    @Test func readOnlyReportDoesNotStartAnythingOrRetainLocalIdentifiers() async throws {
        _ = NSApplication.shared
        let r = try Rig()
        defer { r.cleanup() }
        let ui = try HostWindowController(host: r.host, login: ReadyLogin())
        defer { ui.close() }
        let initial = ui.readiness()
        #expect(initial.server == .configured && !initial.canAccept && r.starts == 0 && r.verified == 0)
        #expect(!initial.summary.contains("desk.example.test") && !initial.summary.contains(r.screen.name))
        try await r.start(true, resume: true)
        try ui.loadRecord()
        #expect(!ui.readiness().canAccept)
        try r.feed.push(#"{"kind":"registered"}"#)
        try await r.wait { r.host.registered }
        let established = ui.readiness()
        #expect(established.canAccept && established.canRestoreOnLogin)
        let id = try #require(r.host.deviceID)
        #expect(!established.summary.contains(id) && !established.summary.contains(r.screen.uuid))
        r.screens = false
        #expect(!ui.readiness().canAccept && r.host.running && r.verified == 1)
        r.screens = true
        try r.profile.stop()
        #expect(!ui.readiness().canRestoreOnLogin)
        #expect(r.vault.interactiveReads == 0 && !r.video.stopped && r.video.began == 0 && r.starts == 1)
    }
}

@MainActor private final class ReadyLogin: HostLoginItem {
    var state: LoginItemState { .enabled }
    func manage() { Issue.record("Readiness navigated to System Settings") }
    func change(_ enabled: Bool) async throws { Issue.record("Readiness changed login items") }
}

extension HostLifecycleTests {
    @Test func historyTracksOnlyAuthorizedStateTransitionsAndClearsOnServerChange() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        r.settings.logLevel = .debug
        try r.profile.store.save(r.settings)
        try await r.start(true, resume: true)
        try r.offer(true)
        try await r.wait { r.feed.sent.count == 1 }
        try r.feed.push(#"{"kind":"active","token":31,"input":true}"#)
        try await r.wait { r.feed.sent.count == 2 }
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        try r.feed.push(#"{"kind":"text","token":31,"text":"不要写入记录"}"#)
        try await r.wait { !r.sink.received.isEmpty }
        r.host.suspend()
        let snapshot = r.host.history
        #expect(snapshot.entries.map(\.event) == [.started, .registered, .offer, .controlled, .suspended])
        let summary = snapshot.summary
        let id = try #require(r.host.deviceID)
        for sensitive in [id, "示例", "不要写入记录", "desk.example.test", r.screen.uuid] {
            #expect(!summary.contains(sensitive))
        }
        r.settings.server = nil
        try r.profile.store.save(r.settings)
        r.host.checkNow()
        #expect(!r.host.enabled && r.host.history.entries.isEmpty)
    }
    @Test func repeatedRetriesNeverFillTheHistoryWithIdenticalOfflineEntries() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true)
        try r.feed.push(#"{"kind":"offline","retry":2}"#)
        try r.feed.push(#"{"kind":"offline","retry":4}"#)
        try r.feed.push(#"{"kind":"registered"}"#)
        try await r.wait { r.host.registered }
        #expect(r.host.history.entries.map(\.event) == [.offline])
        #expect(r.host.history.entries.last?.count == 2)
        r.host.clearHistory()
        #expect(r.host.history.entries.isEmpty && r.host.running)
        r.host.shutdown()
        #expect(r.host.history.entries.isEmpty)
    }
}

extension HostLifecycleTests {
    @Test func anotherCopyCannotReplaceAnActiveOrSuspendedHostOrEraseItsChoice() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true, resume: true)
        let original = try #require(r.host.deviceID)
        let other = HostCoordinator(storage: r.profile, environment: r.host.environment)
        defer { other.shutdown() }
        for n in 0..<2 {
            if n == 1 { r.host.suspend() }
            #expect(throws: HostIssue.anotherHost) { try other.restore() }
            other.stop(HostIssue.anotherHost)
            let record = try HostRecord.create(for: r.settings)
            await #expect(throws: HostIssue.anotherHost) {
                try await other.enable(record: record, settings: r.settings)
            }
            #expect(throws: HostIssue.anotherHost) { try other.resetIdentity(settings: r.settings) }
            #expect(r.starts == 1 && r.verified == 1 && !other.enabled)
            #expect(try r.profile.restored(r.settings)?.id == original)
        }
        r.host.shutdown()
        r.feed = DemoTransport()
        try other.restore()
        #expect(other.running && other.deviceID == original && r.starts == 2 && r.video.began == 0)
        other.stop()
        #expect(try r.profile.restored(r.settings) == nil)
    }

    @Test func directoryGuardIsReleasedOnCancelledAuthorizationAndNotSharedAcrossUsers() async throws {
        let r = try Rig()
        let independent = try Rig()
        defer {
            r.cleanup()
            independent.cleanup()
        }
        r.owner = false
        await #expect(throws: HostIssue.cancelled) { try await r.start(true) }
        r.owner = true
        try await r.start(true)
        try await independent.start(true)
        #expect(r.host.running && independent.host.running)
        #expect(r.starts == 1 && independent.starts == 1)
        r.host.stop()
        try r.host.resetIdentity(settings: r.settings)
        #expect(r.vault.data.isEmpty && independent.host.running)
    }

    @Test func newSettingsDirectoryDoesNotInheritTheOldOwnersLiveHost() async throws {
        let r = try Rig()
        let retired = r.folder.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer {
            r.cleanup()
            try? FileManager.default.removeItem(at: retired)
        }
        try await r.start(true, resume: true)
        try FileManager.default.moveItem(at: r.folder, to: retired)
        try FileManager.default.copyItem(at: retired, to: r.folder)
        r.host.checkNow()
        #expect(!r.host.enabled && r.feed.stopped)
        #expect(try r.profile.restoreGeneration(r.settings) != nil)
    }
}

extension HostLifecycleTests {
    @Test func oneOutstandingPictureAndNoTimerPollingWhileAnApprovedDesktopIsStill() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(true)
        try r.offer(true)
        try await r.wait { r.feed.sent.count == 1 }
        try r.feed.push(#"{"kind":"active","token":31,"input":true}"#)
        try await r.wait { r.feed.sent.count == 2 }
        let encoder = try FrameEncoder(width: 640, height: 360, fps: 30, kbps: 800, codec: .h264)
        let pixels = try encoder.buffer()
        try CalibrationBoard(dimensions: r.screen.pixels).paint(pixels, time: 1)
        r.video.frame = FinishedImage(pixel: pixels)
        for _ in 0..<150 { r.video.notify?() }
        try await Task.sleep(for: .milliseconds(65))
        #expect(r.feed.sent.count == 2 && r.video.pulls == 1)
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        try await r.wait { r.feed.sent.count == 3 }
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        try await Task.sleep(for: .milliseconds(100))
        let before = r.video.pulls
        #expect(before == 2)
        try await Task.sleep(for: .milliseconds(180))
        #expect(r.video.pulls == before && r.feed.sent.count == 3)
        try r.feed.push(#"{"kind":"refresh","token":31}"#)
        try await r.wait { r.feed.sent.count == 4 }
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        try await Task.sleep(for: .milliseconds(70))
        r.video.frame = FinishedImage(pixel: pixels)
        r.video.notify?()
        try await r.wait { r.feed.sent.count == 5 }
        r.host.stop()
        r.video.notify?()
        #expect(r.video.stopped && r.feed.sent.count == 5)
    }
    @Test func lateCaptureNeverAllowsABurstOrAccumulatesOneFrameOfExtraDelay() {
        let base = ContinuousClock.now
        var pace = HostFramePacer(fps: 60)
        pace.accepted(at: base)
        let due = base.advanced(by: pace.period)
        #expect(pace.next == due)
        pace.accepted(at: due.advanced(by: .microseconds(600)))
        #expect(pace.next == due.advanced(by: pace.period))
        let late = base.advanced(by: .seconds(20))
        pace.accepted(at: late)
        #expect(pace.next == late.advanced(by: pace.period))
    }
}

private actor PausedEncoder: HostVideoEncoding {
    private(set) var requests = [Bool]()
    var open = false
    func unblock() { open = true }
    func prepare(layout: OSType?, quality: ClientSettings.Quality) {}
    func encode(_ image: FinishedImage, pts: Int64, refresh: Bool, quality: ClientSettings.Quality) async throws
        -> DeskPacket
    {
        requests.append(refresh)
        let index = requests.count
        if index == 2 {
            while !open && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(3)) }
        }
        return .video(codec: .h264, display: 0, pts: 0, key: false, data: Data([UInt8(index)]))
    }
}

extension HostLifecycleTests {
    @Test func anEncodingResultCannotCrossAPrivatePromptOrAStop() async throws {
        for stop in [false, true] {
            let r = try Rig()
            defer { r.cleanup() }
            let worker = PausedEncoder()
            r.testEncoder = worker
            try await r.start(false, exchange: .init(clipboard: true))
            try r.feed.push(#"{"kind":"registered"}"#)
            try r.feed.push(
                #"{"kind":"offer","token":31,"input":true,"clipboard":true,"direct":true,"peer":"示例","automatic":false,"fps":30,"codec":"h264","quality":"balanced"}"#
            )
            try await r.wait { r.host.pending != nil }
            try r.host.allow(input: true)
            try r.feed.push(#"{"kind":"active","token":31,"input":true,"clipboard":true}"#)
            try await r.wait { r.feed.sent.count == 2 }
            try r.feed.push(#"{"kind":"sent","token":31}"#)
            try await r.wait { r.host.mayExchange }
            try r.feed.push(#"{"kind":"refresh","token":31}"#)
            for _ in 0..<200 {
                if await worker.requests.count == 2 { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(await worker.requests.count == 2)
            if stop {
                r.host.stop()
            } else {
                try await r.host.exchangeText(sending: true, board: MemoryClipboard()) { _ in false }
            }
            await worker.unblock()
            if !stop { try await r.wait { r.feed.sent.count == 3 } }
            try await Task.sleep(for: .milliseconds(70))
            #expect(r.feed.sent.count == (stop ? 2 : 3))
            #expect(r.feed.sent.last?.last == (stop ? 1 : 3))
            if !stop {
                let flags = await worker.requests
                #expect(flags == [false, true, true])
                #expect(r.host.running)
            }
        }
    }
}

extension HostLifecycleTests {
    @Test(arguments: [false, true]) func aLateReceiptCanHideBehindOneEncodeButNeverCreatesAWireQueue(
        suspendBeforeReceipt: Bool
    ) async throws {
        let r = try Rig()
        defer { r.cleanup() }
        let worker = PausedEncoder()
        r.testEncoder = worker
        try await r.start(true)
        try r.offer(true)
        try await r.wait { r.feed.sent.count == 1 }
        try r.feed.push(#"{"kind":"active","token":31,"input":true}"#)
        try await r.wait { r.feed.sent.count == 2 }
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        let pixel = try FrameEncoder(width: 640, height: 360, fps: 30, kbps: 800, codec: .h264).buffer()
        r.video.frame = FinishedImage(pixel: pixel)
        r.video.notify?()
        for _ in 0..<200 {
            if await worker.requests.count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await worker.requests.count == 2)
        r.video.frame = FinishedImage(pixel: pixel)
        r.video.notify?()
        // The callback source itself retains the newest image. Do not pop a
        // stale one while the worker is blocked, or fill the display pool.
        try await Task.sleep(for: .milliseconds(100))
        #expect(r.video.frame != nil)
        await worker.unblock()
        try await r.wait { r.feed.sent.count == 3 }
        try await Task.sleep(for: .milliseconds(80))
        #expect(await worker.requests.count == 3)
        #expect(r.feed.sent.count == 3)
        let pulls = r.video.pulls
        r.video.frame = FinishedImage(pixel: pixel)
        r.video.notify?()
        try await Task.sleep(for: .milliseconds(55))
        #expect(r.video.pulls == pulls && r.feed.sent.count == 3)
        if suspendBeforeReceipt {
            let retired = r.feed
            r.host.suspend()
            r.feed = DemoTransport()
            try r.host.wake()
            try await Task.sleep(for: .milliseconds(80))
            #expect(retired.stopped && retired.sent.count == 3 && r.video.stopped)
            #expect(r.host.running && r.host.active == nil && r.feed.sent.isEmpty)
            return
        }
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        try await r.wait { r.feed.sent.count == 4 }
        #expect(r.feed.sent.last?.last == 3)
        r.host.stop()
    }
}

extension HostLifecycleTests {
    @Test func aDirectoryIdentityFailureDoesNotBecomeAnApprovalOrAStaleWarning() async throws {
        let rig = try Rig()
        defer { rig.cleanup() }
        try await rig.start(true)
        try rig.feed.push(#"{"kind":"offline","retry":4,"directoryUnverified":true}"#)
        try await rig.wait { rig.host.detail.contains("公钥") }
        #expect(rig.host.status == "等待验证服务器")
        #expect(!rig.host.registered && rig.host.running && rig.host.active == nil && rig.video.began == 0)
        #expect(rig.host.detail.contains("4 秒"))
        try rig.feed.push(#"{"kind":"offline","retry":8}"#)
        try await rig.wait { rig.host.detail.contains("8 秒") }
        #expect(!rig.host.detail.contains("公钥"))
        try rig.feed.push(#"{"kind":"registered"}"#)
        try await rig.wait { rig.host.registered }
        #expect(rig.host.status == "等待连接" && !rig.host.detail.contains("重试"))
        #expect(rig.video.began == 0)
    }
}

extension HostLifecycleTests {
    @Test func directVerificationCannotUseScreenInputKeychainOrDirectory() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        r.settings.server = nil
        try r.profile.store.save(r.settings)
        r.allowScreen = false
        r.allowInput = false
        r.screens = false
        r.owner = false
        let listener = try PeerEndpoint(.listen, address: "::1", port: "49322", family: .ipv6)
        let password = HostPassword.generate()
        let record = try HostRecord.forDirectAccess(password, confirm: password)
        await #expect(throws: HostIssue.noScreenAccess) {
            try await r.host.enable(record: record, settings: r.settings, listener: listener)
        }
        var unsafe = record
        unsafe.options.input = true
        await #expect(throws: HostIssue.invalidIdentity) {
            try await r.host.enable(record: unsafe, settings: r.settings, listener: listener, testMinutes: 2)
        }
        try await r.host.enable(record: record, settings: r.settings, listener: listener, testMinutes: 1)
        #expect(r.host.enabled && r.host.testingPeer && r.host.deviceID == nil)
        #expect(r.directStarts == 1 && r.starts == 0 && r.verified == 0 && r.vault.data.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: r.profile.marker.path))
        try r.feed.push(#"{"kind":"listening"}"#)
        try await r.wait { r.host.registered }
        try r.feed.push(
            #"{"kind":"offer","token":91,"input":false,"direct":true,"peer":"试验端","automatic":true,"fps":30,"codec":"h264","quality":"balanced"}"#)
        try await r.wait { r.feed.sent.count == 1 }
        try r.feed.push(#"{"kind":"active","token":91,"input":false}"#)
        try await r.wait { r.feed.sent.count == 2 }
        try r.feed.push(#"{"kind":"sent","token":91}"#)
        try await r.wait { r.host.status == "正在验证直连" }
        try r.feed.push(#"{"kind":"ended"}"#)
        try await r.wait { !r.host.enabled }
        #expect(r.video.began == 0 && r.feed.stopped && r.sink.received.isEmpty)
        #expect(r.host.peerID == nil && !r.host.testingPeer && r.host.listener == nil)
        try r.host.restore()
        #expect(!r.host.enabled && r.directStarts == 1)
    }

    @Test func realDirectRequiresOwnerAndCannotWakeOrGrantOtherChannels() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        let bind = try PeerEndpoint(.listen, address: "127.0.0.1", port: "45010", family: .ipv4)
        let p = HostPassword.generate()
        let record = try HostRecord.forDirectAccess(p, confirm: p, input: true)
        r.allowInput = false
        await #expect(throws: HostIssue.noInputAccess) {
            try await r.host.enable(record: record, settings: r.settings, listener: bind)
        }
        r.allowInput = true
        r.owner = false
        await #expect(throws: HostIssue.cancelled) {
            try await r.host.enable(record: record, settings: r.settings, listener: bind)
        }
        #expect(!r.host.enabled && r.directStarts == 0)
        r.owner = true
        try await r.host.enable(record: record, settings: r.settings, listener: bind)
        #expect(r.host.running && !r.host.testingPeer && r.host.peerID != nil)
        try r.feed.push(#"{"kind":"listening"}"#)
        try await r.wait { r.host.registered }
        #expect(r.verified == 2 && r.vault.data.isEmpty && !r.host.resumeConfirmed && r.starts == 0)
        r.host.suspend()
        try r.host.wake()
        #expect(!r.host.enabled && r.feed.stopped && r.directStarts == 1 && !r.host.canRetryStandby)
    }

    @Test func reservedPeerNoticesCannotSwitchAnExistingSessionBetweenRoutes() async throws {
        for direct in [false,true] {
            let r = try Rig()
            defer { r.cleanup() }
            if direct {
                let ep = try PeerEndpoint(.listen, address: "::1", port: "47412", family: .ipv6)
                let secret = HostPassword.generate()
                let record = try HostRecord.forDirectAccess(secret, confirm: secret)
                try await r.host.enable(record: record, settings: r.settings, listener: ep, testMinutes: 1)
                try r.feed.push(#"{"kind":"registered"}"#)
            } else {
                try await r.start(false)
                try r.feed.push(#"{"kind":"listening"}"#)
            }
            try await r.wait { !r.host.enabled }
            #expect(r.feed.stopped && r.video.began == 0)
        }
    }
}

extension HostLifecycleTests {
    @Test func directPanelOnlyArmsOnClickClearsSecretsAndClosesTheEphemeralRoute() async throws {
        _ = NSApplication.shared
        let r = try Rig()
        defer { r.cleanup() }
        r.settings.server = nil
        try r.profile.store.save(r.settings)
        r.allowScreen = false
        var displayReads = 0
        let panel = try PeerWindowController(
            host:r.host, interfaces:{ _ in [.init(name:"utun4",address:"100.88.1.2",virtual:true)] },
            displays:{displayReads += 1;return [r.screen]})
        r.host.onChange = { [weak panel] in panel?.refresh() }
        let root = try #require(panel.window?.contentView)
        #expect(!panel.hosting && panel.onlyPattern && panel.chosenFamily == .ipv4 && panel.privateOnly)
        #expect(!r.host.enabled && !panel.pinVisible && !panel.allowsInput)
        panel.selectHost(true)
        #expect(panel.hosting && panel.onlyPattern && displayReads == 0 && !panel.pinVisible)
        let buttons = root.subviews.compactMap { $0 as? NSButton }
        let choose = try #require(buttons.first { $0.title == "随机" })
        let go = try #require(buttons.first { $0.title == "开启直连验证" })
        #expect(go.bezelColor == WorkspaceStyle.accent && !go.hasDestructiveAction)
        let secrets = root.subviews.compactMap { $0 as? NSSecureTextField }
        try #require(secrets.count == 2)
        choose.performClick(nil)
        go.performClick(nil)
        #expect(!r.host.enabled && r.directStarts == 0)
        let oneTime = HostPassword.generate()
        secrets.forEach { $0.stringValue = oneTime }
        go.performClick(nil)
        try await r.wait { r.host.enabled }
        #expect(!panel.pinVisible && secrets.allSatisfy { $0.stringValue.isEmpty })
        try r.feed.push(#"{"kind":"listening"}"#)
        try await r.wait { panel.pinVisible }
        #expect(go.title == "停止直连" && go.bezelColor == WorkspaceStyle.danger && go.hasDestructiveAction)
        #expect(panel.statusText.contains("IPv4") && r.host.testingPeer && !panel.allowsInput)
        #expect(r.directStarts == 1 && r.starts == 0 && r.verified == 0 && displayReads == 0)
        #expect(root.subviews.allSatisfy { root.bounds.contains($0.frame) })
        let identity = try #require(r.host.peerID)
        panel.close()
        #expect(r.feed.stopped && !r.host.running && r.host.peerID == nil && r.vault.data.isEmpty)
        #expect(!FileManager.default.fileExists(atPath:r.profile.marker.path))

        let controller = try PeerWindowController(host:r.host,interfaces:{_ in []},displays:{[]})
        defer { controller.close() }
        var request:ViewerRequest?
        controller.connect = { start, _ in request=start }
        let form = try #require(controller.window?.contentView)
        let input = form.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden && $0.isEditable }
        for item in input {
            switch item.accessibilityLabel() {
            case "对方域名或地址": item.stringValue = "mac.example.test"
            case "连接端口": item.stringValue = "40520"
            case "对方校验码": item.stringValue = identity.code
            default: Issue.record("Unexpected direct address field")
            }
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: item)
        }
        let button = try #require(form.subviews.compactMap{$0 as? NSButton}.first{$0.title=="验证主机并连接"})
        button.performClick(nil)
        let snapshot = try #require(request)
        #expect(snapshot.peer?.address=="mac.example.test" && snapshot.peer?.port==40520)
        #expect(snapshot.peer?.role == .connect && snapshot.usePassword && !snapshot.control)
        #expect(snapshot.peer?.privateOnly == true)
        let link = try PrivateInvitation(
            listener: PeerEndpoint(.listen, address: "fd11::9", port: "48006", family: .ipv6, privateOnly: true),
            identity: identity)
        request = nil
        try controller.fillInvitation(link.text)
        #expect(controller.chosenFamily == .ipv6 && request == nil && !r.host.enabled)
        button.performClick(nil)
        #expect(request?.peer == link.target && request?.control == false)
        let session = try NativeSession(settings:r.settings,direct:snapshot)
        session.close()
        #expect(try r.profile.store.load()==r.settings)
        controller.selectHost(true)
        #expect(!controller.canAct && !controller.pinVisible && !r.host.enabled)
    }
}

extension HostLifecycleTests {
    @Test func directTestStopsEvenWhenAnAuthorizedViewerLeavesBeforeTheFirstImage() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        r.settings.server = nil
        r.settings.logLevel = .info
        try r.profile.store.save(r.settings)
        let p = HostPassword.generate()
        let record = try HostRecord.forDirectAccess(p, confirm: p)
        let binding = try PeerEndpoint(.listen, address: "::1", port: "43179", family: .ipv6)
        try await r.host.enable(record: record, settings: r.settings, listener: binding, testMinutes: 1)
        try r.feed.push(#"{"kind":"listening"}"#)
        try r.feed.push(#"{"kind":"ended","cooldown":true}"#)
        try await r.wait { r.host.cooldown }
        #expect(r.host.enabled && r.host.registered && r.host.active == nil)
        try r.feed.push(#"{"kind":"resumed"}"#)
        try await r.wait { !r.host.cooldown && r.host.registered }
        try r.feed.push(
            #"{"kind":"offer","token":84,"input":false,"direct":true,"automatic":true,"peer":"secret-alias","fps":30,"codec":"h264","quality":"balanced"}"#)
        try await r.wait { r.feed.sent.count == 1 }
        try r.feed.push(#"{"kind":"ended"}"#)
        try await r.wait { !r.host.enabled }
        #expect(r.host.detail.contains("尚未发送测试图"))
        #expect(!r.host.registered && r.host.listener == nil && r.host.peerID == nil)
        #expect(r.video.began == 0 && r.feed.stopped && r.sink.received.isEmpty)
        let history = r.host.history
        #expect(history.entries.last?.event == .directStop)
        #expect(!history.entries.contains { $0.event == .directTest || $0.event == .viewed })
        for value in [record.id, p, "43179", "secret-alias", "::1"] {
            #expect(!history.summary.contains(value))
        }
    }
}

extension HostLifecycleTests {
    @Test func directPanelWarnsAboutPrivateAddressBeforeStarting() throws {
        _ = NSApplication.shared
        let r = try Rig()
        defer { r.cleanup() }
        let panel = try PeerWindowController(
            host: r.host, interfaces: { family in
                family == .ipv4 ? [.init(name: "en1", address: "192.168.55.5")] : []
            }, displays: { [] })
        defer { panel.close() }
        panel.selectHost(true)
        #expect(panel.canAct && panel.privateOnly && panel.statusText.contains("局域网"))
        let form = try #require(panel.window?.contentView)
        let families = try #require(form.subviews.compactMap { $0 as? NSSegmentedControl }
            .first { $0.label(forSegment: 0) == "IPv6" })
        families.selectedSegment = 0
        try #require(families.sendAction(families.action, to: families.target))
        #expect(!panel.canAct && panel.statusText.contains("没有可用的 IPv6"))
        families.selectedSegment = 1
        try #require(families.sendAction(families.action, to: families.target))
        let network = try #require(form.subviews.compactMap { $0 as? NSSegmentedControl }
            .first { $0.label(forSegment: 0)?.contains("局域网") == true })
        network.selectedSegment = 1
        try #require(network.sendAction(network.action, to: network.target))
        #expect(!panel.privateOnly)
        #expect(panel.chosenFamily == .ipv4 && panel.canAct && panel.onlyPattern)
        #expect(panel.statusText.contains("内网 IPv4") && panel.statusText.contains("仅填写域名无法从外网连接"))
        #expect(!panel.pinVisible && !panel.allowsInput && !r.host.enabled && r.directStarts == 0)
    }
}

extension HostLifecycleTests {
    @Test func losingSelectedPrivateInterfaceStopsListeningWithoutAutomaticFallback() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        let secret = HostPassword.generate()
        let record = try HostRecord.forDirectAccess(secret, confirm: secret)
        let binding = try PeerEndpoint(
            .listen, address: "10.4.0.2", port: "42000", family: .ipv4,
            privateOnly: true, interfaceName: "utun7")
        r.bindingAvailable = false
        await #expect(throws: PeerIssue.changedInterface) {
            try await r.host.enable(record: record, settings: r.settings, listener: binding, testMinutes: 1)
        }
        #expect(r.directStarts == 0)
        r.bindingAvailable = true
        try await r.host.enable(record: record, settings: r.settings, listener: binding, testMinutes: 1)
        try r.feed.push(#"{"kind":"listening"}"#)
        try await r.wait { r.host.registered }
        r.bindingAvailable = false
        r.host.checkNow()
        #expect(r.host.listener == nil && !r.host.enabled && r.feed.stopped)
        #expect(r.starts == 0 && r.directStarts == 1 && r.vault.data.isEmpty)
        #expect(r.host.warning?.contains("网卡") == true)
    }

    @Test func onlyMatchingAddressesAreOfferedAndARefreshNeverArmsSharing() throws {
        _ = NSApplication.shared
        let r = try Rig()
        defer { r.cleanup() }
        var rows = [PeerEndpoint.Interface(name: "en0", address: "8.8.8.8")]
        let panel = try PeerWindowController(host: r.host, interfaces: { _ in rows }, displays: { [] })
        defer { panel.close() }
        panel.selectHost(true)
        let form = try #require(panel.window?.contentView)
        #expect(!panel.canAct)
        let refresh = try #require(form.subviews.compactMap { $0 as? NSButton }.first { $0.title == "刷新" })
        rows += [.init(name: "en0", address: "192.168.1.5"),
                 .init(name: "utun7", address: "100.74.0.2", virtual: true)]
        refresh.performClick(nil)
        let list = try #require(form.subviews.compactMap { $0 as? NSPopUpButton }.first {
            $0.itemTitles.first?.contains("utun7") == true
        })
        #expect(list.numberOfItems == 2)
        #expect(panel.canAct && panel.statusText.contains("虚拟网卡"))
        list.selectItem(at: 1)
        refresh.performClick(nil)
        #expect(list.title.contains("192.168.1.5"))
        rows = []
        refresh.performClick(nil)
        #expect(!panel.canAct && !r.host.enabled && r.directStarts == 0)
    }
}


extension HostLifecycleTests {
    @Test func approvalExpiryIsTokenBoundAndCannotOpenOrRejectTheNextSession() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try await r.start(false)
        try r.offer(false)
        try await r.wait { r.host.pending != nil }
        let late = ContinuousClock.now.advanced(by: .seconds(31))
        r.host.expireApproval(token: 32, now: late)
        r.host.expireApproval(token: 31, now: .now)
        #expect(r.feed.sent.isEmpty && r.host.pending != nil)
        r.host.expireApproval(token: 31, now: late)
        r.host.expireApproval(token: 31, now: late)
        #expect(r.host.pending == nil && r.feed.sent.count == 1)
        #expect(String(decoding: r.feed.sent[0].dropFirst(4), as: UTF8.self).contains("\"expire\""))
        #expect(throws: HostIssue.interrupted) { try r.host.allow(input: true) }
        #expect(r.video.began == 0 && r.sink.received.isEmpty)
    }

    @Test func terminalApprovalReasonsAreOnlyAcceptedWhileWaiting() throws {
        for (tag, error) in [(UInt8(45), ViewerError.approvalExpired), (46, .approvalDeclined)] {
            var gate = ViewerGate()
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: tag, size: 0) }
            try gate.accept(kind: 1, size: 0)
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: tag, size: 1) }
            #expect(throws: error) { try gate.accept(kind: tag, size: 0) }
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 2, size: 0) }
        }
        #expect(ConnectionProblemDescription(ViewerError.approvalExpired).title == "等待批准超时")
        #expect(ConnectionProblemDescription(ViewerError.approvalDeclined).title == "对方已拒绝")
        #expect(!ViewerError.declined.localizedDescription.contains("拒绝"))
    }
}

extension HostLifecycleTests {
    @Test func inAppSelectionPinsOneScreenUntilOneApprovedSessionEnds() async throws {
        for preflight in [true, false] {
            let audit = PermissionRecheck()
            let r = try Rig(audit: audit)
            defer { r.cleanup() }
            r.allowScreen = preflight
            let check = audit.screen
            check.chooseInApp(r.screen, available: { [r.screen] }, query: { .displays([8, r.screen.id]) })
            #expect(check.result == .checking && !r.host.environment.canCapture())
            try await r.wait { check.result != .checking }
            try #require(check.chosen == r.screen && check.selectionID != nil)
            #expect(!r.host.environment.canCapture() && r.starts == 0 && r.video.began == 0)
            #expect(!check.permitsAttempt(.init(), screens: [r.screen, r.screen]))
            #expect(!check.permitsAttempt(.init(), screens: [r.screen], now: .now.advanced(by: .seconds(181))))
            await #expect(throws: HostIssue.noScreenAccess) { try await r.start(true) }
            await #expect(throws: HostIssue.noScreenAccess) { try await r.start(false, resume: true) }
            try await r.start(false)
            try r.offer(false)
            try await r.wait { r.host.pending != nil }
            #expect(r.host.screenCount == 1 && r.video.began == 0 && r.sink.received.isEmpty)
            try r.host.allow(input: true)
            try r.feed.push(#"{"kind":"active","token":31,"input":true}"#)
            try await r.wait { r.feed.sent.count == 2 }
            #expect(r.video.began == 1 && r.feed.sent[1][4] == 0 && r.sink.received.isEmpty)
            try r.feed.push(#"{"kind":"sent","token":31}"#)
            try r.feed.push(#"{"kind":"pointer","token":31,"mask":0,"flags":0,"x":42,"y":20}"#)
            try r.feed.push(#"{"kind":"key","token":31,"code":55,"down":true,"press":false}"#)
            try await r.wait { r.sink.received.count == 2 }
            try r.feed.push(#"{"kind":"ended","cooldown":false}"#)
            try await r.wait { !r.host.enabled }
            #expect(r.video.stopped && check.selectionID == nil && check.result == .idle)
        }
    }

    @Test func inAppLookupReportsDenialMissingDisplayAndReusedDisplayID() async throws {
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        let check = audit.screen
        let cases: [(ScreenVerification.Result, ScreenVerification.Result)] = [
            (.denied, .denied), (.unavailable(-3803), .unavailable(-3803)), (.displays([8]), .displayMissing)
        ]
        for (answer, expected) in cases {
            check.chooseInApp(r.screen, available: { [r.screen] }, query: { answer })
            try await r.wait { check.result != .checking }
            #expect(check.result == expected && check.selectionID == nil)
            if expected == .denied {
                #expect(check.message.contains(r.screen.name) && check.message.contains("3801"))
            }
        }
        check.chooseInApp(r.screen, available: r.host.environment.displays, query: {
            r.replacement = HostDisplay(id: r.screen.id, uuid: UUID().uuidString, name: r.screen.name,
                                        bounds: r.screen.bounds, pixels: r.screen.pixels)
            return .displays([r.screen.id])
        })
        try await r.wait { check.result != .checking }
        #expect(check.result == .pickerMismatch && check.selectionID == nil && r.starts == 0)
    }

    @Test func inAppSelectionIsRevokedWhenTheChosenDisplayVanishes() async throws {
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        let check = audit.screen
        check.chooseInApp(r.screen, available: r.host.environment.displays, query: { .displays([r.screen.id]) })
        try await r.wait { check.chosen == r.screen }
        check.displaysChanged()
        #expect(check.selectionID != nil)
        r.screens = false
        check.displaysChanged()
        #expect(check.result == .pickerMismatch && check.selectionID == nil)
        #expect(!check.permitsAttempt(.init(), screens: [r.screen]) && r.video.began == 0)
    }

    @Test func inAppLookupIgnoresCancelledAndExpiredResponses() async throws {
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        let check = audit.screen
        var pending: CheckedContinuation<ScreenVerification.Result, Never>?
        check.chooseInApp(r.screen, available: { [r.screen] }, query: {
            await withCheckedContinuation { pending = $0 }
        })
        try await r.wait { pending != nil }
        check.cancelPicker()
        #expect(check.result != .checking && check.selectionID == nil)
        check.chooseInApp(r.screen, available: { [r.screen] }, query: {
            try? await Task.sleep(for: .seconds(1))
            return .displays([r.screen.id])
        }, limit: .milliseconds(20))
        pending?.resume(returning: .displays([r.screen.id]))
        try await r.wait { check.result != .checking }
        #expect(check.result == .timedOut && check.selectionID == nil)
        check.chooseInApp(r.screen, available: { [r.screen] }, query: { .displays([r.screen.id]) })
        try await r.wait { check.chosen != nil }
        check.cancelPicker()
        #expect(check.chosen == nil && check.selectionID == nil && r.starts == 0)
    }

    @Test func screenListingIsNotARecordingGrantAndNeedsLocalApprovalEveryTime() async throws {
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        r.allowScreen = false
        audit.screen.start(query: { .displays([9]) })
        try await r.wait { audit.screen.result != .checking }
        #expect(!r.host.environment.canCapture())
        #expect(!audit.screen.permitsAttempt(HostOptions(), screens: [r.screen], now: .now.advanced(by: .seconds(181))))
        await #expect(throws: HostIssue.noScreenAccess) { try await r.start(true) }
        await #expect(throws: HostIssue.noScreenAccess) { try await r.start(false, resume: true) }
        r.allowInput = false
        await #expect(throws: HostIssue.noInputAccess) { try await r.start(false) }
        r.allowInput = true
        try await r.start(false)
        try r.offer(false)
        try await r.wait { r.host.pending != nil }
        #expect(r.video.began == 0 && r.sink.received.isEmpty && r.verified == 1)
        try r.host.allow(input: true)
        try r.feed.push(#"{"kind":"active","token":31,"input":true}"#)
        try await r.wait { r.feed.sent.count >= 2 }
        #expect(r.video.began == 1 && r.sink.received.isEmpty)
        try r.feed.push(#"{"kind":"ended","cooldown":false}"#)
        try await r.wait { !r.host.enabled }
        #expect(r.video.stopped && audit.screen.result == .idle)
        await #expect(throws: HostIssue.noScreenAccess) { try await r.start(false) }
    }

    @Test func blockedListingWrongDisplayOrLostApprovalNeverEnableCapture() async throws {
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        r.allowScreen = false
        for result in [ScreenVerification.Result.denied, .unavailable(-3803), .displays([]), .displays([8])] {
            audit.screen.start(query: { result })
            try await r.wait { audit.screen.result != .checking }
            await #expect(throws: HostIssue.noScreenAccess) { try await r.start(false) }
        }
        #expect(r.starts == 0 && r.video.began == 0 && r.verified == 0)
        audit.screen.start(query: { .displays([9]) })
        try await r.wait { audit.screen.result != .checking }
        try await r.start(false)
        audit.screen.reset()
        r.host.checkNow()
        #expect(!r.host.enabled && r.video.began == 0)
    }

    @Test func cancelledOrTimedOutScreenCheckIgnoresLateResponse() async throws {
        let check = ScreenVerification()
        var pending: CheckedContinuation<ScreenVerification.Result, Never>?
        check.start(query: { await withCheckedContinuation { pending = $0 } }, limit: .milliseconds(25))
        for _ in 0..<150 where check.result == .checking { try await Task.sleep(for: .milliseconds(5)) }
        #expect(check.result == .timedOut)
        check.start(query: { .denied })
        pending?.resume(returning: .displays([9]))
        for _ in 0..<100 where check.result == .checking { try await Task.sleep(for: .milliseconds(5)) }
        #expect(check.result == .denied)
        check.start(query: { .displays([9]) })
        check.reset()
        await Task.yield()
        #expect(check.result == .idle)
    }
}

@MainActor private final class TestDisplayPicker: AttendedDisplayPicking {
    var deliver: ((ScreenVerification.Result) -> Void)?
    var closed = false
    var allowFilter = true
    var attached: [HostDisplay] = []
    func present(didCall: @escaping @MainActor (String) -> Void,
                 notify: @escaping @MainActor (ScreenVerification.Result) -> Void) { deliver = notify }
    func attach(to source: any HostCapture, display: HostDisplay) -> Bool {
        guard allowFilter && !closed else { return false }
        attached.append(display)
        return true
    }
    func close() { closed = true }
}

extension HostLifecycleTests {
    @Test(arguments: [false, true])
    func unattendedRelayReconnectSurvivesRejectedAndExpiredFileRequests(temporary: Bool) async throws {
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        let picker = TestDisplayPicker()
        r.allowScreen = !temporary
        if temporary {
            audit.screen.choose(using: picker)
            picker.deliver?(.chosen(r.screen))
        }
        var record = try HostRecord.create(for: r.settings)
        let secret = HostPassword.generate()
        try record.configure(mode: .unattended, secret: secret, confirmation: secret)
        record.options.input = true
        record.options.displayUUID = r.screen.uuid
        record.options.exchange = HostExchange(files: true)
        r.host.showFiles = { _ in true }
        r.host.filesVisible = { true }
        try await r.host.enable(record: record, settings: r.settings, temporarySelection: audit.screen.systemSelection)
        try r.feed.push(#"{"kind":"registered"}"#)

        func connect(_ token: UInt64) async throws {
            r.video = SyntheticSource()
            let sent = r.feed.sent.count
            try r.feed.push(
                #"{"kind":"offer","token":\#(token),"input":true,"direct":false,"peer":"测试","automatic":true,"fps":30,"codec":"h264","quality":"balanced"}"#)
            try await r.wait { r.feed.sent.count == sent + 1 }
            #expect(r.host.pending == nil && r.video.began == 0)
            try r.feed.push(#"{"kind":"active","token":\#(token),"input":true}"#)
            try await r.wait { r.feed.sent.count == sent + 2 }
            try r.feed.push(#"{"kind":"sent","token":\#(token)}"#)
            try await r.wait { r.host.detail.contains("中转") }
            #expect(!r.host.awaitingApproval)
            #expect(r.host.active?.token == token && r.host.screenName == r.screen.name)
        }

        try await connect(31)
        try r.feed.push(#"{"kind":"ended"}"#)
        try await r.wait { r.video.stopped }
        for token: UInt64 in [32, 33] {
            try r.feed.push(#"{"kind":"fileOffer","token":\#(token),"peer":"测试","direct":false}"#)
            try await r.wait { r.host.file?.token == token }
            #expect(r.host.awaitingApproval)
            if token == 32 { r.host.decline() }
            else { r.host.expireApproval(token: token, now: .now.advanced(by: .seconds(61))) }
            #expect(!r.host.awaitingApproval)
            let decision = try #require(r.feed.sent.last)
            #expect(String(decoding: decision.dropFirst(4), as: UTF8.self).contains(token == 32 ? "reject" : "expire"))
            try r.feed.push(#"{"kind":"ended"}"#)
            try await r.wait { !r.host.running || r.host.status == "等待连接" }
            try #require(r.host.registered && r.host.file == nil && r.host.session == nil)
            #expect(!picker.closed && r.video.stopped && r.video.began == 1)
        }
        try await connect(34)
        #expect(r.verified == 1 && r.starts == 1 && r.vault.interactiveReads == 0)
        #expect(picker.attached == (temporary ? [r.screen, r.screen] : []))
        r.host.disconnect()
        #expect(r.video.stopped && r.host.active == nil)
        if temporary { #expect(!r.host.enabled && picker.closed && audit.screen.standbyID == nil) }
    }

    @Test func systemPickerStandbyOnlyReusesAnExplicitOwnerSelectionDuringOneRun() async throws {
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        r.allowScreen = false
        let picker = TestDisplayPicker()
        audit.screen.choose(using: picker)
        picker.deliver?(.chosen(r.screen))
        let id = try #require(audit.screen.systemSelection)
        var record = try HostRecord.create(for: r.settings)
        let secret = HostPassword.generate()
        try record.configure(mode: .unattended, secret: secret, confirmation: secret)
        record.options.input = true
        record.options.displayUUID = r.screen.uuid
        #expect(!audit.screen.permitsStandby(id, options: record.options, screens: [r.screen],
                                             now: .now.advanced(by: .seconds(181))))
        await #expect(throws: HostIssue.noScreenAccess) {
            try await r.host.enable(record: record, settings: r.settings, temporarySelection: UUID())
        }
        record.options.resume = true
        await #expect(throws: HostIssue.noScreenAccess) {
            try await r.host.enable(record: record, settings: r.settings, temporarySelection: id)
        }
        record.options.resume = false
        r.owner = false
        await #expect(throws: HostIssue.cancelled) {
            try await r.host.enable(record: record, settings: r.settings, temporarySelection: id)
        }
        #expect(audit.screen.standbyID == nil && r.starts == 0 && r.vault.data.isEmpty)
        r.owner = true
        try await r.host.enable(record: record, settings: r.settings, temporarySelection: id)
        #expect(r.host.temporaryStandby && !r.host.resumeConfirmed && r.verified == 2)
        #expect(audit.screen.permitsStandby(id, options: record.options, screens: [r.screen],
                                            now: .now.advanced(by: .seconds(181))))
        #expect(try r.profile.restored(r.settings) == nil)
        try r.feed.push(#"{"kind":"registered"}"#)
        for (i, token) in [31, 32].enumerated() {
            r.video = SyntheticSource()
            #expect(picker.attached.count == i && r.video.began == 0)
            try r.feed.push(
                #"{"kind":"offer","token":\#(token),"input":true,"direct":true,"peer":"测试","automatic":true,"fps":30,"codec":"h264","quality":"balanced"}"#)
            try await r.wait { r.feed.sent.count == 2 * i + 1 }
            #expect(r.host.pending == nil && r.video.began == 0)
            try r.feed.push(#"{"kind":"active","token":\#(token),"input":true}"#)
            try await r.wait { r.feed.sent.count == 2 * i + 2 }
            #expect(picker.attached.last == r.screen && r.video.began == 1)
            try r.feed.push(#"{"kind":"sent","token":\#(token)}"#)
            try r.feed.push(#"{"kind":"ended","cooldown":false}"#)
            try await r.wait { r.video.stopped }
            #expect(r.host.registered && r.host.session == nil && !picker.closed)
        }
        #expect(r.verified == 2 && picker.attached == [r.screen, r.screen])
        r.host.suspend()
        #expect(!r.host.enabled && picker.closed && audit.screen.standbyID == nil)
        try r.host.restore()
        #expect(!r.host.enabled && r.starts == 1)
    }

    @Test func staleOrRevokedTemporaryPickerCannotFallBackToOtherAccess() async throws {
        for revoked in [false, true] {
            let audit = PermissionRecheck()
            let r = try Rig(audit: audit)
            defer { r.cleanup() }
            let picker = TestDisplayPicker()
            var record = try HostRecord.create(for: r.settings)
            let secret = HostPassword.generate()
            try record.configure(mode: .unattended, secret: secret, confirmation: secret)
            record.options.input = true
            record.options.displayUUID = r.screen.uuid
            audit.screen.chooseInApp(r.screen, available: { [r.screen] }, query: { .displays([r.screen.id]) })
            try await r.wait { audit.screen.chosen == r.screen }
            let localID = try #require(audit.screen.selectionID)
            await #expect(throws: HostIssue.noScreenAccess) {
                try await r.host.enable(record: record, settings: r.settings, temporarySelection: localID)
            }
            audit.screen.cancelPicker()
            audit.screen.choose(using: picker)
            picker.deliver?(.chosen(r.screen))
            let id = try #require(audit.screen.systemSelection)
            try await r.host.enable(record: record, settings: r.settings, temporarySelection: id)
            if revoked {
                picker.deliver?(.pickerCancelled)
                r.host.checkNow()
            } else {
                picker.allowFilter = false
                try r.offer(true)
                try r.feed.push(#"{"kind":"active","token":31,"input":true}"#)
                try await r.wait { !r.host.enabled }
            }
            #expect(!r.host.enabled && picker.closed && r.video.began == 0 && r.sink.received.isEmpty)
            #expect(r.allowScreen && audit.screen.systemSelection == nil)
        }
    }

    @Test func hostPanelKeepsPickerStandbyAndAutomaticExchangeOffUntilChosen() throws {
        _ = NSApplication.shared
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        r.allowScreen = false
        let picker = TestDisplayPicker()
        audit.screen.choose(using: picker)
        picker.deliver?(.chosen(r.screen))
        let panel = try HostWindowController(host: r.host)
        defer { panel.close() }
        try panel.loadRecord(readIdentity: true)
        let controls = try #require(panel.window?.contentView).hostFormItems
        let method = try #require(controls.compactMap { $0 as? NSSegmentedControl }.first)
        func mode(_ n: Int) {
            method.selectedSegment = n
            _ = method.sendAction(method.action, to: method.target)
        }
        func toggle(_ id: String) throws -> NSSwitch {
            try #require(controls.compactMap { $0 as? NSSwitch }.first { $0.accessibilityIdentifier() == id })
        }
        let reuse = try toggle("reuse-system-display")
        let audio = try toggle("host-system-sound")
        let text = try toggle("host-allow-text")
        let sync = try toggle("host-sync-text")
        #expect(reuse.isHidden && !sync.isEnabled && panel.canStart)
        audio.state = .on
        #expect(panel.currentOptions.allowsAudio)
        mode(1)
        #expect(!reuse.isHidden && reuse.isEnabled && reuse.state == .off && !panel.canStart)
        #expect(!panel.currentOptions.allowsAudio && !panel.currentOptions.allowsAutoClipboard)
        reuse.state = .on
        panel.refresh()
        #expect(panel.canStart && !panel.currentOptions.resume && panel.readiness().temporarySelection)
        let input = try #require(controls.compactMap { $0 as? NSSwitch }.first { $0.accessibilityLabel() == "允许键鼠控制" })
        input.state = .on
        text.state = .on
        panel.refresh()
        #expect(sync.isEnabled && !panel.currentOptions.allowsAutoClipboard)
        sync.state = .on
        audio.state = .on
        #expect(panel.currentOptions.allowsAutoClipboard && panel.currentOptions.allowsAudio)
        mode(0)
        #expect(reuse.isHidden && reuse.state == .off && !panel.currentOptions.allowsAutoClipboard)
        #expect(!panel.currentOptions.allowsAudio && !r.host.enabled)
    }

    @Test func localPickerBindsOneApprovedDisplayAndRequiresFirstFrameForInput() async throws {
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        r.allowScreen = false
        audit.screen.start(query: { .denied })
        try await r.wait { audit.screen.result == .denied }
        let picker = TestDisplayPicker()
        audit.screen.choose(using: picker)
        #expect(audit.screen.result == .choosing)
        picker.deliver?(.chosen(r.screen))
        #expect(!r.host.environment.canCapture())
        #expect(!audit.screen.permitsAttempt(.init(), screens: [r.screen, r.screen]))
        #expect(!audit.screen.permitsAttempt(.init(), screens: [r.screen], now: .now.advanced(by: .seconds(181))))
        await #expect(throws: HostIssue.noScreenAccess) { try await r.start(true) }
        await #expect(throws: HostIssue.noScreenAccess) { try await r.start(false, resume: true) }
        #expect(audit.screen.permitsAttempt(.init(exchange: .init(audio: true)), screens: [r.screen]))
        await #expect(throws: HostIssue.noScreenAccess) { try await r.start(false, exchange: .init(files: true)) }
        r.allowInput = false
        await #expect(throws: HostIssue.noInputAccess) { try await r.start(false) }
        r.allowInput = true
        try await r.start(false)
        try r.offer(false)
        try await r.wait { r.host.pending != nil }
        #expect(picker.attached.isEmpty && r.video.began == 0)
        try r.host.allow(input: true)
        try r.feed.push(#"{"kind":"active","token":31,"input":true}"#)
        try await r.wait { r.feed.sent.count == 2 }
        #expect(picker.attached == [r.screen] && r.video.began == 1 && r.sink.received.isEmpty)
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        try r.feed.push(#"{"kind":"key","token":31,"code":55,"down":true,"press":false}"#)
        try await r.wait { r.sink.received.count == 1 }
        r.host.disconnect()
        #expect(picker.closed && r.video.stopped && !r.host.enabled)
        #expect(audit.screen.selectionID == nil)
        await #expect(throws: HostIssue.noScreenAccess) { try await r.start(false) }
    }

    @Test(arguments: [true, false])
    func attendedPickerSoundRequiresApprovalAndFirstFrame(accepted: Bool) async throws {
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        r.allowScreen = false
        let picker = TestDisplayPicker()
        audit.screen.choose(using: picker)
        picker.deliver?(.chosen(r.screen))
        try await r.start(false, exchange: .init(audio: true))
        try r.feed.push(#"{"kind":"registered"}"#)
        try r.feed.push(
            #"{"kind":"offer","token":31,"input":false,"direct":true,"audio":true,"peer":"示例","automatic":false,"fps":30,"codec":"h264","quality":"balanced"}"#)
        try await r.wait { r.host.pending != nil }
        #expect(!r.video.soundStarted && picker.attached.isEmpty)
        try r.host.allow(input: false, audio: accepted)
        try r.feed.push(#"{"kind":"active","token":31,"input":false,"audio":\#(accepted)}"#)
        try await r.wait { r.feed.sent.count == 2 }
        #expect(!r.video.soundStarted && picker.attached == [r.screen])
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        try await r.wait { r.host.detail.hasPrefix("已加密") && (r.video.soundStarted || !accepted) }
        #expect(r.video.soundStarted == accepted)
        if accepted {
            try r.feed.push(#"{"kind":"audioOff","token":31}"#)
            try await r.wait { r.video.soundStopped }
            #expect(!r.video.stopped && r.host.active?.audio == false)
        }
        r.host.disconnect()
        #expect(r.video.stopped && picker.closed)
    }

    @Test func rejectedPickerFilterNeverFallsBackToGlobalCapture() async throws {
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        let picker = TestDisplayPicker()
        picker.allowFilter = false
        audit.screen.choose(using: picker)
        picker.deliver?(.chosen(r.screen))
        #expect(!r.host.environment.canCapture() && r.allowScreen)
        try await r.start(false)
        try r.offer(false)
        try await r.wait { r.host.pending != nil }
        try r.host.allow(input: true)
        try r.feed.push(#"{"kind":"active","token":31,"input":true}"#)
        try await r.wait { !r.host.enabled }
        #expect(picker.closed && r.video.began == 0 && r.sink.received.isEmpty)
    }

    @Test func cancelledChangedAndStalePicksCannotGrantAccess() async throws {
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        r.allowScreen = false
        #expect(ScreenVerification.match([], available: [r.screen]) == nil)
        #expect(ScreenVerification.match([9, 9], available: [r.screen]) == nil)
        #expect(ScreenVerification.match([8], available: [r.screen]) == nil)
        #expect(ScreenVerification.match([9], available: [r.screen, r.screen]) == nil)
        #expect(ScreenVerification.match([9], available: [r.screen]) == r.screen)
        let first = TestDisplayPicker()
        audit.screen.choose(using: first)
        audit.screen.cancelPicker()
        let second = TestDisplayPicker()
        audit.screen.choose(using: second)
        first.deliver?(.chosen(r.screen))
        #expect(first.closed && audit.screen.selectionID == nil)
        second.deliver?(.chosen(r.screen))
        #expect(audit.screen.selectionID != nil)
        try await r.start(false)
        second.deliver?(.chosen(r.screen))
        r.host.checkNow()
        #expect(!r.host.enabled && second.closed && r.video.began == 0)
    }
}

extension HostLifecycleTests {
    @Test func selectedDisplayRemainsPinnedAfterLoadingHostSettings() throws {
        _ = NSApplication.shared
        let audit = PermissionRecheck()
        let r = try Rig(audit: audit)
        defer { r.cleanup() }
        r.allowScreen = false
        let picker = TestDisplayPicker()
        audit.screen.choose(using: picker)
        picker.deliver?(.chosen(r.screen))
        let panel = try HostWindowController(host: r.host)
        defer { panel.close() }
        try panel.loadRecord(readIdentity: true)
        #expect(panel.canStart && !r.host.enabled)
        #expect(panel.currentOptions.displayIDs == [r.screen.uuid])
        #expect(!panel.currentOptions.allowsAudio && !panel.currentOptions.allowsFiles && !panel.currentOptions.resume)
        audit.screen.cancelPicker()
        panel.refresh()
        #expect(!panel.canStart && r.video.began == 0 && picker.closed)
    }
}

@MainActor private final class RecordingPicker: DisplayPickerAPI {
    var isActive = false
    var available = true
    var defaultConfiguration = SCContentSharingPickerConfiguration()
    weak var observer: (any SCContentSharingPickerObserver)?
    var panels = 0
    var styles: [SCShareableContentStyle] = []
    func add(_ observer: any SCContentSharingPickerObserver) { self.observer = observer }
    func remove(_ observer: any SCContentSharingPickerObserver) { self.observer = nil }
    func present() { panels += 1 }
    func present(using style: SCShareableContentStyle) { styles.append(style) }
}

extension HostLifecycleTests {
    @Test(arguments: [false, true])
    func pickerCallsSystemOnceRegardlessOfFocus(panel: Bool) async throws {
        guard #available(macOS 15.2, *) else { return }
        let r = try Rig()
        defer { r.cleanup() }
        for (active, key) in [(false, false), (false, true), (true, false), (true, true)] {
            let api = RecordingPicker()
            let screen = ScreenVerification()
            var activations = 0
            let service = AttendedDisplayPicker(picker: api, usePanel: panel,
                activateWindow: { activations += 1 }, focus: { (active, key) })
            screen.choose(using: service)
            #expect(activations == 1 && !screen.message.contains("已调用"))
            try await r.wait { api.isActive }
            #expect(api.observer === service)
            #expect(api.panels == (panel ? 1 : 0))
            #expect(api.styles == (panel ? [] : [.display]))
            #expect(screen.message.contains(panel ? "已调用「选屏面板」" : "已调用「系统选屏」"))
            #expect(screen.message.contains(active ? "应用活跃 是" : "应用活跃 否"))
            #expect(screen.message.contains(key ? "窗口焦点 是" : "窗口焦点 否"))
            #expect(screen.result == .choosing && screen.selectionID == nil)
            #expect(!screen.permitsAttempt(.init(), screens: [r.screen]))
            screen.cancelPicker()
            #expect(!api.isActive && api.observer == nil && !screen.message.contains("已调用"))
        }
    }

    @Test func pickerCancelBeforePresentationAndSystemRefusalNeverReportACall() async throws {
        guard #available(macOS 15.2, *) else { return }
        let r = try Rig()
        defer { r.cleanup() }
        let api = RecordingPicker()
        let screen = ScreenVerification()
        func service() -> AttendedDisplayPicker {
            AttendedDisplayPicker(picker: api, usePanel: true, activateWindow: {}, focus: { (false, false) })
        }
        let cancelled = service()
        screen.choose(using: cancelled)
        screen.cancelPicker()
        try await Task.sleep(for: .milliseconds(10))
        #expect(screen.result == .pickerCancelled && api.panels == 0)
        screen.choose(using: service())
        api.isActive = true
        try await r.wait { screen.result == .pickerBusy }
        #expect(api.isActive && api.panels == 0)
        api.isActive = false
        api.available = false
        screen.choose(using: service())
        try await r.wait { screen.result == .pickerUnavailable }
        #expect(!api.isActive && api.panels == 0 && !screen.message.contains("已调用"))
    }

    @Test func pickerStartErrorKeepsCallDetailsOnlyForThatRequest() async throws {
        guard #available(macOS 15.2, *) else { return }
        let r = try Rig()
        defer { r.cleanup() }
        let api = RecordingPicker()
        let screen = ScreenVerification()
        let service = AttendedDisplayPicker(picker: api, usePanel: false,
            activateWindow: {}, focus: { (false, false) })
        screen.choose(using: service)
        try await r.wait { api.isActive }
        service.contentSharingPickerStartDidFailWithError(NSError(domain: "test", code: -42))
        try await r.wait { screen.result == .unavailable(-42) }
        #expect(!api.isActive && screen.message.contains("已调用「系统选屏」"))
        #expect(screen.message.contains("启动失败（-42）") && screen.selectionID == nil)
        screen.choose(using: TestDisplayPicker())
        #expect(!screen.message.contains("已调用"))
        screen.cancelPicker()
    }

    @Test func pickerTimeoutIsDistinctFromAnExpiredGrant() async throws {
        guard #available(macOS 15.2, *) else { return }
        let screen = ScreenVerification()
        let service = TestDisplayPicker()
        screen.choose(using: service, limit: .milliseconds(5))
        let r = try Rig()
        defer { r.cleanup() }
        try await r.wait { service.closed }
        #expect(screen.result == .pickerTimedOut)
        service.deliver?(.chosen(r.screen))
        #expect(screen.selectionID == nil && screen.result == .pickerTimedOut)
        // Timer delivery may be delayed by a busy main thread.
        let late = TestDisplayPicker()
        screen.choose(using: late, limit: .zero)
        late.deliver?(.chosen(r.screen))
        #expect(late.closed && screen.selectionID == nil && screen.result == .pickerTimedOut)
        let config = AttendedDisplayPicker.configuration()
        #expect(config.allowedPickerModes == [.singleDisplay] && !config.allowsChangingSelectedContent)
    }

    @Test(arguments: [true, false])
    func idTestImageNeedsApprovalAndNeverReadsOrSharesDesktop(direct: Bool) async throws {
        let r = try Rig()
        defer { r.cleanup() }
        r.screens = false
        r.allowScreen = false
        r.allowInput = false
        r.vault.locked = true
        try r.host.startIDTest(settings: r.settings)
        #expect(r.host.testingPeer && r.host.deviceID?.count == 9 && r.host.listener == nil)
        #expect(r.starts == 1 && r.directStarts == 0 && r.host.options?.mode == .ask)
        #expect(r.host.options?.input == false && r.host.options?.exchange?.requested == false)
        try r.feed.push(#"{"kind":"registered"}"#)
        try r.feed.push(
            #"{"kind":"offer","token":31,"input":false,"direct":\#(direct),"peer":"测试","automatic":false,"fps":30,"codec":"h264","quality":"balanced"}"#)
        try await r.wait { r.host.pending != nil }
        #expect(r.feed.sent.isEmpty && r.host.active == nil)
        try r.host.allow(input: false)
        try r.feed.push(#"{"kind":"active","token":31,"input":false}"#)
        try await r.wait { r.feed.sent.count == 2 }
        try r.feed.push(#"{"kind":"sent","token":31}"#)
        try await r.wait { r.host.detail.contains(direct ? "P2P" : "中转") }
        #expect(r.host.status.contains("测试图") && r.video.began == 0 && r.sink.received.isEmpty)
        r.host.disconnect()
        #expect(!r.host.enabled && r.feed.stopped && r.host.deviceID == nil)
        #expect(r.vault.interactiveReads == 0 && r.vault.data.isEmpty && r.verified == 0)
        #expect(!FileManager.default.fileExists(atPath: r.profile.marker.path))
    }

    @Test func idTestStopsOnSleepAndRejectsInputAndMissingProfile() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try r.host.startIDTest(settings: r.settings)
        r.host.suspend()
        try r.host.wake()
        #expect(!r.host.enabled && r.feed.stopped)
        r.feed = DemoTransport()
        try r.host.startIDTest(settings: r.settings)
        try r.offer(false)
        try await r.wait { !r.host.enabled }
        #expect(r.feed.sent.isEmpty && r.video.began == 0 && r.sink.received.isEmpty)
        r.settings.server = nil
        try r.profile.store.save(r.settings)
        #expect(throws: SettingsIssue.noServer) { try r.host.startIDTest(settings: r.settings) }
        #expect(!r.host.enabled && r.starts == 2)
    }
}

extension HostLifecycleTests {
    @Test func idTestButtonsWorkWithoutReadingHostIdentityOrStartingOnFirstPress() async throws {
        _ = NSApplication.shared
        let r = try Rig()
        defer { r.cleanup() }
        r.vault.locked = true
        r.allowScreen = false
        let panel = try HostWindowController(host: r.host)
        defer { panel.close() }
        let views = try #require(panel.window?.contentView).hostFormItems
        let buttons = views.compactMap { $0 as? NSButton }
        let prepare = try #require(buttons.first { $0.accessibilityIdentifier() == "prepare-id-test" })
        let start = try #require(buttons.first { $0.accessibilityIdentifier() == "start-id-test" })
        #expect(prepare.isEnabled && start.isHidden && !start.isEnabled)
        prepare.performClick(nil)
        #expect(!r.host.enabled && !start.isHidden && start.isEnabled)
        prepare.performClick(nil)
        #expect(!r.host.enabled && start.isHidden)
        prepare.performClick(nil)
        start.performClick(nil)
        #expect(r.host.testingID && !prepare.isEnabled && start.isHidden && r.vault.interactiveReads == 0)
        let stop = try #require(buttons.first { $0.title == "停止测试" })
        stop.performClick(nil)
        #expect(!r.host.enabled && r.feed.stopped && r.vault.data.isEmpty)
    }

    @Test func idTestDeclineEndsTemporaryRegistrationWithoutFrame() async throws {
        let r = try Rig()
        defer { r.cleanup() }
        try r.host.startIDTest(settings: r.settings)
        try r.feed.push(#"{"kind":"registered"}"#)
        try r.feed.push(
            #"{"kind":"offer","token":31,"input":false,"direct":false,"peer":"测试","automatic":false,"fps":30,"codec":"h264","quality":"balanced"}"#)
        try await r.wait { r.host.pending != nil }
        r.host.decline()
        try r.feed.push(#"{"kind":"ended"}"#)
        try await r.wait { !r.host.enabled }
        #expect(r.feed.sent.count == 1 && r.video.began == 0 && r.feed.stopped)
    }
}

extension HostLifecycleTests {
    @Test func fileRequestCountdownTracksOnlyThePendingTokenWithoutChangingConsent() throws {
        let r = try Rig()
        defer { r.cleanup() }
        let panel = HostFilePanel(host: r.host)
        defer { panel.dismiss() }
        let request = HostFileSession(token: 101, peer: "测试", direct: false)
        panel.update(request)
        let root = try #require(panel.window?.contentView)
        func label() -> String {
            root.subviews.compactMap { ($0 as? NSTextField)?.stringValue }
                .first { $0.contains("剩余") } ?? ""
        }
        #expect(label().contains("60 秒"))
        panel.updateCountdown(token: 100, seconds: 58)
        #expect(label().contains("60 秒"))
        panel.updateCountdown(token: 101, seconds: 34)
        panel.updateCountdown(token: 101, seconds: 35)
        #expect(label().contains("34 秒"))
        #expect(panel.canChooseSource && r.feed.sent.isEmpty && !r.host.enabled)
        panel.update(HostFileSession(token: 102, peer: "测试", direct: false))
        #expect(label().contains("60 秒"))
    }
}

extension HostLifecycleTests {
    @Test func directViewerRequiresThreeNonblankFieldsAndNeverConnectsWhenTyping() throws {
        _ = NSApplication.shared
        let r = try Rig()
        defer { r.cleanup() }
        let direct = try PeerWindowController(host: r.host, interfaces: { _ in [] }, displays: { [] })
        defer { direct.close() }
        direct.connect = { _, _ in Issue.record("Typing initiated a connection") }
        let view = try #require(direct.window?.contentView)
        let fields = view.subviews.compactMap { $0 as? NSTextField }.filter { $0.isEditable && !$0.isHidden }
        let controls = view.subviews.compactMap { $0 as? WorkspaceCheckbox }
        #expect(controls.count == 3)
        let button = try #require(view.subviews.compactMap { $0 as? WorkspaceButton }
            .first { $0.title == "验证主机并连接" })
        try #require(fields.count == 3)
        func type(_ value: String, into field: NSTextField) {
            field.stringValue = value
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            direct.window?.appearance = NSAppearance(named: appearance)
            for field in fields { type("", into: field) }
            for field in fields {
                #expect(!direct.canAct && button.bezelColor == nil)
                type("example", into: field)
            }
            #expect(direct.canAct && button.bezelColor == WorkspaceStyle.accent)
            for field in fields {
                type("  \n", into: field)
                #expect(!direct.canAct && button.bezelColor == nil)
                type("example", into: field)
            }
            direct.selectHost(true)
            direct.selectHost(false)
            #expect(direct.canAct)
        }
        #expect(!r.host.enabled && r.directStarts == 0 && r.starts == 0 && r.verified == 0)
    }

    @Test func directFormsExplainControlsAndFitBothDirectionsWithoutSharing() throws {
        _ = NSApplication.shared
        let r = try Rig()
        defer { r.cleanup() }
        let direct = try PeerWindowController(host: r.host, interfaces: { family in
            [.init(name: "en0", address: family == .ipv4 ? "192.168.1.9" : "fd01::8")]
        }, displays: { [r.screen] })
        let network = NetworkCheckPanel()
        let diagnostics = ConnectionPanel()
        defer { direct.close(); network.close(); diagnostics.close() }
        network.start(configured: false) { Issue.record("Unexpected network check"); return "" }
        diagnostics.render(SessionMetrics().snapshot(), ended: false)
        let window = try #require(direct.window)
        let form = try #require(window.contentView)
        let pattern = try #require(form.subviews.compactMap { $0 as? NSButton }.first { $0.title == "仅发测试图" })
        let scope = try #require(form.subviews.compactMap { $0 as? NSSegmentedControl }.first {
            $0.label(forSegment: 0)?.contains("局域网") == true
        })
        for picker in form.subviews.compactMap({ $0 as? NSSegmentedControl }) {
            #expect(picker.segmentStyle == .rounded && picker.segmentDistribution == .fillEqually)
            #expect(picker.controlSize == .large)
        }
        for button in form.subviews.compactMap({ $0 as? NSButton }) where button.title.contains("私网连接信息") {
            #expect(button.bezelStyle == .push && button.imageHugsTitle && button.image != nil)
        }
        func inspect(_ view: NSView) throws {
            view.layoutSubtreeIfNeeded()
            let visible = view.subviews.compactMap { $0 as? NSControl }.filter { !$0.isHidden }
            for (index, control) in visible.enumerated() {
                #expect(view.bounds.contains(control.frame))
                #expect(!visible.prefix(index).contains { $0.frame.intersects(control.frame) })
                // Decorative symbols and read-only labels still take part in the geometry check.
                guard control is NSButton || control is NSSegmentedControl || (control as? NSTextField)?.isEditable == true
                else { continue }
                if let input = control as? NSTextField, input.isEditable {
                    #expect(input.bounds.height == input.intrinsicContentSize.height)
                }
                let hint = try #require(control.toolTip)
                #expect(!hint.isEmpty && control.accessibilityHelp() == hint)
                if let segments = control as? NSSegmentedControl {
                    for i in 0..<segments.segmentCount { #expect(segments.toolTip(forSegment: i) != nil) }
                }
                if let choices = control as? NSPopUpButton {
                    #expect(choices.itemArray.allSatisfy { $0.toolTip != nil })
                }
                #expect(control.intrinsicContentSize.width <= control.frame.width + 1)
            }
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            for panel in [direct, network, diagnostics] as [NSWindowController] {
                panel.window?.appearance = NSAppearance(named: appearance)
            }
            for index in 0...1 {
                direct.selectHost(false)
                scope.selectedSegment = index
                try #require(scope.sendAction(scope.action, to: scope.target))
                try inspect(form)
                direct.selectHost(true)
                let port = try #require(form.subviews.compactMap { $0 as? NSTextField }
                    .first { !$0.isHidden && $0.placeholderString == "端口号" })
                let random = try #require(form.subviews.compactMap { $0 as? NSButton }.first { $0.title == "随机" })
                #expect(random.frame.midY == port.frame.midY && random.frame.maxX == scope.frame.maxX)
                #expect(random.frame.minX - port.frame.maxX >= 8)
                for state in [NSControl.StateValue.on, .off] {
                    pattern.state = state
                    try #require(pattern.sendAction(pattern.action, to: pattern.target))
                    try inspect(form)
                }
            }
            try inspect(#require(network.window?.contentView))
            try inspect(#require(diagnostics.window?.contentView))
        }
        #expect(!r.host.enabled && r.directStarts == 0 && r.starts == 0 && r.verified == 0)
    }
}
