import AppKit

/// File and desktop requests stay visible without stealing keyboard focus.
@MainActor enum SharingPanel {
    static let width: CGFloat = 508
    static let inset: CGFloat = 24
    static let column: CGFloat = 76
    static let bodyWidth = width - 2 * inset
    static let dividerY: CGFloat = 76
    static var textWidth: CGFloat { width - column - inset }

    static func actionFrame(x: CGFloat, width: CGFloat, centerY: CGFloat = 40) -> NSRect {
        let height = WorkspaceStyle.actionHeight
        return NSRect(x: x, y: centerY - height / 2, width: width, height: height)
    }

    static func make(_ title: String) -> NSPanel {
        let panel = NSPanel(
            contentRect: .init(x: 0, y: 0, width: width, height: 220),
            styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered, defer: false)
        panel.animationBehavior = .none
        panel.title = Identity.chinese + " · " + title
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.canHide = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = WorkspaceStyle.canvas
        return panel
    }

    // Peer-supplied names must not push the scope or the decision offscreen.
    static func height(_ label: NSTextField, width: CGFloat = textWidth) -> CGFloat {
        let size = label.cell?.cellSize(forBounds: .init(x: 0, y: 0, width: width, height: 1_000))
        return ceil(size?.height ?? label.intrinsicContentSize.height) + 4
    }
}

/// Local incoming requests and active sharing remain visible independently of
/// the home window. There is no action to remember a remote user's approval.
@MainActor
final class HostSessionPanel: NSWindowController, NSWindowDelegate {
    private let titleLabel = NSTextField(wrappingLabelWithString: "")
    private let details = NSTextField(wrappingLabelWithString: "")
    private let divider = NSBox()
    private let inputStatus = NSTextField(labelWithString: "")
    private let exchangeHint = NSTextField(labelWithString: "")
    private let syncState = NSTextField(labelWithString: "")
    private let audioState = NSTextField(labelWithString: "")
    private var offeredSync = false
    private var exchangeResult: String?
    private var receivedRevision: UInt64?
    private var hasIncomingText = false
    private var exchangeReset: Task<Void, Never>?
    private var exchangeDefault = ""
    private var gestureToken: UInt64?
    private var gestureScreen = 0
    private let requestIcon = DialogIcon(symbol: "person.badge.clock")
    private let sharingIcon = DialogIcon(symbol: "display", color: WorkspaceStyle.danger)
    private let refuse = WorkspaceButton("拒绝", symbol: "xmark.circle", kind: .danger)
    private let view = WorkspaceButton("仅查看", kind: .primary)
    private let control = WorkspaceButton("允许控制", kind: .secondary)
    private let send = WorkspaceButton("发送文本…", kind: .secondary)
    private let receive = WorkspaceButton("取回文本…", kind: .secondary)
    private let stopText = WorkspaceButton("停止剪贴板同步", kind: .secondary)
    private let shareAudio = WorkspaceCheckbox(checkboxWithTitle: "本次共享系统声音（不含麦克风）", target: nil, action: nil)
    private let silence = WorkspaceButton("停止声音", kind: .secondary)
    private var pendingToken: UInt64?
    private var remainingSeconds = 30
    private var pendingScope = ""
    var testingPeer = false
    var peerRoute: String?
    var mute: (() -> Void)?
    var exchange: ((Bool) -> Void)?
    var stopSync: (() -> Void)?
    var decide: ((Bool, Bool) -> Void)?
    var disconnect: (() -> Void)?
    var controlVisible: Bool { !control.isHidden && control.isEnabled }
    var canDecline: Bool { refuse.isEnabled && !refuse.isHidden }

    init() {
        let panel = SharingPanel.make("远程访问")
        super.init(window: panel)
        panel.delegate = self
        panel.center()
        guard let root = panel.contentView else { return }
        divider.boxType = .separator
        titleLabel.font = .systemFont(ofSize: 19, weight: .semibold)
        details.font = .systemFont(ofSize: 13)
        titleLabel.lineBreakMode = .byCharWrapping
        details.lineBreakMode = .byCharWrapping
        details.textColor = .secondaryLabelColor
        inputStatus.identifier = NSUserInterfaceItemIdentifier("host-left-gesture")
        inputStatus.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        inputStatus.lineBreakMode = .byTruncatingTail
        inputStatus.toolTip = "显示最近的左键操作或文字提交。请在前台文稿中核对文字。"
        inputStatus.isHidden = true
        exchangeHint.identifier = NSUserInterfaceItemIdentifier("host-text-status")
        exchangeHint.font = .systemFont(ofSize: 12)
        exchangeHint.textColor = .secondaryLabelColor
        exchangeHint.lineBreakMode = .byTruncatingTail
        exchangeHint.isHidden = true
        for label in [syncState, audioState] {
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.textColor = .secondaryLabelColor
            label.alignment = .center
            label.isHidden = true
        }
        refuse.controlSize = .large
        for button in [refuse, view, control, send, receive, stopText, silence] { button.target = self }
        silence.action = #selector(stopAudio)
        silence.setAccessibilityIdentifier("host-stop-audio")
        silence.setAccessibilityLabel("停止系统声音")
        WorkspaceStyle.help(silence, "停止把这台 Mac 的声音发给对方，屏幕仍然共享。想再开声音需要重新连接。")
        shareAudio.setAccessibilityIdentifier("host-approve-audio")
        WorkspaceStyle.help(shareAudio, "仅限本次。勾选后对方能听到系统播放的声音，包括通知声，不含麦克风。关闭后不传声音，下次连接要重新选择。")
        silence.isHidden = true
        shareAudio.isHidden = true
        refuse.action = #selector(end)
        refuse.keyEquivalent = "\u{1b}"
        view.setAccessibilityIdentifier("approve-view-only")
        view.action = #selector(allowView)
        control.action = #selector(allowControl)
        send.action = #selector(sendText)
        send.setAccessibilityIdentifier("host-send-text")
        receive.action = #selector(takeText)
        receive.setAccessibilityIdentifier("host-receive-text")
        stopText.action = #selector(stopClipboard)
        stopText.setAccessibilityIdentifier("host-stop-clipboard")
        stopText.setAccessibilityLabel("停止自动同步")
        WorkspaceStyle.help(stopText, "同步会把两端新复制的纯文本自动发给另一台电脑，切换应用后也会继续。点这里停止本次剪贴板共享，屏幕仍然共享。")
        stopText.isHidden = true
        stopText.isEnabled = false
        send.isHidden = true
        receive.isHidden = true
        for item: NSView in [
            titleLabel, details, inputStatus, exchangeHint, requestIcon, sharingIcon, divider, refuse, view, control,
            send, receive, stopText, silence, syncState, audioState, shareAudio
        ] {
            root.addSubview(item)
        }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func configure(
        _ request: HostOffer, pending: Bool, control allowed: Bool, index: Int = 0, count: Int = 1,
        audio: Bool = false, audioStopped: Bool = false
    ) {
        guard let window else { return }
        let route = peerRoute ?? (request.direct ? "直连" : "中转")
        requestIcon.isHidden = !pending
        sharingIcon.isHidden = pending
        refuse.rename(pending ? "拒绝" : "立即断开")
        control.isHidden = !pending || !allowed || !request.input
        control.isEnabled = !control.isHidden
        view.rename(testingPeer ? "仅发测试图" : "仅查看")
        view.isHidden = !pending
        view.isEnabled = pending
        let soundRequested = request.audio && !request.automatic
        shareAudio.isHidden = !pending || !soundRequested
        if shareAudio.isHidden || request.token != pendingToken { shareAudio.state = .off }
        let newApproval = pending && request.token != pendingToken
        if newApproval { remainingSeconds = 30 }
        pendingToken = pending ? request.token : nil
        let showMedia = !pending && !testingPeer
        let sharingAudio = showMedia && request.audio && audio
        silence.isHidden = !sharingAudio
        audioState.isHidden = !showMedia || sharingAudio
        audioState.stringValue = audioStopped ? "系统声音已停止" : "系统声音未开启"
        let hasText = showMedia && allowed && request.clipboard
        offeredSync = showMedia && request.autoClipboard
        syncState.isHidden = !showMedia || hasText
        syncState.stringValue = "自动同步未开启"
        send.isHidden = !hasText || request.autoClipboard
        receive.isHidden = send.isHidden
        exchangeHint.isHidden = !hasText
        if send.isHidden || gestureToken != request.token || gestureScreen != index {
            resetTextResult()
            receivedRevision = nil
            hasIncomingText = false
            send.isEnabled = false
            receive.isEnabled = false
        }
        stopText.isHidden = !hasText || !request.autoClipboard
        let showGesture = !pending && allowed && !testingPeer
        inputStatus.isHidden = !showGesture
        if !showGesture || gestureToken != request.token || gestureScreen != index {
            inputStatus.stringValue = showGesture ? "等待左键或文字输入" : ""
        }
        gestureToken = showGesture ? request.token : nil
        gestureScreen = index
        divider.isHidden = !pending && !showMedia
        if pending {
            WorkspaceStyle.help(refuse, "拒绝这一次访问，不会共享画面。认不出来的请求建议拒绝。")
            WorkspaceStyle.help(view, testingPeer
                ? "只发送生成的测试图，不会共享真实屏幕。"
                : "只允许看屏幕，不能操作这台 Mac。演示时建议选这个。")
            WorkspaceStyle.help(control, request.autoClipboard
                ? "对方可以控制鼠标、键盘，还会自动双向同步新复制的纯文本。仅在完全信任对方时允许。"
                : "对方可以控制鼠标和键盘，能打开文件和修改内容。只需要看画面时建议选「仅查看」。")
            titleLabel.stringValue = "“\(request.peer)”请求访问此 Mac"
            let scope = testingPeer ? "只发测试图" : (count > 1 ? "可切换 \(count) 块屏幕" : "共享一块屏幕")
            pendingScope = "\(route) · \(scope) · 名称由对方填写"
            if !control.isHidden {
                pendingScope += "\n选「允许控制」后，对方可操作键盘和鼠标。演示时选「仅查看」。"
                if request.autoClipboard {
                    pendingScope += "\n控制时会自动双向同步新复制的纯文本。请勿复制密码。"
                } else if request.clipboard {
                    pendingScope += "\n控制时双方可手动收发剪贴板文本。"
                }
            }
            updateCountdown(token: request.token, seconds: remainingSeconds)
            let left = SharingPanel.inset
            let right = SharingPanel.width - left
            let width = SharingPanel.bodyWidth
            let titleHeight = SharingPanel.height(titleLabel)
            let bodyHeight = SharingPanel.height(details, width: width)
            let y = SharingPanel.dividerY + 18 + (soundRequested ? 36 : 0)
            let headerY = y + bodyHeight + 14
            let headerHeight = max(40, titleHeight)
            let top = headerY + headerHeight
            window.setContentSize(.init(width: SharingPanel.width, height: top + left))
            requestIcon.setFrameOrigin(.init(x: left, y: top - 40))
            titleLabel.frame = .init(x: SharingPanel.column, y: headerY + floor((headerHeight - titleHeight) / 2),
                                     width: SharingPanel.textWidth, height: titleHeight)
            details.frame = .init(x: left, y: y, width: width, height: bodyHeight)
            shareAudio.frame = .init(x: left, y: SharingPanel.dividerY + 17, width: width, height: 24)
            divider.frame = .init(x: left, y: SharingPanel.dividerY, width: width, height: 1)
            refuse.frame = SharingPanel.actionFrame(x: left, width: 94)
            control.frame = SharingPanel.actionFrame(x: right - 234, width: 112)
            view.frame = SharingPanel.actionFrame(x: right - 112, width: 112)
        } else {
            WorkspaceStyle.help(refuse, "立即结束这次共享。需要阻止后续访问时，请从菜单栏选择「停止被控」。")
            titleLabel.stringValue = allowed ? "\(Identity.chinese) · 正在被控制" : "\(Identity.chinese) · 正在共享屏幕"
            if count > 1 {
                titleLabel.stringValue = "\(Identity.chinese) · 屏幕 \(index+1)/\(count) · " + (allowed ? "控制中" : "共享中")
            }
            if testingPeer { titleLabel.stringValue = "\(Identity.chinese) · 仅发送测试图" }
            if request.audio && !testingPeer {
                titleLabel.stringValue += sharingAudio ? " · 含声音" : " · 未共享声音"
            }
            // Keep the complete audio warning beside the disconnect action on any screen.
            let titleWidth = max(274, ceil(titleLabel.intrinsicContentSize.width) + 10)
            let left = SharingPanel.inset
            let column = SharingPanel.column
            let width = column + titleWidth + 16 + 112 + left
            let auth = request.automatic ? "无人值守" : "本机批准"
            details.stringValue = "\(request.peer) · \(auth) · \(route)"
            let detailHeight = SharingPanel.height(details, width: titleWidth)
            let gestureHeight: CGFloat = showGesture ? 22 : 0
            // Retain both stop slots when either party revokes just one media permission.
            let actionsHeight: CGFloat = hasText ? 110 : (showMedia ? SharingPanel.dividerY : 0)
            let textY = actionsHeight + gestureHeight + (showMedia ? 16 : left)
            let height = textY + detailHeight + 32 + left
            let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            window.setContentSize(.init(width: width, height: height))
            if let frame = visibleFrame { keepVisible(in: frame) }
            sharingIcon.setFrameOrigin(.init(x: left, y: height - left - 40))
            titleLabel.frame = .init(x: column, y: textY + detailHeight + 4, width: titleWidth, height: 28)
            details.frame = .init(x: column, y: textY, width: titleWidth, height: detailHeight)
            inputStatus.frame = .init(x: column, y: 16 + actionsHeight, width: titleWidth, height: 20)
            let actionX = width - left - 112
            refuse.frame = SharingPanel.actionFrame(x: actionX, width: 112, centerY: height - left - 20)
            if showMedia {
                divider.frame = .init(x: left, y: actionsHeight, width: width - 2 * left, height: 1)
                exchangeHint.frame = .init(x: left, y: 75, width: width - 2 * left, height: 20)
                silence.frame = SharingPanel.actionFrame(x: actionX, width: 112)
                let leftWidth = actionX - left - 10
                let half = floor((leftWidth - 10) / 2)
                send.frame = SharingPanel.actionFrame(x: left, width: half)
                receive.frame = SharingPanel.actionFrame(x: left + half + 10, width: half)
                stopText.frame = SharingPanel.actionFrame(x: left, width: leftWidth)
                syncState.frame = .init(x: left, y: 30, width: leftWidth, height: 20)
                audioState.frame = .init(x: actionX, y: 30, width: 112, height: 20)
            }
        }
        details.toolTip = details.stringValue
        titleLabel.toolTip = titleLabel.stringValue
        if newApproval {
            // A nonactivating panel may get no further foreground activity.
            // Commit the incoming request's text before ordering the panel.
            window.contentView?.layoutSubtreeIfNeeded()
            window.display()
            CATransaction.flush()
        }
    }

    private func keepVisible(in frame: NSRect) {
        guard let window, !frame.contains(window.frame) else { return }
        let box = window.frame
        window.setFrameTopLeftPoint(CGPoint(
            x: max(frame.minX, min(box.minX, frame.maxX - box.width - 16)),
            y: min(frame.maxY, max(box.maxY, frame.minY + box.height))))
    }

    func refresh(_ request: HostOffer, host: HostCoordinator) {
        let grant = host.active
        configure(
            request, pending: host.pending != nil && !request.automatic,
            control: grant?.input ?? (host.pending != nil && request.input),
            index: grant?.index ?? 0, count: host.screenCount,
            audio: grant?.audio == true, audioStopped: grant?.audioStopped == true)
        let revoked = grant?.clipboard == false || (grant?.autoClipboard == true && !host.canStopClipboardSync)
        updateExchange(enabled: host.mayExchange, available: host.textAvailable, syncing: host.canStopClipboardSync,
                       paired: grant?.paired == true, revoked: revoked, revision: host.textRevision, expired: host.textExpired)
        if let activity = host.clipboardActivity { showSyncActivity(activity) }
    }

    func showSyncActivity(_ activity: ClipboardSync.Activity) {
        guard offeredSync, !stopText.isHidden else { return }
        exchangeDefault = "剪贴板 · " + activity.label
        displayTextResult()
    }

    func present(_ request: HostOffer, host: HostCoordinator) -> Bool {
        guard let window else { return false }
        refresh(request, host: host)
        if pendingToken != nil {
            window.center()
        } else if let frame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame {
            window.setFrameTopLeftPoint(CGPoint(x: frame.maxX - window.frame.width - 16, y: frame.maxY - 14))
        }
        window.orderFrontRegardless()
        window.displayIfNeeded()
        return window.isVisible
    }

    func updateInputStatus(_ text: String) {
        guard gestureToken != nil else { return }
        inputStatus.stringValue = text
    }

    func updateCountdown(token: UInt64, seconds: Int) {
        guard pendingToken == token, (1...remainingSeconds).contains(seconds) else { return }
        remainingSeconds = seconds
        details.stringValue = "\(pendingScope)\n不认识对方请拒绝。剩余 \(seconds) 秒，超时后请求失效。"
        details.toolTip = details.stringValue
    }

    func updateExchange(enabled: Bool, available: Bool, syncing: Bool = false, paired: Bool = false,
                        revoked: Bool = false, revision: UInt64? = nil, expired: Bool = false) {
        if receivedRevision != revision || (available && !hasIncomingText) || !enabled {
            resetTextResult()
        }
        receivedRevision = revision
        hasIncomingText = available
        if offeredSync && revoked {
            stopText.isHidden = true
            syncState.isHidden = false
            syncState.stringValue = "自动同步已停止"
        }
        stopText.isEnabled = syncing && !revoked
        stopText.title = syncing ? "停止剪贴板同步" : "等待自动同步"
        send.isEnabled = enabled
        receive.isEnabled = enabled && available
        send.rename(paired ? "发送文本" : "发送文本…")
        receive.rename(available ? (paired ? "取回新文本" : "取回新文本…") : "暂无新文本")
        WorkspaceStyle.apply(available ? .primary : .secondary, to: receive)
        let hint = paired ? "设备配对已验证 · 点击即收发纯文本，最多 64 KiB" : "手动收发纯文本需要本机验证并确认。"
        WorkspaceStyle.help(send, paired
            ? "直接发送本机剪贴板中的纯文本，最多 64 KiB。发送前请确认没有密码等敏感内容。"
            : "本机验证并确认后，发送剪贴板里的纯文本，最多 64 KiB。建议先检查内容。")
        WorkspaceStyle.help(receive, !available ? "对方发送后，这里会变成「取回新文本」。请在 60 秒内取回。" :
            (paired ? "点一下就用收到的文字替换本机剪贴板。60 秒后过期。"
                    : "验证并确认后用收到的文字替换本机剪贴板。60 秒后过期。"))
        if revoked { exchangeDefault = "本次连接已停止文本收发。" }
        else if offeredSync { exchangeDefault = "等待首帧后同步新复制的纯文本。" }
        else if available {
            exchangeDefault = (paired ? "设备配对已验证 · " : "") + "收到新文本，请在 60 秒内取回。"
        } else if expired { exchangeDefault = TextExchangeIssue.expired.localizedDescription }
        else { exchangeDefault = hint }
        displayTextResult()
    }

    private func displayTextResult() {
        exchangeHint.stringValue = exchangeResult ?? exchangeDefault
        exchangeHint.toolTip = exchangeHint.stringValue
        // An unattended, nonactivating panel can go a whole visit without
        // keyboard or pointer activity on the host.
        window?.displayIfNeeded()
        CATransaction.flush()
    }

    private func resetTextResult() {
        exchangeReset?.cancel()
        exchangeReset = nil
        exchangeResult = nil
    }

    func beginExchange() {
        resetTextResult()
        send.isEnabled = false
        receive.isEnabled = false
        displayTextResult()
    }

    func showTextResult(_ result: String) {
        resetTextResult()
        exchangeResult = result
        displayTextResult()
        exchangeReset = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.resetTextResult()
            self.displayTextResult()
        }
    }
    @objc private func sendText() { exchange?(true) }
    @objc private func takeText() { exchange?(false) }
    @objc private func stopClipboard() { stopSync?() }
    @objc private func stopAudio() { mute?() }
    private var includeAudio: Bool { !shareAudio.isHidden && shareAudio.state == .on }
    @objc private func allowView() { decide?(false, includeAudio) }
    @objc private func allowControl() { decide?(true, includeAudio) }
    @objc private func end() { disconnect?() }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        disconnect?()
        return false
    }
}
