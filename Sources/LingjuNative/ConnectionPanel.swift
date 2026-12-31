import AppKit

/// A short-lived inspector. It gets numbers and fixed labels only, with no
/// reference to a peer profile, session credentials or display contents.
@MainActor
final class ConnectionPanel: NSWindowController, NSWindowDelegate {
    private let subtitle = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let copyButton = WorkspaceButton("复制诊断摘要", symbol: "doc.on.doc", kind: .primary)
    private var cards = [NSTextField]()
    private var values = [NSTextField]()
    private(set) var summary = ""
    private var refreshTask: Task<Void, Never>?
    var onClose: (() -> Void)?

    init() {
        let window = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 582, height: 656),
            styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: true)
        window.title = "\(Identity.chinese) · 会话诊断"
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.backgroundColor = WorkspaceStyle.canvas
        window.hidesOnDeactivate = false
        super.init(window: window)
        window.delegate = self
        window.center()
        guard let base = window.contentView else { return }
        func place(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            view.frame = CGRect(x: x, y: y, width: width, height: height)
            base.addSubview(view)
        }
        func box(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            let background = WorkspaceStyle.card()
            place(background, x, y, width, height)
        }
        place(DialogIcon(symbol: "waveform.path.ecg"), 24, 596, 40, 40)
        place(WorkspaceStyle.text("连接质量", 19, .semibold), 76, 614, 285, 26)
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.textColor = .secondaryLabelColor
        subtitle.setAccessibilityLabel("连接路径")
        place(subtitle, 76, 590, 482, 21)
        status.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        status.alignment = .right
        status.textColor = .secondaryLabelColor
        WorkspaceStyle.help(status, "显示连接状态和获准后的时长。连接结束后保留最后一次统计。")
        place(status, 378, 616, 180, 22)
        let metrics = [
            ("往返时间 RTT", "arrow.left.arrow.right", "消息来回一趟要多久。数值越小越快，实际操作还要等画面更新。"),
            ("提交帧率", "rectangle.stack", "每秒交给系统显示的画面数，实际屏幕刷新可能不同。"),
            ("视频码率", "waveform.path.ecg", "视频每秒占用的带宽，不含声音和网络协议开销。")
        ]
        box(24, 504, 534, 72)
        for (i, metric) in metrics.enumerated() {
            let x = 24 + CGFloat(i) * 178
            if i > 0 {
                let rule = NSBox()
                rule.boxType = .separator
                place(rule, x, 518, 1, 44)
            }
            let icon = NSImageView()
            icon.image = WorkspaceStyle.icon(metric.1, WorkspaceStyle.accent, size: 14)
            icon.setAccessibilityElement(false)
            place(icon, x + 16, 545, 20, 20)
            let label = WorkspaceStyle.text(metric.0, 12, .medium, .secondaryLabelColor)
            WorkspaceStyle.help(label, metric.2)
            place(label, x + 41, 545, 127, 20)
            let value = NSTextField(labelWithString: "—")
            value.font = .monospacedDigitSystemFont(ofSize: 20, weight: .semibold)
            value.setAccessibilityLabel(metric.0)
            WorkspaceStyle.help(value, metric.2)
            place(value, x + 16, 512, 149, 30)
            cards.append(value)
        }
        let labels = ["显示器", "画面与编码", "视频接收量", "建连与身份校验", "等待确认或验证", "获准到首帧", "RTT 中位数 / P95", "已提交 / 未提交", "等待关键帧", "清理显示队列", "画面间隔 ≥ 50 ms"]
        let tips = [
            "正在查看第几块屏幕，以及对方提供了几块屏幕。", "收到的画面宽高和视频压缩方式。",
            "本次累计收到的视频数据，不含音频和其他流量。", "从发起连接到可以验证身份，花了多长时间。",
            "等待对方同意或输入验证信息的时间。", "通过验证后，多久才把第一张画面交给系统显示。",
            "最近一分钟的往返时间。中位数代表通常的速度，P95 能看出偶尔的延迟。",
            "成功交给系统显示的帧数和未提交的帧数。", "画面中断后，等待下一张完整画面的次数。",
            "为追上最新画面而清掉积压画面的次数。", "只看连续更新的画面。间隔较长时，屏幕可能会短暂停顿。",
            "这次连接是否请求和播放对方的系统声音。", "三项数字依次表示收到、解码、交给系统播放的音频包数。",
            "有声音的包数和收到的声音峰值。即使有信号，设备静音时也听不到。"
        ]
        box(24, 120, 534, 368)
        var y: CGFloat = 458
        for (i, (name, tip)) in zip(labels + ConnectionSnapshot.soundLabels, tips).enumerated() {
            let label = WorkspaceStyle.text(name, 13, .regular, .secondaryLabelColor)
            WorkspaceStyle.help(label, tip)
            place(label, 40, y, 164, 20)
            let value = NSTextField(labelWithString: "—")
            value.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
            value.alignment = .right
            value.setAccessibilityLabel(name)
            WorkspaceStyle.help(value, tip)
            place(value, 214, y, 328, 20)
            values.append(value)
            if i == 2 || i == 5 || i == labels.count - 1 {
                let rule = NSBox()
                rule.boxType = .separator
                place(rule, 40, y - 5, 502, 1)
                y -= 6
            }
            y -= 24
        }
        let note = NSTextField(
            wrappingLabelWithString:
                "“—”表示暂无数据。帧率按提交给系统的画面统计，声音渲染不代表扬声器已发声。复制的摘要不含设备信息、画面或声音内容。")
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        place(note, 26, 71, 530, 38)
        let divider = NSBox()
        divider.boxType = .separator
        place(divider, 24, 65, 534, 1)
        copyButton.target = self
        copyButton.action = #selector(copySummary)
        copyButton.isEnabled = false
        WorkspaceStyle.help(copyButton, "把本次连接的统计复制到剪贴板，方便排查卡顿。不会自动发送给别人。")
        place(copyButton, 400, 13, 158, WorkspaceStyle.actionHeight)
        let close = WorkspaceButton("关闭", kind: .secondary, target: self, action: #selector(dismiss))
        close.keyEquivalent = "\u{1b}"
        WorkspaceStyle.help(close, "关闭诊断窗口，远程桌面继续运行。")
        place(close, 294, 13, 96, WorkspaceStyle.actionHeight)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func render(_ current: ConnectionSnapshot, ended: Bool) {
        summary = current.text
        copyButton.isEnabled = !summary.isEmpty
        subtitle.stringValue = current.route
        subtitle.toolTip = current.route + "。显示本次实际连接路径，待确认时尚无结果。"
        status.stringValue = (ended ? "已结束" : (current.approved ? "已加密" : "连接中")) + "  ·  " + current.elapsed
        status.textColor = ended ? .secondaryLabelColor : current.approved ? WorkspaceStyle.positive : WorkspaceStyle.actionText
        let ms = ConnectionSnapshot.ms
        for (label, text) in zip(cards, [ms(current.rtt), current.frameLabel, current.rateLabel]) {
            label.stringValue = text
        }
        let rows = [
            current.monitor, current.resolution, current.totalLabel, ms(current.linkMS),
            ms(current.consentMS), ms(current.pictureMS),
            "\(ms(current.median)) / \(ms(current.p95))   ·   \(current.rttSamples) 次",
            "\(current.submitted) / \(current.skipped) 帧", "\(current.recoveries) 次",
            "\(current.displayFlushes) 次", current.cadence.label
        ]
        for (label, text) in zip(values, rows + current.soundValues) {
            label.stringValue = text
        }
    }

    func watch(_ provider: @escaping @MainActor () -> (ConnectionSnapshot, Bool)?) {
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let (stats, ended) = provider(), let self else { return }
                self.render(stats, ended: ended)
                if ended { return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }
    @objc private func copySummary() {
        guard !summary.isEmpty else { return }
        NSPasteboard.general.clearContents()
        copyButton.rename(NSPasteboard.general.setString(summary, forType: .string) ? "已复制" : "复制失败")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.copyButton.rename("复制诊断摘要")
        }
    }
    @objc private func dismiss() { close() }
    func windowWillClose(_ notification: Notification) {
        refreshTask?.cancel()
        refreshTask = nil
        summary = ""
        copyButton.isEnabled = false
        onClose?()
    }
}
