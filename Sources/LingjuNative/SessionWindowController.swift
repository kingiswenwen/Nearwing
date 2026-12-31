import AppKit

/// Keep the glass behind related tools and outside the video. AppKit still
/// handles focus, button tracking and keyboard navigation on the controls.
@MainActor
private enum MediaToolbar {
    static func symbol(_ name: String, on button: NSButton) {
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        button.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        button.imagePosition = .imageLeading
        button.imageHugsTitle = true
    }

    @discardableResult
    static func group(_ first: NSButton, _ last: NSButton, in root: NSView) -> NSView {
        for item in [first, last] {
            item.bezelStyle = .accessoryBar
            item.showsBorderOnlyWhileMouseInside = true
            item.font = .systemFont(ofSize: 13, weight: .medium)
        }
        let background = NSView()
        background.translatesAutoresizingMaskIntoConstraints = false
        background.setAccessibilityElement(false)
        WorkspaceStyle.glass(in: background, radius: 18)
        root.addSubview(background, positioned: .below, relativeTo: nil)
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: first.leadingAnchor, constant: -6),
            background.trailingAnchor.constraint(equalTo: last.trailingAnchor, constant: 6),
            background.centerYAnchor.constraint(equalTo: first.centerYAnchor),
            background.heightAnchor.constraint(equalToConstant: 36)
        ])
        return background
    }
}

/// Only an explicitly requested, peer-approved foreground session can send input.
@MainActor
final class SessionWindowController: NSWindowController, NSWindowDelegate {
    let session: NativeSession
    private let surface = VideoSurface(frame: .zero)
    private let liveVideo = LiveVideoActivity()
    private let status = NSTextField(labelWithString: "正在准备连接…")
    private let closeButton = WorkspaceButton("取消", kind: .plain)
    private let message = NSTextField(wrappingLabelWithString: "正在连接…")
    private let waitingSymbol = NSImageView()
    private let displays = NSPopUpButton()
    private let toggle = NSButton(title: "启用键鼠", target: nil, action: nil)
    private let text = NSButton(title: "输入文字…", target: nil, action: nil)
    private var textPrompt: RemoteTextPrompt?
    private let clipboardButton = NSButton(title: "剪贴板", target: nil, action: nil)
    private let videoMenu = NSPopUpButton(frame: .zero, pullsDown: true)
    private let soundButton = NSButton(title: "声音", target: nil, action: nil)
    private var quality: ClientSettings.Quality = .balanced
    private(set) var smoothPlayback = false
    private var currentCodec: MovieCodec?
    private var chrome = ViewerChrome()
    private var conceal: Task<Void, Never>?
    private var toolbar: NSStackView?
    private var toolbarGroups = [NSView]()
    private var videoTop: NSLayoutConstraint?
    private var videoBottom: NSLayoutConstraint?
    private var link = ""
    private var metrics = SessionMetrics()
    private var ended: ConnectionSnapshot?
    private var inspector: ConnectionPanel?
    private let statsButton = WorkspaceButton("诊断", symbol: "waveform.path.ecg", kind: .plain)
    private let dragButton = WorkspaceButton("两点拖选", kind: .plain)
    private let shortcutButton = WorkspaceButton("快捷键", kind: .plain)
    private weak var shortcutMenu: NSMenu?
    private var gesture = ""
    private var initialFlushes = 0
    var diagnostics: ConnectionSnapshot {
        if let ended { return ended }
        var value = metrics.snapshot()
        value.displayFlushes = surface.schedule.backoffs - initialFlushes
        value.soundStatus = soundStatus
        value.soundPackets = soundPackets
        value.soundProgress = playback?.progress ?? finalSoundProgress
        return value
    }
    private var process: ViewerProcess?
    var footprint: MemoryReading { process?.footprint ?? .inactive }
    private var loop: Task<Void, Never>?
    private var recovery = SessionRecovery()
    private let store: SettingsStore?
    private var route = ""
    private var alias = ""
    private var request: ViewerRequest?
    private(set) var targetID: String?
    var hasLiveSession: Bool { session.handle != 0 && (process != nil || loop != nil) }
    private var playback: MacSoundPlayback?
    private var soundStatus = SessionSoundStatus.off
    private var soundPackets = 0
    private var finalSoundProgress = SoundProgress()
    private var audioRevision = UUID()
    private(set) var scope: ViewerCapabilities?
    private(set) var controlling = false
    private var hasPicture = false
    private var inputPolicy = LiveInputPolicy()
    private var keyframes = KeyframeRequests()
    private var offer: ViewerTextOffer?
    private var offerExpiry: Task<Void, Never>?
    private var clipboardSync: ClipboardSync?
    private var clipboardStopped = false
    private let manualMenu = ManualClipboardMenu()
    private let textBoard: any LocalTextBoard & SyncTextBoard
    private var manualBusy = false
    private var textNotice: String?
    private var noticeExpiry: Task<Void, Never>?
    private var format = ""
    private var lastStats = ProcessInfo.processInfo.systemUptime
    private var frames = 0
    private var fps = ""
    var onClose: (() -> Void)?
    var onAvailable: (() -> Void)?
    var onPresence: ((DevicePresence) -> Void)?
    var onDesktopAction: ((DesktopAction) -> Void)?
    enum DesktopAction: Int, CaseIterable {
        case favorite = 10, files, reverse
        var label: String {
            switch self {
            case .favorite: "收藏这台设备…"
            case .files: "文件传输…"
            case .reverse: "反向控制这台 Mac…"
            }
        }
        var help: String {
            switch self {
            case .favorite: "保存这台设备的名称和 ID，方便下次连接。收藏不会授予访问权限。"
            case .files: "查看与这台 Mac 传文件的选项。需先断开桌面，传输前仍要双方确认。"
            case .reverse: "确认后断开当前桌面，打开这台 Mac 的被控设置。对方需要重新发起连接。"
            }
        }
    }
    var onConnectionAction: ((ConnectionAction) -> Void)?
    private var problem: ConnectionProblem?

    init(session: NativeSession, store: SettingsStore? = nil,
         textBoard: any LocalTextBoard & SyncTextBoard = MacTextBoard()) {
        self.textBoard = textBoard
        self.session = session
        self.store = store
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 644),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.backgroundColor = WorkspaceStyle.canvas
        window.minSize = CGSize(width: 810, height: 415)
        super.init(window: window)
        window.delegate = self
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.center()
        surface.setScale(session.settings?.display.scale ?? .fit)
        quality = session.settings?.display.quality ?? .balanced
        smoothPlayback = session.settings?.display.maxFPS == 60 && session.settings?.display.prefersSmoothPlayback == true
        chrome.enabled = session.settings?.display.prefersHiddenBars ?? true
        configureVideoMenu()
        guard let base = window.contentView else { return }
        for (button, action) in [
            (closeButton, #selector(closeViewer)), (toggle, #selector(toggleControl)),
            (text, #selector(sendText)), (clipboardButton, #selector(showClipboard))
        ] {
            button.target = self
            button.action = action
        }
        statsButton.target = self
        statsButton.action = #selector(openDiagnostics)
        WorkspaceStyle.help(statsButton, "打开本次连接的统计，查看网络、画面和声音。打开时会暂停键鼠。")
        dragButton.target = self
        dragButton.action = #selector(twoPointDrag)
        dragButton.refusesFirstResponder = true
        dragButton.setAccessibilityIdentifier("session-two-point-drag")
        shortcutButton.target = self
        shortcutButton.action = #selector(showShortcuts)
        shortcutButton.refusesFirstResponder = true
        shortcutButton.setAccessibilityIdentifier("session-remote-shortcuts")
        WorkspaceStyle.help(shortcutButton, "把组合键发给对方的 Mac。想在远端切换应用、关闭窗口时从这里选择。")
        WorkspaceStyle.help(closeButton, "取消本次连接并关闭窗口，对方不会获得本机的控制权。")
        toggle.setAccessibilityIdentifier("session-toggle-input")
        text.setAccessibilityIdentifier("session-input-text")
        MediaToolbar.symbol("keyboard", on: toggle)
        MediaToolbar.symbol("text.cursor", on: text)
        WorkspaceStyle.help(text, "先点远端文稿放好光标。打开输入框会暂停键鼠，点发送后只输入这一段文字。")
        clipboardButton.refusesFirstResponder = true
        MediaToolbar.symbol("doc.on.clipboard", on: clipboardButton)
        clipboardButton.setAccessibilityIdentifier("session-clipboard")
        clipboardButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        displays.target = self
        displays.action = #selector(switchDisplay)
        displays.setAccessibilityLabel("远端显示器")
        WorkspaceStyle.help(displays, "查看对方允许共享的屏幕。一般保持当前屏幕，切换时会暂停键鼠。")
        displays.addItem(withTitle: "显示器")
        displays.lastItem?.toolTip = "等待对方允许共享屏幕。"
        displays.widthAnchor.constraint(greaterThanOrEqualToConstant: 182).isActive = true
        displays.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        displays.setContentCompressionResistancePriority(.required, for: .horizontal)
        soundButton.target = self
        soundButton.action = #selector(showSound)
        soundButton.refusesFirstResponder = true
        MediaToolbar.symbol("speaker.wave.2", on: soundButton)
        soundButton.setAccessibilityIdentifier("session-stop-audio")
        soundButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        // Only telemetry may truncate. Media consent and stop controls have
        // their own space in the footer, even while shortcuts are visible.
        let bar = NSStackView(views: [displays, videoMenu, status, text, toggle])
        toolbar = bar
        bar.orientation = .horizontal
        bar.distribution = .fill
        bar.spacing = 8
        bar.setCustomSpacing(16, after: videoMenu)
        bar.setCustomSpacing(16, after: status)
        for control in [videoMenu, text, toggle] {
            control.setContentHuggingPriority(.required, for: .horizontal)
            control.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        waitingSymbol.image = WorkspaceStyle.icon("display", .white, size: 40, weight: .regular)
        waitingSymbol.setAccessibilityElement(false)
        message.textColor = .white
        message.alignment = .center
        message.font = .systemFont(ofSize: 15, weight: .medium)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.85)
        shadow.shadowBlurRadius = 4
        message.shadow = shadow
        status.alignment = .center
        status.maximumNumberOfLines = 2
        status.usesSingleLineMode = false
        status.cell?.wraps = true
        status.lineBreakMode = .byWordWrapping
        status.setContentHuggingPriority(.defaultLow, for: .horizontal)
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        surface.transmit = { [weak self] in self?.send($0) }
        surface.preparePaste = { [weak self] in self?.preparePaste() == true }
        surface.pause = { [weak self] in self?.pauseInput() }
        surface.onGesture = { [weak self] summary in
            self?.gesture = summary
            self?.updateControls()
        }
        for view: NSView in [bar, surface, clipboardButton, soundButton, shortcutButton, dragButton, statsButton, closeButton, message, waitingSymbol] {
            view.translatesAutoresizingMaskIntoConstraints = false
            base.addSubview(view)
        }
        toolbarGroups = [MediaToolbar.group(text, toggle, in: base), MediaToolbar.group(clipboardButton, soundButton, in: base)]
        let top = surface.topAnchor.constraint(equalTo: base.topAnchor, constant: 52)
        let bottom = surface.bottomAnchor.constraint(equalTo: base.bottomAnchor, constant: -52)
        videoTop = top
        videoBottom = bottom
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: base.leadingAnchor, constant: 16),
            bar.trailingAnchor.constraint(equalTo: base.trailingAnchor, constant: -22),
            bar.topAnchor.constraint(equalTo: base.topAnchor),
            bar.heightAnchor.constraint(equalToConstant: 52),
            top,
            surface.leadingAnchor.constraint(equalTo: base.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: base.trailingAnchor),
            bottom,
            clipboardButton.leadingAnchor.constraint(equalTo: base.leadingAnchor, constant: 22),
            clipboardButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            soundButton.leadingAnchor.constraint(equalTo: clipboardButton.trailingAnchor, constant: 8),
            soundButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            soundButton.trailingAnchor.constraint(lessThanOrEqualTo: shortcutButton.leadingAnchor, constant: -16),
            shortcutButton.trailingAnchor.constraint(equalTo: dragButton.leadingAnchor, constant: -8),
            shortcutButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            dragButton.trailingAnchor.constraint(equalTo: statsButton.leadingAnchor, constant: -8),
            dragButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            statsButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -12),
            statsButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            closeButton.centerYAnchor.constraint(equalTo: base.bottomAnchor, constant: -26),
            closeButton.trailingAnchor.constraint(equalTo: base.trailingAnchor, constant: -16),
            message.centerXAnchor.constraint(equalTo: surface.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: surface.centerYAnchor, constant: 26),
            message.widthAnchor.constraint(lessThanOrEqualTo: surface.widthAnchor, multiplier: 0.8),
            waitingSymbol.centerXAnchor.constraint(equalTo: surface.centerXAnchor),
            waitingSymbol.bottomAnchor.constraint(equalTo: message.topAnchor, constant: -16)
        ])
        updateControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func start(_ request: ViewerRequest, alias: String) throws {
        guard !request.files, process == nil, session.settings != nil, session.handle != 0 else {
            throw NativeSession.Failure.closed
        }
        metrics = SessionMetrics(peerFamily: request.peer?.family, privateOnly: request.peer?.privateOnly == true)
        soundPackets = 0
        finalSoundProgress = SoundProgress()
        initialFlushes = surface.schedule.backoffs
        ended = nil
        if let inspector { watch(inspector) }
        problem?.removeFromSuperview()
        problem = nil
        let child = try ViewerProcess(request: request)
        process = child
        self.alias = alias
        self.request = request
        targetID = request.id
        clipboardStopped = false
        soundStatus = request.audio ? .requested : .off
        audioRevision = UUID()
        window?.title = alias + " · 正在连接"
        message.isHidden = false
        waitingSymbol.isHidden = false
        message.stringValue = "正在连接…"
        closeButton.rename("取消")
        WorkspaceStyle.apply(.plain, to: closeButton)
        WorkspaceStyle.help(closeButton, "取消这次连接并关闭窗口，之后仍可重新发起。")
        status.stringValue = "正在验证对方身份与加密连接"
        loop = Task { [weak self, reader = child.reader] in
            do {
                while !Task.isCancelled {
                    let event = try await reader.next()
                    guard !Task.isCancelled, let self, self.session.handle != 0 else { return }
                    try await self.consume(event)
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.disconnected(error)
            }
        }
        onPresence?(.connecting)
    }

    private func disconnected(_ error: Error) {
        if request?.peer != nil && (error as? ViewerError) == .authenticationFailed {
            fail(ViewerError.peerPassword)
            return
        }
        guard let store, let snapshot = session.settings, let request, request.peer == nil, snapshot.connection.reconnect
        else { fail(error); return }
        let delay: Int
        if request.trusted {
            guard let next = recovery.pairedDelay(after: error, approved: !route.isEmpty)
            else { fail(error); return }
            delay = next
        } else {
            guard recovery.reserve(after: error, enabled: true, approved: !route.isEmpty)
            else { fail(error); return }
            delay = 5
        }
        clearConnection()
        onPresence?(DevicePresence(after: error))
        window?.title = alias + " · 网络中断"
        closeButton.rename("取消重连")
        WorkspaceStyle.apply(.plain, to: closeButton)
        WorkspaceStyle.help(closeButton, "停止倒计时并关闭窗口，不再自动连接。")
        status.stringValue = request.trusted
            ? "重连将重新验证配对，键鼠需手动启用。" : "已暂停键鼠和剪贴板。重连需重新验证，仅恢复查看。"
        loop = Task { @MainActor [weak self] in
            do {
                for seconds in (1...delay).reversed() {
                    self?.message.stringValue = "网络中断，\(seconds) 秒后尝试重新连接…"
                    try await Task.sleep(for: .seconds(1))
                }
                guard let self, !Task.isCancelled, self.session.handle != 0 else { return }
                let fresh = try SessionRecovery.revalidate(
                    request, alias: self.alias, snapshot: snapshot, store: store)
                try self.session.retry()
                try self.start(fresh, alias: self.alias)
            } catch {
                if !Task.isCancelled { self?.fail(error) }
            }
        }
        message.isHidden = false
        waitingSymbol.isHidden = false
    }

    private func watch(_ panel: ConnectionPanel) {
        panel.watch { [weak self] in
            guard let self else { return nil }
            return (self.diagnostics, self.ended != nil)
        }
    }
    @objc private func openDiagnostics() {
        pauseInput()
        let panel = inspector ?? ConnectionPanel()
        inspector = panel
        panel.onClose = { [weak self] in self?.inspector = nil }
        panel.render(diagnostics, ended: ended != nil)
        watch(panel)
        panel.showWindow(nil)
    }

    private func preparePaste() -> Bool {
        guard let clipboardSync else { return true }
        clipboardSync.flush()
        guard self.clipboardSync === clipboardSync, controlling, mayControl else { return false }
        switch clipboardSync.activity {
        case .reading, .paused, .unreadable:
            showTextResult("本机剪贴板暂不可读，未粘贴。请稍后再按 ⌘V。")
            return false
        default: return true
        }
    }

    private func send(_ command: ViewerCommand) {
        do { try process?.writer.send(command) } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        let registration = request?.registrationDiagnostic
        stop(error: error)
        message.isHidden = true
        waitingSymbol.isHidden = true
        if onConnectionAction != nil {
            let notice = ConnectionProblem(error: error, registration: registration)
            notice.onChoose = { [weak self, weak notice] action in
                guard let self, let notice, self.problem === notice else { return }
                self.onConnectionAction?(action)
            }
            problem?.removeFromSuperview()
            problem = notice
            notice.cover(surface)
            status.stringValue = "已断开 · 未在后台重试"
        } else {
            message.stringValue = error.localizedDescription
            message.isHidden = false
            status.stringValue = "已断开"
        }
        window?.title = alias + " · 已断开"
        closeButton.rename("关闭")
        WorkspaceStyle.apply(.plain, to: closeButton)
        WorkspaceStyle.help(closeButton, "关闭已结束的会话窗口。下次连接需要重新验证。")
    }

    private func clearOffer() {
        manualMenu.cancel()
        offer = nil
        offerExpiry?.cancel()
        offerExpiry = nil
    }

    private var mayControl: Bool {
        hasPicture && inputPolicy.ready && scope?.keyboard == true && request?.control == true
    }
    private var clipboardAuthorized: Bool {
        scope?.keyboard == true && scope?.clipboard == true && request?.control == true
            && request?.clipboard == true && !clipboardStopped
    }
    private var mayShare: Bool { hasPicture && inputPolicy.ready && clipboardAuthorized }
    private var automaticText: Bool {
        clipboardAuthorized && request?.autoClipboard == true && scope?.autoClipboard == true
    }

    private var clipboardStatus: ViewerClipboardStatus {
        guard let request, scope != nil else { return .waiting }
        if clipboardStopped { return .stopped }
        guard request.clipboard else { return .unrequested }
        guard clipboardAuthorized else { return .unavailable }
        if automaticText {
            guard mayShare, let clipboardSync, clipboardSync.activity != .paused else { return .syncWaiting }
            return .syncing
        }
        guard mayShare else { return .waiting }
        return .manualExchange(incoming: offer != nil, syncDeclined: request.autoClipboard)
    }

    private func endClipboardSync() {
        clipboardSync?.stop()
        clipboardSync = nil
    }

    private func stopClipboardSync() {
        guard automaticText, let scope else { return }
        clipboardStopped = true
        endClipboardSync()
        clearOffer()
        send(.init(kind: .stopClipboard, epoch: scope.epoch))
        updateControls()
    }

    private func updateClipboardSync() {
        guard automaticText, let epoch = scope?.epoch else { endClipboardSync(); return }
        guard mayShare, clipboardSync == nil else { return }
        clipboardSync = ClipboardSync(
            board: textBoard,
            permission: { [weak self] in
                // Switching to a local document to copy pauses keyboard control.
                // A visible, explicitly opted-in desktop still exchanges text.
                guard let self, self.automaticText, self.scope?.epoch == epoch,
                    self.process != nil, let window = self.window, window.isVisible,
                    !window.isMiniaturized, !NSApp.isHidden else { return .revoked }
                return self.mayShare && window.attachedSheet == nil && NSApp.modalWindow == nil ? .ready : .paused
            },
            send: { [weak self] value in
                guard let writer = self?.process?.writer else { throw ViewerError.ended }
                try writer.send(.init(kind: .clipboard, epoch: epoch, text: value))
            },
            revoke: { [weak self] in self?.stopClipboardSync() })
        clipboardSync?.onActivity = { [weak self] in self?.updateControls() }
        if clipboardSync == nil { stopClipboardSync() }
    }

    private func updateControls() {
        updateClipboardSync()
        updateChrome()
        toggle.isEnabled = mayControl
        toggle.title = controlling ? "暂停键鼠" : "启用键鼠"
        toggle.contentTintColor = controlling ? WorkspaceStyle.accent : nil
        WorkspaceStyle.help(toggle, controlling
            ? "点这里或按 Control + Option + Esc 暂停转发键鼠。画面会保留，剪贴板同步要单独停止。"
            : "建议先只看画面。需要操作且对方同意后再启用，键鼠会发给远端。移开焦点或按 Control + Option + Esc 暂停。")
        dragButton.isHidden = !controlling
        dragButton.isEnabled = controlling && mayControl
        let dragTitle = surface.twoPointActive ? "取消拖选" : "两点拖选"
        if dragButton.title != dragTitle { dragButton.rename(dragTitle) }
        WorkspaceStyle.help(dragButton, surface.twoPointActive
            ? "取消这次拖选并恢复普通点按，也可以按 Esc。"
            : "拖不准时再用。依次点起点和终点，远端会从头拖到尾。按 Esc 取消。")
        shortcutButton.isHidden = !controlling
        shortcutButton.isEnabled = controlling && mayControl && !surface.twoPointActive
        if !shortcutButton.isEnabled {
            shortcutMenu?.cancelTracking()
            shortcutMenu = nil
        }
        if let prompt = textPrompt {
            if prompt.epoch != scope?.epoch || scope?.keyboard != true { prompt.cancel() }
            else { prompt.ready = mayControl }
        }
        text.isEnabled = mayControl && textPrompt == nil
        if !clipboardAuthorized { clearOffer() }
        let exchange = clipboardStatus
        let syncLabel = clipboardSync.map { "剪贴板 · " + $0.activity.label }
        if exchange == .waiting { manualMenu.cancel() }
        clipboardButton.title = exchange.title
        let clipboardHelp = [syncLabel, clipboardSync?.receiptSummary, exchange.help].compactMap { $0 }.joined(separator: "\n")
        WorkspaceStyle.help(clipboardButton, clipboardHelp)
        clipboardButton.isEnabled = exchange != .waiting
        clipboardButton.contentTintColor = exchange == .incoming || exchange == .incomingFallback ? WorkspaceStyle.accent : nil
        videoMenu.isEnabled = scope != nil
        for action in DesktopAction.allCases {
            let entry = videoMenu.menu?.item(withTag: action.rawValue)
            entry?.isHidden = onDesktopAction == nil || request?.peer != nil || (action == .favorite && store != nil)
            entry?.isEnabled = hasPicture && scope != nil
        }
        let smooth = videoMenu.menu?.item(withTag: 8)
        smooth?.isEnabled = canSmooth && scope != nil
        smooth?.state = smoothPlayback && canSmooth ? .on : .off
        let sound = videoMenu.menu?.item(withTag: 7)
        sound?.isHidden = request?.audio != true
        soundButton.title = scope == nil ? "声音" : soundStatus.buttonTitle
        WorkspaceStyle.help(soundButton, scope == nil ? "连接获准后可查看声音状态。只看画面不用请求声音。" : soundStatus.help)
        soundButton.isEnabled = scope != nil
        sound?.isEnabled = soundButton.isEnabled && soundStatus.canStop
        sound?.title = soundStatus.menuTitle
        sound?.toolTip = soundStatus.help
        displays.isEnabled = (scope?.screens.count ?? 0) > 1
        guard !route.isEmpty else { return }
        let state = controlling ? "正在控制" : (mayControl ? "键鼠已暂停" : "只读")
        window?.title = alias + " · " + state + (request?.trusted == true ? " · 配对已验证" : "")
        let hint =
            controlling ? "⌃⌥Esc 暂停" : (scope?.keyboard == false && request?.control == true ? "对方未开放键鼠" : "")
        let summary = [state, route, "已加密", hint].filter { !$0.isEmpty }.joined(separator: " · ")
        let figures = [format, fps, link].filter { !$0.isEmpty }.joined(separator: " · ")
        let activity = [textNotice ?? "", gesture, syncLabel ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        updateReadout()
        status.toolTip = [summary, activity, figures].filter { !$0.isEmpty }.joined(separator: "\n")
            + "\nRTT 是本次会话的往返时间。码率只统计视频消息，帧率按提交给系统显示的画面计。"
        if smoothPlayback && canSmooth { status.toolTip? += "\n已开启 60 帧平滑显示。若需要最低延迟，可在「画面」中关闭。" }
        if surface.scale == .actual && !controlling { status.toolTip? += "\n滚动触控板或滚轮可移动原始大小的画面。" }
    }

    // The full route explanation and media figures remain available on
    // hover and in Diagnostics. Give prompts priority at narrow widths.
    private func updateReadout() {
        guard !route.isEmpty else { return }
        if let textNotice {
            status.stringValue = textNotice
            return
        }
        let state = controlling ? "控制中 · ⌃⌥Esc 暂停" : (mayControl ? "键鼠已暂停" : "只读")
        let compactRoute = route.components(separatedBy: " · ").first ?? route
        let summary = [state, compactRoute, "已加密"].joined(separator: " · ")
        let detail: String
        if surface.twoPointActive {
            detail = gesture
        } else if let clipboardSync {
            detail = clipboardSync.activity.label
        } else if !gesture.isEmpty {
            detail = gesture
        } else if scope?.keyboard == false && request?.control == true {
            detail = "对方未开放键鼠"
        } else {
            let wide = (window?.contentView?.bounds.width ?? 0) >= 1040
            detail = [wide ? format : "", fps, link].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        status.stringValue = detail.isEmpty ? summary : summary + "\n" + detail
    }

    func windowDidResize(_ notification: Notification) { updateReadout() }

    func pauseInput() {
        guard controlling else { return }
        controlling = false
        if surface.twoPointActive { gesture = "拖选已取消" }
        surface.control(epoch: nil)
        updateControls()
    }

    @objc private func twoPointDrag() {
        guard controlling, mayControl, window?.attachedSheet == nil else { return }
        surface.toggleTwoPointDrag()
    }

    @objc private func showShortcuts() {
        guard controlling, mayControl, !surface.twoPointActive, window?.attachedSheet == nil else { return }
        let menu = NSMenu(title: "发送到远端 Mac")
        menu.autoenablesItems = false
        for group in RemoteShortcut.groups {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            for shortcut in group {
                let item = menu.addItem(withTitle: shortcut.title, action: #selector(sendShortcut(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = shortcut
                item.toolTip = "向对方的 Mac 发送一次「\(shortcut.title)」，作用于远端当前应用。"
            }
        }
        shortcutMenu = menu
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: shortcutButton.bounds.maxY), in: shortcutButton)
    }

    @objc private func sendShortcut(_ item: NSMenuItem) {
        guard controlling, mayControl, let menu = shortcutMenu, item.menu === menu,
            let shortcut = item.representedObject as? RemoteShortcut else { return }
        surface.sendShortcut(shortcut)
    }

    @objc private func toggleControl() {
        if controlling {
            pauseInput()
            return
        }
        guard mayControl, let scope, let window, window.attachedSheet == nil else { return }
        // Only an explicit local click may bring an approved desktop forward.
        // Never queue a grant for a later activation or relax the focus checks.
        if !window.isKeyWindow {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
        guard window.isKeyWindow, window.attachedSheet == nil, mayControl, self.scope?.epoch == scope.epoch else {
            window.title = alias + " · 请先选中会话窗口再启用键鼠"
            return
        }
        surface.control(epoch: scope.epoch)
        guard window.firstResponder === surface, window.isKeyWindow else {
            surface.control(epoch: nil)
            return
        }
        controlling = true
        updateControls()
    }

    @objc private func switchDisplay() {
        guard let scope, displays.selectedTag() != scope.current else { return }
        pauseInput()
        let index = displays.selectedTag()
        displays.selectItem(withTag: scope.current)
        send(.init(kind: .switch, epoch: scope.epoch, index: index))
    }

    private func configureVideoMenu() {
        videoMenu.addItem(withTitle: "画面")
        WorkspaceStyle.help(videoMenu, "只调整这次连接的画质和显示方式。建议先用「适应窗口」和「自动平衡」。")
        videoMenu.lastItem?.toolTip = videoMenu.toolTip
        guard let menu = videoMenu.menu else { return }
        menu.autoenablesItems = false
        func item(_ name: String, _ action: Selector, _ tag: Int = 0, help: String) {
            let entry = menu.addItem(withTitle: name, action: action, keyEquivalent: "")
            entry.target = self
            entry.tag = tag
            entry.toolTip = help
        }
        item("刷新画面", #selector(refreshVideo), help: "画面卡住或显示不全时，要求对方重新发一张完整画面。")
        item("切换全屏", #selector(toggleFullScreen), help: "让远端画面占满本机屏幕，再选一次退出全屏。切换时会暂停键鼠。")
        item("全屏时自动隐藏工具栏", #selector(toggleAutoHide), 6,
             help: "建议开启。全屏只看画面时，工具栏会自动收起，鼠标移到顶部或底部可找回。关闭后始终显示。")
        item("60 帧平滑显示", #selector(toggleSmoothPlayback), 8,
             help: "建议关闭，操作响应更快。H.264 或 H.265 的 60 帧画面滚动不匀时再开，预留约 12 毫秒缓冲。")
        item("会话诊断…", #selector(openDiagnostics), help: "查看这次连接的网络、画面和声音统计。打开时会暂停键鼠。")
        item("停止接收声音", #selector(muteAudio), 7, help: "停止本次声音，桌面继续连接。想再听需要重新连接并请求声音。")
        menu.addItem(.separator())
        item("适应窗口", #selector(setScale(_:)), 1, help: "建议选这个。自动缩放，让整张桌面都看得见。")
        item("原始大小 · 暂停键鼠后滚动", #selector(setScale(_:)), 2, help: "看小字或细节时用。窗口装不下时，暂停键鼠再滚动查看。")
        menu.addItem(.separator())
        item("自动平衡", #selector(setQuality(_:)), 3, help: "推荐日常使用，兼顾清晰度和流畅度。")
        item("高清办公", #selector(setQuality(_:)), 4, help: "网络稳定时看小字更清晰，可能增加流量。")
        item("流畅 / 省流量", #selector(setQuality(_:)), 5, help: "网络慢或画面卡时选，细节可能变模糊。")
        menu.addItem(.separator())
        for action in DesktopAction.allCases {
            item(action.label, #selector(desktopAction(_:)), action.rawValue, help: action.help)
        }
        markVideoOptions()
    }

    @objc private func desktopAction(_ sender: NSMenuItem) {
        guard let action = DesktopAction(rawValue: sender.tag), sender.menu === videoMenu.menu,
              !sender.isHidden, sender.isEnabled, request?.peer == nil, process != nil,
              hasPicture, scope != nil, window?.attachedSheet == nil else { return }
        pauseInput()
        onDesktopAction?(action)
    }

    private func markVideoOptions() {
        let scaleTag = surface.scale == .fit ? 1 : 2
        let qualityTag = quality == .balanced ? 3 : (quality == .sharp ? 4 : 5)
        for item in videoMenu.itemArray where (1...6).contains(item.tag) {
            item.state =
                item.tag == scaleTag || item.tag == qualityTag || (item.tag == 6 && chrome.enabled) ? .on : .off
        }
    }

    private var canSmooth: Bool {
        guard session.settings?.display.maxFPS == 60 else { return false }
        return currentCodec == nil || currentCodec == .h264 || currentCodec == .hevc
    }

    @objc func toggleSmoothPlayback() {
        guard canSmooth, scope != nil else { return }
        smoothPlayback.toggle()
        surface.resetTiming()
        updateControls()
    }

    private func present(_ frame: FinishedImage, codec: MovieCodec) throws -> Bool {
        if currentCodec != codec {
            currentCodec = codec
            surface.resetTiming()
        }
        return try surface.present(frame, smooth: smoothPlayback && canSmooth)
    }

    @objc private func setScale(_ sender: NSMenuItem) {
        pauseInput()
        surface.setScale(sender.tag == 1 ? .fit : .actual)
        markVideoOptions()
        updateControls()
    }

    @objc private func setQuality(_ sender: NSMenuItem) {
        guard let scope else { return }
        quality = sender.tag == 3 ? .balanced : (sender.tag == 4 ? .sharp : .smooth)
        send(.init(kind: .quality, epoch: scope.epoch, quality: quality))
        markVideoOptions()
    }

    @objc private func toggleFullScreen() {
        pauseInput()
        window?.toggleFullScreen(nil)
    }

    @objc private func refreshVideo() {
        guard let scope else { return }
        send(.init(kind: .refresh, epoch: scope.epoch))
    }

    @objc private func sendText() {
        guard mayControl, let epoch = scope?.epoch, let sender = process, textPrompt == nil,
              let window, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        pauseInput()
        let prompt = RemoteTextPrompt(peer: alias, epoch: epoch) { [weak self, weak sender] value in
            guard let self else { return }
            self.textPrompt = nil
            guard let value, let sender, sender === self.process, self.scope?.epoch == epoch, self.mayControl else {
                self.updateControls()
                return
            }
            do {
                try sender.writer.send(.init(kind: .text, epoch: epoch, text: value))
                self.showTextResult("已提交发送 \(value.utf8.count) 字节，请核对远端文稿。")
            } catch { self.fail(error) }
        }
        textPrompt = prompt
        text.isEnabled = false
        prompt.present(on: window)
    }

    private func explain(_ warning: String) {
        let alert = WorkspaceStyle.alert("info.circle")
        alert.messageText = warning
        WorkspaceStyle.help(alert.addButton(withTitle: "好"), "关闭说明，返回会话。键鼠保持暂停。")
        alert.runModal()
    }

    @objc private func showClipboard() {
        guard !manualBusy, let window, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
        let exchange = clipboardStatus
        switch exchange {
        case .waiting: return
        case .syncing, .syncWaiting: stopClipboardSync()
        case .manual, .incoming, .manualFallback, .incomingFallback:
            guard let sender = process, let epoch = scope?.epoch else { return }
            manualBusy = true
            defer {
                manualBusy = false
                updateControls()
            }
            clearTextNotice()
            pauseInput()
            updateControls()
            guard let choice = manualMenu.choose(exchange, present: { menu in
                menu.popUp(positioning: nil, at: NSPoint(x: 0, y: clipboardButton.bounds.maxY), in: clipboardButton)
            }), sender === process, scope?.epoch == epoch, mayShare, !automaticText else { return }
            exchangeText(choice, sender: sender, epoch: epoch)
        case .unrequested, .unavailable, .stopped:
            pauseInput()
            explain(exchange.help)
        }
    }

    private func clearTextNotice() {
        noticeExpiry?.cancel()
        noticeExpiry = nil
        textNotice = nil
    }

    private func showTextResult(_ result: String) {
        guard !route.isEmpty else { return }
        clearTextNotice()
        textNotice = result
        noticeExpiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.clearTextNotice()
            self.updateControls()
        }
        updateControls()
    }

    private func exchangeText(_ choice: ManualClipboardMenu.Choice, sender: ViewerProcess, epoch: UInt64) {
        let sending = choice == .send
        let incoming = offer
        func sameScope() -> Bool {
            sender === process && epoch == scope?.epoch && clipboardAuthorized && !automaticText
        }
        func authorized() -> Bool { sameScope() && mayShare }
        func confirm(_ count: Int) throws -> Bool {
            try ManualTextPrompt.confirm(sending: sending, count: count, peer: alias)
        }
        do {
            let completed: Bool
            if sending {
                completed = try ViewerTextOffer.send(from: textBoard, authorized: authorized, confirm: confirm) { value in
                    try sender.writer.send(.init(kind: .clipboard, epoch: epoch, text: value))
                }
            } else {
                guard let incoming else { return }
                completed = try incoming.copy(to: textBoard, epoch: epoch,
                    now: { ProcessInfo.processInfo.systemUptime },
                    authorized: { self.offer === incoming && authorized() }, confirm: confirm)
            }
            // A modal loop may process a replacement offer, expiry or disconnect.
            guard sameScope(), self.offer === incoming else { return }
            if !sending, let incoming {
                if completed { clearOffer() }
                else if !incoming.available(epoch: epoch, now: ProcessInfo.processInfo.systemUptime) {
                    clearOffer()
                    showTextResult(TextExchangeIssue.expired.localizedDescription)
                    return
                } else if !mayShare {
                    showTextResult(TextExchangeIssue.interrupted.localizedDescription)
                    return
                }
            }
            showTextResult(ManualTextPrompt.result(sending: sending, completed: completed))
        } catch let issue as TextExchangeIssue {
            guard sameScope(), self.offer === incoming else { return }
            if issue == .rejected { clearOffer() }
            showTextResult(issue.localizedDescription)
        } catch {
            if sender === process { fail(error) }
        }
    }

    private func silence() {
        audioRevision = UUID()
        if let playback {
            playback.stop()
            finalSoundProgress = playback.progress
            self.playback = nil
        }
    }
    @objc private func showSound() {
        guard scope != nil else { return }
        if soundStatus.canStop {
            muteAudio()
        } else {
            pauseInput()
            explain(soundStatus.help)
        }
    }
    @objc private func muteAudio() { stopReceivingSound(.stopped) }

    private func stopReceivingSound(_ reason: SessionSoundStatus) {
        guard request?.audio == true, soundStatus.canStop else { return }
        soundStatus = reason
        silence()
        if let scope { send(.init(kind: .mute, epoch: scope.epoch)) }
        updateControls()
    }

    func update(_ event: ViewerEvent) throws {
        switch event {
        case .audioFormat:
            guard soundStatus == .requested, scope != nil else { return }
            soundStatus = .approved
            updateControls()
        case .audio(let packet):
            guard soundStatus.acceptsPackets else { return }
            soundPackets += 1
            guard hasPicture, !inputPolicy.stalled else { return }
            if playback == nil {
                soundStatus = .receiving
                let revision = audioRevision
                playback = MacSoundPlayback(onFirstRender: { [weak self] in
                    guard let self, self.audioRevision == revision else { return }
                    self.soundStatus.didRender()
                    self.updateControls()
                }, onFailure: { [weak self] in
                    guard let self, self.audioRevision == revision else { return }
                    self.stopReceivingSound(.unavailable)
                })
                updateControls()
            }
            playback?.append(packet)
        case .audioOff:
            soundStatus.peerStopped()
            silence()
            updateControls()
        case .files: throw ViewerError.protocolViolation
        case .statistics(let sample):
            link = sample.label
            let now = ProcessInfo.processInfo.systemUptime
            let wasStalled = inputPolicy.stalled
            inputPolicy.heartbeat(idleMS: sample.idleMs ?? 0)
            if inputPolicy.stalled && !wasStalled {
                pauseInput()
                hasPicture = false
                keyframes.recovered()
                message.isHidden = false
                message.stringValue = "暂未收到对方消息，键鼠已暂停。"
            }
            if !inputPolicy.stalled && !hasPicture && scope != nil {
                if wasStalled { message.stringValue = "连接已恢复，正在刷新画面…" }
                if keyframes.shouldRefresh(now: now) { refreshVideo() }
            }
            metrics.measure(sample, at: now)
            let snapshot = metrics.snapshot(at: now)
            route = snapshot.route
            if snapshot.approved && inputPolicy.stalled != wasStalled {
                onPresence?(inputPolicy.stalled ? .unknown : .online)
            }
            let elapsed = now - lastStats
            if elapsed > 0.25 {
                fps = hasPicture ? String(format: "%.1f FPS", Double(frames) / elapsed) : ""
                frames = 0
                lastStats = now
            }
            updateControls()
        case .cursor(let position): surface.cursor(position)
        case .waiting:
            metrics.waiting(at: ProcessInfo.processInfo.systemUptime)
            let password = request?.usePassword == true
            status.stringValue = request?.trusted == true ? "正在验证本机配对" : (password ? "等待密码验证" : "正在等待对方同意")
            if password {
                message.stringValue = "已建立加密连接。"
            } else if request?.control == true {
                message.stringValue = "已请求控制。请对方在来访框到期前选择「允许控制」。"
            } else {
                message.stringValue = "本次仅查看。需要键鼠时，请重新连接并选择「请求控制」。"
            }
        case .deviceProof(let binding):
            guard let store, let request, let snapshot = session.settings, let process else { throw DeviceIssue.stale }
            let response = try ViewerPair.proof(binding, for: request, alias: alias, settings: snapshot, store: store)
            try process.answer(response.base64EncodedString(), second: false)
            status.stringValue = "正在验证本机配对"
        case .credential(let second):
            guard let window, let process else { throw ViewerError.ended }
            status.stringValue = "等待远程访问验证"
            message.stringValue = "等待验证结果…"
            try process.authentication.present(second: second, owner: window, alias: alias, process: process) {
                [weak self] error in self?.fail(error)
            }
        case .approved(let direct):
            guard process?.authentication.active != true else { throw ViewerError.protocolViolation }
            metrics.approve(direct: direct, at: ProcessInfo.processInfo.systemUptime)
            route = metrics.snapshot().route
            onPresence?(.online)
            message.stringValue = "已获授权，等待画面…"
            closeButton.rename("断开")
            WorkspaceStyle.apply(.danger, to: closeButton)
            WorkspaceStyle.help(closeButton, "立即结束桌面连接，同时停止键鼠、声音和剪贴板同步。")
            updateControls()
        case .capabilities(let value):
            pauseInput()
            clearTextNotice()
            if automaticText && !value.clipboard { clipboardStopped = true }
            endClipboardSync()
            gesture = ""
            clearOffer()
            surface.cursor(nil)
            if value.current != scope?.current || value.screens != scope?.screens {
                inputPolicy.waitForFrame()
                keyframes.recovered()
                metrics.switchDisplay(index: value.current, count: value.screens.count)
                currentCodec = nil
                hasPicture = false
                surface.clear()
                format = ""
                fps = ""
                frames = 0
                lastStats = ProcessInfo.processInfo.systemUptime
                message.stringValue = "等待显示器画面…"
                message.isHidden = false
                waitingSymbol.isHidden = false
            }
            scope = value
            if !route.isEmpty && !hasPicture && !value.screens.isEmpty {
                // Return to the reader first. Prepare the visible layer while
                // the decoder runs on its own queue, after authorization.
                Task { @MainActor [weak self, epoch = value.epoch] in
                    guard let self, self.scope?.epoch == epoch, !self.route.isEmpty,
                        !self.hasPicture, self.session.handle != 0 else { return }
                    self.surface.prepareApprovedDisplay()
                }
            }
            displays.removeAllItems()
            for screen in value.screens {
                displays.addItem(withTitle: "屏幕 \(screen.index + 1) · \(screen.width)×\(screen.height)")
                displays.lastItem?.tag = screen.index
                displays.lastItem?.toolTip = "切到对方的第 \(screen.index + 1) 块屏幕。切换后需要重新启用键鼠。"
            }
            if value.screens.isEmpty {
                displays.addItem(withTitle: "显示器")
                displays.lastItem?.toolTip = "对方没有提供可切换的屏幕。"
            } else {
                displays.selectItem(withTag: value.current)
            }
            updateControls()
        case .clipboard(let content, let epoch):
            guard clipboardAuthorized, epoch == scope?.epoch else { return }
            if automaticText {
                clipboardSync?.receive(content)
                return
            }
            clearOffer()
            clearTextNotice()
            let incoming = ViewerTextOffer(content, epoch: epoch, now: ProcessInfo.processInfo.systemUptime)
            offer = incoming
            updateControls()
            offerExpiry = Task { @MainActor [weak self, weak incoming] in
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                guard !Task.isCancelled, let self, let incoming, self.offer === incoming else { return }
                self.clearOffer()
                self.showTextResult(TextExchangeIssue.expired.localizedDescription)
            }
        case .recovering:
            metrics.recovering()
            surface.resetTiming()
            inputPolicy.waitForFrame()
            if !inputPolicy.stalled && keyframes.shouldRefresh(now: ProcessInfo.processInfo.systemUptime) {
                refreshVideo()
            }
            pauseInput()
            hasPicture = false
            updateControls()
            message.stringValue = "等待新的关键帧…"
            message.isHidden = false
        case .picture(let frame, let codec):
            try record(frame, codec, submitted: present(frame, codec: codec))
        }
    }

    // At most one decoded surface is borrowed by the consumer, including
    // during backpressure. A transient retry counts as one presentation.
    func consume(_ event: ViewerEvent) async throws {
        guard case .picture(let frame, let codec) = event else {
            try update(event)
            return
        }
        liveVideo.touch()
        let accepted = try await FramePresentation.submit(waitForCapacity: {
            try await self.surface.waitForCapacity()
        }) {
            guard self.session.handle != 0 else { throw NativeSession.Failure.closed }
            return try self.present(frame, codec: codec)
        }
        if !accepted { surface.resetTiming() }
        record(frame, codec, submitted: accepted)
    }

    private func record(_ frame: FinishedImage, _ codec: MovieCodec, submitted: Bool) {
        let size = frame.size
        let formatChanged = metrics.picture(
            width: Int(size.width), height: Int(size.height), codec: codec,
            at: ProcessInfo.processInfo.systemUptime, submitted: submitted, sourcePTS: frame.sourcePTS)
        if submitted {
            if !message.isHidden {
                message.isHidden = true
                waitingSymbol.isHidden = true
            }
            if let onAvailable {
                self.onAvailable = nil
                onAvailable()
            }
            if request?.trusted == true { recovery.pairedPicture() }
            if inputPolicy.stalled && metrics.snapshot().approved { onPresence?(.online) }
            inputPolicy.picture()
            keyframes.recovered()
            let firstPicture = !hasPicture
            hasPicture = true
            frames += 1
            if firstPicture || formatChanged {
                format = "\(Int(size.width)) × \(Int(size.height))   \(codec.title)"
                updateControls()
            }
        } else if hasPicture {
            // The last update may be a still desktop. Don't send new input
            // against it if the replacement could not be presented after
            // recovery. The next heartbeat can request a fresh picture.
            hasPicture = false
            inputPolicy.waitForFrame()
            pauseInput()
            // This is a transient presentation failure, not a change of
            // clipboard grant. Keep the original deadline while input waits.
            message.stringValue = "显示暂时中断，正在等待新画面…"
            message.isHidden = false
            updateControls()
        }
    }

    @objc private func toggleAutoHide() {
        chrome.enabled.toggle()
        markVideoOptions()
        updateChrome()
    }

    private func setBarsHidden(_ hidden: Bool) {
        guard let toolbar, toolbar.isHidden != hidden else { return }
        toolbar.isHidden = hidden
        for group in toolbarGroups { group.isHidden = hidden }
        for item: NSView in [statsButton, closeButton, clipboardButton, soundButton] { item.isHidden = hidden }
        videoTop?.constant = hidden ? 0 : 52
        videoBottom?.constant = hidden ? 0 : -52
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    private func updateChrome() {
        chrome.picture = hasPicture && !route.isEmpty
        chrome.controlling = controlling || automaticText || offer != nil || soundStatus.canStop || manualBusy || textNotice != nil
        chrome.focused = window?.isKeyWindow == true
        chrome.accessibility = chrome.fullscreen && NSWorkspace.shared.isVoiceOverEnabled
        if !chrome.shouldHide {
            conceal?.cancel()
            conceal = nil
            setBarsHidden(false)
            return
        }
        guard conceal == nil, toolbar?.isHidden == false else { return }
        conceal = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self else { return }
            self.conceal = nil
            guard self.chrome.shouldHide, self.window?.attachedSheet == nil else { return }
            self.setBarsHidden(true)
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        chrome.fullscreen = true
        chrome.pointerOnEdge = false
        surface.edgeChanged = { [weak self] edge in
            guard let self, self.chrome.pointerOnEdge != edge else { return }
            self.chrome.pointerOnEdge = edge
            self.updateChrome()
        }
        updateChrome()
    }
    func windowWillExitFullScreen(_ notification: Notification) {
        chrome.fullscreen = false
        surface.edgeChanged = nil
        updateChrome()
    }
    func windowDidBecomeKey(_ notification: Notification) { updateChrome() }
    @objc private func closeViewer() {
        // Only the explicit Disconnect action keeps the ended view. Cancel,
        // Close and the window close button still dismiss the entire window.
        guard !route.isEmpty, onConnectionAction != nil else { close(); return }
        disconnected(ViewerError.ended)
    }
    func windowDidResignKey(_ notification: Notification) {
        pauseInput()
        updateChrome()
    }
    func windowDidMiniaturize(_ notification: Notification) {
        stopClipboardSync()
        pauseInput()
        updateChrome()
    }

    private func clearConnection() {
        clipboardStopped = true
        endClipboardSync()
        if ended == nil { ended = diagnostics }
        inspector?.render(diagnostics, ended: true)
        loop?.cancel()
        loop = nil
        liveVideo.end()
        soundStatus = .off
        silence()
        let child = process
        process = nil
        controlling = false
        surface.control(epoch: nil)
        child?.stop()
        gesture = ""
        clearTextNotice()
        route = ""
        link = ""
        format = ""
        fps = ""
        frames = 0
        displays.removeAllItems()
        displays.addItem(withTitle: "显示器")
        displays.lastItem?.toolTip = "连接已结束，已停止显示远端桌面。"
        quality = session.settings?.display.quality ?? .balanced
        markVideoOptions()
        status.toolTip = nil
        hasPicture = false
        inputPolicy = LiveInputPolicy()
        keyframes.recovered()
        scope = nil
        currentCodec = nil
        request = nil
        clearOffer()
        updateControls()
        surface.clear()
    }

    private func stop(error: Error? = nil) {
        // An ended window can stay open for review after a new session starts.
        let finish = onPresence
        onPresence = nil
        onAvailable = nil
        onDesktopAction = nil
        clearConnection()
        targetID = nil
        session.close()
        finish?(DevicePresence(after: error))
    }

    func windowWillClose(_ notification: Notification) {
        stop()
        problem?.removeFromSuperview()
        problem = nil
        onConnectionAction = nil
        inspector?.close()
        inspector = nil
        onClose?()
    }
}
