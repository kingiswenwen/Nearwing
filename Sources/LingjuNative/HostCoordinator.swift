import AppKit
import LocalAuthentication

@MainActor
struct HostEnvironment {
    var displays: @MainActor () -> [HostDisplay] = HostDisplay.available
    var screenAccess: @MainActor () -> Bool = { CGPreflightScreenCaptureAccess() }
    var inputAccess: @MainActor () -> Bool = { MacInputSink.permitted }
    // These closures are used by the local settings window only.
    var accessibilityTrust: @MainActor () -> Bool = { PermissionReport.allAppsTrusted() }
    var recheck: PermissionRecheck? = nil
    var requestPostAccess: @MainActor () -> Bool = { CGRequestPostEventAccess() }
    var requestScreenAccess: @MainActor () -> Bool = { CGRequestScreenCaptureAccess() }
    var authenticate: @MainActor () async throws -> Void = {
        let auth = LAContext()
        let reason = "允许\(Identity.chinese)在这台 Mac 上接收经授权的远程桌面连接"
        guard auth.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { throw HostIssue.cancelled }
        do {
            guard try await auth.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            else { throw HostIssue.cancelled }
        } catch { throw HostIssue.cancelled }
    }
    var authenticateText: @MainActor () async throws -> Void = {
        let auth = LAContext()
        do {
            guard
                try await auth.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "确认由本机用户手动交换本次会话的剪贴板文本")
            else { throw TextExchangeIssue.authorizationDenied }
        } catch let error as LAError {
            throw HostEnvironment.textAuthenticationError(error.code)
        } catch is CancellationError {
            throw HostIssue.cancelled
        } catch { throw TextExchangeIssue.authorizationDenied }
    }
    static func textAuthenticationError(_ code: LAError.Code) -> any Error {
        switch code {
        case .userCancel, .userFallback, .systemCancel, .appCancel: HostIssue.cancelled
        default: TextExchangeIssue.authorizationDenied
        }
    }
    var connect: @MainActor (ClientSettings, HostRecord) throws -> any HostTransport = {
        try HostProcess(settings: $0, record: $1)
    }
    var listen: @MainActor (ClientSettings, HostRecord, PeerEndpoint) throws -> any HostTransport = {
        try HostProcess(settings: $0, record: $1, listener: $2)
    }
    var interfaceAvailable: @MainActor (PeerEndpoint) -> Bool = { endpoint in
        endpoint.interfaceName == nil || endpoint.isPresent(in: PeerEndpoint.interfaces(endpoint.family))
    }
    var capture: @MainActor () -> any HostCapture = { MacDisplayCapture() }
    var encoder: @MainActor (HostGrant, ClientSettings.Display) -> any HostVideoEncoding = { grant, display in
        HostEncoder(
            grant: grant, maxKbps: display.maxKbps, qualityPreference: display.quality,
            h264LowLatency: display.prefersH264LowLatency)
    }
    var input: @MainActor () -> any HostInputSink = { MacInputSink() }
    var clipboard: any SyncTextBoard = MacTextBoard()
}

@MainActor
final class HostCoordinator {
    private struct Standby {
        let settings: ClientSettings
        let id: String
        let options: HostOptions
        let screens: [HostDisplay]
        let generation: UUID
        let listener: PeerEndpoint?
        let peerID: PeerIdentity?
        let testUntil: ContinuousClock.Instant?
        let manualScreen: Bool
        let selectionID: UUID?
        let hasTrustedViewer: Bool
        let needsPairingRepair: Bool
        var temporaryStandby: Bool { manualScreen && options.mode == .unattended && selectionID != nil }
        var singleUseScreen: Bool { manualScreen && !temporaryStandby }
    }

    let storage: HostStore
    let environment: HostEnvironment
    private var ownership: HostOwnership?
    private var standby: Standby?
    private var suspended: Standby?
    private var deferredRestore: (settings: ClientSettings, generation: UUID)?
    private(set) var waitingForDisplay = false
    var canRetryStandby: Bool { !running && (suspended != nil || deferredRestore != nil) }
    private var delayedOptions: HostOptions?
    private var process: (any HostTransport)?
    private var capture: (any HostCapture)?
    private var input: (any HostInputSink)? {
        didSet { (input as? MacInputSink)?.onLeftGesture = onInputStatus }
    }
    private var inputState = HostInputState()
    private var soundTask: Task<Void, Never>?
    private var stream: Task<Void, Never>?
    private let liveVideo = LiveVideoActivity()
    private var frameSignal: AsyncStream<Void>.Continuation?
    private var encoding: Task<Void, Never>?
    private var receipt: CheckedContinuation<Void, Never>?
    private var privacyEpoch: UInt64 = 0
    private var events: Task<Void, Never>?
    private var health: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var decisionDue: ContinuousClock.Instant?
    private var closingDirectDecision = false
    private var activity: NSObjectProtocol?
    private var gate = HostSessionGate(options: HostOptions())
    private var generation: UInt64 = 0
    private var quality: ClientSettings.Quality = .balanced
    private var refresh = false
    private var waitingSince: TimeInterval?
    private var firstFrame = false
    private(set) var history = HostHistory()
    private var journalScope: String?
    private var authenticating = false
    private var textOffer = TextOffer()
    private var expiry: Task<Void, Never>?
    private var localAction: UUID?
    private(set) var textRevision: UInt64 = 0
    private(set) var textExpired = false
    private var clipboardSync: ClipboardSync?
    private var clipboardStopped = false
    var clipboardActivity: ClipboardSync.Activity? { clipboardSync?.activity }
    var onClipboardActivity: ((ClipboardSync.Activity) -> Void)?
    var syncingClipboard: Bool { clipboardSync != nil }
    var canStopClipboardSync: Bool { active?.autoClipboard == true && !clipboardStopped }
    var mayExchange: Bool {
        firstFrame && active?.clipboard == true && active?.input == true && localAction == nil
            && active?.autoClipboard != true && !clipboardStopped
    }
    var textAvailable: Bool {
        guard let grant = active, grant.input, grant.clipboard, !grant.autoClipboard, !clipboardStopped else {
            return false
        }
        return textOffer.value(epoch: grant.token, now: ProcessInfo.processInfo.systemUptime) != nil
    }
    private(set) var pending: HostOffer?
    var awaitingApproval: Bool { pending != nil || file?.stage == .requested }
    private(set) var status = "已关闭"
    private(set) var detail = "本机不会接收远程访问请求。"
    private(set) var warning: String?
    private(set) var cooldown = false
    var onChange: (() -> Void)?
    var onInputStatus: ((String) -> Void)?
    var approvalTick: ((UInt64, Int) -> Void)?
    var showSession: ((HostOffer) -> Bool)?
    var onFileProgress: ((HostFileSession) -> Void)?
    var showFiles: ((HostFileSession) -> Bool)?
    var filesVisible: (() -> Bool)?
    var file: HostFileSession? { gate.file }
    var sessionVisible: (() -> Bool)?
    var active: HostGrant? { gate.active }
    var session: HostOffer? { gate.offer }
    var running: Bool { process != nil }
    var footprint: MemoryReading { (process as? HostProcess)?.footprint ?? (running ? .unavailable : .inactive) }
    var enabled: Bool { running || suspended != nil || deferredRestore != nil }
    var registered: Bool { gate.registered }
    var listener: PeerEndpoint? { standby?.listener }
    var peerID: PeerIdentity? { standby?.peerID }
    var testingPeer: Bool { standby?.testUntil != nil }
    var testingID: Bool { testingPeer && listener == nil }
    private var testStatus: String { testingID ? "正在发送测试图" : "正在验证直连" }
    var deviceID: String? { listener == nil ? (standby ?? suspended)?.id : nil }
    var options: HostOptions? { (standby ?? suspended)?.options ?? delayedOptions }
    var temporaryStandby: Bool { standby?.temporaryStandby == true }
    var hasTrustedViewer: Bool { (standby ?? suspended)?.hasTrustedViewer == true }
    var needsPairingRepair: Bool { (standby ?? suspended)?.needsPairingRepair == true }
    var resumeConfirmed: Bool {
        if let deferredRestore, delayedOptions?.resume == true {
            return (try? storage.restoreGeneration(deferredRestore.settings)) == deferredRestore.generation
        }
        guard let current = standby ?? suspended, current.options.resume else { return false }
        return (try? storage.restoreGeneration(current.settings)) == current.generation
    }
    var screenName: String? {
        guard let group = (standby ?? suspended)?.screens else { return nil }
        let index = active?.index ?? 0
        return group.indices.contains(index) ? group[index].name : nil
    }
    var screenCount: Int { (standby ?? suspended)?.screens.count ?? 0 }
    private var sharedScreen: HostDisplay? {
        guard let screens = standby?.screens, let index = active?.index, screens.indices.contains(index) else {
            return nil
        }
        return screens[index]
    }
    var busy: Bool { authenticating }

    init(storage: HostStore, environment: HostEnvironment = HostEnvironment()) {
        self.storage = storage
        self.environment = environment
    }

    // Trust changes never edit a running worker or create a login/restore grant.
    func updateTrust(_ key: Data?, for original: HostRecord, settings: ClientSettings) async throws {
        guard key != ViewerPair.obsoletePublicKey else { throw HostIssue.invalidIdentity }
        guard !enabled, !busy, original.options.mode == .unattended,
            try storage.store.load() == settings else { throw HostIssue.busy }
        let claim = try HostOwnership(storage.store)
        defer { withExtendedLifetime(claim) {} }
        let attempt = generation
        authenticating = true
        defer { authenticating = false; onChange?() }
        try await environment.authenticate()
        guard !Task.isCancelled, generation == attempt, !enabled, claim.isCurrent,
            try storage.store.load() == settings,
            var current = try storage.record(for: settings, interactive: false),
            current.generation == original.generation, current.id == original.id,
            current.options.mode == .unattended
        else { throw SettingsIssue.changedOnDisk }
        current.options.resume = false
        current.trustedViewer = key
        current.generation = UUID()
        try storage.commit(current, settings: settings)
    }

    func clearHistory() {
        history.clear()
        onChange?()
    }
    func updateHistoryScope(_ settings: ClientSettings) {
        let next = try? HostRecord.scope(for: settings)
        if next != journalScope || next == nil { history.clear() }
        journalScope = next
        history.configure(settings.logLevel)
    }

    private func changed(_ state: String, _ message: String) {
        status = state
        detail = message
        onChange?()
    }

    private func validate(
        _ record: HostRecord, _ settings: ClientSettings, listener: PeerEndpoint? = nil, testMinutes: Int? = nil,
        temporarySelection: UUID? = nil
    ) throws -> [HostDisplay] {
        guard try storage.store.load() == settings else { throw SettingsIssue.changedOnDisk }
        _ = try HostBootstrap(settings: settings, record: record, listener: listener)
        if let temporarySelection {
            guard testMinutes == nil, listener == nil, let audit = environment.recheck, audit.permitsScreen,
                  let screens = try? record.options.screens(in: environment.displays()),
                  audit.screen.permitsStandby(temporarySelection, options: record.options, screens: screens)
            else { throw HostIssue.noScreenAccess }
            guard !record.options.input || environment.canPost() else { throw HostIssue.noInputAccess }
            return screens
        }
        if let listener, !environment.interfaceAvailable(listener) { throw PeerIssue.changedInterface }
        if let testMinutes {
            if listener == nil {
                guard testMinutes == 3, record.options == HostOptions(displayUUID: record.uuid)
                else { throw HostIssue.invalidIdentity }
                return [PeerTestImage.screen(uuid: record.uuid, idTest: true)]
            }
            guard (1...10).contains(testMinutes), !record.options.input,
                record.options.exchange?.requested != true, record.options.mode == .unattended,
                record.options.displayUUID == nil || record.options.displayUUID == record.uuid
            else { throw HostIssue.invalidIdentity }
            return [PeerTestImage.screen(uuid: record.uuid)]
        }
        guard record.options.allowsDesktop else { return [] }
        if !environment.canCapture() {
            guard record.options.mode == .ask, !record.options.resume,
                let selected = try? record.options.screens(in: environment.displays()),
                environment.canTryScreenKit(record.options, screens: selected)
            else { throw HostIssue.noScreenAccess }
        }
        guard !record.options.input || environment.canPost() else { throw HostIssue.noInputAccess }
        return try record.options.screens(in: environment.displays())
    }

    // A throwaway identity, separate from both the saved host and address listeners.
    // Never persist the key, a restore marker or any synthetic display selection.
    func startIDTest(settings: ClientSettings) throws {
        guard !enabled, !authenticating else { throw HostIssue.busy }
        let state = environment.recheck?.screen.result
        guard state != .checking, state != .choosing, environment.recheck?.screen.chosen == nil
        else { throw HostIssue.busy }
        var record = try HostRecord.create(for: settings)
        record.options.displayUUID = record.uuid
        ownership = try HostOwnership(storage.store)
        updateHistoryScope(settings)
        do { try launch(record, settings: settings, testMinutes: 3) }
        catch { ownership = nil; throw error }
    }

    // Another copy may have changed trust while this window was editing a
    // draft. Check the generation originally read from storage under the
    // ownership lock. Only updateTrust may add or replace a trusted viewer.
    private func checkIdentity(_ candidate: HostRecord, settings: ClientSettings, replacing baseline: UUID?) throws {
        guard let current = try storage.record(for: settings, interactive: false) else {
            guard baseline == nil, candidate.trustedViewer == nil else { throw SettingsIssue.changedOnDisk }
            return
        }
        // configure rotates the salt and clears trust on a password or mode change.
        let retained = candidate.salt == current.salt ? current.trustedViewer : nil
        guard current.generation == (baseline ?? candidate.generation),
              candidate.id == current.id, candidate.uuid == current.uuid,
              candidate.trustedViewer == retained else { throw SettingsIssue.changedOnDisk }
    }

    /// Only invoked by the local confirmation UI. A suspended owner prompt
    /// loses its authority if the app is stopped or the configuration changes.
    func enable(record: HostRecord, settings: ClientSettings, listener: PeerEndpoint? = nil,
                testMinutes: Int? = nil, temporarySelection: UUID? = nil, replacing baseline: UUID? = nil) async throws {
        guard !enabled && !authenticating else { throw HostIssue.busy }
        guard testMinutes == nil || listener != nil else { throw HostIssue.invalidIdentity }
        let selectionID = environment.recheck?.screen.selectionID
        let selected = try validate(record, settings, listener: listener, testMinutes: testMinutes,
                                    temporarySelection: temporarySelection)
        let claim = try HostOwnership(storage.store, createIfMissing: listener != nil)
        updateHistoryScope(settings)
        var scoped = record
        scoped.options.displayUUID = selected.first?.uuid
        scoped.generation = UUID()
        let attempt = generation
        authenticating = true
        onChange?()
        defer {
            authenticating = false
            onChange?()
        }
        if testMinutes == nil, listener != nil || scoped.options.mode == .unattended || scoped.options.input || scoped.options.resume
            || scoped.options.allowsFiles
        {
            try await environment.authenticate()
        }
        guard generation == attempt, !Task.isCancelled else { throw HostIssue.cancelled }
        guard selectionID == environment.recheck?.screen.selectionID else { throw HostIssue.cancelled }
        guard try validate(scoped, settings, listener: listener, testMinutes: testMinutes,
                           temporarySelection: temporarySelection) == selected else { throw HostIssue.displayUnavailable }
        guard claim.isCurrent else { throw SettingsIssue.changedOnDisk }
        // A serverless enablement never writes a credential or a restore
        // marker, including when a directory profile already exists.
        if listener == nil {
            try checkIdentity(record, settings: settings, replacing: baseline)
            try storage.commit(scoped, settings: settings)
        }
        ownership = claim
        do {
            try launch(scoped, settings: settings, listener: listener, testMinutes: testMinutes,
                       temporarySelection: temporarySelection)
        } catch {
            if temporarySelection != nil { environment.recheck?.screen.reset() }
            if listener == nil && claim.isCurrent { try? storage.stop(ifCurrent: scoped.generation) }
            ownership = nil
            throw error
        }
    }

    func restore() throws {
        guard !enabled, !authenticating else { return }
        let settings = try storage.store.load()
        updateHistoryScope(settings)
        guard FileManager.default.fileExists(atPath: storage.marker.path) else { return }
        let claim = try HostOwnership(storage.store)
        guard let generation = try storage.restoreGeneration(settings) else {
            try withExtendedLifetime(claim) {
                if claim.isCurrent { try storage.stop() }
            }
            return
        }
        ownership = claim
        deferredRestore = (settings, generation)
        try wake()
    }

    func resetIdentity(settings: ClientSettings) throws {
        guard !enabled, !authenticating else { throw HostIssue.busy }
        let claim = try HostOwnership(storage.store)
        try withExtendedLifetime(claim) {
            guard claim.isCurrent, try storage.store.load() == settings else { throw SettingsIssue.changedOnDisk }
            try storage.reset(for: settings)
            history.clear()
        }
    }

    func discardInactiveRestore() throws {
        guard !enabled, !authenticating, FileManager.default.fileExists(atPath: storage.marker.path) else { return }
        do {
            let claim = try HostOwnership(storage.store)
            try withExtendedLifetime(claim) {
                if claim.isCurrent { try storage.stop() }
            }
        } catch HostIssue.anotherHost {
            // The active owner checks changes before granting any new access.
        }
    }

    private func launch(_ record: HostRecord, settings: ClientSettings, listener: PeerEndpoint? = nil,
                        testMinutes: Int? = nil, temporarySelection: UUID? = nil) throws {
        guard ownership?.isCurrent == true else { throw SettingsIssue.changedOnDisk }
        let screens = try validate(record, settings, listener: listener, testMinutes: testMinutes,
                                   temporarySelection: temporarySelection)
        let manualScreen = testMinutes == nil && record.options.allowsDesktop && !environment.canCapture()
        if let temporarySelection {
            guard manualScreen, let audit = environment.recheck else { throw HostIssue.noScreenAccess }
            try audit.screen.beginStandby(temporarySelection, options: record.options, screens: screens)
        } else if manualScreen && !environment.canTryScreenKit(record.options, screens: screens) {
            throw HostIssue.noScreenAccess
        }
        let identity = try listener.map { _ in try PeerIdentity(record: record) }
        let child: any HostTransport
        if let listener {
            child = try environment.listen(settings, record, listener)
        } else {
            child = try environment.connect(settings, record)
        }
        suspended = nil
        deferredRestore = nil
        delayedOptions = nil
        waitingForDisplay = false
        generation &+= 1
        let generation = generation
        process = child
        standby = Standby(
            settings: settings, id: record.id, options: record.options, screens: screens,
            generation: record.generation, listener: listener, peerID: identity,
            testUntil: testMinutes.map { ContinuousClock.now.advanced(by: .seconds(60 * $0)) },
            manualScreen: manualScreen, selectionID: manualScreen ? environment.recheck?.screen.selectionID : nil,
            hasTrustedViewer: record.activeTrustedViewer != nil, needsPairingRepair: record.needsPairingRepair)
        gate = HostSessionGate(options: record.options, hasTrustedViewer: record.activeTrustedViewer != nil)
        warning = nil
        cooldown = false
        if record.options.keepAwake {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled],
                reason: "\(Identity.chinese)在用户允许的远程访问期间保持此 Mac 唤醒")
        }
        history.record(listener == nil ? .started : .directStart)
        if let listener {
            changed("正在开启直连", "正在监听 \(listener.family.label) 端口 \(listener.port)。")
        } else {
            changed("正在注册", "已启用被控，等待配置的 ID 服务器确认。")
        }
        events = Task { @MainActor [weak self] in
            do {
                while !Task.isCancelled {
                    let notice = try await child.next()
                    guard let self, self.generation == generation, !Task.isCancelled else { return }
                    try self.handle(notice)
                }
            } catch {
                guard let self, self.generation == generation, !Task.isCancelled else { return }
                self.stop(error)
            }
        }
        let expires = standby?.testUntil
        health = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let next = ContinuousClock.now.advanced(by: .seconds(2))
                let check = expires.map { min($0, next) } ?? next
                do { try await Task.sleep(until: check, tolerance: .milliseconds(20), clock: .continuous) }
                catch { return }
                guard let self, self.generation == generation else { return }
                self.checkNow()
            }
        }
    }

    private func checkStandby() throws {
        guard let standby, running else { throw HostIssue.interrupted }
        guard ownership?.isCurrent == true else { throw SettingsIssue.changedOnDisk }
        guard try storage.store.load() == standby.settings else { throw SettingsIssue.changedOnDisk }
        if standby.options.resume {
            guard try storage.restoreGeneration(standby.settings) == standby.generation else {
                throw HostIssue.invalidIdentity
            }
        }
        if let endpoint = standby.listener, !environment.interfaceAvailable(endpoint) {
            throw PeerIssue.changedInterface
        }
        if let until = standby.testUntil {
            guard !standby.options.input, !standby.options.resume, standby.options.exchange?.requested != true,
                  standby.options.mode == (standby.listener == nil ? .ask : .unattended)
            else { throw HostIssue.invalidIdentity }
            guard ContinuousClock.now < until else { throw PeerIssue.expired }
        } else if standby.options.allowsDesktop {
            if standby.temporaryStandby {
                guard let id = standby.selectionID, let audit = environment.recheck, audit.permitsScreen,
                      audit.screen.standbyID == id,
                      audit.screen.permitsStandby(id, options: standby.options, screens: standby.screens)
                else { throw HostIssue.noScreenAccess }
            } else if standby.manualScreen {
                // An approved live stream remains subject to ScreenCaptureKit.
                // A pending request may never outlive the local validation.
                guard environment.recheck?.permitsScreen == true,
                    standby.selectionID == environment.recheck?.screen.selectionID,
                    (capture != nil && active != nil) ||
                        environment.canTryScreenKit(standby.options, screens: standby.screens)
                else { throw HostIssue.noScreenAccess }
            } else if !environment.canCapture() { throw HostIssue.noScreenAccess }
            guard !standby.options.input || environment.canPost() else { throw HostIssue.noInputAccess }
            guard try standby.options.screens(in: environment.displays()) == standby.screens else {
                throw HostIssue.displayUnavailable
            }
        }
        if file != nil, filesVisible?() == false { throw HostIssue.interrupted }
        if active != nil, sessionVisible?() == false { throw HostIssue.interrupted }
        if capture?.failed == true { throw HostIssue.noFrames }
    }

    func checkNow() {
        if let expected = suspended?.settings ?? deferredRestore?.settings {
            if (try? storage.store.load()) != expected { stop(SettingsIssue.changedOnDisk) }
            return
        }
        guard running else { return }
        do {
            try checkStandby()
            if let since = waitingSince, ProcessInfo.processInfo.systemUptime - since > 12 {
                throw HostIssue.noFrames
            }
        } catch HostIssue.displayUnavailable {
            // A disconnected idle dock can return. Never silently change the
            // display of an existing or pending session, even on a resize.
            guard let standby, standby.options.resume, session == nil, file == nil,
                !standby.options.displayIDs.isEmpty
            else {
                stop(HostIssue.displayUnavailable)
                return
            }
            suspended = standby
            retire()
            waitForDisplay()
        } catch { stop(error) }
    }

    private func waitForDisplay() {
        waitingForDisplay = true
        history.record(.waitingDisplay)
        changed("等待显示器", "原先授权的显示器尚未就绪。接回后只恢复待机，当前不接收连接。")
    }

    private func waitingStatus() {
        if gate.registered && cooldown {
            changed("暂缓接听", "多次验证未通过，暂停接听 60 秒。")
        } else if gate.registered, let listener {
            changed(testingPeer ? "等待直连验证" : (listener.privateOnly ? "等待私网连接" : "等待直连"),
                    "\(listener.family.label) · TCP \(listener.port) · " + (testingPeer ? "仅发送测试图" : "校验码与密码保护"))
        } else if gate.registered && testingID {
            changed("等待连接 · 测试图", "临时 ID 仅供本次测试。来访需确认，只发测试图，不共享桌面。启动 3 分钟后自动停止。")
        } else if gate.registered && options?.mode == .files {
            changed("等待文件请求", "仅单文件收发。需要在本机确认，不共享屏幕和键鼠。")
        } else if gate.registered {
            let method = options?.mode == .unattended
                ? (hasTrustedViewer ? "访问密码或可信设备验证后免批准连接" : "访问密码验证后免批准连接")
                : "每次连接都需要本机确认"
            if temporaryStandby {
                changed("等待连接", method + "。仅本次待机尝试复用系统选屏。静候时不录屏，系统拒绝即停止。")
                return
            }
            changed("等待连接", standby?.manualScreen == true
                ? "临时验证。请在验证后 3 分钟内确认一次来访，结束后自动停止被控。"
                : method + "。已记住所选屏幕，待机时不录屏。")
        } else {
            let retry = gate.retryAfter.map { "将在 \($0) 秒后重试。" } ?? "正在尝试重新注册。"
            if gate.directoryUnverified {
                changed("等待验证服务器", "无法验证 ID 服务器，请核对地址和公钥指纹。" + retry)
            } else {
                changed("暂时离线", "未连上指定的 ID 服务器。" + retry)
            }
        }
    }

    private func handle(_ notice: HostNotice) throws {
        if listener != nil {
            guard notice.kind != .registered, notice.kind != .offline,
                notice.kind != .fileOffer || (notice.direct == true && !testingPeer),
                notice.kind != .offer || (notice.direct == true && notice.automatic == (options?.mode == .unattended))
            else { throw ViewerError.protocolViolation }
        } else if notice.kind == .listening || notice.kind == .listenFailed {
            throw ViewerError.protocolViolation
        }
        let fileInterruption = gate.fileInterruption
        let wasFile = file != nil || fileInterruption != nil
        let fileReceipt = file?.receipt
        let hadTestGrant = testingPeer && session != nil
        let wasRegistered = registered
        switch try gate.receive(notice) {
        case .availability:
            if notice.kind == .resumed {
                cooldown = false
                history.record(.resumed)
            }
            if notice.kind == .offline { history.record(.offline) }
            if notice.kind == .registered && !wasRegistered { history.record(.registered) }
            if notice.kind == .listening && !wasRegistered { history.record(.directListening) }
            if session == nil && file == nil { waitingStatus() } else { onChange?() }
        case .file(let state):
            try fileNotice(state)
        case .offer(let request):
            try checkStandby()
            guard let standby, request.fps <= standby.settings.display.maxFPS,
                !(request.direct && standby.settings.connection.strategy == .forceRelay),
                !(!request.direct && standby.settings.connection.strategy == .directOnly)
            else { throw ViewerError.protocolViolation }
            cooldown = false
            history.record(.offer)
            pending = request
            guard showSession?(request) == true else { throw HostIssue.interrupted }
            if request.automatic {
                try allow(input: request.input, audio: request.audio && standby.options.allowsAudio)
            } else {
                armApproval(token: request.token, seconds: 30)
                changed("请求确认", "对方正在等待。30 秒内未确认，请求将过期。")
            }
        case .open(let grant):
            try checkStandby()
            guard let standby, showSession?(grant.offer) == true else { throw HostIssue.interrupted }
            if testingPeer && (grant.input || grant.audio || grant.clipboard) { throw HostIssue.interrupted }
            if grant.input { input = environment.input() }
            if !testingPeer { history.record(grant.input ? .controlled : .viewed) }
            quality = grant.offer.quality
            waitingSince = ProcessInfo.processInfo.systemUptime
            changed(testingPeer ? testStatus : (grant.input ? "正在被控制" : "正在共享屏幕"), "正在准备第一帧。")
            startCapture(grant, standby)
        case .display(let grant):
            // A new capture would have no knowledge of the active prompt.
            guard localAction == nil else { throw HostIssue.interrupted }
            try checkStandby()
            guard let standby, sharedScreen != nil else { throw HostIssue.displayUnavailable }
            // A new screen gets a new stream token, a freshly initialized
            // encoder and an empty input state, even if its dimensions match.
            releaseDisplay()
            if testingPeer && (grant.input || grant.audio || grant.clipboard) { throw HostIssue.interrupted }
            if grant.input { input = environment.input() }
            waitingSince = ProcessInfo.processInfo.systemUptime
            history.record(.screen)
            changed("正在切换屏幕", "正在准备屏幕 \(grant.index+1) 的第一帧。")
            startCapture(grant, standby)
        case .input(let action):
            guard localAction == nil else {
                // Never replay text after a private local prompt. Its target may have changed.
                if case .text = action { onInputStatus?("本机确认期间已跳过文字") }
                return
            }
            guard let grant = active, let screen = sharedScreen, let input, grant.input, firstFrame else {
                throw ViewerError.protocolViolation
            }
            guard sessionVisible?() != false else { throw HostIssue.interrupted }
            guard environment.canPost() else { throw HostIssue.noInputAccess }
            let events = inputState.translate(action, screen: screen, grant: grant)
            try input.submit(events)
            // Quartz cannot confirm whether an editor accepted these events.
            if case .text(let value)? = events.first {
                onInputStatus?("已向系统提交文字 · \(value.utf8.count) 字节")
            }
        case .refresh(let new):
            if let new { quality = new }
            refresh = true
            frameSignal?.yield(())
        case .clipboard(let text):
            guard let grant = active else { throw ViewerError.protocolViolation }
            guard !clipboardStopped else { return }
            if grant.autoClipboard {
                clipboardSync?.receive(text)
                return
            }
            clearText()
            textOffer.receive(text, epoch: grant.token, now: ProcessInfo.processInfo.systemUptime)
            let revision = textRevision
            expiry = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard !Task.isCancelled, let self, self.textRevision == revision else { return }
                self.clearText(expired: true)
                self.onChange?()
            }
            onChange?()
        case .audioOff:
            history.record(.soundEnded)
            stopSound()
            onChange?()
        case .clipboardOff:
            endClipboardSync()
            clearText()
            onChange?()
        case .readOnly:
            history.record(.readOnly)
            endClipboardSync()
            clearText()
            releaseInput()
            changed("正在共享屏幕", "键盘和鼠标权限已撤销。")
        case .closed(let blocked):
            if closingDirectDecision || standby?.singleUseScreen == true {
                stop()
                if let fileInterruption, warning == nil { changed("已关闭", fileInterruption.message + "已停止被控。") }
                return
            }
            if hadTestGrant {
                let sent = firstFrame
                let temporaryID = testingID
                stop()
                if temporaryID {
                    changed("验证已结束", sent ? "测试图已发送，临时 ID 已停用。" : "未发送测试图，临时 ID 已停用。")
                    return
                }
                changed("验证已结束", sent ? "直连测试图已发送，临时监听已关闭。" : "尚未发送测试图，临时监听已关闭。")
                return
            }
            if blocked { history.record(.cooldown) } else { history.record(.finished) }
            releaseSession()
            cooldown = blocked
            waitingStatus()
            if wasFile && registered {
                let result = fileInterruption?.message
                    ?? fileReceipt.map { $0 + "本次文件权限已结束。" }
                    ?? "文件连接已中断，未收到完成确认。"
                changed(status, blocked ? result + detail : result)
            }
        case .none:
            if notice.kind == .sent, let grant = active, (notice.stream ?? notice.token) == grant.frameToken {
                waitingSince = encoding == nil ? nil : ProcessInfo.processInfo.systemUptime
                releaseReceipt()
                // If no pixels are pending the source owns the next wakeup.
                // A frame arriving after this check posts its own notification.
                if refresh || capture?.pendingImage == true { frameSignal?.yield(()) }
                if !firstFrame {
                    firstFrame = true
                    if grant.autoClipboard { startClipboardSync(grant) }
                    if testingPeer { history.record(.directTest) }
                    if grant.audio { startSound(grant) }
                    let route = listener?.routeLabel ?? (grant.offer.direct ? "P2P 直连" : "中转")
                    changed(
                        testingPeer ? testStatus : (grant.input ? "正在被控制" : "正在共享屏幕"),
                        "已加密 · " + route + " · " + grant.offer.codec.title + " · \(grant.width) × \(grant.height)")
                }
            }
        }
    }

    func allow(input: Bool, audio: Bool = false) throws {
        guard let standby, let pending, let process else { throw HostIssue.interrupted }
        if let decisionDue, ContinuousClock.now >= decisionDue {
            expireApproval(token: pending.token)
            return
        }
        try checkStandby()
        let dimensions = try standby.screens.map { item in
            let size = try item.output(standby.options.resolution, quality: pending.quality)
            return HostSize(width: Int(size.width), height: Int(size.height))
        }
        guard let size = dimensions.first else { throw HostIssue.displayUnavailable }
        let command = try gate.approve(
            token: pending.token, width: size.width, height: size.height, input: input,
            others: Array(dimensions.dropFirst()), audio: audio)
        deadline?.cancel()
        deadline = nil
        decisionDue = nil
        self.pending = nil
        waitingSince = ProcessInfo.processInfo.systemUptime
        process.send(try command.frame())
        changed("正在接通", "正在确认本次共享权限。")
    }

    private func armApproval(token: UInt64, seconds: Int) {
        deadline?.cancel()
        let due = ContinuousClock.now.advanced(by: .seconds(seconds))
        decisionDue = due
        let desktop = pending?.token == token
        deadline = Task { @MainActor [weak self] in
            for remaining in (1..<seconds).reversed() {
                let tick = due.advanced(by: .seconds(-remaining))
                do { try await Task.sleep(until: tick, clock: .continuous) } catch { return }
                guard !Task.isCancelled, let self else { return }
                guard desktop ? self.pending?.token == token
                    : (self.file?.token == token && self.file?.stage == .requested) else { return }
                if ContinuousClock.now >= due { break }
                self.approvalTick?(token, remaining)
            }
            do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
            guard !Task.isCancelled else { return }
            self?.expireApproval(token: token)
        }
    }

    func expireApproval(token: UInt64, now: ContinuousClock.Instant = .now) {
        guard let decisionDue, now >= decisionDue,
            pending?.token == token || (file?.token == token && file?.stage == .requested)
        else { return }
        endRequest(expired: true)
    }

    func decline() { disconnect() }

    func disconnect() {
        endRequest(expired: decisionDue.map { .now >= $0 } ?? false)
    }

    private func endRequest(expired: Bool) {
        let direct = listener != nil || testingID
        let awaiting = awaitingApproval
        let stopAfterDecision = (direct || standby?.manualScreen == true) && !awaiting
        if stopAfterDecision && file == nil { stop(); return }
        guard let token = session?.token ?? file?.token, let process else { return }
        do {
            let command = try gate.close(token: token, expired: expired)
            releaseSession()
            if awaiting {
                history.record(expired ? .approvalExpired : .approvalDeclined)
            }
            // Flush the decision before closing a one-shot listener. Rejecting
            // or timing out a file offer does not end reusable desktop standby.
            // A local disconnect during sharing still stops it above.
            if direct || standby?.singleUseScreen == true || stopAfterDecision {
                closingDirectDecision = true
                deadline = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    if self?.closingDirectDecision == true { self?.stop() }
                }
            }
            process.send(try command.frame())
            if let reason = gate.fileInterruption {
                changed("正在结束文件连接", reason.message)
            } else if awaiting {
                changed(expired ? "等待批准超时" : "本机已拒绝", "本次请求已结束，未共享屏幕或文件。")
            } else {
                changed("正在断开", "已在本机停止共享和键鼠操作。")
            }
        } catch { stop(error) }
    }

    private func startCapture(_ grant: HostGrant, _ standby: Standby) {
        guard let screen = sharedScreen else {
            stop(HostIssue.displayUnavailable)
            return
        }
        let source: any HostCapture = standby.testUntil == nil ? environment.capture() : PeerTestImage(idTest: testingID)
        (source as? MacDisplayCapture)?.manualScreen = standby.manualScreen
        (source as? MacDisplayCapture)?.temporaryStandby = standby.temporaryStandby
        if let id = standby.selectionID {
            guard grant.offer.automatic == standby.temporaryStandby, standby.screens == [screen],
                  environment.recheck?.screen.attach(id, to: source, display: screen) == true else {
                source.stop()
                stop(HostIssue.noScreenAccess)
                return
            }
        }
        let encoder = environment.encoder(
            grant, standby.settings.displayForStream(direct: grant.offer.direct))
        let revision = generation
        capture = source
        if standby.selectionID != nil, let mac = source as? MacDisplayCapture {
            mac.selectionStopped = { [weak self, weak mac] in
                guard let self, let mac, self.generation == revision, self.capture === mac else { return }
                self.stop()
            }
        }
        liveVideo.touch()
        // One bit of pending work is sufficient: the pixel mailbox holds
        // only the latest complete picture. No task is created per callback.
        let (signals, notify) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        frameSignal = notify
        let eventDriven = source.watchFrames { notify.yield(()) }
        stream = Task(priority: grant.offer.fps >= 60 ? .high : nil) { @MainActor [weak self] in
            do {
                let initialLayout = source.initialPixelFormat
                async let warm: Void? = try? encoder.prepare(layout: initialLayout, quality: grant.offer.quality)
                try await source.begin(screen: screen, grant: grant)
                _ = await warm
                var pace = HostFramePacer(fps: grant.offer.fps)
                var wake = signals.makeAsyncIterator()
                let base = ProcessInfo.processInfo.systemUptime
                var pts: Int64 = -1
                while !Task.isCancelled {
                    // Wait for actual work before arming a pacing timer. A
                    // notification stays buffered if it races the readiness read.
                    if eventDriven, !source.pendingImage, self?.refresh == false, !source.failed {
                        guard await wake.next() != nil else { return }
                        continue
                    }
                    if let due = pace.deadline(eventDriven: eventDriven), due > ContinuousClock.now {
                        try await Task.sleep(until: due, tolerance: .microseconds(250), clock: .continuous)
                    }
                    guard !Task.isCancelled, let self, self.generation == revision,
                        self.active?.frameToken == grant.frameToken
                    else {
                        return
                    }
                    if source.failed { throw HostIssue.noFrames }
                    // Preparing the next raw picture may overlap encoding. Once
                    // the previous picture is on the wire, only its receipt
                    // can release the slot. Never pipeline the first frame.
                    guard self.localAction == nil, self.gate.canSendFrame,
                        self.firstFrame || self.encoding == nil
                    else {
                        guard await wake.next() != nil else { return }
                        continue
                    }
                    let privacy = self.privacyEpoch
                    let previous = self.encoding
                    // Let a callback source coalesce newer surfaces while the
                    // encoder finishes. Never retain a second stale surface.
                    if eventDriven, let previous {
                        await previous.value
                        guard !Task.isCancelled, self.generation == revision,
                            self.active?.frameToken == grant.frameToken
                        else { return }
                        guard self.privacyEpoch == privacy, self.localAction == nil else { continue }
                    }
                    let start = ContinuousClock.now
                    guard let image = source.take(refresh: self.refresh) else {
                        if eventDriven {
                            guard await wake.next() != nil else { return }
                        } else {
                            try await Task.sleep(for: pace.period)
                        }
                        continue
                    }
                    // At most one picture may be encoding. Its already prepared
                    // successor can start when the previous frame was written,
                    // without putting a second frame in the transport.
                    if !eventDriven, let previous { await previous.value }
                    guard !Task.isCancelled, self.generation == revision,
                        self.active?.frameToken == grant.frameToken
                    else { return }
                    guard self.privacyEpoch == privacy, self.localAction == nil else { continue }
                    guard self.sessionVisible?() != false else { throw HostIssue.interrupted }
                    self.liveVideo.touch()
                    pace.accepted(at: start, arrivedAt: eventDriven ? image.arrivedAt : nil)
                    let now = ProcessInfo.processInfo.systemUptime
                    pts = max(pts + 1, Int64((now - base) * 1000))
                    if self.waitingSince == nil { self.waitingSince = now }
                    self.submitPicture(
                        image, pts: pts, grant: grant, encoder: encoder, revision: revision, privacy: privacy)
                }
            } catch {
                if let self, !Task.isCancelled, self.generation == revision,
                    self.active?.frameToken == grant.frameToken
                {
                    self.stop(error)
                }
            }
        }
    }

    private func releaseReceipt() {
        let pending = receipt
        receipt = nil
        pending?.resume()
    }

    private func submitPicture(
        _ image: FinishedImage, pts: Int64, grant: HostGrant, encoder: any HostVideoEncoding, revision: UInt64,
        privacy: UInt64
    ) {
        let force = refresh
        let quality = quality
        refresh = false
        encoding = Task { @MainActor [weak self] in
            do {
                try Task.checkCancellation()
                let picture = try await encoder.encode(image, pts: pts, refresh: force, quality: quality)
                guard !Task.isCancelled, let self, self.generation == revision,
                    self.active?.frameToken == grant.frameToken
                else { return }
                if !self.gate.canSendFrame {
                    guard self.receipt == nil else { throw ViewerError.protocolViolation }
                    await withCheckedContinuation { self.receipt = $0 }
                    guard !Task.isCancelled, self.generation == revision,
                        self.active?.frameToken == grant.frameToken
                    else { return }
                }
                self.encoding = nil
                guard self.privacyEpoch == privacy, self.localAction == nil else {
                    // This reference was never sent: the next output must
                    // be independently decodable even after the prompt ends.
                    self.waitingSince = nil
                    self.refresh = true
                    self.frameSignal?.yield(())
                    return
                }
                guard self.sessionVisible?() != false else { throw HostIssue.interrupted }
                guard self.gate.reserveFrame(token: grant.frameToken) else { throw ViewerError.protocolViolation }
                self.process?.sendVideo(try HostCommand.videoParts(picture, token: grant.frameToken))
            } catch {
                if !Task.isCancelled, let self, self.generation == revision,
                    self.active?.frameToken == grant.frameToken
                {
                    self.stop(error)
                }
            }
        }
    }

    private func startSound(_ grant: HostGrant) {
        guard let source = capture, grant.audio, grant.offer.audio, options?.allowsAudio == true,
            firstFrame, soundTask == nil, sessionVisible?() != false
        else {
            mute()
            return
        }
        let revision = generation
        soundTask = Task { @MainActor [weak self] in
            do {
                guard !Task.isCancelled, self?.capture === source, self?.active?.audio == true else { return }
                try await source.startSound()
                while !Task.isCancelled {
                    guard let self, self.generation == revision, self.active?.frameToken == grant.frameToken,
                        self.active?.audio == true
                    else { return }
                    guard !source.soundFailed, self.sessionVisible?() != false else { throw AudioIssue.unavailable }
                    if self.localAction != nil {
                        _ = source.takeSound()
                    } else if self.gate.canSendAudio {
                        let packets = source.takeSound()
                        if !packets.isEmpty, self.gate.reserveAudio(token: grant.frameToken) {
                            self.process?.send(try HostCommand.audio(packets, token: grant.frameToken))
                        }
                    }
                    try await Task.sleep(for: .milliseconds(18))
                }
            } catch {
                if let self, !Task.isCancelled, self.generation == revision,
                    self.active?.frameToken == grant.frameToken
                {
                    self.mute()
                }
            }
        }
    }

    private func stopSound() {
        soundTask?.cancel()
        soundTask = nil
        capture?.stopSound()
    }
    func mute() {
        guard let command = gate.mute() else { return }
        history.record(.soundEnded)
        stopSound()
        do {
            process?.send(try command.frame())
            onChange?()
        } catch { stop(error) }
    }

    private func startClipboardSync(_ grant: HostGrant) {
        guard !clipboardStopped, grant.autoClipboard, !testingPeer else { return }
        clipboardSync = ClipboardSync(
            board: environment.clipboard,
            permission: { [weak self] in
                guard let self, self.firstFrame, self.process != nil, !self.clipboardStopped,
                    self.active?.frameToken == grant.frameToken, self.active?.input == true,
                    self.active?.clipboard == true, self.active?.autoClipboard == true,
                    self.options?.allowsAutoClipboard == true, self.sessionVisible?() == true
                else { return .revoked }
                return self.localAction == nil && NSApp?.modalWindow == nil ? .ready : .paused
            },
            send: { [weak self] value in
                guard let process = self?.process else { throw HostIssue.interrupted }
                process.send(try HostCommand.clipboard(value, token: grant.token))
            },
            revoke: { [weak self] in self?.stopClipboardSync() })
        clipboardSync?.onActivity = { [weak self] in
            guard let self, let activity = self.clipboardActivity else { return }
            self.onClipboardActivity?(activity)
        }
        if clipboardSync == nil { stopClipboardSync() }
    }

    private func endClipboardSync() {
        clipboardSync?.stop()
        clipboardSync = nil
    }

    func stopClipboardSync() {
        guard let grant = active, canStopClipboardSync else { return }
        clipboardStopped = true
        endClipboardSync()
        clearText()
        do {
            process?.send(try HostCommand(kind: .stopClipboard, token: grant.token).frame())
            onChange?()
        } catch { stop(error) }
    }

    private func clearText(expired: Bool = false) {
        expiry?.cancel()
        expiry = nil
        textOffer = TextOffer()
        textExpired = expired
        textRevision &+= 1
    }

    /// The button click is the confirmation for an authenticated paired
    /// desktop. All other visits retain the private local owner prompt.
    /// No manual exchange starts a pasteboard watcher.
    @discardableResult
    func exchangeText(sending: Bool, board: any LocalTextBoard & SyncTextBoard,
                      confirm: (Int) throws -> Bool) async throws -> Bool {
        guard mayExchange, let grant = active, let process else { throw HostIssue.interrupted }
        guard sending || textAvailable else { throw TextExchangeIssue.expired }
        let token = grant.token
        let paired = grant.paired
        let operation = UUID()
        let revision = textRevision
        let epoch = generation
        privacyEpoch &+= 1
        localAction = operation
        textExpired = false
        capture?.pausePictures(true)
        defer {
            if localAction == operation {
                _ = capture?.takeSound()
                capture?.pausePictures(false)
                localAction = nil
                refresh = true
                frameSignal?.yield(())
                onChange?()
            }
        }
        try input?.submit(inputState.release())
        onChange?()
        func validate() throws {
            guard !Task.isCancelled, epoch == generation, localAction == operation, active?.token == token,
                firstFrame, active?.clipboard == true, active?.input == true, !clipboardStopped,
                active?.autoClipboard == false, active?.paired == paired,
                sessionVisible?() ?? !paired
            else { throw HostIssue.interrupted }
            if !sending && revision != textRevision {
                throw textAvailable ? TextExchangeIssue.replaced : TextExchangeIssue.expired
            }
            try checkStandby()
        }
        if !paired { try await environment.authenticateText() }
        try validate()
        if sending {
            let initial = board.revision
            let content = try (paired ? board.readForSync().value : board.read())
            guard let text = content, (1...65_536).contains(text.utf8.count), !text.contains("\0"),
                !paired || ClipboardSync.shareable(text)
            else {
                throw TextExchangeIssue.invalid
            }
            guard initial == board.revision else { throw TextExchangeIssue.changed }
            if !paired, try !confirm(text.count) { return false }
            try validate()
            guard initial == board.revision else { throw TextExchangeIssue.changed }
            process.send(try HostCommand.clipboard(text, token: token))
        } else {
            guard let text = textOffer.value(epoch: token, now: ProcessInfo.processInfo.systemUptime)
            else { throw TextExchangeIssue.expired }
            let accepted: Bool
            do {
                accepted = try paired || confirm(text.count)
            } catch TextExchangeIssue.rejected {
                try validate()
                clearText()
                throw TextExchangeIssue.rejected
            }
            try validate()
            guard textAvailable else { throw TextExchangeIssue.expired }
            guard accepted else { return false }
            try board.write(text)
            // A failed write may be retried within the original deadline.
            // Reentrant pasteboard callbacks must not erase a newer offer.
            if localAction == operation, revision == textRevision { clearText() }
        }
        return true
    }

    private func releaseInput() {
        let release = inputState.release()
        try? input?.submit(release)
        input = nil
    }

    private func releaseSession() {
        clipboardStopped = false
        closingDirectDecision = false
        deadline?.cancel()
        deadline = nil
        decisionDue = nil
        pending = nil
        releaseDisplay()
    }

    private func releaseDisplay() {
        endClipboardSync()
        localAction = nil
        clearText()
        liveVideo.end()
        stream?.cancel()
        stream = nil
        encoding?.cancel()
        encoding = nil
        releaseReceipt()
        frameSignal?.finish()
        frameSignal = nil
        stopSound()
        capture?.stop()
        capture = nil
        if let id = standby?.selectionID { environment.recheck?.screen.endStream(id) }
        releaseInput()
        firstFrame = false
        refresh = false
        waitingSince = nil
    }

    private func retire() {
        generation &+= 1
        events?.cancel()
        events = nil
        health?.cancel()
        health = nil
        releaseSession()
        process?.stop()
        process = nil
        standby = nil
        cooldown = false
        gate = HostSessionGate(options: HostOptions())
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    func suspend() {
        environment.recheck?.screen.reset()
        if authenticating { generation &+= 1 }
        guard let standby else { return }
        if standby.listener != nil || standby.manualScreen || testingID { stop(); return }
        suspended = standby
        retire()
        history.record(.suspended)
        changed("已暂停", "系统正在休眠或切换用户。恢复后仅回到待机。")
    }

    func wake() throws {
        guard canRetryStandby else { return }
        do {
            guard ownership?.isCurrent == true else { throw SettingsIssue.changedOnDisk }
            let record: HostRecord
            let settings: ClientSettings
            if let deferredRestore {
                settings = deferredRestore.settings
                guard try storage.store.load() == settings else { throw SettingsIssue.changedOnDisk }
                guard let restored = try storage.restored(settings),
                    restored.generation == deferredRestore.generation
                else {
                    throw HostIssue.invalidIdentity
                }
                record = restored
            } else if let snapshot = suspended {
                settings = snapshot.settings
                guard try storage.store.load() == settings else { throw SettingsIssue.changedOnDisk }
                if snapshot.options.resume {
                    guard try storage.restoreGeneration(settings) == snapshot.generation else {
                        throw HostIssue.invalidIdentity
                    }
                }
                guard let current = try storage.record(for: settings, interactive: false),
                    current.generation == snapshot.generation, current.options == snapshot.options,
                    current.id == snapshot.id
                else {
                    throw HostIssue.invalidIdentity
                }
                record = current
            } else {
                return
            }
            // Automatic recovery can never choose an arbitrary first display.
            guard !record.options.allowsDesktop || !record.options.displayIDs.isEmpty else {
                throw HostIssue.invalidIdentity
            }
            if deferredRestore != nil { delayedOptions = record.options }
            try launch(record, settings: settings)
        } catch HostIssue.displayUnavailable {
            waitForDisplay()
        } catch HostIssue.keychainLocked {
            waitingForDisplay = false
            history.record(.waitingKeychain)
            changed("等待解锁", HostIssue.keychainLocked.localizedDescription)
        } catch {
            stop(error)
            throw error
        }
    }

    func stop(_ error: Error? = nil) {
        environment.recheck?.screen.reset()
        let direct = listener != nil
        let temporaryID = testingID
        let current = direct || temporaryID ? nil : (standby?.generation ?? suspended?.generation ?? deferredRestore?.generation)
        suspended = nil
        deferredRestore = nil
        delayedOptions = nil
        waitingForDisplay = false
        retire()
        if (error as? SettingsIssue) == .changedOnDisk {
            history.clear()
            journalScope = nil
        } else if temporaryID && error as? PeerIssue == .expired {
            history.record(.stopped)
        } else if let error {
            history.failure(error)
        } else if direct {
            history.record(.directStop)
        } else if current != nil || temporaryID {
            history.record(.stopped)
        }
        warning = error?.localizedDescription
        if temporaryID && error as? PeerIssue == .expired { warning = "测试图验证到期，临时 ID 已停用。" }
        if temporaryID && error as? HostIssue == .collision { warning = "临时 ID 冲突，请重新启动测试图。" }
        do {
            if let current, ownership?.isCurrent == true { try storage.stop(ifCurrent: current) }
        } catch { warning = "已停止。未能清除恢复记录，请重置本机被控身份。" }
        ownership = nil
        changed("已关闭", warning ?? "已停止被控。下次打开应用不会自动恢复待机。")
    }

    func shutdown() {
        environment.recheck?.screen.reset()
        history.clear()
        journalScope = nil
        // A deliberate quit closes all network activity. Only an explicitly
        // saved launch preference survives a normal quit.
        suspended = nil
        deferredRestore = nil
        delayedOptions = nil
        waitingForDisplay = false
        retire()
        ownership = nil
    }
}

extension HostCoordinator {
    private func fileNotice(_ state: HostFileSession) throws {
        guard let standby, standby.options.allowsFiles, capture == nil, input == nil, session == nil,
            !(state.direct && standby.settings.connection.strategy == .forceRelay),
            !(!state.direct && standby.settings.connection.strategy == .directOnly)
        else { throw ViewerError.protocolViolation }
        if state.stage == .requested {
            guard showFiles?(state) == true else { throw HostIssue.interrupted }
            armApproval(token: state.token, seconds: 60)
        }
        guard filesVisible?() != false else { throw HostIssue.interrupted }
        switch state.stage {
        case .requested:
            history.record(.file)
            changed("文件请求", "按 ⇧⌘2 显示文件请求，等待本机确认。不会共享屏幕或目录。")
        case .destination: changed("待选择位置", "请在本机选择文件保存位置。")
        case .completed:
            history.record(.fileDone)
            changed("传输完成", SharedFilePolicy.receipt(verified: state.verified))
        case .transferring: if status != "文件传输中" { changed("文件传输中", "仅本次选中的单个文件。") } else { onFileProgress?(state) }
        default: changed("文件传输", "仅允许传输本次确认的单个文件。")
        }
    }
    func offerFile(_ source: URL?, token: UInt64) throws {
        guard let process, filesVisible?() != false else { throw HostIssue.interrupted }
        try checkStandby()
        if let decisionDue, ContinuousClock.now >= decisionDue {
            expireApproval(token: token)
            return
        }
        let cmd = try gate.selectFile(token: token, source: source)
        deadline?.cancel()
        deadline = nil
        decisionDue = nil
        process.send(try cmd.frame())
        onChange?()
    }
    func acceptFile(_ folder: URL, token: UInt64, job: Int) throws {
        guard let process, filesVisible?() != false else { throw HostIssue.interrupted }
        try checkStandby()
        let cmd = try gate.destination(token: token, job: job, folder: folder)
        process.send(try cmd.frame())
        onChange?()
    }
}
