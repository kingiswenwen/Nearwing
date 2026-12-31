import AppKit

/// Each diagram describes the same two roles, regardless of which Mac opened Help.
@MainActor final class ConnectionHelp: NSView {
    private enum Topic: Int, CaseIterable {
        case id, direct, pairing

        var title: String {
            switch self {
            case .id: "设备 ID"
            case .direct: "按地址直连"
            case .pairing: "设备配对"
            }
        }
    }

    enum Destination {
        case host, connect, shareByAddress, direct, devices

        var title: String {
            switch self {
            case .host: "被控设置"
            case .connect: "输入设备 ID"
            case .shareByAddress: "设置直连共享"
            case .direct: "填写对方地址"
            case .devices: "我的设备"
            }
        }

        var help: String {
            switch self {
            case .host: WelcomeGuide.Destination.host.help
            case .connect: "在远程桌面填写对方的 ID。首次使用请先设置服务器。"
            case .shareByAddress: "打开「允许连接本机」，不会自动共享。已有直连窗口时保留原来的输入。"
            case .direct: "打开「连接另一台 Mac」，不会自动连接。已有直连窗口时保留原来的输入。"
            case .devices: WelcomeGuide.Destination.devices.help
            }
        }
    }

    private weak var alert: WorkspaceAlert?
    private let picker = NSSegmentedControl(labels: Topic.allCases.map(\.title), trackingMode: .selectOne,
                                            target: nil, action: nil)
    private let intro = WorkspaceStyle.text("", 13)
    private let diagram = ConnectionDiagram()
    private let left = NSTextField(wrappingLabelWithString: "")
    private let right = NSTextField(wrappingLabelWithString: "")
    private let note = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    private var sharing: Destination = .host
    private var viewing: Destination = .connect
    override var isFlipped: Bool { true }

    init(in alert: WorkspaceAlert) {
        self.alert = alert
        super.init(frame: NSRect(x: 0, y: 0, width: 568, height: 302))
        WorkspaceStyle.help(alert.addButton(withTitle: "完成"), "关闭帮助，回到原来的窗口。")
        alert.addButton(withTitle: viewing.title)
        alert.addButton(withTitle: sharing.title)
        WorkspaceStyle.configure(picker)
        picker.controlSize = .large
        picker.setAccessibilityLabel("连接方式与配对")
        picker.target = self
        picker.action = #selector(changeTopic)
        picker.selectedSegment = 0
        picker.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 36)
        addSubview(picker)

        func center(_ label: NSTextField, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) {
            label.alignment = .center
            label.frame = NSRect(x: x, y: y, width: width, height: height)
            addSubview(label)
        }
        center(intro, 0, 46, bounds.width, 21)
        let card = WorkspaceStyle.card()
        card.frame = NSRect(x: 0, y: 78, width: bounds.width, height: 190)
        addSubview(card)
        diagram.frame = NSRect(x: 0, y: 78, width: bounds.width, height: 84)
        addSubview(diagram)
        for (x, role, instructions) in [(0.0, "共享屏幕的 Mac", left), (284.0, "查看画面的 Mac", right)] {
            center(WorkspaceStyle.text(role, 15, .semibold), x, 163, 284, 23)
            center(instructions, x + 6, 191, 272, 64)
        }
        center(note, 0, 281, bounds.width, 20)
        changeTopic()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func destination(for response: NSApplication.ModalResponse) -> Destination? {
        switch response {
        case .alertSecondButtonReturn: viewing
        case .alertThirdButtonReturn: sharing
        default: nil
        }
    }

    @objc private func changeTopic() {
        guard let topic = Topic(rawValue: picker.selectedSegment) else { return }
        switch topic {
        case .id:
            intro.stringValue = "先在两台 Mac 的「服务器」设置中保存相同的服务器地址和公钥。"
            diagram.configure("设备 ID", symbol: "number")
            left.stringValue = "在「被控设置」读取身份，选「每次询问」。\n选好屏幕，点「开始被控」，\n把本机 ID 告诉对方，核对来访请求。"
            right.stringValue = "在「远程桌面」输入对方的 ID，\n点「连接」，首次选「仅查看」。\n等对方同意后就能看到画面。"
            note.stringValue = "共享方可以随时断开。操作远程桌面时，按 ⌃⌥Esc 可暂停键鼠控制。"
            (sharing, viewing) = (.host, .connect)
        case .direct:
            intro.stringValue = "两台 Mac 在同一局域网或虚拟网络内能互相访问时，无需设置 ID 服务器。"
            diagram.configure("地址和校验码", symbol: "network")
            left.stringValue = "选「允许连接本机」，设置独立密码。\n保留「仅发测试图」，开启直连验证。\n把私网连接信息和密码分开发给对方。"
            right.stringValue = "选「连接另一台 Mac」，粘贴连接信息。\n核对地址、端口和校验码，再点\n「验证主机并连接」，验证后输入密码。"
            note.stringValue = "看到测试图后，共享方先停止直连，取消「仅发测试图」，选屏共享后再发送新信息。"
            (sharing, viewing) = (.shareByAddress, .direct)
        case .pairing:
            intro.stringValue = "只给信任的常用设备开通免密访问。临时帮忙时，选择「每次询问」即可。"
            diagram.configure("配对公钥", symbol: "key.fill", reverse: true)
            left.stringValue = "在「被控设置」选「无人值守」，\n设置独立密码，开启被控后再停止。\n点「添加可信设备」，粘贴对方的公钥。"
            right.stringValue = "在「我的设备」收藏对方的 ID。\n从「管理」选「配对这台 Mac」，\n点「显示配对公钥」，把公钥交给对方。"
            note.stringValue = "两台 Mac 显示的指纹一致后，共享方再确认添加并重新开始被控。"
            (sharing, viewing) = (.host, .devices)
        }
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineSpacing = 3
        for field in [left, right] {
            field.attributedStringValue = NSAttributedString(string: field.stringValue, attributes: [
                .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
            ])
        }
        guard let alert else { return }
        for (button, destination) in zip(alert.buttons.dropFirst(), [viewing, sharing]) {
            (button as? WorkspaceButton)?.rename(destination.title)
            WorkspaceStyle.help(button, destination.help)
        }
        if window != nil { alert.layout() }
    }
}

@MainActor private final class ConnectionDiagram: NSView {
    private let caption = WorkspaceStyle.text("", 12, .medium, WorkspaceStyle.actionText)
    private let glyph = NSImageView()
    private let arrow = NSImageView()
    private var reverse = false
    override var isFlipped: Bool { true }

    func configure(_ title: String, symbol: String, reverse: Bool = false) {
        self.reverse = reverse
        caption.stringValue = title
        caption.alignment = .center
        caption.frame = NSRect(x: 211, y: 22, width: 146, height: 19)
        glyph.image = WorkspaceStyle.icon(symbol, .white, size: 17)
        glyph.frame = NSRect(x: reverse ? 413 : 130, y: 26, width: 24, height: 22)
        arrow.image = WorkspaceStyle.icon(reverse ? "chevron.left" : "chevron.right",
                                           WorkspaceStyle.actionText, size: 12, weight: .bold)
        arrow.frame = NSRect(x: reverse ? 192 : 362, y: 44, width: 14, height: 16)
        for view in [caption, glyph, arrow] where view.superview == nil { addSubview(view) }
        glyph.setAccessibilityElement(false)
        arrow.setAccessibilityElement(false)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let rim = WorkspaceStyle.adaptive(0x42556D, 0xB8CBDE)
        let base = WorkspaceStyle.adaptive(0x8DA3BC, 0x8197AA)
        let link = WorkspaceStyle.actionText
        for x in stride(from: 209, through: 359, by: 10) {
            WorkspaceStyle.box(NSRect(x: x, y: 50, width: 4, height: 4), 2, link.withAlphaComponent(0.65))
        }
        func display(_ rect: NSRect, _ top: Int, _ bottom: Int) {
            WorkspaceStyle.box(rect, 6, rim)
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 2, dy: 2), xRadius: 4, yRadius: 4)
            NSGradient(starting: WorkspaceStyle.ink(top), ending: WorkspaceStyle.ink(bottom))?.draw(in: path, angle: 55)
        }
        WorkspaceStyle.box(NSRect(x: 133, y: 61, width: 18, height: 11), 2, base)
        WorkspaceStyle.box(NSRect(x: 124, y: 71, width: 36, height: 3), 1.5, rim)
        display(NSRect(x: 102, y: 12, width: 80, height: 51), 0x26B6CA, 0x1164A3)
        display(NSRect(x: 387, y: 17, width: 78, height: 50), 0x499FFC, 0x4149B8)
        WorkspaceStyle.box(NSRect(x: 379, y: 65, width: 94, height: 5), 2.5, base)
        WorkspaceStyle.box(NSRect(x: 415, y: 65, width: 22, height: 2), 1, rim)
        let remote = NSRect(x: reverse ? 126 : 409, y: reverse ? 27 : 31, width: 33, height: 21)
        WorkspaceStyle.box(remote, 3, .white.withAlphaComponent(0.78))
        WorkspaceStyle.box(remote.insetBy(dx: 2, dy: 2), 2, WorkspaceStyle.ink(reverse ? 0x3264CA : 0x1198AC))
    }
}
