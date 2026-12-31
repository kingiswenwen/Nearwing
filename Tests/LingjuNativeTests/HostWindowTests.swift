import AppKit
import Testing

@testable import LingjuNative

// Host forms keep the status and action bar in place while the middle scrolls.
extension NSView {
    @MainActor var hostFormItems: [NSView] {
        subviews.flatMap { child -> [NSView] in
            if let form = child as? HostForm { return form.hostFormItems }
            if let form = (child as? NSScrollView)?.documentView as? HostForm { return form.hostFormItems }
            return [child]
        }
    }
}

private final class NoHostSecrets: HostSecrets {
    func load(_ key: String, interactive: Bool) throws -> Data? {
        Issue.record("Unexpected Keychain access")
        return nil
    }
    func save(_ value: Data, key: String) throws { Issue.record("Unexpected Keychain write") }
    func remove(_ key: String) throws { Issue.record("Unexpected Keychain delete") }
}
@MainActor private final class NoLogin: HostLoginItem {
    var state: LoginItemState { .disabled }
    func change(_ enabled: Bool) async throws { Issue.record("Unexpected system login change") }
    func manage() { Issue.record("Unexpected navigation") }
}
private final class ApprovalTextProbe: NSTextFieldCell {
    var painted = ""
    override func drawInterior(withFrame frame: NSRect, in view: NSView) {
        super.drawInterior(withFrame: frame, in: view)
        if !frame.isEmpty { painted = stringValue }
    }
}
private final class HostButtonProbe: NSButtonCell {
    var painted = ""
    override func drawInterior(withFrame frame: NSRect, in view: NSView) {
        super.drawInterior(withFrame: frame, in: view)
        if !frame.isEmpty { painted = title }
    }
}

@MainActor struct HostWindowTests {
    @Test func obsoletePairOffersRepairThenAnOwnerCanReplaceAndRevokeIt() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SettingsStore(file: root.appendingPathComponent("settings.json"))
        var settings = try ClientSettings.defaults()
        settings.server = .init(idServer: "private.example.test", relayServer: "",
                                publicKey: Data(1...32).base64EncodedString())
        try store.save(settings)
        let storage = HostStore(store: store, secrets: MemorySecrets())
        var original = try HostRecord.create(for: settings)
        let secret = HostPassword.generate()
        try original.configure(mode: .unattended, secret: secret, confirmation: secret)
        original.trustedViewer = ViewerPair.obsoletePublicKey
        try storage.commit(original, settings: settings)
        var confirmations = 0
        let host = HostCoordinator(storage: storage, environment: HostEnvironment(
            displays: { [] }, screenAccess: { false }, inputAccess: { false }, authenticate: { confirmations += 1 }))
        let panel = try HostWindowController(host: host, login: NoLogin())
        defer { panel.close() }
        func verify(_ title: String, trusted: Bool) throws {
            try panel.loadRecord(readIdentity: true)
            let buttons = panel.window?.contentView?.hostFormItems.compactMap { $0 as? NSButton } ?? []
            #expect(buttons.contains { $0.title == title && !$0.isHidden && $0.isEnabled })
            #expect(panel.readiness().trustedViewer == trusted)
        }
        try verify("重新配对…", trusted: false)
        await #expect(throws: HostIssue.invalidIdentity) {
            try await host.updateTrust(ViewerPair.obsoletePublicKey, for: original, settings: settings)
        }
        let code = try ViewerPair(settings, id: original.id, secrets: MemorySecrets()).issue()
        let key = try ViewerPair.parse(code, for: original.id)
        try await host.updateTrust(key, for: original, settings: settings)
        try verify("撤销设备信任…", trusted: true)
        let paired = try #require(try storage.record(for: settings, interactive: false))
        #expect(paired.id == original.id && paired.activeTrustedViewer == key)
        try await host.updateTrust(nil, for: paired, settings: settings)
        try verify("添加可信设备…", trusted: false)
        #expect(confirmations == 2 && !host.enabled)
    }

    @Test func unconfiguredHostWindowIsInertAndNeverRequestsSystemAccess() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SettingsStore(file: root.appendingPathComponent("settings.json"))
        let environment = HostEnvironment(
            displays: { [] }, screenAccess: { false }, inputAccess: { false },
            authenticate: { Issue.record("Unexpected authorization") },
            connect: { _, _ in throw HostIssue.interrupted },
            capture: { preconditionFailure() }, input: { preconditionFailure() })
        let host = HostCoordinator(
            storage: HostStore(store: store, secrets: NoHostSecrets()), environment: environment)
        let controller = try HostWindowController(host: host, login: NoLogin())
        defer { controller.close() }
        #expect(!controller.canStart && !host.enabled)
        #expect(controller.currentOptions.mode == .ask && !controller.currentOptions.input)
        #expect(!controller.currentOptions.resume && !controller.currentOptions.keepAwake)
        #expect(controller.window?.isVisible == false)
        #expect(controller.window?.contentView?.subviews.isEmpty == false)
        let actions = try #require(controller.window?.contentView).hostFormItems.compactMap { $0 as? WorkspaceButton }
        let setup = try #require(actions.first { $0.title == "设置服务器…" && !$0.isHidden })
        var requests = 0
        controller.showSettings = { requests += 1 }
        setup.performClick(nil)
        #expect(requests == 1 && !controller.canStart && !host.enabled)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        try host.restore()
        #expect(!host.running)
    }

    @Test func openingConfiguredSettingsDoesNotReadPreviousSigningIdentity() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SettingsStore(file: root.appendingPathComponent("settings.json"))
        var settings = try ClientSettings.defaults()
        settings.server = .init(idServer: "private.example.test", relayServer: "",
                                publicKey: Data(1...32).base64EncodedString())
        try store.save(settings)
        let host = HostCoordinator(storage: HostStore(store: store, secrets: NoHostSecrets()),
            environment: HostEnvironment(displays: { [] }, screenAccess: { false }, inputAccess: { false }))
        let panel = try HostWindowController(host: host, login: NoLogin())
        defer { panel.close() }
        panel.settingsChanged()
        let buttons = panel.window?.contentView?.hostFormItems.compactMap { $0 as? NSButton } ?? []
        #expect(buttons.contains { $0.title == "请求键鼠权限…" && $0.isEnabled })
        #expect(buttons.contains { $0.title == "请求录屏权限…" && $0.isEnabled })
        #expect(!panel.canStart && !host.enabled)
        let window = try #require(panel.window)
        let view = try #require(window.contentView)
        let read = try #require(buttons.first { $0.accessibilityIdentifier() == "host-read-identity" })
        #expect(read.title == "读取身份…" && read.isEnabled && !read.isHiddenOrHasHiddenAncestor)
        #expect(read.bezelColor == WorkspaceStyle.accent && read.keyEquivalent.isEmpty)
        #expect(read.toolTip?.contains("钥匙串") == true)
        #expect(view.hostFormItems.compactMap { $0 as? NSSegmentedControl }.allSatisfy { $0.isHiddenOrHasHiddenAncestor })
        let fields = view.hostFormItems.compactMap { $0 as? NSTextField }
        #expect(!fields.contains { ($0.stringValue + ($0.toolTip ?? "")).contains("private.example.test") })
        for text in ["先读取本机身份", "日常办公", "推荐", "每次询问", "仅收发文件"] {
            #expect(fields.contains { $0.stringValue == text && !$0.isHiddenOrHasHiddenAncestor })
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(window.contentMinSize)
            view.layoutSubtreeIfNeeded()
            let scroll = try #require(view.subviews.compactMap { $0 as? NSScrollView }.first)
            let buttonRect = read.convert(read.bounds, to: view)
            #expect(view.bounds.contains(buttonRect) && buttonRect.maxY < scroll.frame.minY)
        }
        #expect(!host.enabled && !host.running && !window.isVisible)
    }

    @Test func sharingPresetsOnlyEditDraftAndRespectFileMode() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SettingsStore(file: root.appendingPathComponent("settings.json"))
        var settings = try ClientSettings.defaults()
        settings.server = .init(idServer: "private.example.test", relayServer: "",
                                publicKey: Data(1...32).base64EncodedString())
        try store.save(settings)
        let vault = HostStore(store: store, secrets: MemorySecrets())
        let host = HostCoordinator(storage: vault, environment: HostEnvironment(
            displays: { [] }, screenAccess: { false }, inputAccess: { false }, accessibilityTrust: { false },
            requestPostAccess: { Issue.record("Unexpected input request"); return false },
            requestScreenAccess: { Issue.record("Unexpected screen request"); return false },
            authenticate: { Issue.record("Unexpected owner verification") }))
        let panel = try HostWindowController(host: host, login: NoLogin())
        defer { panel.close() }
        let items = try #require(panel.window?.contentView).hostFormItems
        let controls = items.compactMap { $0 as? NSSegmentedControl }
        let preset = try #require(controls.first { $0.accessibilityIdentifier() == "host-sharing-preset" })
        let method = try #require(controls.first { $0.accessibilityLabel() == "访问方式" })
        for picker in [method, preset] {
            #expect(picker.segmentStyle == .rounded && picker.segmentDistribution == .fillEqually)
            #expect(picker.controlSize == .large && picker.segmentCount == 3)
        }
        for index in 0..<preset.segmentCount { #expect(preset.image(forSegment: index) != nil) }
        let text = try #require(items.compactMap { $0 as? NSSwitch }.first { $0.accessibilityIdentifier() == "host-allow-text" })
        let disclosure = try #require(items.compactMap { $0 as? NSButton }.first {
            $0.accessibilityIdentifier() == "host-standby-settings"
        })
        let awake = try #require(items.compactMap { $0 as? NSSwitch }.first {
            $0.accessibilityLabel() == "待机时防止自动睡眠"
        })
        func choose(_ control: NSSegmentedControl, _ index: Int) {
            control.selectedSegment = index
            _ = control.sendAction(control.action, to: control.target)
        }
        #expect(!preset.isEnabled && awake.isHiddenOrHasHiddenAncestor)
        #expect(!disclosure.isBordered && disclosure.contentTintColor == WorkspaceStyle.actionText)
        choose(preset, 2)
        #expect(panel.currentOptions == HostOptions())
        let read = try #require(items.compactMap { $0 as? NSButton }.first {
            $0.accessibilityIdentifier() == "host-read-identity"
        })
        read.performClick(nil)
        #expect(read.isHidden && !read.isEnabled && !host.enabled)
        #expect(items.compactMap { $0 as? NSTextField }.contains {
            $0.stringValue == "推荐「日常办公」" && !$0.isHiddenOrHasHiddenAncestor
        })
        #expect(preset.isEnabled && preset.selectedSegment == 0)
        disclosure.performClick(nil)
        #expect(!awake.isHiddenOrHasHiddenAncestor)
        #expect(disclosure.isAccessibilityExpanded())
        awake.state = .on
        disclosure.performClick(nil)
        #expect(awake.isHiddenOrHasHiddenAncestor)
        #expect(!disclosure.isAccessibilityExpanded())
        for mode in [0, 1] {
            choose(method, mode)
            choose(preset, 1)
            let office = panel.currentOptions
            #expect(office.input && office.allowsClipboard && office.allowsFiles)
            #expect(!office.allowsAutoClipboard && !office.allowsAudio)
            choose(preset, 2)
            let full = panel.currentOptions
            #expect(full.input && full.allowsClipboard && full.allowsFiles && full.allowsAutoClipboard && full.allowsAudio)
            #expect(full.exchange?.audio == (mode == 0) && full.exchange?.unattendedAudio == (mode == 1))
            #expect(full.keepAwake && !full.resume && !panel.canStart)
            text.state = .off
            _ = text.sendAction(text.action, to: text.target)
            #expect(preset.selectedSegment == -1 && !panel.currentOptions.allowsAutoClipboard)
            choose(preset, 0)
            #expect(!panel.currentOptions.input && panel.currentOptions.exchange?.requested == false)
        }
        choose(method, 2)
        #expect(!preset.isEnabled && preset.isHiddenOrHasHiddenAncestor)
        #expect(items.compactMap { $0 as? NSTextField }.contains {
            $0.stringValue == "接收到此 Mac" && !$0.isHiddenOrHasHiddenAncestor
        })
        choose(preset, 2)
        let files = panel.currentOptions
        #expect(files.mode == .files && files.allowsFiles && !files.allowsDesktop && !files.input && !files.allowsAudio)
        #expect(!files.allowsClipboard && !files.allowsAutoClipboard)
        #expect(try vault.record(for: settings, interactive: false) == nil)
        #expect(try store.load() == settings)
        #expect(!host.enabled && !host.running)
    }

    @Test func incomingControlsMatchHostGrantAndAlwaysOfferAnExit() {
        _ = NSApplication.shared
        let prompt = HostSessionPanel()
        defer { prompt.close() }
        for input in [true, false] {
            let offer = HostOffer(
                token: 42, peer: "示例设备", input: input, automatic: false, direct: true,
                codec: .h264, fps: 30, quality: .balanced)
            prompt.configure(offer, pending: true, control: input)
            #expect(prompt.controlVisible == input && prompt.canDecline)
            prompt.configure(offer, pending: false, control: false)
            #expect(!prompt.controlVisible && prompt.canDecline)
        }
    }

    @Test func startConfirmationLaysOutTheFullNoticeBeforeItsFirstFrame() throws {
        _ = NSApplication.shared
        let note = """
            将共享整块屏幕，可能包括邻翼窗口。请先收起敏感内容。本次断开后自动停止被控。
            服务器：server.example.test
            共享屏幕：1 · 示例显示器
            允许查看和键鼠控制。每次来访都要在本机确认。

            退出应用后需要重新开启。关闭主窗口后可在菜单栏立即停止被控。
            """
        let alert = HostWindowController.startConfirmation(desktop: true, note: note)
        let root = try #require(alert.window.contentView)
        let fields = root.subviews.compactMap { $0 as? NSTextField }
        let title = try #require(fields.first { $0.stringValue == "在此 Mac 上开启远程访问？" })
        let body = try #require(fields.first { $0.stringValue == note })
        #expect(!alert.window.isVisible && !title.isHidden && !body.isHidden)
        #expect(alert.buttons.map(\.title) == ["确认开启", "取消"])
        #expect(body.frame.height > title.frame.height * 4)
        #expect(root.bounds.contains(body.frame) && !body.frame.intersects(title.frame))
    }

    @Test func firstIncomingApprovalPaintsBeforeOrderingWithoutUserActivity() throws {
        _ = NSApplication.shared
        for audio in [false, true] {
            let prompt = HostSessionPanel()
            defer { prompt.close() }
            let window = try #require(prompt.window)
            let fields = try #require(window.contentView).subviews.compactMap { $0 as? NSTextField }
            // Observe genuine AppKit drawing without showing a request, spinning
            // the run loop, taking a screenshot or initiating a connection.
            let probes = fields.map { field in
                let probe = ApprovalTextProbe(textCell: "")
                field.cell = probe
                return probe
            }
            let offer = HostOffer(token: 51, peer: "示例设备", input: true, automatic: false,
                                  direct: false, codec: .h264, fps: 30, quality: .balanced, audio: audio)
            prompt.configure(offer, pending: true, control: true)
            #expect(!window.isVisible && window.styleMask.contains(.nonactivatingPanel))
            let painted = probes.map(\.painted)
            #expect(painted.contains("“示例设备”请求访问此 Mac"))
            #expect(painted.contains { $0.contains("中转 · 共享一块屏幕") && $0.contains("剩余 30 秒") })
        }
    }

    @Test func inputStatusOnlyPersistsForTheSameControlledScreen() throws {
        _ = NSApplication.shared
        let panel = HostSessionPanel()
        defer { panel.close() }
        let root = try #require(panel.window?.contentView)
        func request(_ token: UInt64, extras: Bool) -> HostOffer {
            HostOffer(token: token, peer: "示例设备", input: true, automatic: false,
                      direct: false, codec: .h264, fps: 30, quality: .balanced, clipboard: extras, audio: extras)
        }
        let offer = request(10, extras: true)
        panel.configure(offer, pending: true, control: true)
        let line = try #require(root.subviews.compactMap { $0 as? NSTextField }
            .first { $0.identifier?.rawValue == "host-left-gesture" })
        #expect(line.isHidden)
        let report = "已松开 · 移动 8 次 · 位移 67 点"
        for extras in [false, true] {
            let session = request(10, extras: extras)
            panel.configure(session, pending: false, control: true, count: 2, audio: extras)
            #expect(!line.isHidden && line.stringValue == "等待左键或文字输入")
            for label in [report, "已向系统提交文字 · 4096 字节", "本机确认期间已跳过文字"] {
                panel.updateInputStatus(label)
                panel.configure(session, pending: false, control: true, count: 2, audio: extras)
                #expect(line.stringValue == label && root.bounds.contains(line.frame))
                #expect(line.intrinsicContentSize.width <= line.frame.width)
            }
            for view in root.subviews where view !== line && !view.isHidden {
                #expect(!line.frame.intersects(view.frame))
            }
            panel.configure(session, pending: false, control: true, index: 1, count: 2, audio: extras)
            #expect(line.stringValue == "等待左键或文字输入")
            panel.updateInputStatus(report)
            panel.configure(session, pending: false, control: false)
            #expect(line.isHidden && line.stringValue != report)
        }
        panel.configure(offer, pending: false, control: true)
        panel.updateInputStatus(report)
        panel.configure(request(11, extras: true), pending: false, control: true)
        #expect(line.stringValue == "等待左键或文字输入")
    }

    @Test func pairedManualButtonsAndResultsStayVisibleUntilTheVisitEnds() throws {
        _ = NSApplication.shared
        let panel = HostSessionPanel()
        defer { panel.close() }
        let root = try #require(panel.window?.contentView)
        let buttons = root.subviews.compactMap { $0 as? NSButton }
        let send = try #require(buttons.first { $0.accessibilityIdentifier() == "host-send-text" })
        let receive = try #require(buttons.first { $0.accessibilityIdentifier() == "host-receive-text" })
        let hint = try #require(root.subviews.compactMap { $0 as? NSTextField }
            .first { $0.identifier?.rawValue == "host-text-status" })
        func offer(_ token: UInt64) -> HostOffer {
            HostOffer(token: token, peer: "示例", input: true, automatic: true, direct: true,
                      codec: .h264, fps: 30, quality: .balanced, clipboard: true, audio: true)
        }
        panel.configure(offer(53), pending: false, control: true, audio: true)
        panel.updateExchange(enabled: true, available: true, paired: true)
        #expect(send.title == "发送文本" && receive.title == "取回新文本")
        #expect(!hint.isHidden && hint.stringValue.contains("设备配对已验证") && root.bounds.contains(hint.frame))
        #expect(hint.intrinsicContentSize.width <= hint.frame.width)
        for view in root.subviews where view !== hint && !view.isHidden {
            #expect(!hint.frame.intersects(view.frame))
        }
        var clicks = [Bool]()
        panel.exchange = { clicks.append($0) }
        send.performClick(nil)
        receive.performClick(nil)
        #expect(clicks == [true, false])
        panel.showTextResult(HostIssue.cancelled.localizedDescription)
        #expect(hint.stringValue.contains("取消"))
        panel.showTextResult(TextExchangeIssue.authorizationDenied.localizedDescription)
        panel.configure(offer(53), pending: false, control: true, audio: true)
        panel.updateExchange(enabled: true, available: false, paired: true)
        #expect(hint.stringValue.contains("拒绝") && !receive.isEnabled)
        panel.updateExchange(enabled: true, available: true, paired: true)
        #expect(hint.stringValue.contains("新文本") && !hint.stringValue.contains("拒绝"))
        panel.updateExchange(enabled: false, available: true, paired: true)
        #expect(!receive.isEnabled && receive.title.contains("新文本"))
        panel.updateExchange(enabled: true, available: true, paired: true, revision: 1)
        panel.showTextResult(ManualTextPrompt.result(sending: false, completed: false))
        panel.updateExchange(enabled: true, available: true, paired: true, revision: 1)
        #expect(hint.stringValue.contains("重试") && receive.isEnabled)
        panel.updateExchange(enabled: true, available: true, paired: true, revision: 2)
        #expect(hint.stringValue.contains("收到新文本") && !hint.stringValue.contains("取消"))
        panel.showTextResult(TextExchangeIssue.failed.localizedDescription)
        panel.beginExchange()
        #expect(!receive.isEnabled && !send.isEnabled && !hint.stringValue.contains("重试"))
        panel.updateExchange(enabled: true, available: false, paired: true, revision: 3, expired: true)
        #expect(hint.stringValue.contains("过期") && !receive.isEnabled)
        panel.configure(offer(54), pending: false, control: true)
        panel.updateExchange(enabled: true, available: false)
        #expect(send.title == "发送文本…" && hint.stringValue.contains("本机验证") && !hint.stringValue.contains("拒绝"))
        panel.updateExchange(enabled: false, available: false, revoked: true)
        #expect(!send.isEnabled && !receive.isEnabled && hint.stringValue.contains("停止"))
    }

    @Test func fullBrandLeavesRoomForAudioAndDisconnectOnMultipleDisplays() throws {
        _ = NSApplication.shared
        let panel = HostSessionPanel()
        defer { panel.close() }
        let offer = HostOffer(
            token: 42, peer: "示例设备", input: true, automatic: false, direct: true,
            codec: .h264, fps: 30, quality: .balanced, clipboard: true, audio: true)
        let root = try #require(panel.window?.contentView)
        for count in [1, 2, 16, 1] {
            panel.configure(offer, pending: false, control: true, index: count - 1, count: count, audio: true)
            let label = try #require(root.subviews.compactMap { $0 as? NSTextField }.first {
                $0.stringValue.hasPrefix("邻翼远程") && $0.stringValue.hasSuffix("含声音")
            })
            let stop = try #require(root.subviews.compactMap { $0 as? NSButton }.first { $0.title == "立即断开" })
            #expect(label.frame.width >= label.intrinsicContentSize.width + 8)
            #expect(label.frame.maxX < stop.frame.minX)
            #expect(root.bounds.contains(stop.frame) && panel.canDecline)
        }
    }

    @Test func pairedPanelKeepsStopsOnScreenAndShowsRevocationWithoutForegroundActivity() throws {
        _ = NSApplication.shared
        let panel = HostSessionPanel()
        defer { panel.close() }
        let window = try #require(panel.window)
        let root = try #require(window.contentView)
        let buttons = root.subviews.compactMap { $0 as? NSButton }
        let sync = try #require(buttons.first { $0.accessibilityIdentifier() == "host-stop-clipboard" })
        let sound = try #require(buttons.first { $0.accessibilityIdentifier() == "host-stop-audio" })
        let syncProbe = HostButtonProbe(textCell: sync.title)
        let soundProbe = HostButtonProbe(textCell: sound.title)
        sync.cell = syncProbe
        sound.cell = soundProbe
        let offer = HostOffer(token: 54, peer: "示例设备", input: true, automatic: true, direct: false,
                              codec: .h264, fps: 30, quality: .balanced,
                              clipboard: true, audio: true, autoClipboard: true)
        panel.configure(offer, pending: false, control: true, audio: true)
        let frame = try #require(window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame)
        window.setFrameTopLeftPoint(CGPoint(x: frame.maxX - window.frame.width - 16, y: frame.maxY - 14))
        panel.configure(offer, pending: false, control: true, index: 15, count: 16, audio: true)
        panel.updateExchange(enabled: false, available: false, syncing: true, paired: true)
        #expect(frame.contains(window.frame))
        #expect(!sync.isHidden && sync.isEnabled && !sound.isHidden && sound.isEnabled)
        #expect(syncProbe.painted == sync.title && soundProbe.painted == sound.title)
        #expect(root.bounds.contains(sync.frame) && root.bounds.contains(sound.frame))
        #expect(!sync.frame.intersects(sound.frame) && panel.canDecline)
        let status = try #require(root.subviews.compactMap { $0 as? NSTextField }.first {
            $0.stringValue == "自动同步未开启"
        })
        let statusProbe = ApprovalTextProbe(textCell: "")
        status.cell = statusProbe
        panel.updateExchange(enabled: false, available: false, paired: true, revoked: true)
        #expect(!sound.isHidden && sound.isEnabled && panel.canDecline)
        #expect(!status.isHidden && statusProbe.painted == "自动同步已停止" && root.bounds.contains(status.frame))
        #expect(!window.isVisible)
    }

    @Test func offlineCheckUsesSyntheticFramesAndLocalCoordinates() async throws {
        let result = try await HostSelfCheck.run()
        #expect(result.codecs == [.h264, .hevc])
        #expect(result.size == CGSize(width: 640, height: 360))
        #expect(result.released)
    }
}

extension HostWindowTests {
    @Test func audioMustBeCheckedAgainForEachNewRequestAndCanAlwaysBeStopped() throws {
        _ = NSApplication.shared
        let panel = HostSessionPanel()
        defer { panel.close() }
        func request(_ token: UInt64, _ automatic: Bool = false) -> HostOffer {
            HostOffer(
                token: token, peer: "测试", input: true, automatic: automatic, direct: true, codec: .h264, fps: 30,
                quality: .balanced, audio: true)
        }
        panel.configure(request(1), pending: true, control: true)
        let buttons = try #require(panel.window?.contentView?.subviews.compactMap { $0 as? NSButton })
        let audio = try #require(buttons.first { $0.title.contains("本次共享系统声音") })
        let mute = try #require(buttons.first { $0.title == "停止声音" })
        let accept = try #require(buttons.first { $0.title == "允许控制" })
        #expect(!audio.isHidden && audio.state == .off && mute.isHidden)
        var accepted = false
        panel.decide = { keyboard, sound in accepted = keyboard && sound }
        audio.state = .on
        panel.configure(request(1), pending: true, control: true)
        accept.performClick(nil)
        #expect(accepted)
        panel.configure(request(1), pending: false, control: true, audio: true)
        #expect(audio.isHidden && !mute.isHidden && panel.canDecline)
        var stopped = false
        panel.mute = { stopped = true }
        mute.performClick(nil)
        #expect(stopped)
        panel.configure(request(2), pending: true, control: true)
        #expect(!audio.isHidden && audio.state == .off && mute.isHidden)
        panel.configure(request(3, true), pending: true, control: true)
        #expect(audio.isHidden && mute.isHidden)
        panel.configure(request(3, true), pending: false, control: true, audio: true)
        #expect(audio.isHidden && !mute.isHidden && panel.canDecline)
        stopped = false
        mute.performClick(nil)
        #expect(stopped)
        panel.configure(request(3, true), pending: false, control: true, audio: false)
        #expect(audio.isHidden && mute.isHidden)
        #expect(panel.window?.isVisible == false)
    }
}

extension HostWindowTests {
    @Test func checkingNetworkCompletesWithoutModalConfirmationAndRespectsOfflineMode() async throws {
        _ = NSApplication.shared
        let panel = NetworkCheckPanel()
        defer { panel.close() }
        panel.start(configured: false) { Issue.record("Unexpected network check"); return "" }
        #expect(panel.result.contains("未配置"))
        panel.start(configured: true) { "本机网络检查完成" }
        for _ in 0..<100 where panel.running { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!panel.running && panel.result == "本机网络检查完成")
        #expect(panel.window?.isVisible == false)
        panel.start(configured: true) { "不应显示的旧结果" }
        panel.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        #expect(!panel.running)
        #expect(panel.result != "不应显示的旧结果")
    }
}

extension HostWindowTests {
    @Test func bothPanelsFollowTheCurrentSpaceAndExposeKeyboardActions() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SettingsStore(file: root.appendingPathComponent("settings.json"))
        let host = HostCoordinator(storage: HostStore(store: store, secrets: NoHostSecrets()),
            environment: HostEnvironment(displays: { [] }, screenAccess: { false }, inputAccess: { false }))
        let sharing = try HostWindowController(host: host, login: NoLogin())
        let network = NetworkCheckPanel()
        defer { sharing.close(); network.close() }
        for panel in [sharing as NSWindowController, network] {
            let window = try #require(panel.window)
            #expect(window.collectionBehavior.contains(.moveToActiveSpace))
            #expect(!window.isVisible)
        }
        let buttons = try #require(sharing.window?.contentView).hostFormItems.compactMap { $0 as? NSButton }
        let check = try #require(buttons.first { $0.identifier?.rawValue == "refresh-permissions" })
        #expect(check.keyEquivalent == "r" && check.keyEquivalentModifierMask == .command)
        for (id, key) in [("request-screen", "s"), ("request-input", "k")] {
            let button = try #require(buttons.first { $0.identifier?.rawValue == id })
            #expect(button.keyEquivalent == key && button.keyEquivalentModifierMask == [.command, .option])
            #expect(button.accessibilityIdentifier() == id && button.isEnabled)
        }
        let controls = try #require(network.window?.contentView).subviews.compactMap { $0 as? NSButton }
        let retry = try #require(controls.first { $0.identifier?.rawValue == "network-recheck" })
        #expect(retry.keyEquivalent == "\r" && retry.keyEquivalentModifierMask.isEmpty)
        #expect(!host.enabled && !sharing.canStart)
    }
}

extension HostWindowTests {
    @Test func localPermissionButtonsReadFreshGrantsAndNeverStartAHost() throws {
        _ = NSApplication.shared
        final class Grants {
            var ax = true, post = false, capture = false
            var requests = 0
        }
        let grants = Grants()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SettingsStore(file: root.appendingPathComponent("settings.json"))
        let host = HostCoordinator(storage: HostStore(store: store, secrets: NoHostSecrets()),
            environment: HostEnvironment(displays: { [] }, screenAccess: { grants.capture },
                inputAccess: { grants.post }, accessibilityTrust: { grants.ax },
                requestPostAccess: { grants.requests += 1; return false },
                requestScreenAccess: { grants.requests += 1; grants.capture = true; return true }))
        let panel = try HostWindowController(host: host, login: NoLogin())
        defer { panel.close() }
        let base = try #require(panel.window?.contentView)
        let buttons = base.hostFormItems.compactMap { $0 as? NSButton }
        let input = try #require(buttons.first { $0.identifier?.rawValue == "request-input" })
        let screen = try #require(buttons.first { $0.identifier?.rawValue == "request-screen" })
        let check = try #require(buttons.first { $0.identifier?.rawValue == "refresh-permissions" })
        let status = try #require(base.hostFormItems.compactMap { $0 as? NSTextField }.first {
            $0.accessibilityIdentifier() == "current-process-permissions"
        })
        #expect(status.stringValue.contains("辅助功能 已信任") && status.stringValue.contains("键鼠操作 未允许"))
        #expect(grants.requests == 0 && input.isEnabled)
        #expect(status.stringValue.contains("录屏 未通过"))
        let guide = try #require(buttons.first { $0.identifier?.rawValue == "permission-guide" })
        #expect(guide.isEnabled && guide.title == "系统权限…")
        #expect(guide.toolTip?.contains("录屏与键鼠权限") == true)
        input.performClick(nil)
        #expect(grants.requests == 1 && input.title == "修复键鼠授权…")
        var opened = 0
        panel.openPermissionGuide = { opened += 1 }
        input.performClick(nil)
        #expect(grants.requests == 1 && opened == 1)
        guide.performClick(nil)
        #expect(grants.requests == 1 && opened == 2)
        screen.performClick(nil)
        #expect(grants.requests == 2 && !screen.isEnabled)
        grants.ax = false
        grants.post = true
        check.performClick(nil)
        #expect(!input.isEnabled && input.title == "已允许")
        #expect(status.stringValue.contains("辅助功能 未信任") && status.stringValue.contains("键鼠操作 已允许"))
        grants.post = false
        panel.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        #expect(input.isEnabled && input.title == "请求键鼠权限…")
        grants.post = true
        input.performClick(nil)
        #expect(grants.requests == 2 && !input.isEnabled)
        #expect(!host.enabled && !panel.currentOptions.input && !panel.canStart)
    }

    @Test func networkRecheckRunsOnlyAfterCompletionAndStopsWhenOffline() async throws {
        _ = NSApplication.shared
        let panel = NetworkCheckPanel()
        defer { panel.close() }
        let buttons = try #require(panel.window?.contentView).subviews.compactMap { $0 as? NSButton }
        let retry = try #require(buttons.first { $0.identifier?.rawValue == "network-recheck" })
        var count = 0
        panel.onRecheck = { [weak panel] in
            count += 1
            panel?.start(configured: false) { Issue.record("Offline check started"); return "" }
        }
        panel.start(configured: true) { "就绪" }
        #expect(!retry.isEnabled)
        for _ in 0..<100 where panel.running { try await Task.sleep(for: .milliseconds(10)) }
        #expect(retry.isEnabled)
        retry.performClick(nil)
        #expect(count == 1 && !retry.isEnabled && panel.result.contains("未配置"))
    }
}

extension HostWindowTests {
    @Test func permissionReadingsDistinguishRecordingPostingAndAX() {
        for mask in 0..<8 {
            let report = PermissionReport(recording: mask & 1 != 0, trusted: mask & 2 != 0, post: mask & 4 != 0)
            #expect(report.summary.contains(report.recording ? "录屏 已允许" : "录屏 未通过"))
            #expect(report.summary.contains(report.trusted ? "辅助功能 已信任" : "辅助功能 未信任"))
            #expect(report.summary.contains(report.post ? "键鼠操作 已允许" : "键鼠操作 未允许"))
            #expect(report.nextStep.contains("录屏") == !report.recording)
            #expect(report.nextStep.contains("键鼠权限") == !report.post)
            #expect(report.nextStep.contains("检查通过") == (report.recording && report.post))
            if report.trusted && !report.post { #expect(report.explanation.contains("仍未允许")) }
            if !report.trusted && report.post { #expect(report.explanation.contains("已允许模拟点击和按键")) }
        }
    }

    @Test func copyHintsNeverConfuseAnExtraDownloadWithTheCurrentCopy() {
        let home = URL(fileURLWithPath: "/example/person")
        let other = URL(fileURLWithPath: "/example/person-2/NearWing.app")
        let app = home.appendingPathComponent("Downloads/NearWing.app")
        #expect(RunningCopy.displayPath(app, home: home) == "~/Downloads/NearWing.app")
        #expect(RunningCopy.displayPath(other, home: home) == other.path)
        #expect(RunningCopy(url: app, otherCount: 1).guidance.contains("另有 1 个邻翼正在运行"))
        #expect(RunningCopy(url: app, otherCount: 0).guidance.contains("固定位置"))
        let extra = home.appendingPathComponent("Downloads/NearWing 2.app")
        #expect(RunningCopy(url: extra, otherCount: 0).guidance.contains("勿删除"))
        let temporary = URL(fileURLWithPath: "/tmp/AppTranslocation/example/NearWing.app")
        #expect(RunningCopy(url: temporary, otherCount: 0).guidance.contains("临时路径"))
    }

    @Test func inAppDisplayButtonCanPickTheSecondScreenWithoutWindowFocus() async throws {
        _ = NSApplication.shared
        let first = HostDisplay(id: 7, uuid: UUID().uuidString, name: "主屏",
            bounds: CGRect(x: 0, y: 0, width: 1280, height: 720), pixels: CGSize(width: 1280, height: 720))
        let second = HostDisplay(id: 9, uuid: UUID().uuidString, name: "测试外接屏",
            bounds: CGRect(x: -960, y: 0, width: 960, height: 540), pixels: CGSize(width: 1920, height: 1080))
        let audit = PermissionRecheck()
        var queries = 0, opened = 0
        let guide = PermissionGuide(
            read: { PermissionReport(recording: false, trusted: false, post: false) },
            locate: { RunningCopy(url: URL(fileURLWithPath: "/test/NearWing.app"), otherCount: 0) },
            canRequest: { true }, generalTrust: { false }, displays: { [first, second] },
            query: { queries += 1; return .displays([second.id]) })
        defer { audit.screen.reset(); guide.close() }
        guide.openHost = { opened += 1 }
        guide.audit = audit
        audit.changed = { [weak guide] in guide?.render() }
        guide.render()
        let window = try #require(guide.window)
        let root = try #require(window.contentView)
        func find(_ view: NSView, _ id: String) -> NSView? {
            if view.accessibilityIdentifier() == id { return view }
            for child in view.subviews {
                if let match = find(child, id) { return match }
            }
            return nil
        }
        let button = try #require(find(root, "choose-local-display-\(second.id)") as? NSButton)
        let previous = try #require(find(root, "choose-local-display-\(first.id)") as? NSButton)
        #expect(previous.frame.maxY < button.frame.minY && button.frame.width == previous.frame.width)
        #expect(button.bezelStyle == .push && button.frame.height == button.intrinsicContentSize.height)
        let host = try #require(find(root, "open-host-after-picking") as? NSButton)
        let status = try #require(find(root, "screen-kit-result") as? NSTextField)
        #expect(!window.isVisible && !window.isKeyWindow && queries == 0 && host.isHidden)
        #expect(button.title.contains(second.name) && button.title.contains("1920") && button.isEnabled)
        button.performClick(nil)
        for _ in 0..<100 where audit.screen.result == .checking { try await Task.sleep(for: .milliseconds(5)) }
        #expect(queries == 1 && audit.screen.chosen == second && status.stringValue.contains(second.name))
        #expect(!host.isHidden && host.isEnabled && opened == 0)
        host.performClick(nil)
        #expect(opened == 1 && audit.screen.chosen == second)
    }

    @Test func copyGuideRefreshIsReadOnlyAndFinderAlwaysTargetsTheRunningApp() throws {
        _ = NSApplication.shared
        final class Fixture {
            var seen: [URL] = []
            var recording = false
        }
        let fixture = Fixture()
        let app = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/NearWing 2.app")
        let guide = PermissionGuide(
            read: { PermissionReport(recording: fixture.recording, trusted: true, post: false) },
            locate: { RunningCopy(url: app, otherCount: 1) },
            reveal: { fixture.seen.append($0) }, generalTrust: { true }, displays: { [] })
        defer { guide.close() }
        let window = try #require(guide.window)
        #expect(window.collectionBehavior.contains(.moveToActiveSpace) && !window.isVisible)
        let views = try #require(window.contentView).hostFormItems
        let labels = views.compactMap { $0 as? NSTextField }
        let buttons = views.compactMap { $0 as? NSButton }
        let status = try #require(labels.first { $0.accessibilityIdentifier() == "permission-guide-status" })
        #expect(window.title.hasPrefix("检查录屏与键鼠权限"))
        #expect(labels.contains { $0.stringValue == "当前运行的应用" })
        #expect(labels.contains { $0.stringValue == "~/Downloads/NearWing 2.app" })
        #expect(!labels.contains { $0.stringValue.contains("副本") })
        #expect(labels.contains { $0.stringValue.contains("输入监控") })
        #expect(labels.contains { $0.stringValue.contains("废纸篓") && $0.stringValue.contains("不要重置身份") })
        #expect(status.stringValue.contains("录屏 未通过"))
        fixture.recording = true
        let refresh = try #require(buttons.first { $0.accessibilityIdentifier() == "permission-guide-refresh" })
        refresh.performClick(nil)
        #expect(status.stringValue.contains("录屏 已允许") && fixture.seen.isEmpty)
        let finder = try #require(buttons.first { $0.accessibilityIdentifier() == "reveal-running-copy" })
        finder.performClick(nil)
        #expect(fixture.seen == [app])
        for label in labels {
            let size = try #require(label.cell).cellSize(forBounds: NSRect(x: 0, y: 0, width: label.frame.width, height: 1000))
            #expect(size.height <= label.frame.height + 1, "Excess height in guide at y=\(label.frame.minY)")
        }
    }
}

extension HostWindowTests {
    @Test func freshPermissionCheckNeverTurnsADenialIntoAGrant() async throws {
        let off = PermissionReport(recording: false, trusted: false, post: false)
        let on = PermissionReport(recording: true, trusted: true, post: true)
        for i in Int32(0)..<8 {
            let value = try #require(PermissionReport(probeCode: 64 + i))
            #expect(value.probeCode == 64 + i)
            #expect(value.post == (i & 4 != 0))
        }
        #expect(PermissionReport(probeCode: 0) == nil)
        #expect(PermissionReport(probeCode: 72) == nil)
        let verifier = PermissionRecheck()
        #expect(verifier.label.contains("当前应用"))
        verifier.compare(current: on, separate: off)
        #expect(verifier.label.contains("结果不一致"))
        #expect(!verifier.permitsPost && !verifier.permitsScreen)
        #expect(verifier.conflicts == 7)
        verifier.compare(current: on, separate: nil)
        #expect(verifier.label.contains("复查未完成"))
        #expect(!verifier.permitsPost && !verifier.permitsScreen)
        verifier.compare(current: off, separate: on)
        #expect(!verifier.permitsPost && !verifier.permitsScreen)
        verifier.compare(current: on, separate: PermissionReport(recording: true, trusted: false, post: true))
        #expect(verifier.permitsPost && verifier.permitsScreen && verifier.conflicts == 2)
        verifier.compare(current: on, separate: on)
        #expect(verifier.label.contains("两次检查结果一致"))
        #expect(verifier.conflicts == 0)
        let env = HostEnvironment(screenAccess: { false }, inputAccess: { false }, accessibilityTrust: { false },
            recheck: verifier)
        #expect(!env.canPost() && !env.canCapture())
        #expect(env.permissionReport().summary == off.summary)
    }

    @Test func registeredCopiesAreDeduplicatedAndNeverClaimTCCOwnership() {
        let me = URL(fileURLWithPath: "/sample/Current/NearWing.app")
        let prior = URL(fileURLWithPath: "/sample/Old/NearWing.app")
        let extra = URL(fileURLWithPath: "/sample/NearWing 2.app")
        let others = RunningCopy.otherLocations(current: me, registered: [me, prior, prior, extra])
        #expect(others == 2)
        let report = RunningCopy(url: me, otherCount: 0, installedElsewhere: others)
        #expect(report.guidance.contains("2") && report.guidance.contains("其他位置"))
    }
}

extension HostWindowTests {
    @Test func countdownDoesNotRestartOnRoutinePanelRefreshOrAcceptStaleTicks() throws {
        _ = NSApplication.shared
        let panel = HostSessionPanel()
        defer { panel.close() }
        let offer = HostOffer(token: 50, peer: "测试", input: true, automatic: false, direct: false,
                              codec: .h264, fps: 30, quality: .balanced)
        panel.configure(offer, pending: true, control: true)
        let views = try #require(panel.window?.contentView).subviews
        let label = try #require(views.compactMap { $0 as? NSTextField }.first { $0.stringValue.contains("剩余 30 秒") })
        panel.updateCountdown(token: 50, seconds: 7)
        panel.configure(offer, pending: true, control: true)
        panel.updateCountdown(token: 51, seconds: 2)
        panel.updateCountdown(token: 50, seconds: 20)
        #expect(label.stringValue.contains("剩余 7 秒"))
        panel.configure(offer, pending: false, control: true)
        panel.updateCountdown(token: 50, seconds: 1)
        #expect(!label.stringValue.contains("剩余"))
    }
}

extension HostWindowTests {
    @Test func bothChannelsUseAnUnversionedApplicationName() {
        #expect(Identity.name == "NearWing")
        #expect(Identity.expectedBundleName == "NearWing.app")
        let current = RunningCopy(url: URL(fileURLWithPath: "/Applications/NearWing.app"), otherCount: 0)
        #expect(current.guidance.contains("固定位置"))
        let old = RunningCopy(url: URL(fileURLWithPath: "/Applications/Nearwing-B71-0.18.0.app"), otherCount: 0)
        #expect(old.guidance.contains("NearWing.app"))
    }

    @Test func recordingRepairOnlyCopiesTheCurrentBundleOnExplicitClick() throws {
        _ = NSApplication.shared
        let url = URL(fileURLWithPath: "/sample/Nearwing-B38-0.17.2.app")
        let copy = RunningCopy(url: url, otherCount: 0, expectedName: url.lastPathComponent)
        #expect(copy.guidance.contains("固定位置"))
        var copied: [String] = []
        var opened = 0
        let guide = PermissionGuide(read: { PermissionReport(recording: false, trusted: true, post: true) },
            locate: { copy }, reveal: { _ in Issue.record("Unexpected reveal") },
            copyPath: { copied.append($0); return true }, openRecording: { opened += 1; return true })
        defer { guide.close() }
        let buttons = try #require(guide.window?.contentView).hostFormItems.compactMap { $0 as? NSButton }
        let path = try #require(buttons.first { $0.accessibilityIdentifier() == "copy-running-path" })
        let settings = try #require(buttons.first { $0.accessibilityIdentifier() == "open-screen-settings" })
        guide.recheck()
        #expect(copied.isEmpty && opened == 0)
        path.performClick(nil)
        #expect(copied == [url.path] && opened == 0)
        settings.performClick(nil)
        #expect(copied.count == 1 && opened == 1)
    }

    @Test func viewAndControlHaveDifferentShortcutsAndControlRequiresPriorConsent() {
        _ = NSApplication.shared
        for allowed in [false, true] {
            let alert = WorkspaceAlert()
            HomeWindowController.addDesktopActions(to: alert, allowControl: allowed)
            #expect(alert.buttons.first?.keyEquivalent == "\r")
            #expect(alert.buttons.first?.keyEquivalentModifierMask.isEmpty == true)
            #expect(alert.buttons.last?.keyEquivalent == "\u{1b}")
            let control = alert.buttons.first { $0.accessibilityIdentifier() == "desktop-request-control" }
            #expect((control != nil) == allowed)
            if allowed {
                #expect(control?.keyEquivalent == "\r" && control?.keyEquivalentModifierMask == .command)
            }
        }
    }
}

extension HostWindowTests {
    @Test func onlyExplicitAXRequestIncludesPromptAndUsesSameScopeAsRead() {
        let quiet = PermissionReport.allAppsOptions(prompt: false)
        let explicit = PermissionReport.allAppsOptions(prompt: true)
        #expect(quiet.values.allSatisfy { !($0 is Bool) })
        #expect(explicit.count == quiet.count + 1)
        #expect(explicit.values.compactMap { $0 as? Bool } == [true])
        if #available(macOS 27.3, *) {
            let key = kAXTrustedCheckOptionTargetBundleIdentifier as String
            let all = kAXTrustedCheckTargetAllApplications as String
            #expect(quiet[key] as? String == all)
            #expect(explicit[key] as? String == all)
        } else {
            #expect(quiet.isEmpty)
        }
    }

    @Test func repairUsesSeparateRequestsAndNeverPromotesAXOrARequestResultToPost() throws {
        _ = NSApplication.shared
        final class Fixture {
            var all = false, post = false, idle = true, conflicts: Int32 = 0
            var axCalls = 0, sendCalls = 0, opened = 0
        }
        let f = Fixture()
        let guide = PermissionGuide(read: {
            PermissionReport(recording: true, trusted: f.all, post: f.post, conflicts: f.conflicts)
        }, locate: { RunningCopy(url: URL(fileURLWithPath: "/test/NearWing.app"), otherCount: 0) },
            openInput: { f.opened += 1; return false }, canRequest: { f.idle },
            requestPost: { f.sendCalls += 1; return true }, requestAX: { f.axCalls += 1 },
            generalTrust: { true }, displays: { [] })
        defer { guide.close() }
        let views = try #require(guide.window?.contentView).hostFormItems
        let buttons = views.compactMap { $0 as? NSButton }
        let labels = views.compactMap { $0 as? NSTextField }
        let post = try #require(buttons.first { $0.accessibilityIdentifier() == "guide-request-post" })
        let ax = try #require(buttons.first { $0.accessibilityIdentifier() == "guide-request-all-ax" })
        let settings = try #require(buttons.first { $0.accessibilityIdentifier() == "open-input-settings" })
        let status = try #require(labels.first { $0.accessibilityIdentifier() == "permission-guide-status" })
        let help = try #require(labels.first { $0.accessibilityIdentifier() == "permission-repair-step" })
        guide.recheck()
        #expect(f.axCalls == 0 && f.sendCalls == 0 && f.opened == 0)
        #expect(status.stringValue.contains("全局辅助功能 未信任"))
        #expect(post.isEnabled && ax.isEnabled && settings.keyEquivalent == "a")
        settings.performClick(nil)
        #expect(f.opened == 1 && help.stringValue.contains("隐私与安全性"))
        post.performClick(nil)
        #expect(f.sendCalls == 1 && f.axCalls == 0 && status.stringValue.contains("键鼠操作 未允许"))
        ax.performClick(nil)
        #expect(f.sendCalls == 1 && f.axCalls == 1 && post.isEnabled)
        f.all = true
        guide.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification))
        #expect(!ax.isEnabled && post.isEnabled && status.stringValue.contains("键鼠操作 未允许"))
        f.all = false
        f.post = true
        guide.recheck()
        #expect(!post.isEnabled && !ax.isEnabled && status.stringValue.contains("键鼠操作 已允许"))
        f.post = false
        f.conflicts = 4
        guide.recheck()
        #expect(!post.isEnabled && !ax.isEnabled && status.stringValue.contains("待核"))
        f.conflicts = 0
        guide.recheck()
        f.idle = false
        ax.performClick(nil)
        guide.render()
        #expect(!post.isEnabled && !ax.isEnabled && f.axCalls == 1 && f.sendCalls == 1)
    }
}

extension HostWindowTests {
    @Test func sharingFormsKeepActionsVisibleAndExplainOptionsAtBothSizes() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SettingsStore(file: root.appendingPathComponent("settings.json"))
        let host = HostCoordinator(storage: HostStore(store: store, secrets: NoHostSecrets()),
            environment: HostEnvironment(displays: { [] }, screenAccess: { false }, inputAccess: { false },
                                         accessibilityTrust: { false }))
        let sharing = try HostWindowController(host: host, login: NoLogin())
        let guide = PermissionGuide(read: { PermissionReport(recording: false, trusted: false, post: false) },
            locate: { RunningCopy(url: URL(fileURLWithPath: "/test/NearWing.app"), otherCount: 0) },
            generalTrust: { false }, displays: { [] })
        let readiness = HostReadinessPanel()
        readiness.render(sharing.readiness())
        defer { sharing.close(); guide.close(); readiness.close() }

        func check(_ controller: NSWindowController) throws {
            let window = try #require(controller.window)
            let view = try #require(window.contentView)
            let scroll = try #require(view.subviews.compactMap { $0 as? NSScrollView }.first)
            let form = try #require(scroll.documentView)
            let actions = view.hostFormItems.filter { $0 is NSButton || $0 is NSSwitch || $0 is NSSegmentedControl }
            #expect(!actions.isEmpty)
            for control in actions {
                let help = try #require(control.toolTip)
                #expect(!help.isEmpty && control.accessibilityHelp() == help)
                if control is NSSwitch {
                    #expect(control.accessibilityLabel()?.isEmpty == false)
                    #expect(!help.contains("建议先关") && !help.contains("建议关闭"))
                    #expect(control.frame.size == control.intrinsicContentSize)
                }
                if let button = control as? NSButton, !(control is NSPopUpButton), button.isBordered {
                    #expect(button.bezelStyle == .push && button.imageHugsTitle)
                    if button.controlSize == .large {
                        #expect(button.frame.height == WorkspaceStyle.actionHeight)
                    }
                }
            }
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                for size in [window.contentMinSize, window.contentMaxSize] {
                    window.setContentSize(size)
                    view.layoutSubtreeIfNeeded()
                    let fixed = view.subviews.filter { $0 is HostForm && !$0.isHidden }
                    #expect(fixed.count == 2)
                    for bar in fixed {
                        #expect(view.bounds.contains(bar.frame) && !bar.frame.intersects(scroll.frame))
                    }
                    for section in fixed + [form] + form.subviews.compactMap({ $0 as? HostForm }) {
                        let elements = section.subviews.filter { !$0.isHidden && ($0 is NSControl || $0 is NSScrollView) }
                        for (index, item) in elements.enumerated() {
                            #expect(section.bounds.contains(item.frame))
                            for other in elements.dropFirst(index + 1) {
                                #expect(!item.frame.intersects(other.frame), "Overlapping views: \(item) / \(other)")
                            }
                            if let field = item as? NSTextField, let cell = field.cell {
                                let required = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: field.frame.width, height: 1000))
                                #expect(required.height <= field.frame.height + 1, "Clipped text: \(field.stringValue)")
                            }
                        }
                    }
                }
            }
            #expect(!window.isVisible)
        }
        try check(sharing)
        try check(guide)
        try check(readiness)
        readiness.switchHistory()
        try check(readiness)
        #expect(!host.enabled && !FileManager.default.fileExists(atPath: root.path))
    }
}
