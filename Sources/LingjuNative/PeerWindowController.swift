import AppKit

/// A direct route lasts only for this explicit opening. These controls never
/// overwrite server settings, bookmarks, login items or a prior host grant.
@MainActor
final class PeerWindowController: NSWindowController, NSWindowDelegate {
    private let host: HostCoordinator
    private let interfaces: (PeerFamily) -> [PeerEndpoint.Interface]
    private let displays: @MainActor () -> [HostDisplay]
    private var choices = [PeerEndpoint.Interface]()
    private var screens = [HostDisplay]()
    private var work: Task<Void, Never>?
    private var opened = false
    private let direction = NSSegmentedControl(
        labels: ["连接另一台 Mac", "允许连接本机"],
        trackingMode: .selectOne, target: nil, action: nil)
    private let network = NSSegmentedControl(
        labels: ["局域网 / 虚拟组网", "公网 / 其他地址"], trackingMode: .selectOne,
        target: nil, action: nil)
    private let reload = NSButton(title: "刷新", target: nil, action: nil)
    private let copyInvite = NSButton(title: "复制私网连接信息", target: nil, action: nil)
    private let pasteInvite = NSButton(title: "粘贴私网连接信息", target: nil, action: nil)
    private let familyChoice = NSSegmentedControl(
        labels: ["IPv6", "IPv4"], trackingMode: .selectOne,
        target: nil, action: nil)
    private let address = NSTextField()
    private let targetPort = NSTextField()
    private let localPort = NSTextField()
    private let localAddress = NSPopUpButton()
    private let choosePort = NSButton(title: "随机", target: nil, action: nil)
    private let targetPin = NSTextField()
    private let pass = NSSecureTextField()
    private let confirmation = NSSecureTextField()
    private let test = NSButton(checkboxWithTitle: "仅发测试图", target: nil, action: nil)
    private let minutes = NSPopUpButton()
    private let screen = NSPopUpButton()
    private let resolution = NSPopUpButton()
    private let allow = NSButton(checkboxWithTitle: "允许此次键鼠控制", target: nil, action: nil)
    private let control = NSButton(checkboxWithTitle: "请求键鼠控制", target: nil, action: nil)
    private let disclosure = NSButton(title: "系统权限…", target: nil, action: nil)
    private let key = NSTextField(labelWithString: "开启后生成")
    private let copy = NSButton(title: "复制", target: nil, action: nil)
    private let primary = WorkspaceButton("连接", kind: .primary)
    private let cancel = NSButton(title: "关闭", target: nil, action: nil)
    private let status = NSTextField(wrappingLabelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    private let statusIcon = NSImageView()
    private let testHint = WorkspaceStyle.text("初次推荐。到时自动停止。", 12, .regular, .secondaryLabelColor)
    private let inputHint = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    private var serverViews = [NSView]()
    private var viewerViews = [NSView]()
    var onClose: (() -> Void)?
    var connect: ((ViewerRequest, ClientSettings) throws -> Void)?

    var privateOnly: Bool { network.selectedSegment == 0 }
    var hosting: Bool { direction.selectedSegment == 1 }
    var onlyPattern: Bool { test.state == .on }
    var chosenFamily: PeerFamily { familyChoice.selectedSegment == 0 ? .ipv6 : .ipv4 }
    var pinVisible: Bool { copy.isEnabled && hosting }
    var canAct: Bool { primary.isEnabled }
    var allowsInput: Bool { allow.isEnabled && allow.state == .on && !onlyPattern }
    var statusText: String { status.stringValue }

    init(
        host: HostCoordinator,
        interfaces: @escaping (PeerFamily) -> [PeerEndpoint.Interface] = PeerEndpoint.interfaces,
        displays: @escaping @MainActor () -> [HostDisplay] = HostDisplay.available
    ) throws {
        self.host = host
        self.interfaces = interfaces
        self.displays = displays
        let defaults = try PeerPreferences.defaults()
        let frame = NSRect(x: 0, y: 0, width: 704, height: 624)
        let window = NSWindow(
            contentRect: frame, styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: true)
        window.title = "按地址连接 · " + Identity.buildLabel
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.isReleasedWhenClosed = false
        window.backgroundColor = WorkspaceStyle.canvas
        super.init(window: window)
        window.delegate = self
        window.center()
        configure(defaults)
        selectHost(host.listener != nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    private func configure(_ settings: PeerPreferences) {
        guard let root = window?.contentView else { return }
        func place(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, host: Bool? = nil) {
            view.frame = NSRect(x: x, y: y, width: w, height: h)
            root.addSubview(view)
            if host == true { serverViews.append(view) }
            if host == false { viewerViews.append(view) }
        }
        func input(_ field: NSTextField, x: CGFloat, centerY: CGFloat, width: CGFloat, host: Bool) {
            let height = field.intrinsicContentSize.height
            place(field, x, centerY - height / 2, width, height, host: host)
        }

        // Keep the two directions in the same positions. Switching sides never
        // moves the network, port or address away from the user's point of focus.
        func row(_ title: String, _ center: CGFloat, host: Bool? = nil) {
            place(WorkspaceStyle.text(title, 13, .medium), 40, center - 10, 90, 20, host: host)
        }
        func separator(_ y: CGFloat, host: Bool? = nil) {
            let line = NSBox()
            line.boxType = .separator
            place(line, 40, y, 624, 1, host: host)
        }
        let icon = NSImageView()
        icon.image = WorkspaceStyle.icon("network", .controlAccentColor, size: 25)
        icon.setAccessibilityElement(false)
        place(icon, 24, 569, 34, 32)
        place(WorkspaceStyle.text("按地址连接", 22, .semibold), 66, 569, 212, 32)
        place(WorkspaceStyle.text("用 IP 或域名连接，无需设置 ID 服务器。", 12, .regular, .secondaryLabelColor),
              26, 543, 292, 20)
        direction.controlSize = .large
        direction.segmentDistribution = .fillEqually
        direction.target = self
        direction.action = #selector(changeDirection)
        direction.setAccessibilityLabel("直连方向")
        WorkspaceStyle.help(direction, "想看别人的屏幕就选「连接另一台 Mac」。要让别人访问这里，选「允许连接本机」。切换会清空密码。")
        direction.setToolTip("向对方发起访问请求，本机不会开放共享。", forSegment: 0)
        direction.setToolTip("设定允许对方访问的内容。点下方开启按钮后才会开始接听。", forSegment: 1)
        place(direction, 322, 553, 362, 42)

        place(WorkspaceStyle.card(), 24, 374, 656, 150)
        separator(474)
        separator(424)
        row("网络方式", 499)
        network.setAccessibilityLabel("网络方式")
        network.selectedSegment = settings.privateOnly ? 0 : 1
        network.segmentDistribution = .fillEqually
        network.target = self
        network.action = #selector(changeNetwork)
        WorkspaceStyle.help(network, "两台 Mac 在同一内网时，推荐左边的私网方式。切换网络会清空对方的连接信息和本次密码。")
        network.setToolTip("推荐。只接受局域网或虚拟组网内的地址。", forSegment: 0)
        network.setToolTip("允许填写公网地址。先确认对方的地址和端口能从外网访问。", forSegment: 1)
        place(network, 136, 483, 532, 32)
        familyChoice.selectedSegment = settings.family == .ipv6 ? 0 : 1
        familyChoice.target = self
        familyChoice.action = #selector(changeFamily)
        familyChoice.segmentDistribution = .fillEqually
        familyChoice.setAccessibilityLabel("地址类型")
        WorkspaceStyle.help(familyChoice, "两端要选同一种地址。一般用 IPv4，地址里有冒号时选 IPv6。")
        familyChoice.setToolTip("对方给的 IP 含冒号时选这里，两端都需要支持 IPv6。", forSegment: 0)
        familyChoice.setToolTip("地址是四组数字、用点分开时选这里。一般内网推荐 IPv4。", forSegment: 1)
        row("地址类型", 449)
        place(familyChoice, 136, 433, 180, 32)
        place(WorkspaceStyle.text("TCP 端口", 13, .medium), 362, 439, 76, 20)
        for field in [targetPort, localPort] {
            field.placeholderString = "端口号"
            field.setAccessibilityLabel("TCP 端口")
            field.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        }
        targetPort.stringValue = settings.remotePort
        localPort.stringValue = settings.localPort
        WorkspaceStyle.help(targetPort, "必填。输入对方告诉你的连接端口，范围 1–65535。粘贴私网信息会自动填写。")
        WorkspaceStyle.help(localPort, "必填。本机只在这个端口接听。可填 1024–65535，推荐点「随机」后把结果告知对方。")
        WorkspaceStyle.help(choosePort, "随机填入一个端口。只改这一栏，不会开始共享或改路由器。")
        input(targetPort, x: 446, centerY: 449, width: 218, host: false)
        input(localPort, x: 446, centerY: 449, width: 131, host: true)
        place(choosePort, 583, 433, 85, 32, host: true)
        choosePort.target = self
        choosePort.action = #selector(randomPort)

        row("对方地址", 399, host: false)
        address.placeholderString = "对方 Mac 的 IP 地址、主机名或 DDNS 域名"
        address.stringValue = settings.address
        address.setAccessibilityLabel("对方域名或地址")
        WorkspaceStyle.help(address, "必填。向对方索取这台 Mac 的地址，端口另填。也可以粘贴整条私网连接信息。")
        input(address, x: 140, centerY: 399, width: 524, host: false)
        row("本机网卡", 399, host: true)
        localAddress.setAccessibilityLabel("本机监听地址")
        localAddress.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        localAddress.target = self
        localAddress.action = #selector(changeBinding)
        WorkspaceStyle.help(localAddress, "必选。只接听发往这里的连接。选两台 Mac 都加入的网络，换网后请刷新。")
        place(localAddress, 136, 383, 445, 32, host: true)
        reload.target = self
        reload.action = #selector(changeFamily)
        reload.setAccessibilityLabel("刷新网卡地址")
        WorkspaceStyle.help(reload, "重新读取这台 Mac 可用的地址。换了网络或找不到网卡时再点，不会开启共享。")
        place(reload, 583, 383, 85, 32, host: true)

        place(WorkspaceStyle.card(), 24, 154, 656, 204)
        place(WorkspaceStyle.text("核对连接信息", 15, .semibold), 40, 311, 248, 24, host: false)
        pasteInvite.target = self
        pasteInvite.action = #selector(pasteInvitation)
        pasteInvite.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)
        pasteInvite.imagePosition = .imageLeading
        WorkspaceStyle.help(pasteInvite, "用剪贴板里的连接信息填写地址、端口和校验码。不会自动连接，键鼠请求会取消。")
        place(pasteInvite, 474, 308, 194, 32, host: false)
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: 13)
        place(note, 40, 257, 624, 44, host: false)
        row("主机校验码", 234, host: false)
        targetPin.setAccessibilityLabel("主机校验码")
        targetPin.placeholderString = "粘贴对方 Mac 本次生成的 NW1 校验码"
        targetPin.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        WorkspaceStyle.help(targetPin, "必填。用于确认连到的是对方那台 Mac。请和对方单独核对，密码要等校验通过后再输。")
        input(targetPin, x: 140, centerY: 234, width: 524, host: false)
        separator(204, host: false)
        place(control, 40, 165, 276, 28, host: false)
        place(WorkspaceStyle.text("需要点击或打字时，请求键鼠控制。", 12, .regular, .secondaryLabelColor),
              322, 169, 342, 20, host: false)
        WorkspaceStyle.help(control, "勾选后会申请用键盘和鼠标操作对方的 Mac，须双方允许。灰色时先在设置的「访问权限」中开启键盘与鼠标。")

        for y: CGFloat in [307, 256, 205] { separator(y, host: true) }
        row("共享范围", 332, host: true)
        test.state = settings.testOnly ? .on : .off
        test.target = self
        test.action = #selector(modeChanged)
        WorkspaceStyle.help(test, "首次连接建议勾选。只发测试图，不读取屏幕也不接收键鼠。取消后，开启共享会让通过验证的对方看到所选屏幕。")
        place(test, 140, 318, 126, 28, host: true)
        place(testHint, 284, 322, 186, 20, host: true)
        for n in 1...10 {
            minutes.addItem(withTitle: "最多 \(n) 分钟")
            minutes.lastItem?.toolTip = "开启测试 \(n) 分钟后自动停止，也可以随时手动停止。"
        }
        minutes.selectItem(at: settings.testMinutes - 1)
        minutes.setAccessibilityLabel("直连测试时限")
        WorkspaceStyle.help(minutes, "只限制测试图的接听时间，到时自动停止。一般保留默认的 5 分钟即可。")
        place(minutes, 472, 316, 196, 32, host: true)
        screen.setAccessibilityLabel("指定共享屏幕")
        resolution.setAccessibilityLabel("分辨率上限")
        WorkspaceStyle.help(screen, "共享真实桌面时必选。对方会看到这块屏幕上的内容，请先收起私人窗口。")
        WorkspaceStyle.help(resolution, "限制发给对方的画面大小。建议先用 1080p，卡顿时降到 720p。不会更改本机分辨率。")
        for kind in HostResolution.allCases {
            resolution.addItem(withTitle: kind.title)
            resolution.lastItem?.toolTip = kind == .automatic
                ? "让应用决定画面大小。" : "发送画面时使用「\(kind.title)」。分辨率越高越清晰，也越占网速。"
        }
        resolution.selectItem(withTitle: settings.resolution.title)
        place(screen, 268, 316, 199, 32, host: true)
        place(resolution, 472, 316, 196, 32, host: true)
        row("操作权限", 281, host: true)
        place(allow, 140, 267, 150, 28, host: true)
        place(inputHint, 296, 271, 226, 20, host: true)
        allow.state = settings.input ? .on : .off
        WorkspaceStyle.help(allow, "打开后，对方通过验证并获准控制时可在本机打字、点击。只在信任对方时开启。发测试图时不可用。")
        place(disclosure, 526, 265, 142, 32, host: true)
        disclosure.target = self
        disclosure.action = #selector(permissions)
        WorkspaceStyle.help(disclosure, "查看录屏和键鼠的系统权限入口。只发测试图时无需设置。决定共享真实屏幕后再按需授权。")
        row("独立密码", 230, host: true)
        pass.placeholderString = "16–128 位，至少 8 种不同字符"
        confirmation.placeholderString = "再输一次，切勿使用开机密码"
        pass.setAccessibilityLabel("本次独立访问密码")
        confirmation.setAccessibilityLabel("确认本次独立访问密码")
        WorkspaceStyle.help(pass, "必填。为本次直连新设一个密码，和校验码分开告知对方。不要使用 Mac 开机密码。")
        WorkspaceStyle.help(confirmation, "必填。请再输入一次左侧的独立密码。两次完全一致才能继续。")
        input(pass, x: 140, centerY: 230, width: 256, host: true)
        input(confirmation, x: 408, centerY: 230, width: 256, host: true)
        row("本次校验码", 179, host: true)
        key.isSelectable = true
        key.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        WorkspaceStyle.help(key, "本次身份标记。对方要用它核对这台 Mac，停止直连后失效。")
        place(key, 140, 169, 434, 20, host: true)
        place(copy, 583, 163, 85, 32, host: true)
        copy.target = self
        copy.action = #selector(copyCode)
        WorkspaceStyle.help(copy, "只复制本次校验码。把它发给对方核对，密码请分开告知。")

        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        statusIcon.setAccessibilityElement(false)
        place(statusIcon, 27, 118, 20, 20)
        place(status, 55, 70, 625, 66)
        cancel.target = self
        cancel.action = #selector(dismiss)
        cancel.keyEquivalent = "\u{1b}"
        place(cancel, 20, 15, 102, 40)
        copyInvite.target = self
        copyInvite.action = #selector(copyInvitation)
        copyInvite.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copyInvite.imagePosition = .imageLeading
        WorkspaceStyle.help(copyInvite, "把私网地址、端口和校验码一起复制到剪贴板，不含密码。只发给信任的人，密码另行告知。")
        place(copyInvite, 284, 15, 206, 40, host: true)
        for button in [cancel, copyInvite, primary] { button.controlSize = .large }
        primary.target = self
        primary.action = #selector(act)
        place(primary, 494, 15, 190, 40)
    }

    func selectHost(_ value: Bool) {
        direction.selectedSegment = value ? 1 : 0
        changeDirection()
    }
    @objc private func changeDirection() {
        pass.stringValue = ""
        confirmation.stringValue = ""
        control.state = .off
        allow.state = .off
        for v in viewerViews { v.isHidden = hosting }
        for v in serverViews { v.isHidden = !hosting }
        changeFamily()
    }
    @objc private func changeNetwork() {
        control.state = .off
        allow.state = .off
        pass.stringValue = ""
        confirmation.stringValue = ""
        targetPin.stringValue = ""
        address.stringValue = ""
        targetPort.stringValue = ""
        changeFamily()
    }

    @objc private func changeBinding() {
        if host.listener == nil { opened = false }
        refresh()
    }
    @objc private func changeFamily() {
        if host.listener == nil { opened = false }
        if hosting {
            let index = localAddress.indexOfSelectedItem
            let selected = choices.indices.contains(index) ? choices[index] : nil
            choices = interfaces(chosenFamily)
            if privateOnly {
                choices = choices.filter { $0.scope != nil }.sorted {
                    (!$0.virtual ? 1 : 0, $0.rank, $0.name, $0.address)
                        < (!$1.virtual ? 1 : 0, $1.rank, $1.name, $1.address)
                }
            }
            localAddress.removeAllItems()
            for row in choices {
                localAddress.addItem(withTitle: row.title)
                localAddress.lastItem?.toolTip = row.virtual
                    ? "通过虚拟网络接听，双方需要加入同一网络。" : "只在这个网卡地址接听，请选择对方能访问的地址。"
            }
            if let selected, let position = choices.firstIndex(of: selected) {
                localAddress.selectItem(at: position)
            }
            if choices.isEmpty {
                localAddress.addItem(withTitle: "当前没有可用的 \(chosenFamily.label) 地址")
                localAddress.lastItem?.toolTip = "接入网络后点「刷新」，或改选另一种地址类型。"
            }
        }
        modeChanged()
    }
    @objc private func modeChanged() {
        if onlyPattern { allow.state = .off }
        if hosting && !onlyPattern && host.listener == nil {
            screens = displays()
            screen.removeAllItems()
            for item in screens {
                screen.addItem(withTitle: item.name)
                screen.lastItem?.toolTip = "选择后只共享「\(item.name)」。"
            }
        }
        refresh()
    }

    func refresh() {
        let active = host.listener != nil
        let busy = work != nil || host.busy
        direction.isEnabled = !active && !busy
        for item: NSControl in [
            network, familyChoice, localAddress, reload, localPort, choosePort, test, pass, confirmation,
            minutes, screen, resolution,
        ] { item.isEnabled = !busy && !active }
        allow.isEnabled = !busy && !active && !onlyPattern
        disclosure.isEnabled = allow.isEnabled
        minutes.isHidden = !hosting || !onlyPattern
        testHint.isHidden = minutes.isHidden
        inputHint.stringValue = onlyPattern ? "发测试图时不能控制本机。" : "勾选后对方可在获准时操作本机。"
        screen.isHidden = !hosting || onlyPattern
        resolution.isHidden = screen.isHidden
        let keyboard = (try? host.storage.store.load().access.input) == true
        control.isEnabled = keyboard
        if !keyboard { control.state = .off }
        control.title = keyboard ? "请求键鼠控制" : "请求键鼠控制（先在设置中开启）"
        key.stringValue = host.registered ? (host.peerID?.code ?? "开启后生成") : "开启后生成"
        copy.isEnabled = active && host.registered
        copyInvite.isHidden = !hosting || !privateOnly
        copyInvite.isEnabled = copy.isEnabled && host.listener?.privateOnly == true
        pasteInvite.isHidden = hosting || !privateOnly
        note.stringValue = privateOnly
            ? "请先让两台 Mac 加入同一局域网或虚拟网络。向对方索取「私网连接信息」，粘贴后核对即可。也可以分开填写地址、端口和校验码。"
            : "填写被控 Mac 的 DDNS 或 IP。请通过可信渠道核对主机校验码。公网入站需要网络允许访问该端口。"
        primary.isEnabled = !hosting || active || (!busy && !host.enabled && !choices.isEmpty)
        primary.rename(hosting ? (active ? "停止直连" : (onlyPattern ? "开启直连验证" : "开启屏幕共享")) : "验证主机并连接")
        primary.bezelColor = hosting && active ? .systemRed : .controlAccentColor
        WorkspaceStyle.help(cancel, hosting
            ? "关闭窗口并停止本次直连。校验码会失效，密码会清除。"
            : "清空表单并关闭窗口，不会断开已建立的远程桌面。")
        let actionHint = active ? "立即停止本次直连，校验码随即失效。"
            : (onlyPattern ? "临时接听连接，只向验证通过的对方发送测试图。建议先用这个模式检查能否连通。"
               : "确认后开始接听。通过验证的对方可看到所选屏幕，请先检查共享范围。")
        WorkspaceStyle.help(primary, hosting ? actionHint : "核对对方的身份，验证成功并建立加密连接后再输入独立密码。")
        statusIcon.image = WorkspaceStyle.icon("info.circle", .controlAccentColor)
        status.textColor = .secondaryLabelColor
        if !hosting {
            status.stringValue = privateOnly
                ? "只连接私网地址。请通过可信渠道核对连接信息，身份验证并加密后再输入密码。"
                : "请核对 IP 版本。窗口关闭后不会记住地址、端口或主机校验码。"
        } else if active {
            opened = true
            status.textColor = host.cooldown ? WorkspaceStyle.caution : (host.registered ? WorkspaceStyle.positive : .secondaryLabelColor)
            statusIcon.image = WorkspaceStyle.icon(host.cooldown ? "pause.circle" : (host.registered ? "checkmark.circle" : "clock"),
                                                    status.textColor ?? .secondaryLabelColor)
            status.stringValue = host.status + "　" + host.detail + "\n关闭此窗口即停止监听，本次校验码随即失效。"
        } else if busy {
            status.stringValue = "正在确认本机授权…"
        } else if host.enabled {
            status.stringValue = "本机已有被控服务，请先停止再开启本次直连。"
        } else if opened, let warning = host.warning {
            fail(warning)
        } else if opened {
            status.stringValue = host.status + "　" + host.detail
        } else if choices.isEmpty {
            fail(privateOnly
                ? "当前没有可用的 \(chosenFamily.label) 私网地址。请先加入局域网或虚拟网络，再点「刷新」。"
                : "当前没有可用的 \(chosenFamily.label) 网卡地址，请核对连接。")
        } else {
            let notice = onlyPattern
                ? "仅发送生成的测试图，不读取屏幕，不接收键鼠。测试结束、超时或关闭窗口后停止监听。"
                : "通过验证的对方可查看所选屏幕。开启前需要本机所有者确认。关闭窗口后停止监听。"
            let selected = localAddress.indexOfSelectedItem
            let scope = choices.indices.contains(selected) ? choices[selected].scope : nil
            let hint = choices.indices.contains(selected) && choices[selected].virtual
                ? "虚拟网卡需两端组网互通。实际路径由组网工具决定。"
                : "请确认两端局域网互通。异地使用时，请先加入同一虚拟网络并刷新。"
            status.stringValue = notice + (privateOnly ? "\n" + hint : (scope.map { "\n" + $0.hint } ?? ""))
        }
    }

    private func fail(_ text: String) {
        status.textColor = WorkspaceStyle.danger
        statusIcon.image = WorkspaceStyle.icon("exclamationmark.triangle", WorkspaceStyle.danger)
        status.stringValue = text
    }
    @objc private func randomPort() { localPort.stringValue = String(UInt16.random(in: 49152...65535)) }
    @objc private func permissions() {
        guard hosting && !onlyPattern && !host.enabled else { return }
        let menu = NSMenu()
        let record = menu.addItem(withTitle: "屏幕录制", action: #selector(recording), keyEquivalent: "")
        record.target = self
        record.toolTip = "打开系统设置。允许后，邻翼才能向对方发送本机真实屏幕。"
        let hasAccess = host.environment.canPost()
        let request = menu.addItem(withTitle: hasAccess ? "键鼠事件已允许" : "请求键鼠权限（建议限定 App）…",
                                   action: hasAccess ? nil : #selector(accessibility), keyEquivalent: "")
        request.target = self
        request.setAccessibilityIdentifier("direct-request-input")
        request.toolTip = hasAccess ? "本机系统已允许发送键鼠事件。是否允许本次控制仍由你决定。"
            : "向系统申请代为点击和输入的权限。只看屏幕时无需申请。"
        let input = menu.addItem(withTitle: "打开键鼠设置…", action: #selector(openInputSettings), keyEquivalent: "")
        input.target = self
        input.toolTip = "前往系统设置核对授权范围，建议仅允许需要控制的 App。"
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -3), in: disclosure)
    }
    @objc private func recording() { privacy("Privacy_ScreenCapture") }
    @objc private func openInputSettings() { privacy("Privacy_Accessibility") }
    @objc private func accessibility() {
        guard hosting, !host.enabled, !onlyPattern else { return }
        guard !host.environment.inputAccess() else { refresh(); return }
        _ = host.environment.requestPostAccess()
        refresh()
    }
    private func privacy(_ key: String) {
        guard !host.enabled, !onlyPattern else { return }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + key) {
            NSWorkspace.shared.open(url)
        }
    }
    @objc private func copyCode() {
        guard hosting, host.registered, let value = host.peerID else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value.code, forType: .string)
    }

    @objc private func copyInvitation() {
        guard hosting, host.registered, let listener = host.listener, let identity = host.peerID,
            let invitation = try? PrivateInvitation(listener: listener, identity: identity)
        else { return }
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(invitation.text, forType: .string) {
            status.stringValue = "已复制私网地址、端口和校验码。请通过可信渠道发送，密码另行告知。"
        }
    }

    @objc private func pasteInvitation() {
        do {
            try fillInvitation(NSPasteboard.general.string(forType: .string) ?? "")
        } catch { fail(error.localizedDescription) }
    }

    func fillInvitation(_ text: String) throws {
        guard !hosting, privateOnly, text.utf8.count <= 256 else { throw PeerIssue.invitation }
        let invite = try PrivateInvitation(text: text.trimmingCharacters(in: .whitespacesAndNewlines))
        familyChoice.selectedSegment = invite.target.family == .ipv6 ? 0 : 1
        address.stringValue = invite.target.address
        targetPort.stringValue = String(invite.target.port)
        targetPin.stringValue = invite.identity.code
        control.state = .off
        refresh()
        status.stringValue = "已填入私网连接信息。请和对方核对地址与校验码，确认后再连接。"
    }

    // These choices live for one explicit connection or listener only.
    // The generated-image preflight never presents or uses these grants.
    private func chooseExchange(_ settings: ClientSettings) -> HostExchange? {
        if hosting && onlyPattern { return HostExchange() }
        if !hosting && !settings.access.files && !settings.access.audio
            && !(settings.access.clipboard && settings.access.input && control.state == .on) {
            return HostExchange()
        }
        let dialog = NSAlert()
        dialog.messageText = hosting ? "本次直连允许哪些功能？" : "选择本次直连请求"
        dialog.informativeText = hosting
            ? "勾选任一项后，除校验密码外，每次连接还需本机确认。文件单独连接，不共享目录。关闭直连窗口会停止接听。"
            : "主机校验和密码仍然必需。文件不与桌面同时连接。灰色选项需先在访问权限中开启，文本还需请求键鼠。"
        let text = NSPopUpButton()
        text.addItems(withTitles: ["剪贴板关闭", "手动收发剪贴板文本", "双向同步新复制的纯文本"])
        text.setAccessibilityLabel("本次剪贴板方式")
        text.autoenablesItems = false
        text.item(at: 2)?.isEnabled = hosting || settings.access.syncsText
        dialog.informativeText += "\n双方都选同步才会自动收发。切换 App 时仍会同步，请勿复制密码。"
        let sound = NSButton(checkboxWithTitle: "系统声音（不含麦克风）", target: nil, action: nil)
        let files = NSButton(checkboxWithTitle: "单文件收发（每次另行确认）", target: nil, action: nil)
        text.isEnabled = hosting ? allowsInput : settings.access.clipboard && settings.access.input && control.state == .on
        sound.isEnabled = hosting || settings.access.audio
        AuthenticationPrompt.explainClipboard(text)
        WorkspaceStyle.help(sound, hosting
            ? "勾选后对方可在获准后听到本机系统声音，不包含麦克风。"
            : "勾选后请求播放对方的系统声音，不包含麦克风。")
        WorkspaceStyle.help(files, "默认关闭。勾选后允许单独发起文件连接。每个文件仍需在本机选择和确认，不会共享整个文件夹。")
        let stack = NSStackView(views: hosting ? [text, sound, files] : [text, sound])
        stack.spacing = 10
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
        dialog.accessoryView = stack
        WorkspaceStyle.help(dialog.addButton(withTitle: hosting ? "继续开启" : "连接桌面"),
                            hosting ? "按上面的范围继续申请共享，只影响本次直连。" : "按上面的选项请求桌面连接，验证通过后才能查看。")
        WorkspaceStyle.help(dialog.addButton(withTitle: "取消"), "返回表单，不发起本次连接或共享。")
        if !hosting && settings.access.files {
            WorkspaceStyle.help(dialog.addButton(withTitle: "仅传文件"), "只请求发送或接收一个文件，不打开对方桌面。")
        }
        switch dialog.runModal() {
        case .alertFirstButtonReturn:
            let sync = text.isEnabled && text.indexOfSelectedItem == 2 && (hosting || settings.access.syncsText)
            return HostExchange(clipboard: sync || (text.isEnabled && text.indexOfSelectedItem == 1),
                                files: hosting && files.state == .on, audio: sound.isEnabled && sound.state == .on,
                                autoClipboard: sync)
        case .alertThirdButtonReturn where !hosting && settings.access.files: return HostExchange(files: true)
        default: return nil
        }
    }

    @objc private func act() {
        guard work == nil else { return }
        if hosting && host.listener != nil {
            host.stop()
            refresh()
            return
        }
        do {
            let settings = try host.storage.store.load()
            if !hosting {
                let endpoint = try PeerEndpoint(
                    .connect, address: address.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
                    port: targetPort.stringValue, family: chosenFamily, privateOnly: privateOnly)
                let identity = try PeerIdentity(
                    code: targetPin.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
                guard let connect else { throw ViewerError.unavailable }
                guard let exchange = chooseExchange(settings) else { return }
                let request = try ViewerRequest(
                    peer: endpoint, identity: identity, settings: settings, control: control.state == .on, exchange: exchange)
                try connect(request, settings)
                return
            }
            guard !host.enabled && !host.busy, choices.indices.contains(localAddress.indexOfSelectedItem)
            else { throw PeerIssue.local }
            let selected = choices[localAddress.indexOfSelectedItem]
            guard interfaces(chosenFamily).contains(selected) else { throw PeerIssue.local }
            let binding = try PeerEndpoint(
                .listen, address: selected.address, port: localPort.stringValue, family: chosenFamily,
                privateOnly: privateOnly, interfaceName: selected.name)
            let minutes = onlyPattern ? self.minutes.indexOfSelectedItem + 1 : nil
            guard onlyPattern || screens.indices.contains(screen.indexOfSelectedItem) else {
                throw HostIssue.displayUnavailable
            }
            let target = onlyPattern ? nil : screens[screen.indexOfSelectedItem].uuid
            let size = HostResolution.allCases[resolution.indexOfSelectedItem]
            try HostPassword.check(pass.stringValue, confirmation: confirmation.stringValue)
            guard let exchange = chooseExchange(settings) else { return }
            let record = try HostRecord.forDirectAccess(
                pass.stringValue, confirm: confirmation.stringValue,
                input: allowsInput, display: target, resolution: size, exchange: exchange)
            try binding.check(settings)
            pass.stringValue = ""
            confirmation.stringValue = ""
            opened = false
            work = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                defer { self.work = nil }
                do {
                    try await self.host.enable(
                        record: record, settings: settings, listener: binding,
                        testMinutes: minutes)
                    self.work = nil
                    self.refresh()
                } catch {
                    self.work = nil
                    self.refresh()
                    self.fail(error.localizedDescription)
                }
            }
            refresh()
        } catch {
            fail(error.localizedDescription)
        }
    }

    @objc private func dismiss() { close() }
    func windowWillClose(_ notification: Notification) {
        work?.cancel()
        work = nil
        if host.listener != nil { host.stop() }
        pass.stringValue = ""
        confirmation.stringValue = ""
        targetPin.stringValue = ""
        address.stringValue = ""
        localPort.stringValue = ""
        targetPort.stringValue = ""
        key.stringValue = ""
        onClose?()
    }
}
