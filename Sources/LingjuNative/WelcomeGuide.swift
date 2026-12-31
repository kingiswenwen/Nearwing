import AppKit

/// Each topic fits in one small window. Shortcuts open the corresponding local
/// UI only. Viewing the guide never changes settings or initiates a session.
@MainActor
final class WelcomeGuide: NSWindowController, NSWindowDelegate {
    private static let seenKey = "NearwingWelcomeSeen"
    // The steps span two Macs. Only a person can confirm both ends.
    // Bump the checklist version if a step changes meaning or order.
    private static let checklistKey = "NearwingWelcomeChecklist.v1"

    static func shouldPresent(in defaults: UserDefaults) -> Bool { !defaults.bool(forKey: seenKey) }
    static func markSeen(in defaults: UserDefaults) { defaults.set(true, forKey: seenKey) }

    enum Destination {
        case server, host, connect, direct, permissions, devices, files

        var title: String {
            switch self {
            case .server: "设置服务器"
            case .host: "被控设置"
            case .connect: "输入设备 ID"
            case .direct: "按地址连接"
            case .permissions: "访问权限"
            case .devices: "我的设备"
            case .files: "文件传输"
            }
        }

        var help: String {
            switch self {
            case .server: "打开这台 Mac 的服务器设置，导入配置并核对指纹。"
            case .host: "打开这台 Mac 的被控设置，不会自动共享。"
            case .connect: "回到远程桌面填写设备 ID，不会自动连接。"
            case .direct: "打开直连窗口，选择连接方向并核对地址。"
            case .permissions: "选择这台 Mac 向对方请求的权限，保存后生效。"
            case .devices: "打开收藏列表，添加设备或查看配对公钥。"
            case .files: "打开文件传输页，选择设备后再请求。"
            }
        }
    }

    var onClose: (() -> Void)?
    var onNavigate: ((Destination) -> Void)?

    private struct Page {
        let id: String
        let topic: String
        let title: String
        let intro: String
        let steps: [(title: String, detail: String, destination: Destination?)]
    }

    private static let pages = [
        Page(id: "id", topic: "设备 ID", title: "三步连接另一台 Mac",
             intro: "用设备 ID 连接已获授权的 Mac。同一局域网内也可选「按地址」。",
             steps: [
                ("两台 Mac · 使用同一台服务器",
                 "在「设置 → 服务器」导入同一份可信配置。\n向管理员核对公钥指纹，一致后保存。", .server),
                ("共享屏幕的 Mac · 获取本机 ID",
                 "在被控设置读取身份，选「每次询问」和要共享的屏幕。\n点「开始被控」，把本机 ID 告诉对方。", .host),
                ("手边的 Mac · 用对方的 ID 连接",
                 "输入 ID，点「连接」，选「仅查看」。\n对方核对来访，也点「仅查看」后，你就能看到远程桌面。", .connect),
             ]),
        Page(id: "address", topic: "按地址", title: "在同一局域网内直连",
             intro: "直连无需服务器。想先离线预览画面，可按 ⌘T 查看测试图。",
             steps: [
                ("共享屏幕的 Mac · 开启直连验证",
                 "按 ⌘J，选「允许连接本机」，核对本机地址和连接端口。\n保留「仅发测试图」，设置独立密码并开启验证。", .direct),
                ("共享屏幕的 Mac · 发送连接信息",
                 "点「复制私网连接信息」，通过可信渠道交给对方。\n密码请另行告知，切勿使用 Mac 开机密码。", nil),
                ("手边的 Mac · 核对主机",
                 "按 ⌘J 粘贴连接信息，核对地址和校验码后连接。\n验证后输入密码。看桌面时请对方停止直连，取消「仅发测试图」再选屏共享。", nil),
             ]),
        Page(id: "permissions", topic: "办公权限", title: "操作远程桌面",
             intro: "访问权限决定你可以请求什么。对方仍需允许相应操作。",
             steps: [
                ("手边的 Mac · 选「日常办公」并保存",
                 "可请求键鼠、手动收发剪贴板文本和单文件传输。\n「完整控制」还会开启自动同步文本和系统声音请求。", .permissions),
                ("共享屏幕的 Mac · 允许键鼠",
                 "在被控设置里允许键鼠和文本收发，并核对系统权限。\n双方都开自动同步时，新复制的文字会覆盖对方的剪贴板。", .host),
                ("手边的 Mac · 请求控制",
                 "连接时点「请求控制」，看到画面后点「启用键鼠」。\n按 ⌃⌥Esc 暂停操作。对方可随时点「立即断开」。", .connect),
             ]),
        Page(id: "pairing", topic: "设备配对", title: "配对常用的 Mac",
             intro: "配对后可免密访问。临时协助用「每次询问」即可。",
             steps: [
                ("共享屏幕的 Mac · 准备无人值守",
                 "读取身份，选「无人值守」并设置独立访问密码。\n开始一次被控，再点「停止被控」。", .host),
                ("手边的 Mac · 显示配对公钥",
                 "点「添加设备」收藏对方 ID，再从管理菜单\n选「配对这台 Mac → 显示配对公钥」，把公钥交给对方。", .devices),
                ("共享屏幕的 Mac · 核对指纹",
                 "在「无人值守 → 添加可信设备」粘贴公钥。\n两端指纹一致再确认并重新开始被控。撤销信任前须先停止被控。", nil),
             ]),
        Page(id: "files", topic: "传文件", title: "单独收发一个文件",
             intro: "同一设备的桌面和文件不能同时连接。传文件无需共享屏幕。",
             steps: [
                ("手边的 Mac · 允许文件传输",
                 "先断开这台设备的桌面。\n在「访问权限」中开启「文件传输」并保存。", .permissions),
                ("另一台 Mac · 允许单文件传输",
                 "已配对请保留「无人值守」，允许单文件传输后开始被控。\n改为「仅收发文件」并启用会清除原密码和信任。", .host),
                ("手边的 Mac · 发起请求",
                 "在文件传输页选择设备或输入 ID。双方核对方向，\n发送方选文件，接收方选保存位置。每次都需确认。", .files),
             ]),
    ]

    private let topics = NSSegmentedControl(labels: pages.map(\.topic), trackingMode: .selectOne, target: nil, action: nil)
    private let heading = NSTextField(labelWithString: "")
    private let introduction = WorkspaceStyle.text("", 13, .regular, .secondaryLabelColor)
    private let progress = WorkspaceStyle.text("", 13, .medium, .secondaryLabelColor)
    private let skip = WorkspaceButton("跳过", kind: .secondary)
    private let defaults: UserDefaults?
    private var completed: Set<String>
    private var rows: [(title: NSTextField, detail: NSTextField, check: NSButton, action: WorkspaceButton)] = []

    init(progressStore: UserDefaults? = nil) {
        defaults = progressStore
        completed = Set(progressStore?.stringArray(forKey: Self.checklistKey) ?? [])
        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 632, height: 430),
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
        let inset: CGFloat = 24
        let width = root.bounds.width - 2 * inset
        let emblem = NSImageView(frame: NSRect(x: inset, y: 334, width: 54, height: 54))
        emblem.image = Identity.appIcon ?? WorkspaceStyle.icon("display.2", WorkspaceStyle.accent, size: 34)
        emblem.imageScaling = .scaleProportionallyUpOrDown
        emblem.setAccessibilityElement(false)
        heading.font = WorkspaceStyle.heading
        heading.frame = NSRect(x: inset + 66, y: 359, width: width - 254, height: 30)
        progress.alignment = .right
        progress.frame = NSRect(x: inset + width - 180, y: 362, width: 180, height: 20)
        WorkspaceStyle.help(progress, "勾选自己已核对的步骤。进度只保存在这台 Mac 上。")
        introduction.frame = NSRect(x: inset + 66, y: 335, width: width - 66, height: 20)
        [emblem, heading, introduction, progress].forEach(root.addSubview)

        let group = WorkspaceStyle.card()
        let rowHeight: CGFloat = 82
        group.frame = NSRect(x: inset, y: 72, width: width, height: rowHeight * CGFloat(Self.pages[0].steps.count))
        root.addSubview(group)
        for index in Self.pages[0].steps.indices {
            let y = group.frame.maxY - CGFloat(index + 1) * rowHeight
            let number = NSImageView(frame: NSRect(x: inset + 16, y: y + 27, width: 28, height: 28))
            number.image = WorkspaceStyle.icon("\(index + 1).circle", WorkspaceStyle.accent, size: 23)
            number.setAccessibilityElement(false)
            let title = WorkspaceStyle.text("", 14, .semibold)
            let textWidth = width - 196
            title.frame = NSRect(x: inset + 56, y: y + 49, width: textWidth - 98, height: 21)
            let check = WorkspaceCheckbox(checkboxWithTitle: "标记完成", target: self, action: #selector(markStep))
            check.frame = NSRect(x: title.frame.maxX + 8, y: y + 48, width: 90, height: 23)
            check.tag = index
            WorkspaceStyle.help(check, "手动记录或取消这一步的完成标记。打开其他窗口不会自动完成步骤。")
            let detail = NSTextField(wrappingLabelWithString: "")
            detail.font = .systemFont(ofSize: 13)
            detail.textColor = .secondaryLabelColor
            detail.frame = NSRect(x: title.frame.minX, y: y + 9, width: textWidth, height: 37)
            let action = WorkspaceButton("", kind: .secondary, target: self, action: #selector(navigate))
            let actionY = y + (rowHeight - WorkspaceStyle.actionHeight) / 2
            action.frame = NSRect(x: group.frame.maxX - 122, y: actionY, width: 108, height: WorkspaceStyle.actionHeight)
            action.tag = index
            [number, title, detail, check, action].forEach(root.addSubview)
            rows.append((title, detail, check, action))
            if index > 0 {
                let line = NSBox(frame: NSRect(x: title.frame.minX, y: y + rowHeight, width: width - 72, height: 1))
                line.boxType = .separator
                root.addSubview(line)
            }
        }

        WorkspaceStyle.configure(topics)
        topics.controlSize = .large
        topics.target = self
        topics.action = #selector(jump)
        topics.setAccessibilityLabel("新手引导主题")
        WorkspaceStyle.help(topics, "选择想了解的用法。查看引导不会连接设备或更改权限。")
        for (index, page) in Self.pages.enumerated() {
            topics.setToolTip("查看「\(page.title)」的说明。", forSegment: index)
        }
        topics.frame = NSRect(x: inset, y: 18, width: width - 100, height: 36)
        root.addSubview(topics)
        skip.target = self
        skip.action = #selector(finish)
        skip.frame = NSRect(x: group.frame.maxX - 76, y: topics.frame.midY - WorkspaceStyle.actionHeight / 2,
                            width: 76, height: WorkspaceStyle.actionHeight)
        skip.keyEquivalent = "\u{1b}"
        WorkspaceStyle.help(skip, "关闭引导。以后可以从「帮助 → 新手引导」重看。")
        root.addSubview(skip)
    }

    private func showPage(_ index: Int) {
        guard Self.pages.indices.contains(index) else { return }
        let page = Self.pages[index]
        topics.selectedSegment = index
        heading.stringValue = page.title
        introduction.stringValue = page.intro
        for (row, step) in zip(rows, page.steps) {
            row.title.stringValue = step.title
            row.title.setAccessibilityLabel("第\(row.action.tag + 1)步，\(step.title)")
            row.detail.stringValue = step.detail
            row.action.isHidden = step.destination == nil
            let edge = row.action.isHidden ? row.action.frame.maxX : row.action.frame.minX - 18
            row.detail.frame.size.width = edge - row.detail.frame.minX
            if let destination = step.destination {
                row.action.rename(destination.title)
                WorkspaceStyle.help(row.action, destination.help)
            }
        }
        updateProgress(page)
        if window?.isKeyWindow == true { NSAccessibility.post(element: heading, notification: .valueChanged) }
    }

    private func updateProgress(_ page: Page) {
        var count = 0
        for (index, row) in rows.enumerated() {
            let done = completed.contains("\(page.id).\(index)")
            row.check.state = done ? .on : .off
            row.check.title = done ? "已完成" : "标记完成"
            row.check.setAccessibilityLabel("第\(index + 1)步，\(row.title.stringValue)，\(row.check.title)")
            if done { count += 1 }
        }
        progress.stringValue = "手动核对 · 已完成 \(count)/\(rows.count)"
        progress.textColor = count == rows.count ? WorkspaceStyle.positive : .secondaryLabelColor
        skip.rename(count == rows.count ? "完成" : "跳过")
    }

    @objc private func markStep(_ sender: NSButton) {
        let page = Self.pages[topics.selectedSegment]
        let key = "\(page.id).\(sender.tag)"
        if sender.state == .on { completed.insert(key) } else { completed.remove(key) }
        defaults?.set(completed.sorted(), forKey: Self.checklistKey)
        updateProgress(page)
        NSAccessibility.post(element: progress, notification: .valueChanged)
    }

    @objc private func jump() { showPage(topics.selectedSegment) }

    @objc private func navigate(_ sender: NSButton) {
        guard Self.pages.indices.contains(topics.selectedSegment),
              let destination = Self.pages[topics.selectedSegment].steps[sender.tag].destination else { return }
        // Closing releases the app's reference to this window controller.
        let navigate = onNavigate
        close()
        navigate?(destination)
    }

    @objc private func finish() { close() }
    override func cancelOperation(_ sender: Any?) { finish() }

    func windowWillClose(_ notification: Notification) {
        let completion = onClose
        onClose = nil
        onNavigate = nil
        completion?()
    }
}
