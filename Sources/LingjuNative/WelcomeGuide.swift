import AppKit

/// A local, read-only tour. The app records dismissal separately from connection settings.
@MainActor
final class WelcomeGuide: NSWindowController, NSWindowDelegate {
    private static let seenKey = "NearwingWelcomeSeen"

    static func shouldPresent(in defaults: UserDefaults) -> Bool { !defaults.bool(forKey: seenKey) }
    static func markSeen(in defaults: UserDefaults) { defaults.set(true, forKey: seenKey) }

    private struct Page {
        let topic: String
        let symbol: String
        let title: String
        let intro: String
        let tips: [(symbol: String, title: String, detail: String)]
    }

    private static let pages = [
        Page(topic: "开始", symbol: "display.2", title: "欢迎使用邻翼远程",
             intro: "用手边的 Mac 访问另一台 Mac。请只连接自己的设备或已获授权的设备。",
             tips: [
                ("play.circle", "先试试画面预览",
                 "按 ⌘T 看本机生成的测试画面。无需联网、录屏或设置服务器。"),
                ("network", "同一局域网内可按地址连接",
                 "两端按 ⌘J。对方选「允许连接本机」，先用测试图验证。\n核对连接信息，密码另发。要共享屏幕，再取消「仅发测试图」。"),
                ("server.rack", "想用设备 ID 连接",
                 "两端在「设置 → 服务器」导入同一份可信配置。\n核对公钥指纹后保存。未配置时，ID 连接保持离线。"),
             ]),
        Page(topic: "被控", symbol: "display", title: "让另一台 Mac 看到这块屏幕",
             intro: "共享屏幕的 Mac 叫被控端。只想看别人的画面，保持本机被控关闭即可。",
             tips: [
                ("person.crop.circle.badge.checkmark", "在被控端选「每次询问」",
                 "用 ID 连接时，打开「被控设置」，按提示读取原身份。\n建议保留「每次询问」，由你决定是否接受每次来访。"),
                ("macwindow", "只选要共享的屏幕",
                 "在「权限与副本」用系统选屏，或核对录屏权限。\n整块屏幕都可能被看到，先收起私人内容。仅查看无需授权键鼠。"),
                ("stop.circle", "点「开始被控」，把本机 ID 告诉对方",
                 "核对来访再同意。共享中可点「立即断开」。\n关主窗口仍可能接到请求，不再使用时从菜单栏选「停止被控」。"),
             ]),
        Page(topic: "连接", symbol: "laptopcomputer", title: "在手边的 Mac 发起连接",
             intro: "这台 Mac 叫控制端。在「设置 → 访问权限」选择要向对方请求的功能。",
             tips: [
                ("star", "添加常用设备",
                 "在「我的设备」点「添加设备」（⌘N），填名称和对方的设备 ID。\n收藏只方便查找，不会授予访问权。"),
                ("eye", "第一次推荐「仅查看」",
                 "从收藏的「管理 → 连接桌面」发起请求，或按 ⌘K 输入临时 ID。\n核对设备，选「仅查看」，等对方同意。"),
                ("keyboard", "需要操作时再开键鼠",
                 "控制端开启「键盘与鼠标」，被控端允许键鼠并核对系统权限。\n连接时选「请求控制」，获准后点「启用键鼠」。按 ⌃⌥Esc 暂停。"),
             ]),
        Page(topic: "配对", symbol: "lock.shield", title: "只和信任的 Mac 配对",
             intro: "配对是可选的。无人值守允许免批准访问，临时协助请继续用「每次询问」。",
             tips: [
                ("key", "被控端先设置独立访问密码",
                 "选「无人值守」，建议随机生成独立密码，别用 Mac 登录密码。\n开始一次被控，再停止被控，就可以添加可信设备。"),
                ("doc.on.doc", "控制端显示配对公钥",
                 "在收藏行点「管理 → 配对这台 Mac → 显示配对公钥」。\n把公钥交给被控端，私钥留在这台 Mac。"),
                ("checkmark.shield", "被控端核对指纹再信任",
                 "读取身份后选「无人值守 → 添加可信设备」，粘贴公钥。\n两端指纹一致再确认并重新开始被控。要撤销信任，请先停止被控。"),
             ]),
        Page(topic: "共享", symbol: "arrow.left.arrow.right", title: "按需分享文字和声音",
             intro: "建议先保持关闭。双方都同意后再共享，可以单独停止，不必断开桌面。",
             tips: [
                ("doc.on.clipboard", "剪贴板推荐手动收发",
                 "双方开启键鼠，控制端开「共享剪贴板」，被控端开「允许文本收发」。\n选手动并请求控制后，一方发送，另一方在 60 秒内取回纯文本。"),
                ("arrow.triangle.2.circlepath", "自动同步会覆盖剪贴板",
                 "双方都开启并选择自动同步后，新复制的纯文本会双向传送。\n切换到其他 App 仍会同步，复制密码前请先停止同步。"),
                ("speaker.wave.2", "只听系统声音",
                 "控制端开「系统音频」并请求声音，被控端需允许「系统声音」。\n不采集麦克风。只听这一次，可取消「配对连接请求声音」。"),
             ]),
        Page(topic: "文件", symbol: "folder", title: "一次只传一个文件",
             intro: "文件和桌面分开连接。只传文件时，无需开放屏幕录制或键鼠权限。",
             tips: [
                ("rectangle.slash", "控制端先断开这台设备的桌面",
                 "同一设备 ID 不能同时开桌面和文件。\n控制端在「设置 → 访问权限」开启「文件传输」。"),
                ("folder.badge.gearshape", "被控端按需开启文件权限",
                 "初次可选「仅收发文件」。从无人值守切换再开启会清除密码和信任。\n已配对请保留「无人值守」，开启「单文件传输」后再开始被控。"),
                ("arrow.up.arrow.down", "核对方向和文件再确认",
                 "控制端从「文件传输」页输入对方 ID 并请求传输。\n即使已配对，被控端也要逐次选择文件或保存位置，不共享文件夹。"),
             ]),
    ]

    var onClose: (() -> Void)?
    private let topics = NSSegmentedControl(labels: pages.map(\.topic), trackingMode: .selectOne, target: nil, action: nil)
    private let emblem = NSImageView()
    private let heading = NSTextField(labelWithString: "")
    private let introduction = NSTextField(wrappingLabelWithString: "")
    private let skip = NSButton(title: "跳过", target: nil, action: nil)
    private let back = NSButton(title: "上一步", target: nil, action: nil)
    private let forward = NSButton(title: "下一步", target: nil, action: nil)
    private let hint = WorkspaceStyle.text("随时可在「帮助 → 新手引导」重看", 12, .regular, .secondaryLabelColor)
    private var rows: [(icon: NSImageView, title: NSTextField, detail: NSTextField)] = []

    init() {
        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 604, height: 474),
            styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: true)
        panel.title = "新手引导 · " + Identity.chinese
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = WorkspaceStyle.canvas
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self
        if let root = panel.contentView { build(in: root) }
        showPage(0)
        panel.center()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    private func build(in root: NSView) {
        let inset: CGFloat = 32
        let width = root.bounds.width - 2 * inset
        topics.segmentDistribution = .fillEqually
        topics.controlSize = .large
        topics.target = self
        topics.action = #selector(jump)
        topics.setAccessibilityLabel("新手引导章节")
        WorkspaceStyle.help(topics, "选择想了解的内容。查看引导不会连接设备或更改权限。")
        for (index, page) in Self.pages.enumerated() {
            topics.setToolTip("查看「\(page.title)」的说明。", forSegment: index)
        }
        topics.frame = NSRect(x: inset, y: 402, width: width, height: 36)
        emblem.frame = NSRect(x: inset, y: 328, width: 56, height: 56)
        emblem.imageScaling = .scaleProportionallyUpOrDown
        emblem.setAccessibilityElement(false)
        heading.font = WorkspaceStyle.heading
        heading.frame = NSRect(x: inset + 68, y: 0, width: width - 68, height: 30)
        introduction.font = .systemFont(ofSize: 13)
        introduction.textColor = .secondaryLabelColor
        introduction.frame = NSRect(x: inset + 68, y: 0, width: width - 68, height: 0)
        [topics, emblem, heading, introduction].forEach(root.addSubview)

        let group = WorkspaceStyle.card()
        let rowHeight: CGFloat = 78
        let height = rowHeight * CGFloat(Self.pages[0].tips.count)
        group.frame = NSRect(x: inset, y: 76, width: width, height: height)
        root.addSubview(group)
        for index in Self.pages[0].tips.indices {
            let y = group.frame.maxY - CGFloat(index + 1) * rowHeight
            let icon = NSImageView()
            icon.frame = NSRect(x: inset + 16, y: y + 25, width: 28, height: 28)
            icon.setAccessibilityElement(false)
            let title = WorkspaceStyle.text("", 14, .semibold)
            let detail = NSTextField(wrappingLabelWithString: "")
            detail.font = .systemFont(ofSize: 13)
            detail.textColor = .secondaryLabelColor
            title.frame = NSRect(x: inset + 56, y: 0, width: width - 72, height: 20)
            detail.frame = NSRect(x: inset + 56, y: 0, width: width - 72, height: 0)
            [icon, title, detail].forEach(root.addSubview)
            rows.append((icon, title, detail))
            if index > 0 {
                let line = NSBox(frame: NSRect(x: title.frame.minX, y: y + rowHeight, width: title.frame.width, height: 1))
                line.boxType = .separator
                root.addSubview(line)
            }
        }

        hint.frame = NSRect(x: inset, y: 27, width: 250, height: 19)
        root.addSubview(hint)
        for button in [skip, back, forward] {
            button.target = self
            button.controlSize = .large
            button.bezelStyle = .rounded
            root.addSubview(button)
        }
        skip.frame = NSRect(x: inset, y: 18, width: 68, height: 38)
        skip.action = #selector(finish)
        skip.keyEquivalent = "\u{1b}"
        WorkspaceStyle.help(skip, "关闭引导，下次启动不再自动显示。以后可以从「帮助」重看。")
        back.frame = NSRect(x: group.frame.maxX - 200, y: 18, width: 92, height: 38)
        back.action = #selector(previousPage)
        forward.frame = NSRect(x: group.frame.maxX - 100, y: 18, width: 100, height: 38)
        forward.action = #selector(nextPage)
        forward.keyEquivalent = "\r"
        forward.bezelColor = .controlAccentColor
    }

    private func align(_ title: NSTextField, _ detail: NSTextField, with icon: NSImageView) {
        let available = NSRect(x: 0, y: 0, width: detail.frame.width, height: 1_000)
        let lines = ceil(detail.cell?.cellSize(forBounds: available).height ?? detail.fittingSize.height)
        let gap: CGFloat = 4
        detail.frame.size.height = lines
        detail.frame.origin.y = (icon.frame.midY - (title.frame.height + gap + lines) / 2).rounded()
        title.frame.origin.y = detail.frame.maxY + gap
    }

    private func showPage(_ index: Int) {
        guard Self.pages.indices.contains(index) else { return }
        let page = Self.pages[index]
        topics.selectedSegment = index
        let icon = WorkspaceStyle.icon(page.symbol, WorkspaceStyle.accent, size: 38)
        emblem.image = index == 0 ? Identity.appIcon ?? icon : icon
        heading.stringValue = page.title
        introduction.stringValue = page.intro
        align(heading, introduction, with: emblem)
        for (row, tip) in zip(rows, page.tips) {
            row.icon.image = WorkspaceStyle.icon(tip.symbol, WorkspaceStyle.accent, size: 19)
            row.title.stringValue = tip.title
            row.detail.stringValue = tip.detail
            align(row.title, row.detail, with: row.icon)
        }
        let last = index == Self.pages.count - 1
        skip.isHidden = last
        hint.frame.origin.x = last ? skip.frame.minX : skip.frame.maxX + 8
        back.isEnabled = index > 0
        WorkspaceStyle.help(back, index > 0 ? "回到「\(Self.pages[index - 1].topic)」，不会更改设置。" : "已是第一步。")
        forward.title = last ? "完成" : "下一步"
        WorkspaceStyle.help(forward, last ? "关闭引导，以后可从「帮助」重看。" : "继续了解「\(Self.pages[index + 1].topic)」。")
        if window?.isKeyWindow == true { NSAccessibility.post(element: heading, notification: .valueChanged) }
    }

    @objc private func jump() { showPage(topics.selectedSegment) }
    @objc private func previousPage() { showPage(topics.selectedSegment - 1) }
    @objc private func nextPage() {
        if topics.selectedSegment == Self.pages.count - 1 { finish() }
        else { showPage(topics.selectedSegment + 1) }
    }
    @objc private func finish() { close() }
    override func cancelOperation(_ sender: Any?) { finish() }

    func windowWillClose(_ notification: Notification) {
        let completion = onClose
        onClose = nil
        completion?()
    }
}
