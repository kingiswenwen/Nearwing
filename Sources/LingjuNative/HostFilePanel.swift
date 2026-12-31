import AppKit

/// A file connection cannot receive desktop input, and never opens a picker
/// until the Mac user selects a direction. A request grants exactly one file.
@MainActor
final class HostFilePanel: NSWindowController, NSWindowDelegate {
    private weak var host: HostCoordinator?
    private var current: HostFileSession?
    private let headline = NSTextField(wrappingLabelWithString: "")
    private let subtitle = NSTextField(wrappingLabelWithString: "")
    private let divider = NSBox()
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let icon = DialogIcon(symbol: "arrow.up.arrow.down")
    private let completeIcon = DialogIcon(symbol: "checkmark.circle", color: WorkspaceStyle.positive)
    private let bar = NSProgressIndicator()
    private let cancel = WorkspaceButton("拒绝", symbol: "xmark.circle", kind: .danger)
    private let send = WorkspaceButton("选择文件发送…", kind: .secondary)
    private let receive = WorkspaceButton("允许发来一个文件", kind: .secondary)
    private var picker: NSOpenPanel?
    private var confirmation: WorkspaceAlert?
    private var secondsLeft = 60
    var canChooseSource: Bool { !send.isHidden }
    var canChooseDestination: Bool { !receive.isHidden && current?.stage == .destination }

    init(host: HostCoordinator) {
        self.host = host
        let panel = SharingPanel.make("文件传输")
        super.init(window: panel)
        panel.delegate = self
        panel.center()
        guard let root = panel.contentView else { return }
        headline.font = .systemFont(ofSize: 19, weight: .semibold)
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: 13)
        for field in [headline, subtitle, detail] { field.lineBreakMode = .byCharWrapping }
        divider.boxType = .separator
        divider.frame = .init(x: SharingPanel.inset, y: SharingPanel.dividerY, width: SharingPanel.bodyWidth, height: 1)
        bar.setAccessibilityLabel("本次文件传输进度")
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.frame = .init(x: SharingPanel.inset, y: SharingPanel.dividerY + 16, width: SharingPanel.bodyWidth, height: 12)
        bar.isHidden = true
        cancel.controlSize = .large
        for (button, selector) in [
            (cancel, #selector(end)), (send, #selector(chooseFile)), (receive, #selector(chooseFolder))
        ] {
            button.target = self
            button.action = selector
        }
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = SharingPanel.actionFrame(x: SharingPanel.inset, width: 110)
        send.frame = SharingPanel.actionFrame(x: SharingPanel.width - SharingPanel.inset - 164, width: 164)
        WorkspaceStyle.help(send, "从本机选一个文件，核对后再发给对方。对方看不到你的文件夹。")
        for v: NSView in [icon, completeIcon, headline, subtitle, detail, bar, divider, send, receive, cancel] { root.addSubview(v) }
    }

    private func arrangeContent() {
        let w = SharingPanel.textWidth
        let x = SharingPanel.column
        let bottom = cancel.isHidden ? SharingPanel.inset : SharingPanel.dividerY + 16
        bar.setFrameOrigin(.init(x: SharingPanel.inset, y: bottom))
        let y = bottom + (bar.isHidden ? 0 : 26)
        let detailHeight = SharingPanel.height(detail, width: SharingPanel.bodyWidth)
        let subtitleHeight = SharingPanel.height(subtitle)
        let titleHeight = SharingPanel.height(headline)
        let subtitleY = y + detailHeight + 14
        let titleY = subtitleY + subtitleHeight + 4
        let top = titleY + titleHeight
        window?.setContentSize(.init(width: SharingPanel.width, height: top + SharingPanel.inset))
        headline.frame = .init(x: x, y: titleY, width: w, height: titleHeight)
        subtitle.frame = .init(x: x, y: subtitleY, width: w, height: subtitleHeight)
        detail.frame = .init(x: SharingPanel.inset, y: y, width: SharingPanel.bodyWidth, height: detailHeight)
        icon.setFrameOrigin(.init(x: SharingPanel.inset, y: top - 40))
        completeIcon.frame = icon.frame
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func present(_ state: HostFileSession) -> Bool {
        guard let window else { return false }
        update(state)
        window.center()
        window.contentView?.layoutSubtreeIfNeeded()
        window.display()
        CATransaction.flush()
        window.orderFrontRegardless()
        window.displayIfNeeded()
        return window.isVisible
    }
    func update(_ state: HostFileSession) {
        if state.token != current?.token { secondsLeft = 60 }
        let needsLayout = state.stage != current?.stage || state.token != current?.token
        let newlyOffered = state.stage == .destination && current?.stage != .destination
        current = state
        let name = state.name ?? "单个文件"
        let route = state.direct ? "直连" : "中转"
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(clamping: state.size ?? 0), countStyle: .file)
        let role = state.direction == .download ? "发给" : "来自"
        subtitle.stringValue = "\(role) \(state.peer) · 已加密 · \(route)"
        send.isHidden = state.stage != .requested
        receive.isHidden = state.stage != .requested && state.stage != .destination
        if needsLayout {
            receive.rename(state.stage == .requested ? "允许发来一个文件" : "选择保存位置…")
            WorkspaceStyle.apply(state.stage == .destination ? .primary : .secondary, to: receive)
            receive.frame = SharingPanel.actionFrame(x: send.frame.minX - (state.stage == .requested ? 174 : 0), width: 164)
            WorkspaceStyle.help(receive, state.stage == .requested
                ? "允许对方发来一个文件。看到文件名和大小后，再选保存位置。不了解来源时建议拒绝。"
                : "选择本机文件夹后开始接收，不覆盖同名文件。取消选择后还可以重选。")
            WorkspaceStyle.help(cancel, state.stage == .requested
                ? "拒绝本次文件请求，不发送也不接收文件。"
                : "结束这次文件传输。要重试，需要重新发起请求。")
        }
        cancel.rename(state.stage == .requested ? "拒绝" : "取消传输")
        cancel.isEnabled = state.stage != .completed
        cancel.isHidden = state.stage == .completed
        divider.isHidden = cancel.isHidden
        icon.isHidden = cancel.isHidden
        completeIcon.isHidden = !icon.isHidden
        bar.isHidden = state.stage != .transferring && state.stage != .completed
        switch state.stage {
        case .requested:
            headline.stringValue = "文件传输请求"
            subtitle.stringValue += " · 设备名由对方填写"
            detail.stringValue = "只收发一个文件，不共享屏幕或文件夹。不认识对方请拒绝。\n剩余 \(secondsLeft) 秒，请选择发送或接收。"
        case .preparing:
            headline.stringValue = "正在准备文件传输"
            detail.stringValue = "正在建立本次文件连接…"
        case .waiting:
            if state.direction == .upload {
                headline.stringValue = "等待对方选择文件"
                detail.stringValue = "收到文件名和大小后，可选择保存位置或取消传输。"
            } else {
                headline.stringValue = "等待对方下载文件"
                detail.stringValue = "\(name)\n文件大小为 \(bytes)。"
            }
        case .destination:
            // Preserve even long file names including the extension without
            // letting them take over the heading and displace the decision.
            headline.stringValue = "接收这个文件？"
            detail.stringValue = "\(name)\n文件大小为 \(bytes)。只接收你信任的文件，不会覆盖同名文件。"
        case .transferring, .completed:
            let amount = ByteCountFormatter.string(
                fromByteCount: Int64(clamping: state.completed), countStyle: .file)
            headline.stringValue = state.stage == .completed ? "文件传输完成" :
                (state.direction == .upload ? "正在接收文件" : "正在发送文件")
            let status = state.receipt ?? (state.completed == state.size
                ? "数据已传完，正在等待双方确认…" : "\(amount) / \(bytes)")
            detail.stringValue = "\(name)\n\(status)"
            bar.doubleValue = (state.size ?? 0) == 0 ? 1 : Double(state.completed) / Double(state.size ?? 1)
        }
        headline.toolTip = headline.stringValue
        subtitle.toolTip = subtitle.stringValue
        detail.toolTip = detail.stringValue
        if needsLayout { arrangeContent() }
        if newlyOffered {
            window?.display()
            CATransaction.flush()
        }
    }
    func updateCountdown(token: UInt64, seconds: Int) {
        guard let current, current.token == token, current.stage == .requested,
              (1...secondsLeft).contains(seconds) else { return }
        secondsLeft = seconds
        update(current)
        picker?.message = "只选择一个普通文件。请在剩余 \(seconds) 秒内完成选择和确认。"
        confirmation?.buttons.first?.title = "允许下载（\(seconds) 秒）"
    }
    func focusRequest() {
        guard let window, current != nil, host?.file?.token == current?.token else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.attachedSheet?.makeKeyAndOrderFront(nil)
    }
    @objc private func end() {
        guard current?.token == host?.file?.token else { return }
        host?.disconnect()
    }
    func dismiss() {
        if let sheet = confirmation?.window, let parent = sheet.sheetParent {
            parent.endSheet(sheet, returnCode: .abort)
        }
        confirmation = nil
        picker?.cancel(nil)
        picker = nil
        window?.orderOut(nil)
        close()
    }
    @objc private func chooseFile() {
        guard let request = current, request.stage == .requested, host?.file?.token == request.token else { return }
        choose(directory: false, request: request) { [weak self] url in
            guard let self, let host = self.host else { return }
            let size = try SharedFilePolicy.source(url)
            let amount = ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file)
            let alert = WorkspaceStyle.alert("arrow.up.doc")
            alert.messageText = "允许对方下载这个文件？"
            alert.informativeText = "接收设备　\(request.peer)\n文件　\(url.lastPathComponent) · \(amount)\n\n对方看不到本机目录。传完后，本次授权即结束。"
            guard let owner = self.window, self.confirmation == nil,
                  host.file?.token == request.token, host.file?.stage == .requested else { return }
            let allow = alert.addButton(withTitle: "允许下载（\(self.secondsLeft) 秒）")
            allow.setAccessibilityIdentifier("file-confirm-download")
            allow.setAccessibilityLabel("允许下载")
            WorkspaceStyle.help(allow, "只允许对方下载刚才选的文件，传完后授权自动结束。")
            WorkspaceStyle.help(alert.addButton(withTitle: "取消"), "不发送这个文件。在请求过期前，还可以重新选择。")
            alert.window.animationBehavior = .none
            self.confirmation = alert
            HostWindowController.showStartConfirmation(alert, on: owner) { [weak self, weak host, weak alert] reply in
                guard let self, let host, let alert, self.confirmation === alert else { return }
                self.confirmation = nil
                guard reply == .alertFirstButtonReturn, host.file?.token == request.token,
                      host.file?.stage == .requested else { return }
                do {
                    guard try SharedFilePolicy.source(url) == size else { throw ViewerError.invalidFile }
                    try host.offerFile(url, token: request.token)
                } catch { self.showWorkspaceError(error) }
            }
        }
    }
    @objc private func chooseFolder() {
        guard let request = current, let host, host.file?.token == request.token else { return }
        if request.stage == .requested {
            do { try host.offerFile(nil, token: request.token) } catch { showWorkspaceError(error) }
        } else if request.stage == .destination, let job = request.job {
            choose(directory: true, request: request) { [weak host] folder in
                try host?.acceptFile(folder, token: request.token, job: job)
            }
        }
    }
    private func choose(directory: Bool, request: HostFileSession, apply: @escaping @MainActor (URL) throws -> Void)
    {
        guard let window, picker == nil, confirmation == nil else { return }
        focusRequest()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = directory
        panel.canChooseFiles = !directory
        panel.canCreateDirectories = directory
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = directory ? "保存到这里" : "选择文件"
        panel.message = directory ? "接收“\(request.name ?? "")”，不覆盖同名文件。取消选择可重选目录。要结束本次传输，请返回后点「取消传输」。"
            : "只选择一个普通文件。请在剩余 \(secondsLeft) 秒内完成选择和确认。"
        picker = panel
        panel.beginSheetModal(for: window) { [weak self, weak panel] response in
            guard let self, let panel, self.picker === panel else { return }
            self.picker = nil
            guard response == .OK, let url = panel.url, self.host?.file?.token == request.token,
                self.host?.file?.stage == request.stage
            else { return }
            do { try apply(url) } catch { self.showWorkspaceError(error) }
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        end()
        return false
    }
}
