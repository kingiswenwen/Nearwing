import AppKit
import ApplicationServices

/// Keep the live sharing state and the stop button outside the scrolling form.
/// The form is also usable on small displays and with permanent scroll bars.
@MainActor final class HostForm: NSView {
    override var isFlipped: Bool { true }

    static func install(in window: NSWindow, header: CGFloat, minimum: CGFloat, footer: CGFloat = 64)
        -> (header: HostForm, body: HostForm, footer: HostForm, scroll: NSScrollView)
    {
        let size = window.contentLayoutRect.size
        let root = HostForm(frame: NSRect(origin: .zero, size: size))
        window.contentView = root
        let top = HostForm()
        let bottom = HostForm()
        let scroll = NSScrollView()
        let height = size.height - header - footer
        root.put(top, 0, 0, size.width, header)
        root.put(scroll, 0, header, size.width, height)
        root.put(bottom, 0, size.height - footer, size.width, footer)
        top.autoresizingMask = .maxYMargin
        bottom.autoresizingMask = .minYMargin
        scroll.autoresizingMask = .height
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let body = HostForm(frame: NSRect(x: 0, y: 0, width: size.width, height: height))
        body.autoresizingMask = .width
        scroll.documentView = body
        bottom.rule(0, 0, size.width)
        window.contentMinSize = NSSize(width: size.width, height: min(size.height, minimum))
        window.contentMaxSize = size
        if let screen = window.screen ?? NSScreen.main {
            let maximum = screen.visibleFrame.height - (window.frame.height - size.height) - 16
            window.setContentSize(NSSize(width: size.width, height: min(size.height, max(minimum, maximum))))
        }
        window.center()
        return (top, body, bottom, scroll)
    }

    func put(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
        view.frame = NSRect(x: x, y: y, width: w, height: h)
        addSubview(view)
    }

    func putSwitch(_ control: NSSwitch, centerY: CGFloat) {
        let size = control.intrinsicContentSize
        put(control, bounds.width - 16 - size.width, centerY - size.height / 2, size.width, size.height)
    }

    func putButton(_ button: NSButton, x: CGFloat, centerY: CGFloat, width: CGFloat) {
        WorkspaceStyle.apply(.plain, to: button)
        let height = button.intrinsicContentSize.height
        put(button, x, centerY - height / 2, width, height)
    }

    func putAction(_ button: NSButton, x: CGFloat, width: CGFloat) {
        let height = WorkspaceStyle.actionHeight
        button.controlSize = .large
        put(button, x, bounds.midY - height / 2, width, height)
    }

    func rule(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat) {
        let line = NSBox()
        line.boxType = .separator
        put(line, x, y, w, 1)
    }

    func section(_ name: String, _ symbol: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat) {
        let glyph = NSImageView()
        glyph.image = WorkspaceStyle.icon(symbol, WorkspaceStyle.accent, size: 15)
        glyph.setAccessibilityElement(false)
        put(glyph, x, y + 1, 22, 22)
        put(WorkspaceStyle.text(name, 15, .semibold), x + 28, y + 2, width - 28, 22)
    }

    func note(_ text: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, height: CGFloat = 19) {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: 12)
        put(label, x, y, width, height)
    }
}

@MainActor
final class HostWindowController: NSWindowController, NSWindowDelegate {
    private let host: HostCoordinator
    private let login: any HostLoginItem
    private var settings: ClientSettings
    private var record: HostRecord?
    // A draft can rotate its own generation before the owner confirms it.
    private var loadedGeneration: UUID?
    private var displays: [HostDisplay] = []
    private var selection: [String] = []
    private var validSelection: Bool {
        !selection.isEmpty && selection.count <= 32
            && selection.allSatisfy { id in displays.filter { $0.uuid == id }.count == 1 }
    }
    private var screenSummary: String {
        selection.compactMap { id in
            guard let index = displays.firstIndex(where: { $0.uuid == id }) else { return nil }
            return "\(index+1) · \(displays[index].name)"
        }.joined(separator: "、")
    }
    private var awaitingIdentity = false
    private var recordError: Error?
    private let heading = WorkspaceStyle.text("允许访问此 Mac", 22, .semibold)
    private let readIdentity = WorkspaceButton("读取身份…", symbol: "key", kind: .primary)
    private let methodPreview = HostForm()
    private let scopePreview = HostForm()
    private let state = NSTextField(labelWithString: "")
    private let detail = NSTextField(wrappingLabelWithString: "")
    private let identity = NSTextField(labelWithString: "")
    private let directory = NSTextField(labelWithString: "")
    private let copyID = NSButton(title: "复制", target: nil, action: nil)
    private let serverButton = NSButton(title: "设置…", target: nil, action: nil)
    private let method = NSSegmentedControl(
        labels: ["每次询问", "无人值守", "仅收发文件"], trackingMode: .selectOne, target: nil, action: nil)
    private let explanation = NSTextField(wrappingLabelWithString: "")
    private let modeAdvice = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    private let standbySummary = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    private let standbyToggle = NSButton(title: "启动与待机", target: nil, action: nil)
    private let standby = HostForm()
    private let password = NSButton(title: "设置访问密码…", target: nil, action: nil)
    private let trust = NSButton(title: "可信设备…", target: nil, action: nil)
    private let display = NSPopUpButton()
    private let resolution = NSPopUpButton()
    private let desktopScope = HostForm()
    private let fileScope = HostForm()
    private let preset = NSSegmentedControl(
        labels: ["仅查看", "日常办公", "完整控制"], trackingMode: .selectOne, target: nil, action: nil)
    private let scopeHint = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    private let input = WorkspaceSwitch()
    private let exchangeText = WorkspaceSwitch()
    private let syncText = WorkspaceSwitch()
    private let exchangeFiles = WorkspaceSwitch()
    private let shareSound = WorkspaceSwitch()
    private let resume = WorkspaceSwitch()
    private let resumeLabel = NSTextField(labelWithString: "")
    private let reuseScreen = WorkspaceSwitch()
    private var offeredSelection: UUID?
    private var temporarySelection: UUID? {
        guard method.selectedSegment == 1, reuseScreen.state == .on,
              offeredSelection == host.environment.recheck?.screen.systemSelection else { return nil }
        return offeredSelection
    }
    private let keepAwake = WorkspaceSwitch()
    private let permissionHint = NSTextField(wrappingLabelWithString: "")
    private let permissionStatus = NSTextField(labelWithString: "")
    private let recheck = NSButton(title: "重新检查", target: nil, action: nil)
    private var requestedScreen = false
    private var requestedInput = false
    private let recording = NSButton(title: "检查", target: nil, action: nil)
    private let accessibility = NSButton(title: "检查", target: nil, action: nil)
    private let startup = NSButton(title: "设置…", target: nil, action: nil)
    private let resetButton = NSButton(title: "重置被控身份…", target: nil, action: nil)
    private var readinessPanel: HostReadinessPanel?
    private var passwordDraft = false
    private let preflight = NSButton(title: "待机检查…", target: nil, action: nil)
    private let idTest = NSButton(title: "ID 测试图…", target: nil, action: nil)
    private let confirmTest = WorkspaceButton("开启临时 ID", kind: .primary)
    private var preparingTest = false
    private let inspect = NSButton(title: "离线自检", target: nil, action: nil)
    private let configure = WorkspaceButton("设置服务器…", symbol: "server.rack", kind: .primary)
    private let action = WorkspaceButton("开始被控…", kind: .primary)
    var openHealth: (() -> Void)?
    var openPermissionGuide: (() -> Void)?
    private var enabling: Task<Void, Never>?
    private var startAlert: WorkspaceAlert?
    private var loadedOptions: HostOptions?
    var blocksUpdateRestart: Bool {
        enabling != nil || startAlert != nil || preparingTest || passwordDraft || loadedOptions != currentOptions
    }
    var showSettings: (() -> Void)?
    var onClose: (() -> Void)?
    var canStart: Bool { action.isEnabled && !host.enabled && !host.busy && !awaitingIdentity && recordError == nil }

    init(host: HostCoordinator, login: any HostLoginItem = MacLoginItem()) throws {
        self.host = host
        self.login = login
        settings = try host.storage.store.load()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 904, height: 728),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        window.title = "本机被控 · " + Identity.buildLabel
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.setAccessibilityIdentifier("host-settings")
        window.isReleasedWhenClosed = false
        window.backgroundColor = WorkspaceStyle.canvas
        super.init(window: window)
        window.delegate = self
        setup(window)
        try loadRecord()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    private func setup(_ window: NSWindow) {
        let (top, form, bottom, _) = HostForm.install(in: window, header: 88, minimum: 490, footer: 56)
        top.put(heading, 24, 15, 424, 31)
        top.putAction(readIdentity, x: 714, width: 166)
        readIdentity.setAccessibilityIdentifier("host-read-identity")
        readIdentity.target = self
        readIdentity.action = #selector(readSavedIdentity)
        WorkspaceStyle.help(readIdentity, "从钥匙串读取本机 ID 和已保存的设置，可能需要解锁。取消会保留原身份，读取后仍需确认才会开始共享。")
        state.alignment = .right
        state.font = .systemFont(ofSize: 14, weight: .semibold)
        state.setAccessibilityIdentifier("host-connection-state")
        top.put(state, 460, 20, 420, 24)
        detail.font = .systemFont(ofSize: 13)
        detail.setAccessibilityIdentifier("host-connection-detail")
        top.put(detail, 24, 48, 856, 37)

        // Left column: identity, how each visitor is approved and system grants.
        form.section("本机身份", "desktopcomputer", 24, 4, 232)
        resetButton.controlSize = .small
        form.putButton(resetButton, x: 284, centerY: 15, width: 148)
        form.put(WorkspaceStyle.card(), 24, 36, 408, 94)
        form.put(WorkspaceStyle.text("本机设备 ID", 13, .medium), 40, 50, 94, 21)
        identity.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
        identity.isSelectable = true
        identity.setAccessibilityIdentifier("host-device-id")
        form.put(identity, 136, 47, 177, 26)
        form.putButton(copyID, x: 326, centerY: 60, width: 94)
        form.rule(40, 83, 376)
        form.put(WorkspaceStyle.text("ID 服务器", 13, .medium), 40, 97, 94, 21)
        directory.font = .systemFont(ofSize: 13)
        form.put(directory, 136, 97, 184, 21)
        form.putButton(serverButton, x: 326, centerY: 106, width: 94)

        form.section("访问方式", "person.badge.shield.checkmark", 24, 145, 408)
        form.put(WorkspaceStyle.card(), 24, 178, 408, 152)
        WorkspaceStyle.configure(method)
        method.selectedSegment = 0
        method.target = self
        method.action = #selector(modeChanged)
        method.controlSize = .large
        method.setAccessibilityLabel("访问方式")
        form.put(method, 36, 190, 384, 36)
        explanation.font = .systemFont(ofSize: 13)
        form.put(explanation, 40, 233, 376, 38)
        form.putButton(password, x: 36, centerY: 304, width: 188)
        form.putButton(trust, x: 232, centerY: 304, width: 188)
        form.put(modeAdvice, 40, 273, 376, 24)
        trust.target = self
        trust.action = #selector(changeTrust)

        // Until the owner opts into a Keychain read, we don't know their
        // choices. Show available options instead of grayed-out defaults.
        form.put(methodPreview, 40, 179, 376, 150)
        for (index, item) in [
            ("每次询问", "有人来访时，由你接受或拒绝。"),
            ("无人值守", "通过独立密码或配对验证后可直接访问。"),
            ("仅收发文件", "逐次确认文件，不共享屏幕。")
        ].enumerated() {
            let y = CGFloat(index) * 50
            if index > 0 { methodPreview.rule(0, y, 376) }
            methodPreview.put(WorkspaceStyle.text(item.0, 13, .medium), 0, y + 15, 92, 20)
            methodPreview.note(item.1, 98, y + 16, 278)
        }

        form.section("录屏与键鼠", "lock.shield", 24, 347, 145)
        let guide = NSButton(title: "系统权限…", target: self, action: #selector(showPermissionGuide))
        guide.controlSize = .small
        guide.identifier = .init("permission-guide")
        guide.setAccessibilityIdentifier("permission-guide")
        form.putButton(guide, x: 194, centerY: 359, width: 126)
        recheck.controlSize = .small
        recheck.target = self
        recheck.action = #selector(recheckSystemPermissions)
        form.putButton(recheck, x: 328, centerY: 359, width: 104)
        for (button, id, key) in [(recording, "request-screen", "s"), (accessibility, "request-input", "k"),
                                  (recheck, "refresh-permissions", "r")] {
            button.identifier = NSUserInterfaceItemIdentifier(id)
            button.setAccessibilityIdentifier(id)
            button.keyEquivalent = key
            button.keyEquivalentModifierMask = button === recheck ? .command : [.command, .option]
            button.refusesFirstResponder = false
        }
        form.put(WorkspaceStyle.card(), 24, 380, 408, 178)
        form.put(WorkspaceStyle.text("屏幕录制", 13, .medium), 40, 388, 205, 20)
        form.note("共享桌面才需要。", 40, 409, 204)
        form.putButton(recording, x: 254, centerY: 406, width: 166)
        form.rule(40, 432, 376)
        form.put(WorkspaceStyle.text("键鼠系统权限", 13, .medium), 40, 440, 205, 20)
        form.note("只看画面时，无需申请。", 40, 461, 204)
        form.putButton(accessibility, x: 254, centerY: 458, width: 166)
        form.rule(40, 484, 376)
        permissionStatus.font = .systemFont(ofSize: 12, weight: .medium)
        permissionStatus.setAccessibilityIdentifier("current-process-permissions")
        form.put(permissionStatus, 40, 495, 376, 21)
        permissionHint.font = .systemFont(ofSize: 12)
        permissionHint.textColor = .secondaryLabelColor
        form.put(permissionHint, 40, 517, 376, 35)

        form.put(desktopScope, 452, 0, 428, 394)
        form.put(fileScope, 452, 0, 428, 252)
        // Only the draft switches change here. Identity, access mode, display,
        // login and standby are never part of a sharing preset.
        desktopScope.section("共享内容", "rectangle.on.rectangle", 0, 4, 170)
        let recommendation = WorkspaceStyle.text("推荐「日常办公」", 12, .medium, WorkspaceStyle.actionText)
        recommendation.alignment = .right
        desktopScope.put(recommendation, 188, 8, 236, 20)
        desktopScope.put(WorkspaceStyle.card(), 0, 36, 428, 358)
        WorkspaceStyle.configureAccessPresets(preset)
        preset.target = self
        preset.action = #selector(changeScope)
        preset.setAccessibilityLabel("本机共享范围")
        preset.setAccessibilityIdentifier("host-sharing-preset")
        WorkspaceStyle.help(preset, "选择后可单独调整下方开关。确认开始被控后才会生效，系统权限需另行申请。")
        for (index, tip) in ["只共享所选屏幕。", "推荐。允许键鼠、手动收发文字和逐次确认的单文件传输。",
                             "额外允许自动同步文字和共享系统声音，可能泄露敏感信息。"].enumerated() {
            preset.setToolTip(tip, forSegment: index)
        }
        desktopScope.put(preset, 12, 44, 404, 36)
        desktopScope.put(scopeHint, 16, 84, 396, 20)
        desktopScope.rule(16, 108, 396)
        desktopScope.note("显示器", 16, 112, 186)
        desktopScope.note("分辨率", 219, 112, 187)
        display.setAccessibilityLabel("共享的显示器")
        resolution.setAccessibilityLabel("共享分辨率上限")
        resolution.addItems(withTitles: HostResolution.allCases.map(\.title))
        desktopScope.put(display, 12, 132, 198, 32)
        desktopScope.put(resolution, 215, 132, 201, 32)
        display.target = self
        display.action = #selector(chooseDisplay)
        let sharing = [
            (input, "允许键鼠控制", "对方可在此 Mac 上点击、拖动和输入文字。"),
            (exchangeText, "允许文本收发", "开启键鼠后，双方可手动发送和取回纯文本。"),
            (syncText, "双向自动同步", "新复制的文字会覆盖另一端剪贴板，切换应用仍有效。"),
            (exchangeFiles, "单文件传输", "每次收发都由你确认文件或保存位置。"),
            (shareSound, "系统声音", "对方可听到这台 Mac 的声音，不含麦克风。")
        ]
        for (index, row) in sharing.enumerated() {
            let (item, name, hint) = row
            let y = 166 + CGFloat(index) * 45
            desktopScope.rule(16, y, 396)
            desktopScope.put(WorkspaceStyle.text(name, 13, .medium), 16, y + 4, 334, 20)
            desktopScope.note(hint, 16, y + 24, 334)
            desktopScope.putSwitch(item, centerY: y + 22.5)
            item.setAccessibilityLabel(name)
            item.target = self
            item.action = #selector(refresh)
        }
        shareSound.setAccessibilityIdentifier("host-system-sound")
        exchangeText.setAccessibilityIdentifier("host-allow-text")
        syncText.setAccessibilityIdentifier("host-sync-text")

        form.put(scopePreview, 452, 0, 428, 330)
        scopePreview.section("可选的共享内容", "rectangle.on.rectangle", 0, 4, 420)
        scopePreview.put(WorkspaceStyle.card(), 0, 36, 428, 294)
        for (index, item) in [
            ("eye", "仅查看", "对方只能看到你选择的屏幕。", "适合演示，不需要键鼠权限。"),
            ("briefcase", "日常办公", "允许使用键鼠、手动收发文本和传单个文件。", "每次收发文件都要在这台 Mac 上确认。"),
            ("keyboard", "完整控制", "在日常办公基础上，允许自动同步文本和系统声音。", "复制密码等敏感文字前，请先停止同步。")
        ].enumerated() {
            let y = 36 + CGFloat(index) * 98
            if index > 0 { scopePreview.rule(16, y, 396) }
            let icon = NSImageView()
            icon.image = WorkspaceStyle.icon(item.0, WorkspaceStyle.accent, size: 18)
            icon.setAccessibilityElement(false)
            scopePreview.put(icon, 14, y + 13, 32, 24)
            scopePreview.put(WorkspaceStyle.text(item.1, 14, .semibold), 54, y + 15, 200, 21)
            if index == ClientSettings.Access.Preset.office.rawValue {
                scopePreview.put(WorkspaceStyle.text("推荐", 12, .semibold, WorkspaceStyle.actionText),
                                 366, y + 16, 46, 20)
            }
            scopePreview.note(item.2, 54, y + 41, 358)
            scopePreview.note(item.3, 54, y + 63, 358)
        }

        // File-only mode never grants desktop permissions. Show the choices
        // the local owner will have instead of an inactive desktop form.
        fileScope.section("单文件传输", "folder", 0, 4, 428)
        fileScope.put(WorkspaceStyle.card(), 0, 36, 428, 216)
        let steps = [
            ("person.crop.circle.badge.checkmark", "确认来访者", "收到请求后，请在 60 秒内选择发送、接收或拒绝。"),
            ("arrow.up.doc", "从此 Mac 发送", "选择一个文件并确认，对方只能下载这个文件。"),
            ("arrow.down.doc", "接收到此 Mac", "核对文件名和大小后再选保存位置，不覆盖同名文件。")
        ]
        for (index, step) in steps.enumerated() {
            let y = 36 + CGFloat(index) * 72
            if index > 0 { fileScope.rule(16, y, 396) }
            let icon = NSImageView()
            icon.image = WorkspaceStyle.icon(step.0, WorkspaceStyle.accent, size: 19)
            icon.setAccessibilityElement(false)
            fileScope.put(icon, 16, y + 21, 28, 30)
            fileScope.put(WorkspaceStyle.text(step.1, 14, .medium), 58, y + 13, 352, 21)
            fileScope.note(step.2, 58, y + 38, 352)
        }

        standbyToggle.target = self
        standbyToggle.action = #selector(toggleStandby)
        WorkspaceStyle.apply(.link, to: standbyToggle)
        standbyToggle.font = .systemFont(ofSize: 15, weight: .semibold)
        standbyToggle.alignment = .left
        standbyToggle.imagePosition = .imageLeading
        standbyToggle.setAccessibilityIdentifier("host-standby-settings")
        form.put(standbyToggle, 452, 405, 138, 30)
        standbySummary.alignment = .right
        form.put(standbySummary, 595, 412, 282, 20)
        form.put(standby, 452, 440, 428, 120)
        standby.put(WorkspaceStyle.card(), 0, 0, 428, 120)
        standby.put(WorkspaceStyle.text("登录时打开" + Identity.chinese, 13, .medium), 16, 10, 222, 21)
        standby.putButton(startup, x: 252, centerY: 20, width: 160)
        standby.rule(16, 40, 396)
        resumeLabel.font = .systemFont(ofSize: 13, weight: .medium)
        standby.put(resumeLabel, 16, 50, 334, 21)
        standby.putSwitch(resume, centerY: 60)
        standby.putSwitch(reuseScreen, centerY: 60)
        standby.rule(16, 80, 396)
        standby.put(WorkspaceStyle.text("待机时防止自动睡眠", 13, .medium), 16, 90, 334, 21)
        standby.putSwitch(keepAwake, centerY: 100)
        setStandbyExpanded(false)
        for (item, name) in [(resume, "打开应用时恢复待机"), (reuseScreen, "本次待机复用系统选屏"),
                             (keepAwake, "待机时防止自动睡眠")] {
            item.setAccessibilityLabel(name)
            item.target = self
            item.action = #selector(refresh)
        }
        reuseScreen.setAccessibilityIdentifier("reuse-system-display")

        idTest.setAccessibilityIdentifier("prepare-id-test")
        confirmTest.setAccessibilityIdentifier("start-id-test")
        for button in [inspect, idTest, preflight] {
            WorkspaceStyle.apply(.secondary, to: button)
        }
        bottom.putAction(inspect, x: 24, width: 114)
        bottom.putAction(idTest, x: 146, width: 120)
        bottom.putAction(preflight, x: 274, width: 122)
        for button in [action, confirmTest, configure] {
            bottom.putAction(button, x: 714, width: 166)
        }
        for (button, selector) in [
            (copyID, #selector(copyIdentity)), (serverButton, #selector(openSettings)),
            (password, #selector(preparePassword)), (recording, #selector(requestRecording)),
            (accessibility, #selector(requestInput)), (startup, #selector(changeLogin)),
            (resetButton, #selector(resetIdentity)), (inspect, #selector(selfCheck)),
            (preflight, #selector(standbyCheck)),
            (idTest, #selector(prepareIDTest)), (confirmTest, #selector(beginIDTest)),
            (action, #selector(toggle)), (configure, #selector(openSettings))
        ] {
            button.target = self
            button.action = selector
        }
        WorkspaceStyle.help(copyID, "把本机设备 ID 复制到剪贴板。只发给你信任的人，复制不会开启共享。")
        WorkspaceStyle.help(configure, "打开服务器设置。两台 Mac 需要使用同一份配置才能按 ID 连接。")
        WorkspaceStyle.help(serverButton, "打开服务器设置。双方要通过 ID 连接才需要配置，按地址直连可留空。")
        WorkspaceStyle.help(resetButton, "确认后删除当前服务器上的本机身份、访问密码和恢复授权，下次会换 ID。日常无需重置。")
        WorkspaceStyle.help(method, "推荐「每次询问」，每次来访由你同意。无人值守允许验证后直接连接。只传文件请选择「仅收发文件」。")
        for (index, text) in ["推荐。每次都要你在本机确认。", "只在需要离开这台 Mac 后仍能登录时使用。验证通过就能连接。",
                              "只允许一次传一个文件，无需开放屏幕和键鼠。"].enumerated() {
            method.setToolTip(text, forSegment: index)
        }
        WorkspaceStyle.help(guide, "检查录屏与键鼠权限，核对当前运行的应用位置。也可临时选择一块屏幕，不会自动开始共享。")
        WorkspaceStyle.help(resolution, "推荐「自动」，跟随画质选择。卡顿时可降到 720p，原始像素更清楚但需要更多带宽。")
        WorkspaceStyle.help(input, "需有系统授权并允许本次控制，对方才能移动鼠标和打字。关闭键鼠也会关闭文本收发。")
        WorkspaceStyle.help(exchangeText, "需允许键鼠且双方开启文本。已配对设备可直接收发，其余每次需在本机验证。关闭后也会停止自动同步。")
        WorkspaceStyle.help(syncText, "双方开启后，即使切换应用，新复制的纯文本也会自动传给对方，可能包含密码。可在共享浮窗停止。")
        WorkspaceStyle.help(exchangeFiles, "每次都要在这台 Mac 上确认文件或保存位置，不会共享整个文件夹。仅收发文件模式下必须开启。")
        WorkspaceStyle.help(keepAwake, "在被控待机时防止空闲睡眠，会增加耗电。合盖或手动睡眠仍会断开。")
        WorkspaceStyle.help(resume, "下次启动时，授权仍有效就自动接听。停止被控会取消恢复。")
        WorkspaceStyle.help(reuseScreen, "允许断开后再次连接。停止被控、睡眠、退出或系统拒绝后失效。")
        WorkspaceStyle.help(inspect, "不确定能否共享时，先用生成的测试图检查画面处理和模拟输入。不录屏、不联网。")
        WorkspaceStyle.help(preflight, "检查无人值守还缺什么，或查看本次运行记录。只检查本机，不会试连或申请权限。")
        WorkspaceStyle.help(confirmTest, "临时向已配置的服务器登记 3 分钟。只在你同意后发测试图，不共享桌面和键鼠。")
    }

    @objc private func toggleStandby() {
        setStandbyExpanded(standby.isHidden)
        if !standby.isHidden { standby.scrollToVisible(standby.bounds) }
    }

    private func setStandbyExpanded(_ expanded: Bool) {
        standby.isHidden = !expanded
        standbyToggle.image = WorkspaceStyle.icon(expanded ? "chevron.down" : "chevron.right",
                                                  WorkspaceStyle.actionText, size: 12, weight: .semibold)
        standbyToggle.setAccessibilityExpanded(expanded)
        standbyToggle.setAccessibilityValue(expanded ? "已展开" : "已折叠")
        WorkspaceStyle.help(standbyToggle, (expanded ? "收起" : "展开") + "登录项、待机恢复和自动睡眠设置。")
    }

    @objc private func changeScope() {
        guard preset.isEnabled, !host.enabled, !host.busy, enabling == nil, !awaitingIdentity, recordError == nil,
              method.selectedSegment != 2, let choice = ClientSettings.Access.Preset(rawValue: preset.selectedSegment)
        else { refresh(); return }
        let draft = choice.access
        input.state = draft.input ? .on : .off
        exchangeText.state = draft.exchangesText ? .on : .off
        syncText.state = draft.syncsText ? .on : .off
        exchangeFiles.state = draft.files && exchangeFiles.isEnabled ? .on : .off
        shareSound.state = draft.audio ? .on : .off
        refresh()
    }

    private func showScope(_ options: HostOptions, preview: Bool) {
        // A temporary screen in "ask" mode precludes a separate file transfer.
        // Never label those restricted options as the full office preset.
        let choice = ClientSettings.Access.Preset.allCases.first { preset in
            let access = preset.access
            return options.input == access.input && options.allowsFiles == access.files
                && options.allowsClipboard == access.exchangesText && options.allowsAutoClipboard == access.syncsText
                && options.allowsAudio == access.audio
        }
        preset.selectedSegment = choice?.rawValue ?? -1
        scopeHint.textColor = options.allowsAutoClipboard ? WorkspaceStyle.caution : .secondaryLabelColor
        scopePreview.isHidden = !preview
        desktopScope.isHidden = preview || !options.allowsDesktop
        fileScope.isHidden = preview || options.allowsDesktop
        let anchor = preview ? scopePreview.frame.maxY : (options.allowsDesktop ? desktopScope.frame.maxY : fileScope.frame.maxY)
        standbyToggle.frame.origin.y = anchor + 11
        standbySummary.frame.origin.y = anchor + 18
        standby.frame.origin.y = anchor + 46
        if preview || !options.allowsDesktop { return }
        if !exchangeFiles.isEnabled && method.selectedSegment == 0 && host.environment.recheck?.screen.chosen != nil {
            if options.allowsAutoClipboard {
                scopeHint.stringValue = options.allowsAudio
                    ? "自定义 · 本次选屏不传文件。已选声音，自动同步会覆盖剪贴板。"
                    : "自定义 · 本次选屏不传文件。自动同步会覆盖剪贴板。"
            } else {
                scopeHint.stringValue = choice == .viewOnly ? "本次选屏仅共享画面。" : "自定义 · 本次选屏不传文件，按下面的开关共享。"
            }
        } else {
            switch choice {
            case .viewOnly: scopeHint.stringValue = "只共享所选屏幕，对方无法操作此 Mac。"
            case .office: scopeHint.stringValue = "允许键鼠、手动收发文字和逐次确认的单文件传输。"
            case .full: scopeHint.stringValue = "允许键鼠、文件和系统声音。自动同步会覆盖剪贴板。"
            case nil: scopeHint.stringValue = "自定义范围，按下面的开关共享。"
            }
        }
    }

    var currentOptions: HostOptions {
        let n = resolution.indexOfSelectedItem
        let onlyFiles = method.selectedSegment == 2
        return HostOptions(
            mode: onlyFiles ? .files : (method.selectedSegment == 1 ? .unattended : .ask),
            input: !onlyFiles && input.state == .on,
            resume: resume.state == .on, keepAwake: keepAwake.state == .on,
            resolution: HostResolution.allCases.indices.contains(n) ? HostResolution.allCases[n] : .automatic,
            displayUUID: !onlyFiles && validSelection ? selection.first : nil,
            additionalDisplays: !onlyFiles && validSelection && selection.count > 1
                ? Array(selection.dropFirst()) : nil,
            exchange: HostExchange(
                clipboard: !onlyFiles && input.state == .on && exchangeText.state == .on,
                files: onlyFiles || exchangeFiles.state == .on,
                audio: method.selectedSegment == 0 && shareSound.state == .on,
                autoClipboard: !onlyFiles && input.state == .on && exchangeText.state == .on && syncText.state == .on,
                unattendedAudio: method.selectedSegment == 1 && shareSound.state == .on))
    }

    func loadRecord(readIdentity: Bool = false) throws {
        settings = try host.storage.store.load()
        preparingTest = false
        record = nil
        passwordDraft = false
        recordError = nil
        // A legacy keychain ACL may prompt despite an LAContext requesting
        // noninteractive access. Opening this panel must never request a secret.
        awaitingIdentity = settings.server != nil && !host.enabled && !readIdentity
        if settings.server != nil && !host.enabled && readIdentity {
            do { record = try host.storage.record(for: settings, interactive: true) } catch { recordError = error }
        }
        loadedGeneration = record?.generation
        let defaults = try HostOptions.defaults()
        let options = host.options ?? record?.options ?? defaults
        method.selectedSegment = options.mode == .files ? 2 : (options.mode == .unattended ? 1 : 0)
        input.state = options.input ? .on : .off
        shareSound.state = options.allowsAudio ? .on : .off
        exchangeText.state = options.allowsClipboard ? .on : .off
        syncText.state = options.allowsAutoClipboard ? .on : .off
        exchangeFiles.state = options.allowsFiles ? .on : .off
        offeredSelection = nil
        reuseScreen.state = .off
        keepAwake.state = options.keepAwake ? .on : .off
        resume.state = options.resume ? .on : .off
        resolution.selectItem(at: HostResolution.allCases.firstIndex(of: options.resolution) ?? 0)
        loadDisplays(preferred: options.displayIDs)
        refresh()
        // Compare the populated form, including automatic screen selection,
        // without reading any credentials or rechecking system permissions.
        loadedOptions = currentOptions
    }

    private func loadDisplays(preferred: [String]) {
        displays = host.testingID ? [] : host.environment.displays()
        selection = preferred.isEmpty ? Array(displays.prefix(1).map(\.uuid)) : preferred
        display.removeAllItems()
        for (i, item) in displays.enumerated() {
            display.addItem(withTitle: "\(i+1) · " + item.name)
            display.lastItem?.tag = i
        }
        if !validSelection {
            display.addItem(withTitle: host.testingID ? "仅发送测试图" : "所选显示器不可用")
            display.lastItem?.tag = -3
            display.selectItem(withTag: -3)
        } else if selection.count > 1 {
            display.addItem(withTitle: "已选择 \(selection.count) 块屏幕")
            display.lastItem?.tag = -2
            display.selectItem(withTag: -2)
        } else if let index = displays.firstIndex(where: { $0.uuid == selection.first }) {
            display.selectItem(at: index)
        }
        if displays.count > 1 {
            display.menu?.addItem(.separator())
            display.addItem(withTitle: "选择多块屏幕…")
            display.lastItem?.tag = -1
        }
        WorkspaceStyle.help(display, host.testingID ? "只发送测试图，不采集屏幕。" :
            "建议只选要分享的屏幕。对方只能切换你勾选的屏幕，一次看一块。" + (validSelection ? "已选 " + screenSummary : "请重新选择。"))
    }

    @objc private func chooseDisplay() {
        guard !host.enabled else { return }
        let tag = display.selectedTag()
        if displays.indices.contains(tag) {
            selection = [displays[tag].uuid]
        } else if tag == -1 {
            let snapshot = displays
            let previous = selection
            let alert = WorkspaceStyle.alert("display.2")
            alert.messageText = "选择允许切换的屏幕"
            alert.informativeText = "一次只共享一块屏幕。对方可以在勾选的屏幕之间切换，之后接入的屏幕不会加入。"
            let list = NSView(frame: NSRect(x: 0, y: 0, width: 352, height: CGFloat(snapshot.count * 34)))
            var rows = [NSButton]()
            for (i, item) in snapshot.enumerated() {
                let caption = "\(i+1) · \(item.name)   \(Int(item.pixels.width)) × \(Int(item.pixels.height))"
                let button = WorkspaceCheckbox(checkboxWithTitle: caption, target: nil, action: nil)
                WorkspaceStyle.help(button, "勾选后，对方可以切换到这块屏幕。建议只勾选必需的屏幕。" + caption)
                button.state = previous.contains(item.uuid) ? .on : .off
                button.frame = NSRect(x: 2, y: list.bounds.height - CGFloat((i + 1) * 34), width: 343, height: 30)
                button.setAccessibilityLabel(caption)
                rows.append(button)
                list.addSubview(button)
            }
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 370, height: min(272, list.bounds.height)))
            scroll.drawsBackground = false
            scroll.documentView = list
            scroll.hasVerticalScroller = snapshot.count > 8
            scroll.contentView.scroll(to: CGPoint(x: 0, y: max(0, list.bounds.height - 272)))
            alert.accessoryView = scroll
            WorkspaceStyle.help(alert.addButton(withTitle: "使用选中屏幕"), "只允许对方看到选中的屏幕，不会立即开始共享。")
            WorkspaceStyle.help(alert.addButton(withTitle: "取消"), "放弃本次选择，保留原设置。")
            while alert.runModal() == .alertFirstButtonReturn {
                let checked = zip(snapshot, rows).compactMap { item, box in box.state == .on ? item.uuid : nil }
                guard (1...32).contains(checked.count) else {
                    alert.informativeText = "请选择 1 至 32 块屏幕。"
                    continue
                }
                selection = previous.filter { checked.contains($0) } + checked.filter { !previous.contains($0) }
                break
            }
        }
        loadDisplays(preferred: selection)
        refresh()
    }

    func settingsChanged() {
        if (try? host.storage.store.load()) != settings {
            do { try loadRecord() } catch {
                recordError = error
                refresh()
            }
        } else {
            refresh()
        }
    }

    @objc private func recheckSystemPermissions() {
        host.environment.recheck?.refresh()
        refresh()
    }

    @objc func refresh() {
        let configured = settings.server != nil
        let onlyFiles = method.selectedSegment == 2
        let report = onlyFiles ? nil : host.environment.permissionReport()
        let picked = host.environment.recheck?.screen.chosen
        let choosing = host.environment.recheck?.screen.result == .choosing
        let screenOK = report?.recording == true && picked == nil && !choosing
        let keysOK = report?.post == true
        let enabled = host.enabled
        let canRead = !enabled && !host.busy && enabling == nil
        let canTest = canRead && configured && settings.connection.proxy == .direct && picked == nil
            && !choosing && host.environment.recheck?.screen.result != .checking
        if !canTest { preparingTest = false }
        idTest.isEnabled = canTest
        idTest.title = preparingTest ? "取消测试" : "ID 测试图…"
        confirmTest.isHidden = !preparingTest
        confirmTest.isEnabled = preparingTest
        configure.isHidden = configured || enabled
        let needsIdentity = configured && !enabled && (awaitingIdentity || recordError != nil)
        readIdentity.isHidden = !needsIdentity || preparingTest
        readIdentity.isEnabled = !readIdentity.isHidden && canRead && settings.connection.proxy == .direct
        action.isHidden = preparingTest || !configure.isHidden || needsIdentity
        heading.stringValue = readIdentity.isHidden ? "允许访问此 Mac" : "先读取本机身份"
        state.frame.size.width = readIdentity.isHidden ? 420 : 230
        detail.frame.size.width = readIdentity.isHidden ? 856 : 666
        let editable = canRead && !awaitingIdentity && recordError == nil
        let systemSelection = method.selectedSegment == 1 ? host.environment.recheck?.screen.systemSelection : nil
        if offeredSelection != systemSelection {
            offeredSelection = systemSelection
            reuseScreen.state = host.temporaryStandby ? .on : .off
            if systemSelection != nil { setStandbyExpanded(true) }
        }
        resume.isHidden = systemSelection != nil
        reuseScreen.isHidden = systemSelection == nil
        reuseScreen.isEnabled = editable && systemSelection != nil
        resumeLabel.stringValue = systemSelection == nil ? "打开应用时恢复待机" : "本次待机复用系统选屏"
        if let picked, !enabled && !onlyFiles {
            if selection != [picked.uuid] { loadDisplays(preferred: [picked.uuid]) }
            resume.state = .off
            if method.selectedSegment == 0 { exchangeFiles.state = .off }
        }
        let options = currentOptions
        let auto = options.mode == .unattended
        let selected = (try? options.screens(in: displays)) ?? []
        let temporary = canUseTemporaryDisplay(options, screens: selected)
        let manualScreen = !screenOK && !onlyFiles && (temporary || host.environment.canTryScreenKit(options, screens: selected))
        let savedSecret = record?.verifier != nil
        state.stringValue = "●  " + (host.busy ? "正在验证" : host.status)
        state.textColor = host.session != nil ? WorkspaceStyle.danger : (host.registered ? WorkspaceStyle.positive : .secondaryLabelColor)
        detail.textColor = host.warning != nil || recordError != nil ? WorkspaceStyle.caution : .secondaryLabelColor
        if preparingTest {
            detail.stringValue = "向已配置的服务器注册临时 ID，3 分钟后停止。来访需确认，只发测试图，不共享桌面或键鼠。"
        } else if host.testingID {
            detail.stringValue = host.detail
        } else if needsIdentity && settings.connection.proxy != .direct {
            detail.stringValue = "请先在「设置 → 连接与网络」选择「不使用代理」，再读取本机身份。"
        } else if let recordError {
            detail.stringValue = recordError.localizedDescription
        } else if needsIdentity {
            detail.stringValue = "从钥匙串载入本机 ID 和上次的设置，可能需要解锁。读取后可调整下方选项，确认前不会共享。"
        } else if !configured {
            detail.stringValue = "尚未配置 ID 服务器。按地址连接请按 ⌘J，也可先离线自检。"
        } else if enabled || host.warning != nil {
            detail.stringValue = host.detail
        } else if settings.connection.proxy != .direct {
            detail.stringValue = "当前不支持代理连接。请在连接与网络中选择「不使用代理」。"
        } else if onlyFiles {
            detail.stringValue = "仅允许单文件传输。无需屏幕录制或辅助功能权限。"
        } else if options.displayUUID == nil {
            detail.stringValue = "没有可共享的显示器。请接入或重新选择本机显示器。"
        } else if systemSelection != nil && !temporary {
            detail.stringValue = "开启「本次待机复用系统选屏」后，本次运行可免批准接听。长期恢复需取消选屏并获录屏许可。"
        } else if picked != nil && auto && !temporary {
            detail.stringValue = "应用内选屏仅限「每次询问」。请先取消选屏，申请录屏许可或改用「系统选屏」。"
        } else if picked != nil && !manualScreen {
            detail.stringValue = "选屏已失效或屏幕发生变化。请在「系统权限」取消后重新选屏。"
        } else if !screenOK && !manualScreen {
            detail.stringValue = auto
                ? "可申请录屏权限并记住所选屏幕，或在「系统权限」用「系统选屏」开启本次无人值守。"
                : "在「系统权限」点击显示器验证录屏，或用「系统选屏」。仅收发文件无需录屏。"
        } else if options.input && !keysOK {
            detail.stringValue = "这台 Mac 尚未允许键鼠操作。请在「系统权限」核对授权，也可关闭键鼠后仅查看。"
        } else if temporary {
            detail.stringValue = "本次待机尝试复用系统选屏，整屏内容均可能可见。停止、休眠、退出或系统拒绝时结束。"
        } else if picked != nil {
            detail.stringValue = "整屏内容均可能可见。断开后自动停止。单独收发文件可选「仅收发文件」，无需选屏。"
        } else if auto {
            detail.stringValue = "记住所选屏幕，来访无需重选。原屏不可用或系统拒绝时停止。登录后自动待机需开启登录项和恢复待机。"
        } else {
            detail.stringValue = "关闭主窗口后仍可在菜单栏查看状态。退出\(Identity.chinese)会立即停止共享。"
        }
        detail.toolTip = detail.stringValue
        let id = host.deviceID ?? record?.id
        identity.stringValue = id ?? (awaitingIdentity || recordError != nil ? "尚未读取" : "启用后分配")
        copyID.isHidden = needsIdentity
        resetButton.isHidden = needsIdentity
        copyID.isEnabled = id != nil
        directory.stringValue = configured ? "已配置" : "未配置"
        WorkspaceStyle.help(directory, "在「设置 → 服务器」中核对地址和公钥。")
        let paired = host.hasTrustedViewer || record?.activeTrustedViewer != nil
        let repair = host.needsPairingRepair || record?.needsPairingRepair == true
        explanation.stringValue =
            auto
            ? (paired
                ? "已配对。对方可用可信设备或独立密码免批准连接。停止被控后可撤销信任。"
                : "独立密码可免批准连接。首次启动后停止被控，点「读取身份」添加可信设备，即可免输密码。")
            : "接到请求后，在这台 Mac 上核对来访者，再选择接受或拒绝。"
        if repair && auto {
            explanation.stringValue = "旧版配对公钥已停用。请停止被控，点「重新配对」，核对控制端新版显示的公钥。"
        }
        if onlyFiles {
            explanation.stringValue = "每次都要由本机用户选择文件或保存位置。不会共享目录、屏幕、键鼠和剪贴板。"
        }
        if host.testingID {
            explanation.stringValue = "上方为临时 ID。对方选「仅查看」，本机点「仅发测试图」。不开放桌面、键鼠、声音、文本或文件。"
        }
        methodPreview.isHidden = !needsIdentity
        method.isHidden = needsIdentity
        explanation.isHidden = needsIdentity
        trust.isHidden = needsIdentity || !auto
        trust.title = repair ? "重新配对…" : (paired ? "撤销设备信任…" : "添加可信设备…")
        trust.isEnabled = editable && savedSecret && !passwordDraft && recordError == nil
        modeAdvice.isHidden = needsIdentity || auto
        modeAdvice.textColor = savedSecret ? WorkspaceStyle.caution : .secondaryLabelColor
        if savedSecret {
            modeAdvice.stringValue = "开启此模式会清除原无人值守密码和设备信任。"
        } else {
            modeAdvice.stringValue = onlyFiles ? "可随时取消收发。"
                : (options.input ? "每次可单独决定是否允许键鼠控制。" : "如需对方操作，请在「共享内容」中开启键鼠。")
        }
        WorkspaceStyle.help(trust, paired
            ? "确认后，这台设备不能再免密码连接，原访问密码仍有效。更改信任会取消恢复待机。"
            : "仅信任自己核对过的控制端，配对后可以免密码连接。首次设好密码并启动一次无人值守后，先停止被控再管理信任。")
        WorkspaceStyle.help(password, "无人值守需要独立访问密码。建议随机生成，不要使用开机密码。更换后原设备信任会撤销。")
        password.isHidden = needsIdentity || !auto || enabled
        password.title = savedSecret ? "更换访问密码…" : "设置访问密码…"
        password.isEnabled = configured && editable && recordError == nil
        for field: NSControl in [method, input, display, resolution, resume, keepAwake] {
            field.isEnabled = editable
        }
        exchangeText.isEnabled = editable && options.input
        if !options.input { exchangeText.state = .off }
        syncText.isEnabled = editable && options.allowsClipboard
        if !options.allowsClipboard { syncText.state = .off }
        exchangeFiles.isEnabled = editable && !onlyFiles
        shareSound.isEnabled = editable && !onlyFiles
        WorkspaceStyle.help(shareSound, "只共享系统声音，不含麦克风。" + (auto
            ? "无人值守时，验证通过且对方请求声音后将共享系统声音，无需再次确认。"
            : "双方为本次连接单独确认后才会共享系统声音。"))
        if onlyFiles { shareSound.state = .off }
        if picked != nil && !onlyFiles {
            for field: NSControl in [display, resume] { field.isEnabled = false }
            if !auto { exchangeFiles.isEnabled = false }
        }
        if onlyFiles {
            for field: NSControl in [input, display, resolution] { field.isEnabled = false }
            input.state = .off
            exchangeFiles.state = .on
        }
        preset.isEnabled = editable && !onlyFiles
        showScope(options, preview: needsIdentity)
        if screenOK { requestedScreen = false }
        if keysOK { requestedInput = false }
        recording.title = screenOK ? "已允许" : (manualScreen ? "可尝试一次" : (requestedScreen ? "验证录屏…" : "请求录屏权限…"))
        if picked != nil { recording.title = "已选单屏" }
        recording.isEnabled = canRead && !screenOK && !manualScreen && !choosing && picked == nil
            && host.environment.recheck?.screen.result != .checking
        WorkspaceStyle.help(recording, requestedScreen ? "打开「系统权限」，查询可共享的显示器（⌥⌘S）。"
            : "共享桌面才需要录屏权限。点这里向 macOS 申请（⌥⌘S）。允许后仍要你开启被控。")
        accessibility.title = keysOK ? "已允许" : (requestedInput ? "修复键鼠授权…" : "请求键鼠权限…")
        accessibility.isEnabled = canRead && !keysOK
        WorkspaceStyle.help(accessibility, requestedInput ? "打开「系统权限」，分别核对键鼠操作和辅助功能（⌥⌘K）。"
            : "仅查看时无需开启。需要对方操作时再申请键鼠权限（⌥⌘K），不会申请输入监控。")
        permissionStatus.stringValue = report?.summary ?? ""
        permissionStatus.toolTip = report?.explanation
        permissionStatus.setAccessibilityHelp(report?.explanation)
        permissionHint.stringValue = report?.nextStep ?? "无需授予系统录屏或键鼠权限。"
        if !onlyFiles, let audit = host.environment.recheck {
            if temporary { permissionHint.stringValue = "仅本次待机，重新连接仍需系统允许。" }
            else if manualScreen { permissionHint.stringValue = picked == nil
                ? "系统已列出显示器，仅限一次手动确认。" : "已选单屏，仅限本次手动确认。"
            }
            if audit.running { permissionHint.stringValue = "正在复核系统权限…" }
            else if audit.conflicts != 0 { permissionHint.stringValue = "两次检查结果不同，请打开「系统权限」核对。" }
            else if audit.unavailable { permissionHint.stringValue = "未完成独立复查，请按 ⌘R 重试。" }
        }
        WorkspaceStyle.help(recheck, "重新读取当前版本的系统权限，不会申请授权。更改系统设置后请按 ⌘R 复查。"
            + (host.environment.recheck?.label ?? ""))
        permissionHint.toolTip = "系统设置与这里不一致时，点「系统权限」核对当前运行的应用位置。"
        recording.setAccessibilityLabel("屏幕录制，" + (onlyFiles ? "无需授权" : recording.title))
        accessibility.setAccessibilityLabel("键鼠控制，" + (onlyFiles ? "无需授权" : accessibility.title))
        if host.testingID { permissionHint.stringValue = "测试图不需要录屏或键鼠权限。" }
        if onlyFiles || host.testingID {
            WorkspaceStyle.help(recording, "当前不共享屏幕，无需授予录屏权限。")
            WorkspaceStyle.help(accessibility, "当前不允许控制这台 Mac，无需授予键鼠权限。")
            recording.title = "无需授权"
            accessibility.title = "无需授权"
            recording.isEnabled = false
            accessibility.isEnabled = false
        }
        let loginSummary: String
        switch login.state {
        case .disabled: startup.title = "添加登录项…"; loginSummary = "手动启动"
        case .enabled: startup.title = "已开启 · 关闭…"; loginSummary = "登录时打开"
        case .approval: startup.title = "前往批准…"; loginSummary = "登录项待批准"
        case .unavailable: startup.title = "系统设置…"; loginSummary = "登录项待核对"
        }
        let standbyMode = systemSelection == nil ? (options.resume ? "恢复待机" : "手动待机")
            : (reuseScreen.state == .on ? "复用选屏" : "不复用选屏")
        standbySummary.stringValue = [loginSummary, standbyMode, options.keepAwake ? "保持唤醒" : "允许睡眠"]
            .joined(separator: " · ")
        WorkspaceStyle.help(startup, "登录 macOS 后自动打开应用。要自动接听还需单独开启恢复待机。")
        startup.isEnabled = host.session == nil && !host.busy
        resetButton.isEnabled = configured && editable && id != nil
        inspect.isEnabled = !host.busy && host.session == nil && host.file == nil
        if host.testingID { action.rename("停止测试") }
        else if enabled { action.rename(onlyFiles ? "停止收发" : "停止被控") }
        else { action.rename(onlyFiles ? "开始收发…" : "开始被控…") }
        WorkspaceStyle.help(idTest, preparingTest ? "取消准备，不向服务器登记临时 ID。"
            : "仅在需要验证连接时使用。下一步确认后才登记临时 ID，只发测试图，不录屏。")
        let actionHelp: String
        if host.testingID {
            actionHelp = "停止临时 ID 接听，结束本次测试。"
        } else if enabled {
            actionHelp = "立即断开本机连接并停止接听，同时取消自动恢复待机。"
        } else if onlyFiles {
            actionHelp = "确认后允许请求单文件传输，仍需你在本机选择文件或保存位置。"
        } else {
            actionHelp = "核对访问方式和共享内容，确认后这台 Mac 才会接听。"
        }
        WorkspaceStyle.help(action, actionHelp)
        WorkspaceStyle.apply(enabled ? .danger : .primary, to: action)
        action.isEnabled =
            enabled
            || (editable && configured && settings.connection.proxy == .direct
                && (onlyFiles
                    || ((screenOK || manualScreen) && (!options.input || keysOK) && options.displayUUID != nil)))
        preflight.isEnabled = !host.busy && host.session == nil && host.file == nil
        readinessPanel?.render(readiness())
    }

    private func canUseTemporaryDisplay(_ options: HostOptions, screens: [HostDisplay]) -> Bool {
        guard let temporarySelection, let audit = host.environment.recheck, audit.permitsScreen else { return false }
        return audit.screen.permitsStandby(temporarySelection, options: options, screens: screens)
    }

    @objc private func modeChanged() {
        shareSound.state = .off
        syncText.state = .off
        reuseScreen.state = .off
        if method.selectedSegment != 2 {
            exchangeFiles.state = record?.options.allowsFiles == true && record?.options.mode != .files ? .on : .off
        }
        refresh()
    }
    @objc private func copyIdentity() {
        guard let value = host.deviceID ?? record?.id else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
    @objc private func openSettings() { showSettings?() }

    @objc private func showPermissionGuide() { openPermissionGuide?() }

    @objc private func requestRecording() {
        guard recording.isEnabled, !host.enabled, !host.busy else { return }
        defer { refresh() }
        guard !host.environment.canCapture() else { return }
        if requestedScreen {
            if let openPermissionGuide { openPermissionGuide() }
            else { openPrivacy("Privacy_ScreenCapture") }
            return
        }
        requestedScreen = true
        _ = host.environment.requestScreenAccess()
        host.environment.recheck?.refresh()
    }
    @objc private func requestInput() {
        guard accessibility.isEnabled, !host.enabled, !host.busy else { return }
        defer { refresh() }
        guard !host.environment.inputAccess() else { return }
        // Don't launch System Settings on top of a pending system prompt.
        if requestedInput {
            if let openPermissionGuide { openPermissionGuide() }
            else { openPrivacy("Privacy_Accessibility") }
            return
        }
        requestedInput = true
        _ = host.environment.requestPostAccess()
        host.environment.recheck?.refresh()
    }
    private func openPrivacy(_ section: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + section) {
            NSWorkspace.shared.open(url)
        }
    }

    private func confirm(_ title: String, _ note: String, _ button: String) -> Bool {
        let destructive = ["重置身份", "撤销信任", "清除旧记录"].contains(button)
        let alert = WorkspaceStyle.alert("lock.shield", warning: destructive)
        alert.messageText = title
        alert.informativeText = note
        let confirm = alert.addButton(withTitle: button)
        confirm.hasDestructiveAction = destructive
        WorkspaceStyle.help(confirm, note)
        WorkspaceStyle.help(alert.addButton(withTitle: "取消"), "保持原设置，关闭提示。")
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func startConfirmation(desktop: Bool, note: String) -> WorkspaceAlert {
        let alert = WorkspaceStyle.alert(desktop ? "display" : "folder")
        alert.messageText = desktop ? "在此 Mac 上开启远程访问？" : "开启单文件收发？"
        alert.informativeText = note
        WorkspaceStyle.help(alert.addButton(withTitle: "确认开启"), "按上方列出的范围开始接听。请先确认只开放必要的内容。")
        WorkspaceStyle.help(alert.addButton(withTitle: "取消"), "取消开启，不接听新的请求。")
        alert.window.animationBehavior = .none
        alert.layout()
        return alert
    }

    // The system picker can leave this window inactive. Attach to the
    // settings window and draw after AppKit has created the sheet's backing
    // store, without entering a nested runModal loop or waiting for a key.
    static func showStartConfirmation(
        _ alert: WorkspaceAlert, on owner: NSWindow, completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        alert.beginSheetModal(for: owner, completionHandler: completion)
        let panel = alert.window
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.display()
        CATransaction.flush()
    }

    @objc private func changeLogin() {
        guard host.session == nil else { return }
        let state = login.state
        if state == .approval || state == .unavailable {
            login.manage()
            return
        }
        let enable = state == .disabled
        guard
            confirm(
                enable ? "登录时打开\(Identity.chinese)？" : "关闭\(Identity.chinese)的登录项？",
                "此选项只控制登录 macOS 后是否打开应用。恢复被控待机还需要单独开启并确认。",
                enable ? "添加登录项" : "关闭登录项")
        else { return }
        Task { @MainActor [weak self] in
            guard let self, self.host.session == nil else { return }
            do { try await self.login.change(enable) } catch { self.showWorkspaceError(error) }
            self.refresh()
        }
    }

    @objc private func preparePassword() {
        do { _ = try editPassword() } catch { showWorkspaceError(error) }
    }
    private func editPassword() throws -> Bool {
        guard !host.enabled, !awaitingIdentity, settings.server != nil, recordError == nil else { return false }
        var candidate = try record ?? HostRecord.create(for: settings)
        let prompt = WorkspaceStyle.alert("key")
        prompt.messageText = "设置远程访问密码"
        prompt.informativeText = "请使用 16–128 位独立密码。开始被控并通过本机验证后，仅把校验信息保存在钥匙串。"
        let first = NSSecureTextField()
        let second = NSSecureTextField()
        first.placeholderString = "远程访问密码"
        second.placeholderString = "再次填写"
        first.setAccessibilityLabel("远程访问密码")
        second.setAccessibilityLabel("再次填写远程访问密码")
        WorkspaceStyle.help(first, "填写独立的远程访问密码。推荐随机生成，不要用开机密码。")
        WorkspaceStyle.help(second, "再填一次同样的密码，确认没有输错。")
        let stack = NSStackView(views: [first, second])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        for field in [first, second] {
            field.bezelStyle = .roundedBezel
            field.controlSize = .large
            field.widthAnchor.constraint(equalToConstant: 396).isActive = true
        }
        stack.frame = NSRect(origin: .zero, size: stack.fittingSize)
        prompt.accessoryView = stack
        prompt.window.initialFirstResponder = first
        if candidate.trustedViewer != nil { prompt.informativeText += " 更换密码将撤销已配对设备的信任。" }
        WorkspaceStyle.help(prompt.addButton(withTitle: "使用密码"), "将这个密码作为草稿，确认开始被控并通过本机验证后才会保存校验信息。")
        WorkspaceStyle.help(prompt.addButton(withTitle: "取消"), "不更改密码。")
        WorkspaceStyle.help(prompt.addButton(withTitle: "随机生成…"), "生成一个独立密码供你保存，推荐使用。")
        prompt.requireInput([first, second])
        defer {
            first.stringValue = ""
            second.stringValue = ""
        }
        while true {
            let answer = prompt.runModal()
            if answer == .alertThirdButtonReturn {
                let generated = HostPassword.generate()
                let alert = WorkspaceStyle.alert("lock")
                alert.messageText = "请先安全保存这个密码"
                alert.informativeText = "仅在这里显示一次。可以选择下方文字复制，不会自动写入剪贴板。"
                let value = NSTextField(labelWithString: generated)
                value.font = .monospacedSystemFont(ofSize: 16, weight: .medium)
                value.isSelectable = true
                value.frame = NSRect(x: 0, y: 0, width: 320, height: 28)
                alert.accessoryView = value
                WorkspaceStyle.help(alert.addButton(withTitle: "已保存，使用此密码"), "采用这个随机密码。请先将它保存在安全位置。")
                WorkspaceStyle.help(alert.addButton(withTitle: "取消"), "放弃本次选择，保留原设置。")
                defer { value.stringValue = "" }
                guard alert.runModal() == .alertFirstButtonReturn else { continue }
                try candidate.configure(mode: .unattended, secret: generated, confirmation: generated)
            } else if answer == .alertFirstButtonReturn {
                do {
                    try candidate.configure(
                        mode: .unattended, secret: first.stringValue, confirmation: second.stringValue)
                } catch {
                    prompt.informativeText = error.localizedDescription
                    continue
                }
            } else {
                return false
            }
            record = candidate
            passwordDraft = true
            refresh()
            return true
        }
    }

    private func identityError(_ error: Error) {
        if error as? SettingsIssue == .changedOnDisk {
            // Drop the obsolete draft. Let the owner explicitly read the
            // latest identity, including any newly changed trust.
            do { try loadRecord() } catch { recordError = error }
        }
        showWorkspaceError(error)
    }

    @objc private func changeTrust() {
        guard !host.enabled, !host.busy, !passwordDraft, let record, record.options.mode == .unattended else { return }
        let next: Data?
        if let key = record.activeTrustedViewer {
            guard confirm("撤销此设备的信任？", "公钥指纹 " + ViewerPair.fingerprint(key) + "。对方将不能再使用这把密钥登录。原访问密码仍有效。", "撤销信任") else { return }
            next = nil
        } else {
            let dialog = WorkspaceStyle.alert("link")
            dialog.messageText = record.needsPairingRepair ? "重新配对这台 Mac" : "信任一台控制端"
            dialog.informativeText = "在控制端的收藏设备菜单中选择「配对这台 Mac」，将对应本机 ID 的配对公钥粘贴到这里。只接受自己核对过的设备。"
            let field = CenteredTextField(frame: .zero)
            field.placeholderString = "粘贴控制端的配对公钥"
            field.frame.size = NSSize(width: 396, height: 34)
            field.setAccessibilityLabel("控制端配对公钥")
            WorkspaceStyle.help(field, "粘贴对方设备显示的配对公钥，下一步核对指纹。仅在需要免密码连接时设置。")
            dialog.accessoryView = field
            dialog.window.initialFirstResponder = field
            WorkspaceStyle.help(dialog.addButton(withTitle: "核对指纹"), "检查配对公钥。两台 Mac 上的指纹完全相同后才能信任。")
            WorkspaceStyle.help(dialog.addButton(withTitle: "取消"), "不添加新的可信设备。")
            dialog.requireInput([field])
            if record.needsPairingRepair {
                dialog.informativeText += " 请使用 B52 或更新版本重新显示公钥，无需忘记本机配对。"
                WorkspaceStyle.help(dialog.addButton(withTitle: "清除旧记录…"), "下一步确认后，只移除已停用的配对，保留本机身份和访问密码。")
            }
            let choice = dialog.runModal()
            if record.needsPairingRepair && choice == .alertThirdButtonReturn {
                guard confirm("清除已停用的配对记录？", "本机身份和访问密码将保留。恢复待机会取消。", "清除旧记录") else { return }
                next = nil
            } else {
                guard choice == .alertFirstButtonReturn else { return }
                guard let key = try? ViewerPair.parse(field.stringValue, for: record.id) else {
                    let warning = WorkspaceStyle.alert("exclamationmark.triangle", warning: true)
                    warning.messageText = "配对公钥无效或不属于本机 ID"
                    warning.informativeText = "请在新版控制端重新显示并复制此设备的配对公钥。"
                    warning.runModal()
                    return
                }
                guard confirm("两端公钥指纹一致吗？", ViewerPair.fingerprint(key) + "\n开启无人值守后，这台设备可免密码查看桌面，并在你允许时控制键鼠。更改信任会取消恢复待机。", "一致，信任此设备") else { return }
                next = key
            }
        }
        let snapshot = settings
        enabling = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.enabling = nil; self.refresh() }
            do {
                try await self.host.updateTrust(next, for: record, settings: snapshot)
                try self.loadRecord(readIdentity: true)
            } catch { self.identityError(error) }
        }
        refresh()
    }

    @objc private func resetIdentity() {
        guard !host.enabled,
            confirm(
                "重置此服务器上的被控身份？",
                "将移除当前身份、访问密码和自动恢复授权。下次启用会分配新 ID，原来的收藏需要更新。", "重置身份")
        else { return }
        do {
            try host.resetIdentity(settings: settings)
            try loadRecord()
        } catch { showWorkspaceError(error) }
    }

    @objc private func prepareIDTest() {
        guard idTest.isEnabled else { return }
        preparingTest.toggle()
        refresh()
    }

    @objc private func beginIDTest() {
        guard preparingTest, confirmTest.isEnabled else { return }
        preparingTest = false
        do {
            try host.startIDTest(settings: settings)
            do { try loadRecord() } catch {
                host.stop(error)
                throw error
            }
        } catch {
            refresh()
            showWorkspaceError(error)
        }
    }

    @objc private func readSavedIdentity() {
        guard readIdentity.isEnabled, !host.enabled, !host.busy, !preparingTest, enabling == nil,
              startAlert == nil, awaitingIdentity || recordError != nil else { return }
        do {
            guard try host.storage.store.load() == settings else { throw SettingsIssue.changedOnDisk }
            try loadRecord(readIdentity: true)
        } catch { showWorkspaceError(error) }
    }

    @objc private func toggle() {
        guard !preparingTest else { return }
        if host.enabled {
            host.stop()
            do { try loadRecord() } catch { showWorkspaceError(error) }
            return
        }
        guard !host.busy, enabling == nil, startAlert == nil else { return }
        do {
            guard canStart else { return }
            let options = currentOptions
            let approvedSelection = host.environment.recheck?.screen.selectionID
            let temporary = temporarySelection
            if options.mode == .unattended && record?.verifier == nil {
                guard try editPassword() else { return }
            }
            var candidate = try record ?? HostRecord.create(for: settings)
            if options.mode != .unattended {
                try candidate.configure(mode: options.mode, secret: "", confirmation: "")
            }
            candidate.options = options
            let role = !options.allowsDesktop ? "仅允许收发单个文件" : (options.input ? "允许查看和键鼠控制" : "仅允许查看")
            let auth = options.mode == .unattended
                ? (candidate.activeTrustedViewer == nil ? "密码正确即可连接，无需现场确认。" : "独立密码或已信任的设备可免批准连接。")
                : "每次来访都要在本机确认。"
            let next = options.resume ? "下次打开应用时将恢复待机。" : "退出应用后需要重新开启。"
            let code = settings.server?.comparisonCode ?? "—"
            let screen = options.allowsDesktop ? screenSummary : "不共享"
            var office = ""
            if options.allowsDesktop {
                let text = options.allowsAutoClipboard ? "允许双向自动同步" : (options.allowsClipboard ? "仅手动" : "关闭")
                office = "\n剪贴板：\(text) · 系统声音：\(options.allowsAudio ? "允许" : "关闭")\n"
            }
            if options.allowsAutoClipboard {
                office += "双方开启同步时，新复制的纯文本会自动双向传送并覆盖剪贴板，可能包含敏感信息。"
            }
            if options.allowsClipboard {
                office += candidate.activeTrustedViewer == nil
                    ? "手动收发文本需本机验证。"
                    : "设备配对验证通过后，对方可点击共享浮窗直接收发剪贴板文本，无需本机再次确认。其他连接手动收发需本机验证。"
            }
            if options.allowsFiles { office += "单文件传输需要本机逐次确认。" }
            if options.allowsAudio {
                office += options.mode == .unattended
                    ? "对方请求时将自动共享系统声音，不含麦克风。" : "系统声音需在来访时另行同意。"
            }
            var wholeScreen = ""
            if approvedSelection != nil && options.allowsDesktop {
                wholeScreen = "将共享整块屏幕，可能包括邻翼窗口。请先收起敏感内容。"
                wholeScreen += temporary == nil ? "本次断开后自动停止被控。\n"
                    : "对方断开后仍可免批准重连。本次待机尝试复用系统选屏，停止、休眠、退出或系统拒绝时结束。\n"
            }
            let note = wholeScreen + "配置核对码：\(code)\n共享屏幕：\(screen)\n\(role)。\(auth)\(office)\n\n\(next)关闭主窗口后可在菜单栏立即停止被控。"
            let reset = record?.verifier != nil && options.mode != .unattended ? "\n切换模式将清除原无人值守密码和设备信任。" : ""
            guard let window, window.isVisible, window.attachedSheet == nil else { return }
            let settings = settings
            let baseline = loadedGeneration
            let alert = Self.startConfirmation(desktop: options.allowsDesktop, note: note + reset)
            startAlert = alert
            Self.showStartConfirmation(alert, on: window) { [weak self, weak alert] answer in
                guard let self, let alert, self.startAlert === alert else { return }
                self.startAlert = nil
                guard answer == .alertFirstButtonReturn, self.window?.isVisible == true, self.canStart else { return }
                self.enabling = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled else { return }
                    defer {
                        self.enabling = nil
                        self.refresh()
                    }
                    do {
                        guard self.settings == settings, self.currentOptions == options, self.temporarySelection == temporary,
                              approvedSelection == self.host.environment.recheck?.screen.selectionID
                        else { throw HostIssue.cancelled }
                        try await self.host.enable(record: candidate, settings: settings,
                                                   temporarySelection: temporary, replacing: baseline)
                        self.record = nil
                        self.loadedGeneration = nil
                    } catch {
                        if !Task.isCancelled { self.identityError(error) }
                    }
                }
                self.refresh()
            }
        } catch { showWorkspaceError(error) }
    }

    func readiness() -> HostReadiness {
        let options = host.options ?? currentOptions
        var result = HostReadiness()
        if (try? host.storage.store.load()) != settings {
            result.server = .changed
        } else if settings.server == nil {
            result.server = .offline
        } else {
            result.server = settings.connection.proxy == .direct ? .configured : .unsupportedProxy
        }
        result.mode = options.mode
        result.trustedViewer = host.hasTrustedViewer || record?.activeTrustedViewer != nil
        if awaitingIdentity || recordError != nil || (host.canRetryStandby && host.options == nil) {
            result.password = .locked
        } else if host.options?.mode == .unattended {
            result.password = .stored
        } else if record?.verifier != nil {
            result.password = passwordDraft ? .draft : .stored
        }
        if options.allowsDesktop {
            let screens = host.environment.displays()
            if !options.displayIDs.isEmpty, let selected = try? options.screens(in: screens) {
                result.displayCount = selected.count
                result.temporarySelection = canUseTemporaryDisplay(options, screens: selected)
            }
            result.recording = host.environment.canCapture()
            result.wantsInput = options.input
            result.accessibility = options.input && host.environment.canPost()
        }
        if host.session != nil || host.file != nil || host.busy {
            result.transport = .busy
        } else if host.waitingForDisplay {
            result.transport = .waitingForDisplay
        } else if host.canRetryStandby {
            result.transport = .paused
        } else if host.cooldown {
            result.transport = .cooldown
        } else if host.running {
            result.transport = host.registered ? .registered : .registering
        }
        result.login = login.state
        if options.resume {
            result.resume = host.resumeConfirmed ? .confirmed : (host.enabled ? .invalidated : .requested)
        }
        result.keepsAwake = options.keepAwake
        return result
    }

    @objc private func standbyCheck() {
        guard preflight.isEnabled else { return }
        let panel = readinessPanel ?? HostReadinessPanel()
        readinessPanel = panel
        panel.readHistory = { [weak host] in host?.history ?? HostHistory() }
        panel.onClear = { [weak host] in host?.clearHistory() }
        panel.onRefresh = { [weak self, weak panel] in
            guard let self else { return }
            panel?.render(self.readiness())
        }
        panel.onClose = { [weak self] in self?.readinessPanel = nil }
        panel.render(readiness())
        panel.showWindow(nil)
    }

    @objc private func selfCheck() { openHealth?() }

    func windowDidBecomeKey(_ notification: Notification) {
        let selected = selection
        if !host.testingID, host.environment.displays() != displays { loadDisplays(preferred: selected) }
        settingsChanged()
        host.environment.recheck?.refresh()
    }
    func windowWillClose(_ notification: Notification) {
        if let panel = startAlert?.window {
            startAlert = nil
            panel.sheetParent?.endSheet(panel, returnCode: .abort)
        }
        readinessPanel?.close()
        readinessPanel = nil
        enabling?.cancel()
        record = nil
        onClose?()
    }
}
