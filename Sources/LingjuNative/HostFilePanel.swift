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
    private let icon = NSImageView()
    private let bar = NSProgressIndicator()
    private let cancel = NSButton(title: "拒绝", target: nil, action: nil)
    private let send = NSButton(title: "选择文件发送…", target: nil, action: nil)
    private let receive = NSButton(title: "同意接收…", target: nil, action: nil)
    private var picker: NSOpenPanel?
    private var confirmation: NSAlert?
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
        icon.image = WorkspaceStyle.icon("arrow.up.arrow.down", .controlAccentColor, size: 28)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        divider.boxType = .separator
        divider.frame = .init(x: 24, y: 68, width: SharingPanel.width - 48, height: 1)
        bar.setAccessibilityLabel("本次文件传输进度")
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        bar.frame = .init(x: 24, y: 82, width: SharingPanel.width - 48, height: 12)
        bar.isHidden = true
        for (button, selector) in [
            (cancel, #selector(end)), (send, #selector(chooseFile)), (receive, #selector(chooseFolder))
        ] {
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.target = self
            button.action = selector
        }
        cancel.hasDestructiveAction = true
        cancel.contentTintColor = WorkspaceStyle.danger
        cancel.keyEquivalent = "\u{1b}"
        cancel.frame = .init(x: 18, y: 14, width: 110, height: 40)
        send.frame = .init(x: 324, y: 14, width: 166, height: 40)
        WorkspaceStyle.help(send, "从本机选一个文件，核对后再发给对方。对方看不到你的文件夹。")
        for v: NSView in [icon, headline, subtitle, detail, bar, divider, send, receive, cancel] { root.addSubview(v) }
    }

    private func arrangeContent() {
        let w = SharingPanel.textWidth
        let x = SharingPanel.column
        let y: CGFloat = bar.isHidden ? 84 : 106
        let detailHeight = SharingPanel.height(detail)
        let subtitleHeight = SharingPanel.height(subtitle)
        let titleHeight = SharingPanel.height(headline)
        let subtitleY = y + detailHeight + 12
        let titleY = subtitleY + subtitleHeight + 4
        let top = titleY + titleHeight
        window?.setContentSize(.init(width: SharingPanel.width, height: top + SharingPanel.inset))
        headline.frame = .init(x: x, y: titleY, width: w, height: titleHeight)
        subtitle.frame = .init(x: x, y: subtitleY, width: w, height: subtitleHeight)
        detail.frame = .init(x: x, y: y, width: w, height: detailHeight)
        icon.frame = .init(x: 24, y: top - 38, width: 36, height: 36)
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
        let route = state.direct ? "P2P 直连" : "中转"
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(clamping: state.size ?? 0), countStyle: .file)
        headline.stringValue = "“\(state.peer)”请求传输文件"
        subtitle.stringValue = "已加密 · \(route) · 设备名由对方填写"
        send.isHidden = state.stage != .requested
        receive.isHidden = state.stage != .requested && state.stage != .destination
        receive.title = state.stage == .requested ? "允许发来一个文件" : "选择保存位置…"
        receive.frame = .init(x: state.stage == .requested ? 150 : 324, y: 14, width: 166, height: 40)
        if needsLayout {
            WorkspaceStyle.help(receive, state.stage == .requested
                ? "允许对方发来一个文件。看到文件名和大小后，再选保存位置。不了解来源时建议拒绝。"
                : "选择本机文件夹后开始接收，不覆盖同名文件。取消选择后还可以重选。")
            WorkspaceStyle.help(cancel, state.stage == .requested
                ? "拒绝本次文件请求，不发送也不接收文件。"
                : "结束这次文件传输。要重试，需要重新发起请求。")
        }
        cancel.title = state.stage == .requested ? "拒绝" : "取消传输"
        cancel.isEnabled = state.stage != .completed
        bar.isHidden = state.stage != .transferring && state.stage != .completed
        switch state.stage {
        case .requested:
            detail.stringValue = "只传一个文件，不共享屏幕或目录。不认识对方请拒绝。\n剩余 \(secondsLeft) 秒，请确认发送文件或允许对方发来文件。"
        case .preparing: detail.stringValue = "正在准备本次文件连接…"
        case .waiting:
            if state.direction == .upload {
                detail.stringValue = "正在等待对方选择文件。\n收到文件名和大小后，请选择保存位置或取消。"
            } else {
                headline.stringValue = name
                subtitle.stringValue = "发给 \(state.peer) · 已加密 · \(route)"
                detail.stringValue = "正在等待对方下载这个文件（\(bytes)）。"
            }
        case .destination:
            subtitle.stringValue = "来自 \(state.peer) · 已加密 · \(route)"
            headline.stringValue = "是否接收“\(name)”？"
            detail.stringValue = "文件大小为 \(bytes)。不会覆盖同名文件。\n只接收你信任的文件。"
        case .transferring, .completed:
            headline.stringValue = name
            let role = state.direction == .upload ? "来自" : "发给"
            subtitle.stringValue = "\(role) \(state.peer) · 已加密 · \(route)"
            let amount = ByteCountFormatter.string(
                fromByteCount: Int64(clamping: state.completed), countStyle: .file)
            let verb = state.direction == .upload ? "正在接收" : "正在发送"
            detail.stringValue = state.receipt ?? (state.completed == state.size
                ? "数据已传完，正在等待双方确认…" : "\(verb)   \(amount) / \(bytes)")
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
            let alert = NSAlert()
            alert.messageText = "允许“\(request.peer)”下载这一个文件？"
            alert.informativeText = "\(url.lastPathComponent) · \(amount)\n对方不会看到本机目录。传输完毕后，本次授权即结束。"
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
                } catch { self.presentError(error) }
            }
        }
    }
    @objc private func chooseFolder() {
        guard let request = current, let host, host.file?.token == request.token else { return }
        if request.stage == .requested {
            do { try host.offerFile(nil, token: request.token) } catch { presentError(error) }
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
            do { try apply(url) } catch { self.presentError(error) }
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        end()
        return false
    }
}
