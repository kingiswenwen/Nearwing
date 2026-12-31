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
        case server, host, connect, shareByAddress, direct, permissions, devices, files

        var title: String {
            switch self {
            case .server: "设置服务器"
            case .host: "被控设置"
            case .connect: "输入设备 ID"
            case .shareByAddress: "设置直连共享"
            case .direct: "填写对方地址"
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
            case .shareByAddress: "在新直连窗口选中「允许连接本机」。不会自动共享，已打开的窗口保留原有输入。"
            case .direct: "在新直连窗口选中「连接另一台 Mac」。不会自动连接，已打开的窗口保留原有输入。"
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
        let diagram: (direction: GuideDiagram.Direction, left: String, right: String)
        let steps: [(title: String, detail: String, destination: Destination?)]
    }

    private static let pages = [
        Page(id: "id", topic: "设备 ID", title: "用设备 ID 连接",
             intro: "两台 Mac 可以在不同的网络中",
             diagram: (.toViewer, "number", "display"),
             steps: [
                ("两台 Mac · 使用同一台服务器",
                 "在「设置 → 服务器」导入同一份可信配置。\n向管理员核对公钥指纹，一致后保存。", .server),
                ("共享屏幕的 Mac · 获取本机 ID",
                 "在「被控设置」读取身份，选「每次询问」和要共享的屏幕。\n点「开始被控」，把本机 ID 告诉对方。", .host),
                ("手边的 Mac · 用对方的 ID 连接",
                 "输入 ID，点「连接」，选「仅查看」。\n对方核对请求，也点「仅查看」后，你就能看到远程桌面。", .connect),
             ]),
        Page(id: "address", topic: "按地址直连", title: "发送地址和校验码",
             intro: "适合同一局域网或虚拟网络，无需 ID 服务器",
             diagram: (.toViewer, "network", "link"),
             steps: [
                ("共享屏幕的 Mac · 开启直连验证",
                 "按 ⌘J 选「允许连接本机」，核对本机地址和端口。\n保留「仅发测试图」，设置独立密码并开启验证。", .shareByAddress),
                ("共享屏幕的 Mac · 发送连接信息",
                 "点「复制私网连接信息」，通过可信渠道交给对方。\n密码请另行告知，切勿使用 Mac 开机密码。", nil),
                ("手边的 Mac · 核对后连接",
                 "粘贴信息，核对地址、端口和校验码，验证后输入密码。\n看桌面时，请对方停止直连，取消「仅发测试图」再选屏。", .direct),
             ]),
        Page(id: "permissions", topic: "办公权限", title: "请求键鼠控制",
             intro: "对方同意后，才能操作远程桌面",
             diagram: (.toHost, "lock.open", "keyboard"),
             steps: [
                ("手边的 Mac · 选「日常办公」并保存",
                 "可请求键鼠、手动收发剪贴板文本和单文件传输。\n「完整控制」还会开启自动同步文本和系统声音请求。", .permissions),
                ("共享屏幕的 Mac · 允许键鼠",
                 "在被控设置里允许键鼠和文本收发，并核对系统权限。\n双方都开自动同步时，新复制的文字会覆盖对方的剪贴板。", .host),
                ("手边的 Mac · 请求控制",
                 "连接时点「请求控制」，看到画面后点「启用键鼠」。\n按 ⌃⌥Esc 暂停操作。对方可随时点「立即断开」。", .connect),
             ]),
        Page(id: "pairing", topic: "设备配对", title: "发送配对公钥",
             intro: "只给信任的常用设备开通免密访问",
             diagram: (.toHost, "checkmark.shield", "key.fill"),
             steps: [
                ("共享屏幕的 Mac · 准备无人值守",
                 "读取身份，选「无人值守」并设置独立访问密码。\n开始一次被控，再点「停止被控」。", .host),
                ("手边的 Mac · 显示配对公钥",
                 "点「添加设备」收藏对方 ID，再从管理菜单\n选「配对这台 Mac → 显示配对公钥」，把公钥交给对方。", .devices),
                ("共享屏幕的 Mac · 核对指纹",
                 "在「无人值守 → 添加可信设备」粘贴公钥。\n两端指纹一致再确认并重新开始被控。撤销信任前须先停止被控。", .host),
             ]),
        Page(id: "files", topic: "文件传输", title: "双向收发文件",
             intro: "每次传一个文件，双方确认，无需共享屏幕",
             diagram: (.both, "folder.fill", "doc.fill"),
             steps: [
                ("手边的 Mac · 允许文件传输",
                 "如果正在查看这台设备的桌面，先断开连接。\n在「访问权限」中开启「文件传输」并保存。", .permissions),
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
    private let dismiss = WorkspaceButton("关闭", kind: .secondary)
    private let diagram = GuideDiagram(frame: NSRect(x: 20, y: 75, width: 608, height: 72))
    private let hostLabel = WorkspaceStyle.text("", 13, .semibold)
    private let defaults: UserDefaults?
    private var completed: Set<String>
    private var rows: [(number: NSImageView, title: NSTextField, detail: NSTextField, check: NSButton, action: WorkspaceButton)] = []

    init(progressStore: UserDefaults? = nil) {
        defaults = progressStore
        completed = Set(progressStore?.stringArray(forKey: Self.checklistKey) ?? [])
        let frame = NSRect(x: 0, y: 0, width: 648, height: 502)
        let panel = GuideWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                                backing: .buffered, defer: true)
        panel.title = "使用指南"
        panel.titlebarAppearsTransparent = true
        panel.backgroundColor = WorkspaceStyle.canvas
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self
        let root = GuideContent(frame: frame)
        panel.contentView = root
        build(in: root)
        showPage(0)
        panel.center()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    private func build(in root: NSView) {
        let inset: CGFloat = 20
        let width = root.bounds.width - 2 * inset
        WorkspaceStyle.configure(topics)
        topics.controlSize = .large
        topics.target = self
        topics.action = #selector(jump)
        topics.setAccessibilityLabel("使用指南主题")
        WorkspaceStyle.help(topics, "选择想了解的用法。查看指南不会连接设备或更改权限。")
        for (index, page) in Self.pages.enumerated() {
            topics.setToolTip("查看「\(page.title)」的说明。", forSegment: index)
        }
        topics.frame = NSRect(x: inset, y: 34, width: width, height: 36)
        root.addSubview(topics)
        root.addSubview(diagram)
        let viewer = WorkspaceStyle.text("手边的 Mac", 13, .semibold)
        heading.font = .systemFont(ofSize: 19, weight: .semibold)
        heading.frame = NSRect(x: inset + 148, y: 81, width: width - 296, height: 28)
        introduction.frame = NSRect(x: inset + 148, y: 126, width: width - 296, height: 21)
        hostLabel.frame = NSRect(x: inset, y: 148, width: 160, height: 20)
        viewer.frame = NSRect(x: inset + width - 160, y: 148, width: 160, height: 20)
        for label in [hostLabel, heading, introduction, viewer] {
            label.alignment = .center
            root.addSubview(label)
        }

        let group = WorkspaceStyle.card()
        let rowHeight: CGFloat = 84
        group.frame = NSRect(x: inset, y: 180, width: width, height: rowHeight * CGFloat(Self.pages[0].steps.count))
        root.addSubview(group)
        for index in Self.pages[0].steps.indices {
            let y = group.frame.minY + CGFloat(index) * rowHeight
            let number = NSImageView(frame: NSRect(x: inset + 14, y: y + 27, width: 28, height: 28))
            number.setAccessibilityElement(false)
            let title = WorkspaceStyle.text("", 14, .semibold)
            let textWidth = width - 202
            title.frame = NSRect(x: inset + 52, y: y + 10, width: textWidth - 100, height: 21)
            let check = WorkspaceCheckbox(checkboxWithTitle: "标记完成", target: self, action: #selector(markStep))
            check.frame = NSRect(x: title.frame.maxX + 8, y: y + 9, width: 92, height: 23)
            check.tag = index
            WorkspaceStyle.help(check, "手动记录或取消这一步的完成标记。打开其他窗口不会自动完成步骤。")
            let detail = NSTextField(wrappingLabelWithString: "")
            detail.font = .systemFont(ofSize: 13)
            detail.textColor = .secondaryLabelColor
            detail.frame = NSRect(x: title.frame.minX, y: y + 36, width: textWidth, height: 39)
            let action = WorkspaceButton("", kind: .secondary, target: self, action: #selector(navigate))
            let actionY = y + (rowHeight - WorkspaceStyle.actionHeight) / 2
            action.frame = NSRect(x: group.frame.maxX - 136, y: actionY, width: 122, height: WorkspaceStyle.actionHeight)
            action.tag = index
            [number, title, detail, check, action].forEach(root.addSubview)
            rows.append((number, title, detail, check, action))
            if index > 0 {
                let line = NSBox(frame: NSRect(x: title.frame.minX, y: y, width: width - 68, height: 1))
                line.boxType = .separator
                root.addSubview(line)
            }
        }
        progress.frame = NSRect(x: inset + 4, y: 457, width: width - 124, height: 21)
        WorkspaceStyle.help(progress, "勾选自己已核对的步骤。每个主题的进度都只保存在这台 Mac 上。")
        root.addSubview(progress)
        dismiss.target = self
        dismiss.action = #selector(finish)
        dismiss.frame = NSRect(x: group.frame.maxX - 94, y: 447, width: 94, height: WorkspaceStyle.actionHeight)
        dismiss.keyEquivalent = "\r"
        WorkspaceStyle.help(dismiss, "关闭指南。以后可以从「帮助 → 使用指南」继续查看。")
        root.addSubview(dismiss)
        window?.defaultButtonCell = dismiss.cell as? NSButtonCell
        window?.setAccessibilityCancelButton(dismiss)
    }

    private func showPage(_ index: Int) {
        guard Self.pages.indices.contains(index) else { return }
        let page = Self.pages[index]
        topics.selectedSegment = index
        heading.stringValue = page.title
        introduction.stringValue = page.intro
        hostLabel.stringValue = page.id == "files" ? "另一台 Mac" : "共享屏幕的 Mac"
        diagram.configure(page.diagram.direction, left: page.diagram.left, right: page.diagram.right)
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
        window?.recalculateKeyViewLoop()
        if window?.isKeyWindow == true { NSAccessibility.post(element: heading, notification: .valueChanged) }
    }

    private func updateProgress(_ page: Page) {
        var count = 0
        for (index, row) in rows.enumerated() {
            let done = completed.contains("\(page.id).\(index)")
            row.number.image = WorkspaceStyle.icon(done ? "checkmark.circle" : "\(index + 1).circle",
                                                   done ? WorkspaceStyle.positive : WorkspaceStyle.actionText, size: 23)
            row.check.state = done ? .on : .off
            row.check.title = done ? "已完成" : "标记完成"
            row.check.setAccessibilityLabel("第\(index + 1)步，\(row.title.stringValue)，\(row.check.title)")
            if done { count += 1 }
        }
        progress.stringValue = "本页已完成 \(count)/\(rows.count)　进度仅保存在本机"
        progress.textColor = count == rows.count ? WorkspaceStyle.positive : .secondaryLabelColor
        dismiss.rename(count == rows.count ? "完成" : "关闭")
    }

    @objc private func markStep(_ sender: NSButton) {
        guard Self.pages.indices.contains(topics.selectedSegment), rows.indices.contains(sender.tag) else { return }
        let page = Self.pages[topics.selectedSegment]
        let key = "\(page.id).\(sender.tag)"
        if sender.state == .on { completed.insert(key) } else { completed.remove(key) }
        defaults?.set(completed.sorted(), forKey: Self.checklistKey)
        updateProgress(page)
        NSAccessibility.post(element: progress, notification: .valueChanged)
    }

    @objc private func jump() { showPage(topics.selectedSegment) }

    @objc private func navigate(_ sender: NSButton) {
        guard rows.indices.contains(sender.tag), Self.pages.indices.contains(topics.selectedSegment),
              let destination = Self.pages[topics.selectedSegment].steps[sender.tag].destination else { return }
        // Leave this nonmodal window available for the next step.
        onNavigate?(destination)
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

@MainActor private final class GuideWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) { close() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.keyCode == 53,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            cancelOperation(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor private final class GuideContent: NSView {
    override var isFlipped: Bool { true }
}
