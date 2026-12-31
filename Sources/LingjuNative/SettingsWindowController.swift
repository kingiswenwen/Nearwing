import AppKit
import UniformTypeIdentifiers

enum SettingsPane: Int, CaseIterable {
    case server, network, display, permissions, general

    var info: (String, String, String) {
        switch self {
        case .server: ("服务器", "server.rack", "两台 Mac 需使用同一份配置。按地址连接时可留空。")
        case .network: ("连接与网络", "network", "只影响邻翼的 ID 连接，不会改动系统网络。")
        case .display: ("画面", "display", "新连接使用这些设置。会话中也可以临时调整画质和缩放。")
        case .permissions: ("访问权限", "hand.raised", "访问其他设备仍需对方授权。允许别人访问本机请到「被控设置」。")
        case .general: ("通用", "gearshape", "管理这台 Mac 在连接时显示的名称和本机偏好。")
        }
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    var beforeSave: ((ClientSettings, ClientSettings) -> Bool)?
    var onSave: (() -> Void)?
    var onClose: (() -> Void)?
    private let store: SettingsStore
    private var saved: ClientSettings
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let body = NSScrollView()
    private var panels: [SettingsPane: SettingsForm] = [:]
    private let load = WorkspaceButton("导入文件…", symbol: "square.and.arrow.down", kind: .primary)
    private let paste = WorkspaceButton("粘贴配置码", symbol: "doc.on.clipboard", kind: .link)
    private var buttons: [WorkspaceButton] = []
    private let saveButton = WorkspaceButton("保存设置", kind: .primary)
    private let rollbackButton = NSButton(title: "恢复上一版…", target: nil, action: nil)
    private let discardButton = WorkspaceButton("撤销更改", kind: .link)
    private let shareButton = NSButton(title: "导出文件…", target: nil, action: nil)
    private let copyCode = NSButton(title: "复制配置码", target: nil, action: nil)
    private let clearButton = NSButton(title: "清空服务器", target: nil, action: nil)
    private let idServer = NSTextField()
    private let relayServer = NSTextField()
    private let publicKey = NSTextField()
    private let comparison = NSTextField(labelWithString: "")
    private let fingerprint = NSTextField(wrappingLabelWithString: "")
    private let deviceName = NSTextField()
    private let socks5 = NSTextField()
    private let fps = NSTextField()
    private let smoothPreset = WorkspaceButton("推荐 60 帧设置", symbol: "wand.and.stars", kind: .link)
    private let rate = NSTextField()
    private let screen = NSTextField()
    private let directoryProtocol = NSPopUpButton()
    private let relayRate = NSTextField()
    private let strategy = NSPopUpButton()
    private let proxy = NSPopUpButton()
    private let quality = NSPopUpButton()
    private let codec = NSPopUpButton()
    private let scale = NSPopUpButton()
    private let logs = NSPopUpButton()
    private let ipv6 = NSSwitch()
    private let reconnect = NSSwitch()
    private let color = NSSwitch()
    private let h264Latency = NSSwitch()
    private let smoothPlayback = NSSwitch()
    private let autoHide = NSSwitch()
    private let input = NSSwitch()
    private let clipboard = NSSwitch()
    private let autoClipboard = NSSwitch()
    private let pairedAudio = NSSwitch()
    private let files = NSSwitch()
    private let audio = NSSwitch()
    private let presets = AccessPresetPicker()

    init(store: SettingsStore) throws {
        self.store = store
        saved = try store.load()
        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 842, height: 590),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: true)
        panel.minSize = NSSize(width: 748, height: 484)
        panel.title = Identity.name + " 设置"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self
        setup(panel)
        populate(saved)
        select(.server)
        panel.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func setup(_ window: NSWindow) {
        guard let root = window.contentView else { return }
        window.backgroundColor = WorkspaceStyle.canvas
        let rail = SettingsColumn(frame: NSRect(x: 0, y: 0, width: WorkspaceStyle.rail, height: root.bounds.height))
        rail.autoresizingMask = [.height]
        root.addSubview(rail)
        WorkspaceStyle.sidebarMaterial(in: rail)
        rail.addSubview(BrandHeader(frame: NSRect(x: 14, y: 37, width: rail.bounds.width - 23, height: 56)))
        let connectionTop: CGFloat = 130
        let preferencesTop = connectionTop + 2 * WorkspaceStyle.navigationStep + 40
        for (name, top) in [("远程连接", connectionTop), ("使用偏好", preferencesTop)] {
            let heading = WorkspaceStyle.text(name, 12, .semibold, .secondaryLabelColor)
            heading.frame = NSRect(x: 27, y: top - 22, width: rail.bounds.width - 54, height: 18)
            rail.addSubview(heading)
        }
        for pane in SettingsPane.allCases {
            let (title, symbol, description) = pane.info
            let button = WorkspaceButton(title, symbol: symbol, kind: .navigation, target: self, action: #selector(switchPane))
            button.tag = pane.rawValue
            WorkspaceStyle.help(button, "打开「" + title + "」。" + description)
            let index = pane.rawValue - SettingsPane.display.rawValue
            button.frame = index < 0 ? WorkspaceStyle.navigationFrame(top: connectionTop, index: pane.rawValue)
                : WorkspaceStyle.navigationFrame(top: preferencesTop, index: index)
            rail.addSubview(button)
            buttons.append(button)
        }
        let badge = NSTextField(labelWithString: "仅保存在本机")
        badge.font = .systemFont(ofSize: 12, weight: .medium)
        badge.textColor = .secondaryLabelColor
        badge.frame = NSRect(x: 26, y: rail.bounds.height - 47, width: 150, height: 20)
        badge.autoresizingMask = [.minYMargin]
        rail.addSubview(badge)

        titleLabel.font = WorkspaceStyle.heading
        let left = WorkspaceStyle.rail + 24
        let right = root.bounds.width - 24
        let top = root.bounds.height
        titleLabel.frame = NSRect(x: left, y: top - 53, width: 190, height: 30)
        titleLabel.autoresizingMask = [.minYMargin]
        subtitle.textColor = .secondaryLabelColor
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.frame = NSRect(x: left, y: top - 76, width: right - left, height: 20)
        subtitle.autoresizingMask = [.width, .minYMargin]
        for (button, width, offset) in [(load, 120, 123), (paste, 104, 0), (smoothPreset, 136, 0)] {
            button.frame = NSRect(x: right - CGFloat(width + offset), y: top - 55, width: CGFloat(width), height: 34)
            button.autoresizingMask = [.minXMargin, .minYMargin]
            root.addSubview(button)
        }
        load.target = self
        load.action = #selector(importServer)
        paste.target = self
        paste.action = #selector(pasteServer)
        smoothPreset.target = self
        smoothPreset.action = #selector(prepare60FPS)
        WorkspaceStyle.help(load, "选取可信的 .lingju 或 JSON 文件，只填入服务器信息。核对后点「保存设置」才会生效。")
        WorkspaceStyle.help(paste, "读取剪贴板中的配置码。先比较两台电脑的服务器信息，再决定是否填入草稿。")
        WorkspaceStyle.help(smoothPreset, "想让滚动更顺畅时试用。改为每秒最多 60 帧、自动编码和码率，开启低延迟与平滑显示，关闭 4:4:4。保存后用于新连接。")
        body.frame = NSRect(x: WorkspaceStyle.rail, y: 62, width: root.bounds.width - WorkspaceStyle.rail, height: top - 150)
        body.autoresizingMask = [.width, .height]
        body.drawsBackground = false
        body.borderType = .noBorder
        body.hasVerticalScroller = true
        body.autohidesScrollers = true
        body.automaticallyAdjustsContentInsets = false
        status.frame = NSRect(x: left, y: 20, width: right - left - 206, height: 20)
        status.autoresizingMask = [.width]
        status.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 12)
        saveButton.frame = NSRect(x: right - 104, y: 12, width: 104, height: 38)
        discardButton.frame = NSRect(x: right - 196, y: 12, width: 86, height: 38)
        saveButton.autoresizingMask = [.minXMargin]
        discardButton.autoresizingMask = [.minXMargin]
        WorkspaceStyle.help(saveButton, "保存所有页面的修改。更换服务器可能断开当前连接，清空服务器也会删除旧设置备份。")
        WorkspaceStyle.help(discardButton, "丢弃所有页面尚未保存的修改，重新读取本机已保存的设置。")
        saveButton.keyEquivalent = "\r"
        saveButton.target = self
        saveButton.action = #selector(save)
        discardButton.target = self
        discardButton.action = #selector(discard)
        let line = NSBox(frame: NSRect(x: left, y: 61, width: right - left, height: 1))
        line.autoresizingMask = [.width]
        line.boxType = .separator
        [titleLabel, subtitle, body, status, saveButton, discardButton, line].forEach(root.addSubview)

        idServer.placeholderString = "域名或 IP，可附端口"
        relayRate.placeholderString = "自动"
        relayServer.placeholderString = "由 ID 服务器提供"
        publicKey.placeholderString = "只填公钥，切勿粘贴私钥"
        publicKey.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        deviceName.placeholderString = "留空时显示 Nearwing"
        socks5.placeholderString = "主机:端口"
        comparison.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        comparison.isSelectable = true
        comparison.setAccessibilityIdentifier("server-comparison-code")
        fingerprint.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        fingerprint.textColor = .secondaryLabelColor
        fingerprint.isSelectable = true
        fingerprint.lineBreakMode = .byCharWrapping
        for field in [idServer, relayServer, relayRate, publicKey, socks5, deviceName, fps, rate, screen] {
            field.bezelStyle = .roundedBezel
            field.usesSingleLineMode = true
            field.delegate = self
            field.lineBreakMode = .byTruncatingTail
            field.cell?.isScrollable = true
            field.isEditable = true
            field.isSelectable = true
        }
        for field in [fps, rate, screen, relayRate] { field.alignment = .right }
        func options(_ menu: NSPopUpButton, _ choices: [(String, String)]) {
            for (title, help) in choices {
                menu.addItem(withTitle: title)
                menu.lastItem?.toolTip = help
                menu.lastItem?.setAccessibilityHelp(help)
            }
        }
        options(directoryProtocol, [
            ("加密注册（TCP）", "服务器支持时优先选用。设备向服务器登记时也会加密。"),
            ("RustDesk 开源版（UDP）", "使用开源版服务器时选择。登记信息不加密，桌面和键鼠仍会加密。")
        ])
        options(strategy, [
            ("优先 P2P 直连", "推荐。先让两台电脑直接通信，失败后再借助中转服务器。"),
            ("仅直连", "不希望经过中转时选用。两台电脑不能直接通信就会连接失败。"),
            ("强制中转", "始终由服务器转发。仅在直连不稳定时考虑，速度可能受服务器带宽限制。")
        ])
        options(proxy, [
            ("不使用代理", "推荐。邻翼直接发起网络请求，不改动这台 Mac 的网络设置。"),
            ("跟随系统（暂不支持）", "只能查看旧配置。请改选「不使用代理」后再通过 ID 连接。"),
            ("指定 SOCKS5（暂不支持）", "目前无法通过指定代理连接。请改选「不使用代理」或取消连接。")
        ])
        proxy.autoenablesItems = false
        // Old profiles can still be inspected and switched back to direct
        // mode. Never let a new selection silently bypass a requested proxy.
        for item in proxy.itemArray.dropFirst() { item.isEnabled = false }
        options(quality, [
            ("自动平衡", "推荐日常使用，兼顾清晰度和流畅度。"),
            ("高清办公", "更适合阅读小字和代码，可能消耗更多流量。"),
            ("流畅优先", "滚动或拖动时优先保持流畅，画面细节可能减少。"),
            ("节省流量", "网络流量有限时选择，画面可能变模糊。")
        ])
        options(codec, [
            ("自动", "推荐。两台电脑会选择都支持的编码方式。"),
            ("H.264", "遇到画面兼容问题时可以试试。两端都要支持此格式。"),
            ("H.265", "希望减少流量时可以试试。两端都要支持此格式。"),
            ("VP8", "对方需要使用 VP8 时再选，无法搭配 4:4:4 色彩。"),
            ("VP9", "对方支持时可试用 4:4:4 色彩，保留彩色文字的边缘。"),
            ("AV1", "对方支持时可试用 4:4:4 色彩，部分设备处理画面更费力。")
        ])
        options(scale, [
            ("适应窗口", "推荐。调整窗口大小时自动缩放，能看到完整的远程屏幕。"),
            ("原始大小", "保留画面原本的大小。窗口较小时只能看到部分内容。")
        ])
        options(logs, [
            ("仅错误", "只记录导致操作失败的问题，可能错过中途的警告。"),
            ("警告", "推荐。记录错误、短暂掉线等需要留意的问题。"),
            ("信息", "需要回看本次启动、连接和断开过程时选择。"),
            ("调试", "排查问题时再选，会额外记录切屏、请求等状态。")
        ])
        for item: NSControl in [
            directoryProtocol, strategy, proxy, quality, codec, scale, logs, ipv6,
            reconnect, color, h264Latency, smoothPlayback, input, clipboard, autoClipboard, files, audio, pairedAudio, autoHide
        ] {
            item.target = self
            item.action = #selector(changed(_:))
        }
        copyCode.target = self
        copyCode.action = #selector(copyServerCode)
        shareButton.target = self
        shareButton.action = #selector(exportServer)
        clearButton.target = self
        clearButton.action = #selector(clearServer)
        clearButton.contentTintColor = WorkspaceStyle.danger
        clearButton.hasDestructiveAction = true
        WorkspaceStyle.help(copyCode, "把已保存的服务器地址、公钥、注册方式和中转上限复制到剪贴板。不含设备 ID、密码或授权。")
        WorkspaceStyle.help(shareButton, "把已保存的服务器信息另存为配置文件，供另一台电脑导入。不含本机名称、密码或授权。")
        WorkspaceStyle.help(clearButton, "先清空服务器草稿。保存后移除旧设置备份并停用 ID 连接，仍可按地址直连。保存前可以撤销。")
        let serverActions = NSView(frame: NSRect(x: 0, y: 0, width: 652, height: 32))
        shareButton.frame = NSRect(x: 0, y: 0, width: 106, height: 32)
        copyCode.frame = NSRect(x: 114, y: 0, width: 108, height: 32)
        clearButton.frame = NSRect(x: 540, y: 0, width: 112, height: 32)
        clearButton.autoresizingMask = [.minXMargin]
        [shareButton, copyCode, clearButton].forEach(serverActions.addSubview)

        let reset = NSButton(title: "恢复默认设置…", target: self, action: #selector(restoreDefaults))
        let show = NSButton(title: "在访达中显示配置", target: self, action: #selector(revealSettings))
        rollbackButton.target = self
        rollbackButton.action = #selector(rollback)

        reset.contentTintColor = WorkspaceStyle.danger
        reset.hasDestructiveAction = true
        presets.control.target = self
        presets.control.action = #selector(applyPreset)
        // Keep only short cues on screen. Detailed help is also available on
        // the row title, so disabled controls can still be explained.
        panels[.server] = SettingsForm([
            ("连接信息", "network", [
                .init("ID 服务器", idServer, "用设备 ID 找到对方。填写管理员提供的域名或 IP，可附端口。"),
                .init("服务器公钥", publicKey, "向管理员索取 id_ed25519.pub 中的公钥，切勿粘贴私钥。"),
                .init("注册方式", directoryProtocol, "按服务端选择。开源版用 UDP，登记信息不加密，桌面和键鼠仍加密。")
            ]),
            ("保存前核对身份", "checkmark.shield", [
                .init("SHA-256 指纹", fingerprint, "请通过可信渠道逐字核对公钥指纹。如果不同，请不要保存。"),
                .init("配置核对码", comparison, "用来快速比对两端设置。即使相同，也请核对上面的指纹。")
            ])
        ], advanced: ("中转服务器与视频带宽", [
            .init("中转服务器", relayServer, "两台电脑无法直连时转发数据。留空时由 ID 服务器指定。"),
            .init("视频上限 (kbps)", relayRate, "留空或填 0 跟随本机设置。只限制中转流量，不影响直连。")
        ]), footer: serverActions)
        panels[.network] = SettingsForm([
            ("访问设备", "point.3.connected.trianglepath.dotted", [
                .init("连接策略", strategy, "优先直连会在两台电脑无法直连时尝试中转。"),
                .init("尝试 IPv6 直连", ipv6, "网络支持时建议开启，多一种直连方式。关闭后不尝试 IPv6。", "同时保留 IPv4")
            ]),
            ("意外断线", "arrow.clockwise", [
                .init("断线自动重连", reconnect, "常用收藏建议开启。收藏桌面意外断线时重试，关闭后需要手动重连。", "仅重试收藏的桌面")
            ])
        ], advanced: ("旧版代理配置", [
            .init("代理模式", proxy, "旧版代理配置会阻止 ID 连接。请改选「不使用代理」。"),
            .init("SOCKS5 地址", socks5, "只供查看旧配置，通常无需填写。请勿输入账号或密码。")
        ]))
        panels[.display] = SettingsForm([
            ("画质与帧率", "slider.horizontal.3", [
                .init("画质偏好", quality, "自动平衡适合日常使用。看小字选高清，网络慢时选流畅。"),
                .init("帧率上限 (FPS)", fps, "数值越大越耗电，可填 1–120。", "日常用 30，常滚动可试 60"),
                .init("60 帧平滑显示", smoothPlayback, "连续滚动时建议开启。希望更快响应时可以关闭。", "增加约 12 毫秒缓冲")
            ]),
            ("远程屏幕", "display", [
                .init("缩放方式", scale, "适应窗口时显示完整画面。选原始大小可看清细节，可能只看到局部。"),
                .init("默认显示器", screen, "通过 ID 连接时，可填编号指定先看的屏幕。", "填 0 自动选择")
            ])
        ], advanced: ("编码器、码率与色彩", [
            .init("编码器", codec, "自动模式让两台电脑选择都支持的压缩方式。"),
            .init("码率上限 (kbps)", rate, "调低可减少本机发出的流量，画面可能变糊。", "填 0 自动选择"),
            .init("H.264 低延迟", h264Latency, "60 帧时建议开启以减少发送延迟。关闭后使用兼容模式。"),
            .init("优先 4:4:4 色彩", color, "彩色小字需要更清晰时建议开启，会增加流量。", "需自动、VP9 或 AV1 编码")
        ]))
        panels[.permissions] = SettingsForm([
            ("单项权限", "slider.horizontal.3", [
                .init("键盘与鼠标", input, "编辑文档时建议开启。连接时请求控制，获准后再启用键鼠。", "获准后可操作远程桌面"),
                .init("共享剪贴板", clipboard, "日常办公建议开启，配合键鼠权限收发纯文本。", "收发纯文本，需键鼠权限"),
                .init("文件传输", files, "需要传文件时建议开启。一次收发一个文件，由对方确认方向。", "单文件，逐次确认"),
                .init("系统音频", audio, "需要听对方声音时建议开启。默认同时开启配对连接请求声音。", "只听系统声音，不含麦克风")
            ])
        ], advanced: ("自动同步文本与配对声音", [
            .init("双向自动同步文本", autoClipboard, "只在可信设备间建议开启。切换 App 仍会同步，避免复制密码。", "新文本会覆盖剪贴板"),
            .init("配对连接请求声音", pairedAudio, "固定需要声音时建议开启。关闭后仍可在连接面板单次请求。", "仅限配对快连")
        ]), header: presets)
        panels[.general] = SettingsForm([
            ("这台 Mac", "desktopcomputer", [
                .init("本机名称", deviceName, "对方可看到这个名称。留空显示 Nearwing，建议避免使用真实姓名。"),
                .init("全屏隐藏工具栏", autoHide, "全屏办公时建议开启。关闭后工具栏会一直显示。", "移到画面边缘可找回"),
                .init("被控记录级别", logs, "记录保存在内存中，退出后清空。")
            ]),
            ("设置文件", "doc.text", [
                .init("文件位置", show, "首次保存后可打开所在文件夹。设置文件可能含个人信息。")
            ])
        ], advanced: ("回退与重置", [
            .init("上一版设置", rollbackButton, "先查看差异。填入草稿后还要保存才会生效。"),
            .init("重置所有页面", reset, "恢复离线默认值。保存后清空服务器、偏好与旧设置备份。")
        ]))

        func explain(_ control: NSControl, _ more: String) {
            WorkspaceStyle.help(control, (control.toolTip ?? "") + more)
        }
        explain(reconnect, "普通收藏重试一次，已配对最多四次。键鼠需重新启用，声音和剪贴板不会自动恢复。")
        explain(codec, "双方都选自动并协商到 60 FPS，支持 H.265 且未指定 4:4:4 时，优先选 H.265。")
        explain(smoothPlayback, "适用于本机预览和远程接收的连续 60 帧 H.264 或 H.265 画面，会话内也可临时关闭。")
        explain(rate, "用于本机自测和共享屏幕时的编码，中转另有上限时按较低值执行。")
        explain(autoClipboard, "需先开启键鼠和共享剪贴板，对方也须同意。关闭后仍可按权限手动收发文字。")
        explain(audio, "只传系统声音，不含麦克风。关闭后不会请求声音，开启后仍需对方同意。")
        explain(pairedAudio, "需要先开启系统音频。只在主动连接时请求，意外断线后的自动重连不请求。")
        explain(logs, "在「被控设置 → 待机检查 → 本次记录」中最多查看最近 48 条状态。")
    }

    @objc private func switchPane(_ sender: NSButton) {
        if let pane = SettingsPane(rawValue: sender.tag) { select(pane) }
    }

    func select(_ pane: SettingsPane) {
        window?.makeFirstResponder(nil)
        for button in buttons {
            button.chosen = button.tag == pane.rawValue
            button.state = button.chosen ? .on : .off
        }
        smoothPreset.isHidden = pane != .display
        load.isHidden = pane != .server
        paste.isHidden = pane != .server
        titleLabel.stringValue = pane.info.0
        updateSubtitle(pane)
        guard let panel = panels[pane] else { return }
        panel.setFrameSize(NSSize(width: body.contentSize.width, height: panel.frame.height))
        body.documentView = panel
        panel.scroll(.zero)
        window?.recalculateKeyViewLoop()
    }

    var panelFits: Bool {
        guard let panel = body.documentView else { return false }
        return panel.frame.height > 50 && abs(panel.frame.width - body.contentSize.width) <= 1
            && panel.subviews.allSatisfy { $0.isHidden || panel.bounds.contains($0.frame) }
    }

    private func populate(_ value: ClientSettings) {
        deviceName.stringValue = value.deviceName
        let net = value.connection
        strategy.selectItem(at: ClientSettings.Strategy.allCases.firstIndex(of: net.strategy)!)
        proxy.selectItem(at: ClientSettings.Proxy.allCases.firstIndex(of: net.proxy)!)
        ipv6.state = net.ipv6 ? .on : .off
        reconnect.state = net.reconnect ? .on : .off
        socks5.stringValue = net.socks5
        let display = value.display
        quality.selectItem(at: ClientSettings.Quality.allCases.firstIndex(of: display.quality)!)
        codec.selectItem(at: ClientSettings.Codec.allCases.firstIndex(of: display.codec)!)
        scale.selectItem(at: ClientSettings.Scale.allCases.firstIndex(of: display.scale)!)
        autoHide.state = display.prefersHiddenBars ? .on : .off
        color.state = display.chroma444 ? .on : .off
        h264Latency.state = display.prefersH264LowLatency ? .on : .off
        smoothPlayback.state = display.prefersSmoothPlayback ? .on : .off
        fps.stringValue = String(display.maxFPS)
        rate.stringValue = String(display.maxKbps)
        screen.stringValue = String(display.screen)
        populateAccess(value.access)
        if net.proxy != .direct { panels[.network]?.setAdvanced(true) }
        logs.selectItem(at: ClientSettings.LogLevel.allCases.firstIndex(of: value.logLevel)!)
        preview(value.server)
    }

    func reloadIfClean() {
        guard !hasChanges, let latest = try? store.load(), saved != latest else { return }
        saved = latest
        populate(latest)
    }

    @objc func prepare60FPS() {
        window?.makeFirstResponder(nil)
        fps.stringValue = "60"
        rate.stringValue = "0"
        codec.selectItem(at: ClientSettings.Codec.allCases.firstIndex(of: .automatic)!)
        h264Latency.state = .on
        smoothPlayback.state = .on
        color.state = .off
        changed()
        if hasChanges { status.stringValue = "已填入 60 帧设置，保存后用于新连接" }
    }

    func preview(_ profile: ServerProfile?) {
        directoryProtocol.selectItem(at: profile?.directoryProtocol == .rustDeskOSS ? 1 : 0)
        idServer.stringValue = profile?.idServer ?? ""
        relayRate.stringValue = profile?.relayVideoKbps.map(String.init) ?? ""
        relayServer.stringValue = profile?.relayServer ?? ""
        publicKey.stringValue = profile?.publicKey ?? ""
        changed()
    }

    private func serverDraft() -> ServerProfile? {
        let host = idServer.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let relay = relayServer.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = publicKey.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let rateText = relayRate.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let cap = rateText.isEmpty ? 0 : Int(rateText) ?? -1
        if host.isEmpty && relay.isEmpty && key.isEmpty && cap == 0 { return nil }
        return ServerProfile(
            idServer: host, relayServer: relay, publicKey: key,
            directoryProtocol: directoryProtocol.indexOfSelectedItem == 1 ? .rustDeskOSS : nil,
            relayVideoKbps: cap == 0 ? nil : cap)
    }

    func draft() throws -> ClientSettings {
        var value = saved
        value.server = serverDraft()
        value.deviceName = deviceName.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        value.logLevel = ClientSettings.LogLevel.allCases[logs.indexOfSelectedItem]
        value.connection = .init(
            strategy: ClientSettings.Strategy.allCases[strategy.indexOfSelectedItem],
            ipv6: ipv6.state == .on, reconnect: reconnect.state == .on,
            proxy: ClientSettings.Proxy.allCases[proxy.indexOfSelectedItem],
            socks5: socks5.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let maxFPS = Int(fps.stringValue) else { throw SettingsIssue.badFPS }
        guard let maxKbps = Int(rate.stringValue) else { throw SettingsIssue.badRate }
        guard let selectedScreen = Int(screen.stringValue) else { throw SettingsIssue.badScreen }
        value.display = .init(
            quality: ClientSettings.Quality.allCases[quality.indexOfSelectedItem],
            codec: ClientSettings.Codec.allCases[codec.indexOfSelectedItem],
            maxFPS: maxFPS, maxKbps: maxKbps, chroma444: color.state == .on,
            scale: ClientSettings.Scale.allCases[scale.indexOfSelectedItem],
            screen: selectedScreen,
            h264LowLatency: saved.display.h264LowLatency == nil && h264Latency.state == .on
                ? nil : h264Latency.state == .on,
            autoHideBars: saved.display.autoHideBars == nil && autoHide.state == .on ? nil : autoHide.state == .on,
            smoothPlayback: saved.display.smoothPlayback == nil && smoothPlayback.state == .off ? nil : smoothPlayback.state == .on)
        value.access = accessDraft
        try value.validate()
        return value
    }

    private var accessDraft: ClientSettings.Access {
        .init(
            input: input.state == .on, clipboard: clipboard.state == .on,
            files: files.state == .on, audio: audio.state == .on,
            autoClipboard: saved.access.autoClipboard == nil && autoClipboard.state == .off
                ? nil : autoClipboard.state == .on,
            pairedAudio: saved.access.pairedAudio == nil && pairedAudio.state == .off
                ? nil : pairedAudio.state == .on)
    }

    private func populateAccess(_ access: ClientSettings.Access) {
        input.state = access.input ? .on : .off
        clipboard.state = access.clipboard ? .on : .off
        autoClipboard.state = access.syncsText ? .on : .off
        pairedAudio.state = access.playsPairedAudio ? .on : .off
        files.state = access.files ? .on : .off
        audio.state = access.audio ? .on : .off
    }

    @objc private func applyPreset() {
        guard let preset = ClientSettings.Access.Preset(rawValue: presets.control.selectedSegment) else { return }
        populateAccess(preset.access)
        changed()
    }

    private func updateSubtitle(_ pane: SettingsPane) {
        let warning: String?
        switch pane {
        case .server where directoryProtocol.indexOfSelectedItem == 1:
            warning = "开源版的注册信息不加密，桌面和键鼠仍加密。"
        case .network where proxy.indexOfSelectedItem != 0:
            warning = "旧版代理设置会阻止 ID 连接。请在高级选项中改为「不使用代理」。"
        default:
            warning = nil
        }
        subtitle.stringValue = warning ?? pane.info.2
        subtitle.textColor = warning == nil ? .secondaryLabelColor : WorkspaceStyle.caution
    }

    var hasChanges: Bool { (try? draft()) != saved }

    @objc private func changed(_ sender: NSControl? = nil) {
        autoClipboard.isEnabled = input.state == .on && clipboard.state == .on
        if !autoClipboard.isEnabled { autoClipboard.state = .off }
        pairedAudio.isEnabled = audio.state == .on
        // Only a deliberate switch-on may preselect this option. Loading
        // older settings or editing another field must preserve a saved opt-out.
        if sender === audio && pairedAudio.isEnabled { pairedAudio.state = .on }
        if !pairedAudio.isEnabled { pairedAudio.state = .off }
        presets.show(accessDraft)
        if let current = buttons.first(where: \.chosen), let pane = SettingsPane(rawValue: current.tag) {
            updateSubtitle(pane)
        }
        let profile = serverDraft()
        fingerprint.stringValue = profile?.fingerprint ?? "—"
        fingerprint.superview?.needsLayout = true
        comparison.stringValue = profile.map { $0.comparisonCode + "   " + $0.registrationBadge + " · " + $0.relayLimitLabel } ?? "—"
        shareButton.isEnabled = saved.server != nil && saved.server == profile
        copyCode.isEnabled = shareButton.isEnabled
        clearButton.isEnabled = profile != nil
        socks5.isEnabled = proxy.indexOfSelectedItem == ClientSettings.Proxy.allCases.firstIndex(of: .socks5)
        rollbackButton.isEnabled = FileManager.default.fileExists(atPath: store.previousFile.path)
        let dirty = hasChanges
        saveButton.isEnabled = dirty
        discardButton.isEnabled = dirty
        status.textColor = dirty ? WorkspaceStyle.caution : .secondaryLabelColor
        status.stringValue = dirty ? "有未保存的更改" : (saved.server == nil ? "未配置 ID 服务器 · 可手动直连" : "设置已保存")
    }

    func controlTextDidChange(_ obj: Notification) { changed() }

    func persist() throws {
        let next = try draft()
        try store.save(next, replacing: saved)
        saved = next
        populate(next)
        onSave?()
    }

    @objc private func save() {
        window?.makeFirstResponder(nil)
        do {
            let next = try draft()
            if let updated = next.server, saved.server == nil || saved.server?.idServer != updated.idServer {
                let note = updated.checkSummary + "\n\n公钥指纹\n" + updated.fingerprint
                    + "\n\n请与另一端核对。开源版登记信息不加密。若不一致，请取消并导入同一份 .lingju 文件。"
                    + (saved.server == nil ? "" : "\n保存会断开旧会话，原被控授权不会自动迁移。")
                guard confirm("确认服务器和注册方式？", note, "核对后保存") else { return }
            } else if let original = saved.server, let updated = next.server,
                original.publicKey != updated.publicKey || original.directoryProtocol != updated.directoryProtocol
            {
                let changes = SettingsDiff.describe(from: saved, to: next)
                guard confirm("确认更换服务器身份或注册方式？", changes + "\n\n请通过可信方式核对新指纹。保存会断开旧会话，原被控授权不会自动迁移。", "核对后保存") else {
                    return
                }
            }
            guard beforeSave?(saved, next) != false else { return }
            guard try draft() == next else { throw SettingsIssue.changedOnDisk }
            try persist()
        } catch let issue as SettingsIssue {
            revealInvalidSetting(issue)
            show(issue)
        } catch { show(error) }
    }

    // A draft spans every page. Bring an invalid field back into view even
    // when the user collapsed its group or switched pages before saving.
    func revealInvalidSetting(_ issue: SettingsIssue) {
        let pane: SettingsPane
        let control: NSControl
        switch issue {
        case .invalidAddress(let field):
            pane = .server
            control = field == "中转服务器" ? relayServer : idServer
        case .invalidKey:
            pane = .server
            control = publicKey
        case .badRate:
            let cap = serverDraft()?.relayVideoKbps
            let invalidCap = cap.map { !(1...Int(Int32.max)).contains($0) } ?? false
            pane = invalidCap ? .server : .display
            control = invalidCap ? relayRate : rate
        case .incompatibleCodec:
            pane = .display
            control = codec
        case .badFPS:
            pane = .display
            control = fps
        case .badScreen:
            pane = .display
            control = screen
        case .invalidName:
            pane = .general
            control = deviceName
        case .proxyPort:
            pane = .network
            control = socks5
        default:
            return
        }
        select(pane)
        if control.isHiddenOrHasHiddenAncestor { panels[pane]?.setAdvanced(true) }
        window?.contentView?.layoutSubtreeIfNeeded()
        control.scrollToVisible(control.bounds.insetBy(dx: 0, dy: -8))
        window?.makeFirstResponder(control)
    }

    func previewPrevious(_ old: ClientSettings) throws {
        guard try store.load() == saved, try store.previous() == old else { throw SettingsIssue.changedOnDisk }
        populate(old)
    }

    @objc private func rollback() {
        do {
            guard let old = try store.previous() else { throw SettingsIssue.format }
            let info = SettingsDiff.describe(from: (try? draft()) ?? saved, to: old)
            guard confirm("查看上一版设置", info + "\n\n只替换窗口内的草稿。请检查各页，点击「保存设置」才会生效。", "填入草稿") else { return }
            try previewPrevious(old)
            select(.server)
        } catch { show(error) }
    }

    @objc private func discard() {
        do {
            saved = try store.load()
            populate(saved)
        } catch { show(error) }
    }

    @objc private func clearServer() { preview(nil) }

    @objc private func restoreDefaults() {
        guard confirm("恢复默认设置？", "将清空服务器和当前偏好。点保存后才会写入本机。", "恢复默认") else { return }
        do { populate(try .defaults()) } catch { show(error) }
    }

    func confirmServer(_ profile: ServerProfile) {
        select(.server)
        if profile == serverDraft() {
            status.stringValue = saved.server == profile ? "已在使用这份服务器配置" : "已在草稿中，请核对后保存"
            return
        }
        let relay = profile.relayServer.isEmpty ? "由 ID 服务器下发" : profile.relayServer
        let before = serverDraft()?.idServer ?? "未配置"
        let changes = """
        当前服务器　\(before)
        新服务器　\(profile.idServer)
        注册方式　\(serverDraft()?.protocolName ?? "未配置") → \(profile.protocolName)
        配置核对码　\(serverDraft()?.comparisonCode ?? "—") → \(profile.comparisonCode)
        中转　\(relay)
        中转视频上限　\(profile.relayVideoKbps.map { "\($0) kbps" } ?? "跟随本机设置")

        公钥指纹
        \(profile.fingerprint)

        请向服务器所有者核对指纹。仅替换服务器草稿，保存后才生效。
        """
        if confirm("导入这份服务器配置？", changes, "填入设置") {
            preview(profile)
            status.stringValue = "请核对服务器信息，点击「保存设置」生效"
        }
    }

    @objc func pasteServer() {
        do {
            guard let value = NSPasteboard.general.string(forType: .string) else { throw SettingsIssue.format }
            confirmServer(try ServerExchange.decode(value))
        } catch { show(error) }
    }

    @objc private func copyServerCode() {
        do {
            guard saved.server == serverDraft(), try store.load() == saved else { throw SettingsIssue.changedOnDisk }
            let code = try ServerExchange.code(saved)
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            guard pasteboard.setString(code, forType: .string) else { throw SettingsIssue.format }
            status.stringValue = "配置码已复制，可在另一台 Mac 上粘贴"
        } catch { show(error) }
    }

    @objc func importServer() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [ServerExchange.contentType, .json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            confirmServer(try ServerExchange.read(url))
        } catch { show(error) }
    }

    @objc private func exportServer() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [ServerExchange.contentType, .json]
        panel.nameFieldStringValue = Identity.english + "." + ServerExchange.fileExtension
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard try store.load() == saved, saved.server == serverDraft() else { throw SettingsIssue.changedOnDisk }
            guard store.permitsExport(to: url) else { throw SettingsIssue.format }
            try saved.shareServer().write(to: url, options: .atomic)
            status.stringValue = "已导出服务器配置，不含本机授权"
        } catch { show(error) }
    }

    @objc private func revealSettings() {
        if FileManager.default.fileExists(atPath: store.file.path) {
            NSWorkspace.shared.activateFileViewerSelecting([store.file])
        } else {
            _ = confirm("尚未生成配置文件", "首次保存后可在访达中查看。", "知道了", cancel: false)
        }
    }

    func canClose() -> Bool {
        !hasChanges || confirm("放弃未保存的更改？", "已保存的配置会保留。", "放弃更改")
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { canClose() }
    func windowWillClose(_ notification: Notification) { onClose?() }

    private func confirm(_ title: String, _ message: String, _ action: String, cancel: Bool = true) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        let help: String
        switch action {
        case "核对后保存": help = "确认服务器信息无误后才保存所有页面的修改。更换服务器会断开旧会话。"
        case "填入设置": help = "只替换服务器草稿，保留其他页面的修改。点「保存设置」后生效。"
        case "填入草稿": help = "用上一版替换所有页面的草稿。核对后仍需点击保存。"
        case "恢复默认": help = "把各页改为初始值。保存前可撤销，保存后 ID 连接会停用。"
        case "放弃更改": help = "关闭设置窗口，丢弃所有尚未保存的修改。"
        default: help = "关闭提示，回到当前设置。"
        }
        WorkspaceStyle.help(alert.addButton(withTitle: action), help)
        if cancel {
            WorkspaceStyle.help(alert.addButton(withTitle: "取消"), "关闭提示，保留当前草稿和已保存的设置。")
        }
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func show(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "请检查配置"
        alert.informativeText = error.localizedDescription
        WorkspaceStyle.help(alert.addButton(withTitle: "好"), "关闭提示，回到设置检查填写的内容。")
        alert.runModal()
    }
}
