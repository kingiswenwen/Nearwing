import AppKit

/// An explicit menu action owns a single check. A closed panel is never
/// reopened by a slow result, and no alert takes over the app's event loop.
@MainActor
final class NetworkCheckPanel: NSWindowController, NSWindowDelegate {
    private let summary = NSTextField(wrappingLabelWithString: "")
    private let caption = WorkspaceStyle.text("本机网络", 13, .semibold)
    private let spinner = NSProgressIndicator()
    private var task: Task<Void, Never>?
    var running: Bool { task != nil }
    var result: String { summary.stringValue }
    var onClose: (() -> Void)?
    var onRecheck: (() -> Void)?
    private let retry = WorkspaceButton("重新检查", symbol: "arrow.clockwise", kind: .primary)

    init() {
        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 536, height: 282),
            styleMask: [.titled, .closable], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = WorkspaceStyle.canvas
        panel.title = "网络检查 · " + Identity.buildLabel
        panel.collectionBehavior.insert(.moveToActiveSpace)
        panel.setAccessibilityIdentifier("network-check")
        super.init(window: panel)
        panel.delegate = self
        panel.center()
        guard let base = panel.contentView else { return }
        let icon = DialogIcon(symbol: "network")
        icon.setFrameOrigin(NSPoint(x: 24, y: 220))
        let heading = WorkspaceStyle.text("本机直连条件", 19, .semibold)
        heading.frame = NSRect(x: 76, y: 240, width: 436, height: 26)
        let detail = WorkspaceStyle.text("只读取本机网络并查询网关，不更改路由器或端口设置。", 13, .regular, .secondaryLabelColor)
        detail.frame = NSRect(x: 76, y: 215, width: 436, height: 21)
        let group = WorkspaceStyle.card()
        group.frame = NSRect(x: 24, y: 124, width: 488, height: 76)
        caption.frame = NSRect(x: 40, y: 166, width: 410, height: 20)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.frame = NSRect(x: 475, y: 167, width: 18, height: 18)
        for header in [icon, heading, detail, caption, spinner] as [NSView] { header.autoresizingMask = .minYMargin }
        group.autoresizingMask = .height
        summary.frame = NSRect(x: 40, y: 138, width: 456, height: 22)
        summary.autoresizingMask = .height
        summary.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        summary.isSelectable = true
        summary.setAccessibilityLabel("网络检查结果")
        summary.setAccessibilityIdentifier("network-result")
        let note = NSTextField(wrappingLabelWithString:
            "有公网地址或网关响应，也不能保证另一台 Mac 能连上。是否能直连，需要两台设备实际连接后确认。")
        note.frame = NSRect(x: 26, y: 73, width: 484, height: 38)
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: 12)
        let close = WorkspaceButton("关闭", kind: .secondary, target: self, action: #selector(dismissPanel))
        let divider = NSBox(frame: NSRect(x: 24, y: 66, width: 488, height: 1))
        divider.boxType = .separator
        close.frame = NSRect(x: 274, y: 14, width: 96, height: WorkspaceStyle.actionHeight)
        WorkspaceStyle.help(close, "关闭窗口，尚未返回的检查结果会被忽略。不会更改网络设置。")
        close.setAccessibilityIdentifier("network-dismiss")
        retry.frame = NSRect(x: 380, y: 14, width: 132, height: WorkspaceStyle.actionHeight)
        retry.identifier = NSUserInterfaceItemIdentifier("network-recheck")
        retry.setAccessibilityIdentifier("network-recheck")
        retry.target = self
        retry.action = #selector(recheck)
        retry.keyEquivalent = "\r"
        retry.keyEquivalentModifierMask = []
        retry.refusesFirstResponder = false
        WorkspaceStyle.help(retry, "换了网络或想更新结果时按回车重新查询。需要已配置服务器，检查不会自动连接另一台 Mac。")
        retry.isEnabled = false
        close.keyEquivalent = "\u{1b}"
        for view in [icon, heading, detail, group, caption, spinner, summary, note, divider, close, retry] as [NSView] {
            base.addSubview(view)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    // Keep the title and controls anchored when a second interface adds rows.
    private func display(_ title: String, _ text: String) {
        caption.stringValue = title
        summary.stringValue = text
        guard let window, let cell = summary.cell else { return }
        let bounds = NSRect(x: 0, y: 0, width: summary.bounds.width, height: 1000)
        let delta = max(22, ceil(cell.cellSize(forBounds: bounds).height) + 2) - summary.bounds.height
        guard delta != 0 else { return }
        var frame = window.frame
        frame.origin.y -= delta
        frame.size.height += delta
        window.setFrame(frame, display: window.isVisible)
    }

    func start(configured: Bool, read: @escaping @Sendable () -> String) {
        guard task == nil else { return }
        retry.isEnabled = false
        guard configured else {
            display("保持离线", "未配置服务器。请先在「设置 → 服务器」中保存配置，再重新检查。")
            return
        }
        display("正在检查", "正在查询网关和可用的 IPv6 地址，请稍候…")
        spinner.startAnimation(nil)
        task = Task { [weak self] in
            let result = await Task.detached(priority: .utility, operation: read).value
            guard let self, !Task.isCancelled else { return }
            self.display("检查结果", result)
            self.spinner.stopAnimation(nil)
            self.task = nil
            self.retry.isEnabled = self.onRecheck != nil
        }
    }
    @objc private func recheck() {
        guard retry.isEnabled, !running else { return }
        onRecheck?()
    }
    @objc private func dismissPanel() { close() }
    func windowWillClose(_ notification: Notification) {
        task?.cancel()
        task = nil
        spinner.stopAnimation(nil)
        retry.isEnabled = false
        onRecheck = nil
        onClose?()
    }
}
