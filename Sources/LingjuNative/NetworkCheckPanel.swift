import AppKit

/// An explicit menu action owns a single check. A closed panel is never
/// reopened by a slow result, and no alert takes over the app's event loop.
@MainActor
final class NetworkCheckPanel: NSWindowController, NSWindowDelegate {
    private let summary = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private var task: Task<Void, Never>?
    var running: Bool { task != nil }
    var result: String { summary.stringValue }
    var onClose: (() -> Void)?
    var onRecheck: (() -> Void)?
    private let retry = NSButton(title: "重新检查", target: nil, action: nil)

    init() {
        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 536, height: 334),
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
        let icon = NSImageView(frame: NSRect(x: 24, y: 283, width: 32, height: 30))
        icon.image = WorkspaceStyle.icon("network", .controlAccentColor, size: 24)
        icon.setAccessibilityElement(false)
        let heading = WorkspaceStyle.text("直连条件", 22, .semibold)
        heading.frame = NSRect(x: 64, y: 282, width: 376, height: 32)
        let group = WorkspaceStyle.card()
        group.frame = NSRect(x: 24, y: 130, width: 488, height: 132)
        let caption = WorkspaceStyle.text("本机网络", 13, .semibold)
        caption.frame = NSRect(x: 40, y: 228, width: 352, height: 20)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.frame = NSRect(x: 475, y: 229, width: 18, height: 18)
        summary.frame = NSRect(x: 40, y: 138, width: 456, height: 86)
        summary.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        summary.isSelectable = true
        summary.setAccessibilityLabel("网络检查结果")
        summary.setAccessibilityIdentifier("network-result")
        let note = NSTextField(wrappingLabelWithString:
            "检查只读取本机网卡、询问网关，不改路由器的端口设置。即使有公网地址、路由器有响应，也不能保证另一台 Mac 能连上。")
        note.frame = NSRect(x: 26, y: 68, width: 484, height: 46)
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: 12)
        let close = NSButton(title: "关闭", target: self, action: #selector(dismissPanel))
        close.frame = NSRect(x: 20, y: 14, width: 96, height: 40)
        close.controlSize = .large
        WorkspaceStyle.help(close, "关闭窗口，尚未返回的检查结果会被忽略。不会更改网络设置。")
        close.setAccessibilityIdentifier("network-dismiss")
        retry.frame = NSRect(x: 364, y: 14, width: 152, height: 40)
        retry.controlSize = .large
        retry.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        retry.imagePosition = .imageLeading
        retry.identifier = NSUserInterfaceItemIdentifier("network-recheck")
        retry.setAccessibilityIdentifier("network-recheck")
        retry.bezelStyle = .rounded
        retry.target = self
        retry.action = #selector(recheck)
        retry.keyEquivalent = "\r"
        retry.keyEquivalentModifierMask = []
        retry.refusesFirstResponder = false
        WorkspaceStyle.help(retry, "换了网络或想更新结果时按回车重新查询。需要已配置服务器，检查不会自动连接另一台 Mac。")
        retry.isEnabled = false
        close.keyEquivalent = "\u{1b}"
        for view in [icon, heading, group, caption, spinner, summary, note, close, retry] as [NSView] { base.addSubview(view) }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func start(configured: Bool, read: @escaping @Sendable () -> String) {
        guard task == nil else { return }
        retry.isEnabled = false
        guard configured else {
            summary.stringValue = "未配置服务器，保持离线。请在服务器设置中确认配置。"
            return
        }
        summary.stringValue = "正在检查网关和可用的 IPv6 地址，请稍候…"
        spinner.startAnimation(nil)
        task = Task { [weak self] in
            let result = await Task.detached(priority: .utility, operation: read).value
            guard let self, !Task.isCancelled else { return }
            self.summary.stringValue = result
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
