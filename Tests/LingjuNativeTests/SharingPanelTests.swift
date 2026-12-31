import AppKit
import Testing

@testable import LingjuNative

@MainActor struct SharingPanelTests {
    private func checkOverlay(_ root: NSView) {
        root.layoutSubtreeIfNeeded()
        let views = root.subviews.filter { !$0.isHidden }
        #expect(root.window?.backgroundColor == WorkspaceStyle.canvas)
        let icons = views.compactMap { $0 as? DialogIcon }
        #expect(icons.count == 1 && icons.first?.frame.minX == SharingPanel.inset)
        #expect(views.compactMap { $0 as? NSTextField }.contains { $0.font?.pointSize == 19 })
        for (index, item) in views.enumerated() {
            #expect(root.bounds.contains(item.frame))
            for next in views.dropFirst(index + 1) {
                #expect(!item.frame.intersects(next.frame))
            }
            if let field = item as? NSTextField {
                let bounds = NSRect(x: 0, y: 0, width: field.frame.width, height: 1_000)
                #expect((field.cell?.cellSize(forBounds: bounds).height ?? .infinity) <= field.frame.height)
            }
            if let button = item as? NSButton {
                #expect(button.intrinsicContentSize.width <= button.frame.width)
                #expect(button.intrinsicContentSize.height <= button.frame.height)
                #expect(button.toolTip?.isEmpty == false && button.accessibilityHelp() == button.toolTip)
            }
        }
        let actions = views.compactMap { $0 as? WorkspaceButton }
        #expect(actions.filter(\.hasDestructiveAction).count == 1)
        for action in actions {
            #expect(action.isBordered && action.bezelStyle == .push && action.controlSize == .large)
            #expect(action.frame.height == WorkspaceStyle.actionHeight)
            if action.hasDestructiveAction { #expect(action.image != nil && action.imageHugsTitle) }
            #expect(action.keyEquivalent == (action.hasDestructiveAction ? "\u{1b}" : ""))
            #expect(action.cell !== root.window?.defaultButtonCell)
            let row = action.frame.minY...action.frame.maxY
            for other in actions where action !== other && row.contains(other.frame.midY) {
                #expect(action.frame.midY == other.frame.midY)
            }
        }
    }

    @Test func desktopApprovalAndSharingKeepLongPeerNamesAndPermissionsVisible() throws {
        _ = NSApplication.shared
        let panel = HostSessionPanel()
        defer { panel.close() }
        let root = try #require(panel.window?.contentView)
        let request = HostOffer(token: 2, peer: String(repeating: "示例", count: 32), input: true,
            automatic: false, direct: true, codec: .h264, fps: 30, quality: .balanced,
            clipboard: true, audio: true, autoClipboard: true)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            panel.window?.appearance = NSAppearance(named: appearance)
            panel.configure(request, pending: true, control: true, count: 16)
            checkOverlay(root)
            let actions = root.subviews.compactMap { $0 as? WorkspaceButton }
            #expect(actions.first { $0.title == "仅查看" }?.kind == .primary)
            #expect(actions.first { $0.title == "允许控制" }?.kind == .secondary)
            let viewOnly = try #require(actions.first { $0.title == "仅查看" })
            #expect(viewOnly.frame.maxX == root.bounds.maxX - SharingPanel.inset)
            let audio = try #require(root.subviews.compactMap { $0 as? NSButton }
                .first { $0.accessibilityIdentifier() == "host-approve-audio" })
            #expect(audio.state == .off && audio.toolTip?.contains("不含麦克风") == true)
            panel.configure(request, pending: false, control: true, index: 15, count: 16, audio: true)
            panel.updateExchange(enabled: false, available: false, syncing: true)
            checkOverlay(root)
            #expect(panel.canDecline && panel.window?.isVisible == false)
        }
    }

    @Test func incomingTextLosesEmphasisWhileBusyAndWhenNoLongerAvailable() throws {
        _ = NSApplication.shared
        let panel = HostSessionPanel()
        defer { panel.close() }
        let root = try #require(panel.window?.contentView)
        let request = HostOffer(token: 3, peer: "示例", input: true, automatic: false, direct: true,
                                codec: .h264, fps: 30, quality: .balanced, clipboard: true)
        panel.configure(request, pending: false, control: true)
        let receive = try #require(root.subviews.compactMap { $0 as? WorkspaceButton }
            .first { $0.accessibilityIdentifier() == "host-receive-text" })
        for paired in [false, true] {
            panel.updateExchange(enabled: true, available: true, paired: paired)
            checkOverlay(root)
            #expect(receive.bezelColor == WorkspaceStyle.accent && receive.isEnabled)
            #expect(receive.accessibilityLabel() == receive.title)
            panel.beginExchange()
            #expect(!receive.isEnabled && receive.bezelColor == nil)
            panel.updateExchange(enabled: true, available: false, paired: paired)
            #expect(!receive.isEnabled && receive.bezelColor == nil)
            #expect(receive.accessibilityLabel() == "暂无新文本")
        }
    }

    @Test func longFileOfferKeepsDestinationAndDeclineOnscreenWithoutOpeningAPicker() throws {
        _ = NSApplication.shared
        let vault = MemorySecrets()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let host = HostCoordinator(storage: HostStore(store: .init(file: file), secrets: vault))
        let panel = HostFilePanel(host: host)
        defer { panel.dismiss() }
        let root = try #require(panel.window?.contentView)
        var request = HostFileSession(token: 32, peer: String(repeating: "电脑", count: 32), direct: false)
        panel.update(request)
        checkOverlay(root)
        let actions = root.subviews.compactMap { $0 as? WorkspaceButton }
        #expect(actions.filter { $0.kind == .secondary && !$0.isHidden }.count == 2)
        let receive = try #require(actions.first { $0.title == "允许发来一个文件" })
        _ = try request.choose(source: nil)
        let name = String(repeating: "a", count: 250) + ".txt"
        let ready = #"{"kind":"fileReady","token":32,"direction":"upload"}"#
        let offer = #"{"kind":"fileIncoming","token":32,"name":"\#(name)","job":3,"size":5}"#
        for event in [ready, offer] {
            try request.handle(HostNotice.parse(Data(event.utf8)))
            panel.update(request)
            checkOverlay(root)
        }
        #expect(panel.canChooseDestination && panel.window?.attachedSheet == nil)
        #expect(receive.kind == .primary && receive.accessibilityLabel() == "选择保存位置…")
        let nameLabel = try #require(root.subviews.compactMap { $0 as? NSTextField }
            .first { $0.stringValue.contains(name) })
        #expect(nameLabel.frame.width == SharingPanel.bodyWidth && nameLabel.font?.pointSize == 13)
        panel.update(HostFileSession(token: 33, peer: "示例", direct: false))
        #expect(receive.kind == .secondary && receive.accessibilityLabel() == "允许发来一个文件")
        #expect(vault.reads == 0 && !host.enabled)
    }

    @Test func manualTextDialogKeepsRecipientVisibleAndDeclineSeparateFromCancel() {
        _ = NSApplication.shared
        let peer = String(repeating: "示例", count: 32)
        for sending in [false, true] {
            let alert = ManualTextPrompt.confirmation(sending: sending, count: 65_536, peer: peer)
            defer { alert.window.close() }
            alert.layout()
            #expect(alert.informativeText.contains(peer) && alert.informativeText.contains("65536"))
            #expect(alert.buttons.map(\.title) == (sending ? ["发送", "取消"] : ["复制到本机", "取消", "拒绝"]))
            #expect(alert.buttons[1].keyEquivalent == "\u{1b}")
            #expect(alert.buttons.filter(\.hasDestructiveAction).count == (sending ? 0 : 1))
            #expect(alert.buttons.last?.cell !== alert.window.defaultButtonCell)
            #expect(!alert.window.isVisible)
        }
    }

    @Test func minimumTransferWindowExplainsEmptyStatesAndOnlyConfirmsAnExplicitReceipt() throws {
        _ = NSApplication.shared
        let panel = TransferWindowController(alias: "示例")
        defer { panel.close() }
        let window = try #require(panel.window)
        let root = try #require(window.contentView)
        window.setContentSize(window.contentMinSize)
        func verify(_ caption: String) {
            root.layoutSubtreeIfNeeded()
            let labels = root.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }
            #expect(labels.contains { $0.stringValue == caption })
            for label in labels { #expect(root.bounds.contains(label.frame)) }
            let buttons = root.subviews.compactMap { $0 as? NSStackView }.flatMap(\.arrangedSubviews)
                .compactMap { $0 as? NSButton }.filter { !$0.isHidden }
            #expect(!buttons.isEmpty)
            for button in buttons {
                #expect(root.bounds.contains(button.convert(button.bounds, to: root)))
                #expect(button.toolTip?.isEmpty == false && button.accessibilityHelp() == button.toolTip)
            }
        }
        verify("等待对方允许文件传输")
        let list = #"{"state":"list","epoch":1,"directory":"/","atRoot":true,"direction":"upload","entries":[]}"#
        try panel.update(.files(TransferNotice.parse(Data(list.utf8))))
        verify("对方同意接收一个文件")
        let progress = #"{"state":"progress","completed":10,"total":10}"#
        try panel.update(.files(TransferNotice.parse(Data(progress.utf8))))
        #expect(panel.statusText.contains("等待双方确认"))
        try panel.update(.files(TransferNotice.parse(Data(#"{"state":"done"}"#.utf8))))
        verify("文件已传完")
    }
}

extension SharingPanelTests {
    @Test func remoteFileSizeStaysVisibleWhenResizingInBothAppearances() throws {
        _ = NSApplication.shared
        let panel = TransferWindowController(alias: "示例")
        defer { panel.close() }
        let window = try #require(panel.window)
        let root = try #require(window.contentView)
        let scroll = try #require(root.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try #require(scroll.documentView as? NSTableView)
        let list = #"{"state":"list","epoch":1,"directory":"/","atRoot":true,"direction":"download","entries":[{"name":"test.txt","directory":false,"size":5}]}"#
        try panel.update(.files(TransferNotice.parse(Data(list.utf8))))
        for mode in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: mode)
            for size in [NSSize(width: 920, height: 550), window.contentMinSize] {
                window.setContentSize(size)
                root.layoutSubtreeIfNeeded()
                let area = table.rect(ofColumn: 1)
                #expect(area.width >= 110 && area.maxX <= scroll.contentSize.width + 1)
                #expect(table.numberOfRows == 1)
            }
        }
    }
}
