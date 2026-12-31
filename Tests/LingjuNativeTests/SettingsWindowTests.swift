import AppKit
import Testing

@testable import LingjuNative

@MainActor
struct SettingsWindowTests {
    @Test func loadingAnAudioProfileAndChangingAnotherSwitchPreservesPairedOptOut() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(file: dir.appendingPathComponent("settings.json"))
        var saved = try ClientSettings.defaults()
        saved.access = .init(input: true, clipboard: true, files: false, audio: true,
                             autoClipboard: false, pairedAudio: false)
        try store.save(saved)
        let panel = try SettingsWindowController(store: store)
        defer { panel.close() }
        panel.select(.permissions)
        let root = try #require(panel.window?.contentView)
        func switches(_ view: NSView) -> [NSSwitch] {
            view.subviews.compactMap { $0 as? NSSwitch } + view.subviews.flatMap(switches)
        }
        let items = switches(root)
        let audio = try #require(items.first { $0.accessibilityLabel() == "配对连接请求声音" })
        let sync = try #require(items.first { $0.accessibilityLabel() == "双向自动同步文本" })
        #expect(!panel.hasChanges && audio.state == .off && audio.isEnabled)
        sync.state = .on
        _ = sync.sendAction(sync.action, to: sync.target)
        try panel.persist()
        let updated = try store.load()
        #expect(updated.access.syncsText && updated.access.audio && !updated.access.playsPairedAudio)
        let diff = SettingsDiff.describe(from: saved, to: updated)
        #expect(diff.contains("双向自动同步文本") && !diff.contains("配对连接请求声音"))
        audio.state = .on
        #expect(try SettingsDiff.describe(from: updated, to: panel.draft()).contains("配对连接请求声音"))
    }

    @Test func editPreviewSaveReloadAndClear() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(file: folder.appendingPathComponent("settings.json"))
        let controller = try SettingsWindowController(store: store)
        #expect(!controller.hasChanges)
        let profile = ServerProfile(
            idServer: "desk.example.test:23116", relayServer: "relay.example.test:23117",
            publicKey: Data(1...32).base64EncodedString())
        controller.preview(profile)
        #expect(controller.hasChanges)
        #expect(try store.load().server == nil)
        #expect(try controller.draft().server == profile)
        try controller.persist()
        let another = try SettingsWindowController(store: store)
        #expect(try another.draft().server == profile)
        another.preview(nil)
        #expect(try store.load().server == profile)
        try another.persist()
        #expect(try store.load().server == nil)
        controller.preview(nil)
        #expect(throws: SettingsIssue.changedOnDisk) { try controller.persist() }
    }

    @Test func automaticCodecExplains60FPSWithoutChangingTheSavedChoice() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let controller = try SettingsWindowController(store: .init(file: root.appendingPathComponent("settings.json")))
        defer { controller.close() }
        controller.select(.display)
        func picker(in view: NSView) -> NSPopUpButton? {
            if let choice = view as? NSPopUpButton, choice.itemTitles.contains("H.265") { return choice }
            for child in view.subviews {
                if let item = picker(in: child) { return item }
            }
            return nil
        }
        let content = try #require(controller.window?.contentView)
        let codec = try #require(picker(in: content))
        #expect(codec.titleOfSelectedItem == "自动")
        #expect(codec.toolTip?.contains("60 FPS") == true)
        #expect(codec.toolTip?.contains("H.265") == true)
        #expect(try controller.draft().display.maxFPS == 30)
        codec.selectItem(withTitle: "H.264")
        #expect(try controller.draft().display.codec == .h264)
        codec.selectItem(withTitle: "H.265")
        #expect(try controller.draft().display.codec == .h265)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func panesFitAndDefaultsRoundTrip() throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let controller = try SettingsWindowController(
            store: .init(file: root.appendingPathComponent("settings.json")))
        let window = try #require(controller.window)
        let content = try #require(window.contentView)
        for page in SettingsPane.allCases {
            controller.select(page)
            content.layoutSubtreeIfNeeded()
            #expect(!controller.hasChanges)
            #expect(try controller.draft() == ClientSettings.defaults())
            #expect(controller.panelFits)
        }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}

extension SettingsWindowTests {
    @Test func previewPreviousSettingsRequiresSaveAndRejectsStaleBackups() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(file: dir.appendingPathComponent("settings.json"))
        var a = try ClientSettings.defaults()
        a.server = ServerProfile(
            idServer: "before.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        a.display.maxFPS = 45
        try store.save(a)
        var b = a
        b.display.maxFPS = 60
        try store.save(b, replacing: a)
        let controller = try SettingsWindowController(store: store)
        defer { controller.close() }
        let preview = try #require(try store.previous())
        try controller.previewPrevious(preview)
        #expect(try controller.draft() == a)
        #expect(try store.load() == b)
        try controller.persist()
        #expect(try store.load() == a && store.previous() == b)
        #expect(throws: SettingsIssue.changedOnDisk) { try controller.previewPrevious(preview) }
    }
}

extension SettingsWindowTests {
    @Test func h264SettingPersistsAndOlderProfilesRoundTripWithoutChangingTheirDigest() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(file: folder.appendingPathComponent("settings.json"))
        let current = try ClientSettings.defaults()
        #expect(current.display.h264LowLatency == true)
        var older = current
        older.server = ServerProfile(
            idServer: "example.test", relayServer: "",
            publicKey: Data(1...32).base64EncodedString())
        older.display.h264LowLatency = nil
        try store.save(older)
        let controller = try SettingsWindowController(store: store)
        defer { controller.close() }
        controller.select(.display)
        let root = try #require(controller.window?.contentView)
        root.layoutSubtreeIfNeeded()
        #expect(controller.panelFits)
        #expect(!controller.hasChanges)
        let original = try controller.draft()
        #expect(original.display.prefersH264LowLatency && original.display.h264LowLatency == nil)
        #expect(try SettingsJSON.encode(original) == SettingsJSON.encode(older))
        func findSwitch(_ view: NSView) -> NSSwitch? {
            if let item = view as? NSSwitch, item.accessibilityLabel() == "H.264 低延迟" { return item }
            for subview in view.subviews {
                if let found = findSwitch(subview) { return found }
            }
            return nil
        }
        let toggle = try #require(findSwitch(root))
        #expect(toggle.state == .on && toggle.isEnabled)
        toggle.state = .off
        let draft = try controller.draft()
        #expect(draft.display.h264LowLatency == false)
        #expect(SettingsDiff.describe(from: original, to: draft).contains("H.264 低延迟"))
        #expect(try store.load() == original)
        try controller.persist()
        #expect(try store.load() == draft)
        #expect(try store.previous() == original)
        let second = try SettingsWindowController(store: store)
        defer { second.close() }
        #expect(try !second.draft().display.prefersH264LowLatency)
    }
}

extension SettingsWindowTests {
    @Test func importingSameAddressesAndKeyRestoresRegistrationAndCapWithoutAlteringInput() throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(file: folder.appendingPathComponent("settings.json"))
        var local = try ClientSettings.defaults()
        local.server = ServerProfile(idServer: "id.example.test:31116", relayServer: "relay.example.test:31117",
                                     publicKey: Data(1...32).base64EncodedString())
        local.access.input = true
        try store.save(local)
        var source = local
        source.server?.directoryProtocol = .rustDeskOSS
        source.server?.relayVideoKbps = 900
        source.access.input = false
        let profile = try ServerProfile.preview(source.shareServer())
        let window = try SettingsWindowController(store: store)
        defer { window.close() }
        window.preview(profile)
        #expect(window.hasChanges && profile.comparisonCode != local.server?.comparisonCode)
        #expect(try store.load() == local)
        try window.persist()
        let reopened = try SettingsWindowController(store: store)
        defer { reopened.close() }
        let saved = try reopened.draft()
        #expect(saved.access.input && saved.server == profile)
        #expect(try store.previous() == local)
        let device = try Device(id: "723516840", alias: "测试")
        let viewer = try ViewerRequest(device, saved)
        let host = try HostBootstrap(settings: source, record: HostRecord.create(for: source))
        #expect(viewer.directoryProtocol == .rustDeskOSS && host.route.directoryProtocol == viewer.directoryProtocol)
        #expect(host.relayVideoKbps == saved.server?.relayVideoKbps)
        #expect(try ServerExchange.decode(ServerExchange.code(saved)).comparisonCode == profile.comparisonCode)
    }
}

extension SettingsWindowTests {
    @Test func serverOpensWithoutSelectingAnAddressAndShowsTheWholeFingerprint() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(file: directory.appendingPathComponent("settings.json"))
        var saved = try ClientSettings.defaults()
        let profile = ServerProfile(idServer: "desk.example.test:23116", relayServer: "",
                                    publicKey: Data(1...32).base64EncodedString(), directoryProtocol: .rustDeskOSS)
        saved.server = profile
        try store.save(saved)
        let controller = try SettingsWindowController(store: store)
        defer { controller.close() }
        let window = try #require(controller.window)
        let root = try #require(window.contentView)
        window.alphaValue = 0
        window.setContentSize(window.minSize)
        controller.showWindow(nil)
        func views(in view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + views(in: $0) }
        }
        let fields = views(in: root).compactMap { $0 as? NSTextField }
        let address = try #require(fields.first { $0.stringValue == profile.idServer })
        let fingerprint = try #require(fields.first { $0.accessibilityIdentifier() == "server-key-fingerprint" })
        let clear = try #require(views(in: root).compactMap { $0 as? WorkspaceButton }.first { $0.title == "清空服务器" })
        #expect(!window.title.contains(profile.idServer) && address.currentEditor() == nil)
        #expect(clear.isEnabled && clear.hasDestructiveAction && clear.bezelColor == WorkspaceStyle.danger)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            root.layoutSubtreeIfNeeded()
            #expect(fingerprint.isSelectable && fingerprint.usesSingleLineMode)
            #expect(fingerprint.stringValue == profile.fingerprint && fingerprint.stringValue.count == 64)
            #expect(fingerprint.frame.width >= fingerprint.intrinsicContentSize.width)
        }
        // Deliberate editing still works. Returning to this pane leaves it idle.
        try #require(window.makeFirstResponder(address))
        #expect(address.currentEditor() != nil)
        controller.select(.permissions)
        #expect(views(in: root).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("推荐「日常办公」") })
        controller.select(.server)
        #expect(address.currentEditor() == nil)
        try #require(clear.sendAction(clear.action, to: clear.target))
        #expect(!clear.isEnabled && clear.bezelColor == nil && fingerprint.stringValue == "—")
        #expect(try controller.draft().server == nil)
        let undo = try #require(views(in: root).compactMap { $0 as? NSButton }.first { $0.title == "撤销更改" })
        try #require(undo.sendAction(undo.action, to: undo.target))
        #expect(clear.isEnabled && clear.bezelColor == WorkspaceStyle.danger)
        #expect(fingerprint.stringValue == profile.fingerprint)
        #expect(try !controller.hasChanges && store.load() == saved)
    }

    @Test func settingsRowsExplainChoicesAndRemainReachableAtMinimumSize() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(file: directory.appendingPathComponent("settings.json"))
        let controller = try SettingsWindowController(store: store, updatesAvailable: true)
        defer { controller.close() }
        let window = try #require(controller.window)
        let root = try #require(window.contentView)
        let split = try #require(window.contentViewController as? NSSplitViewController)
        let detail = try #require(split.splitViewItems.last?.viewController.view)
        let body = try #require(detail.subviews.compactMap { $0 as? NSScrollView }.first)
        func controls(in view: NSView) -> [NSControl] {
            if view.isHidden { return [] }
            if let field = view as? NSTextField { return field.isEditable ? [field] : [] }
            if let control = view as? NSControl,
                control is NSButton || control is NSSwitch || control is NSSegmentedControl { return [control] }
            return view.subviews.flatMap { controls(in: $0) }
        }
        let initial = window.frame.size
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            if appearance == .darkAqua {
                body.scrollerStyle = .legacy
                body.autohidesScrollers = false
            }
            for size in [window.minSize, initial] {
                window.setContentSize(size)
                for pane in SettingsPane.allCases {
                    controller.select(pane)
                    root.layoutSubtreeIfNeeded()
                    let document = try #require(body.documentView)
                    #expect(controller.panelFits && body.contentView.bounds.minY == 0)
                    #expect(!body.hasHorizontalScroller)
                    let visible = controls(in: document)
                    let disclosure = try #require(visible.first { $0.identifier?.rawValue == "settings-advanced" })
                    let collapsedHeight = document.bounds.height
                    #expect(visible.allSatisfy { body.documentVisibleRect.contains($0.convert($0.bounds, to: document)) })
                    let actions = document.subviews.compactMap { $0 as? NSButton }
                    for button in actions {
                        #expect(button.frame.width >= button.intrinsicContentSize.width)
                        #expect(!actions.contains { $0 !== button && $0.frame.intersects(button.frame) })
                    }
                    #expect(visible.allSatisfy { document.bounds.contains($0.convert($0.bounds, to: document)) })
                    try #require(disclosure.sendAction(disclosure.action, to: disclosure.target))
                    root.layoutSubtreeIfNeeded()
                    let rows = controls(in: document)
                    #expect(rows.count > visible.count && document.bounds.height > collapsedHeight)
                    #expect(controller.panelFits)
                    let fixed = detail.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
                    #expect(fixed.contains { $0.title == "保存设置" })
                    for control in fixed + rows {
                        let help = try #require(control.toolTip)
                        #expect(!help.isEmpty && control.accessibilityHelp() == help)
                        if control is NSSwitch { #expect(help.contains("建议")) }
                        if let menu = control as? NSPopUpButton {
                            #expect(menu.itemArray.allSatisfy { $0.toolTip?.isEmpty == false })
                        }
                    }
                    for control in fixed {
                        #expect(detail.bounds.contains(control.frame) && !control.frame.intersects(body.frame))
                    }
                    for control in rows {
                        let rect = control.convert(control.bounds, to: document)
                        #expect(!rect.isEmpty && document.bounds.contains(rect))
                        let parent = try #require(control.superview)
                        if parent is SettingsRow {
                            #expect(control.alignmentRect(forFrame: control.frame).midY == parent.bounds.midY)
                            #expect(control.frame.height == control.intrinsicContentSize.height)
                            if control is NSSwitch { #expect(control.frame.width == control.intrinsicContentSize.width) }
                        }
                        let captions = parent.subviews.compactMap { $0 as? NSTextField }.filter { $0 !== control }
                        if control is NSSwitch {
                            #expect(captions.contains { $0.stringValue.contains("推荐开启") || $0.stringValue.contains("推荐关闭") })
                        } else if (control as? NSTextField)?.alignment == .right {
                            #expect(captions.contains { $0.stringValue.contains("推荐") })
                        }
                        for caption in captions {
                            #expect(!caption.frame.intersects(control.frame))
                            #expect(caption.intrinsicContentSize.width <= caption.frame.width)
                            let available = NSRect(x: 0, y: 0, width: caption.frame.width, height: 1000)
                            let height = try #require(caption.cell?.cellSize(forBounds: available).height)
                            #expect(height <= caption.bounds.height + 1)
                        }
                    }
                    let last = try #require(rows.last)
                    last.scrollToVisible(last.bounds)
                    #expect(body.documentVisibleRect.contains(last.convert(last.bounds, to: document)))
                    try #require(disclosure.sendAction(disclosure.action, to: disclosure.target))
                    root.layoutSubtreeIfNeeded()
                    #expect(controls(in: document) == visible && document.bounds.height == collapsedHeight)
                    #expect(!controller.hasChanges)
                }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: store.file.path))
    }
}

extension SettingsWindowTests {
    @Test func invalidAdvancedDraftSurvivesCollapseAndCanBeRevealedFromAnotherPage() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(file: dir.appendingPathComponent("settings.json"))
        let controller = try SettingsWindowController(store: store)
        defer { controller.close() }
        let window = try #require(controller.window)
        window.setContentSize(window.minSize)
        let split = try #require(window.contentViewController as? NSSplitViewController)
        let detail = try #require(split.splitViewItems.last?.viewController.view)
        let scroll = try #require(detail.subviews.compactMap { $0 as? NSScrollView }.first)
        let document = try #require(scroll.documentView)
        let disclosure = try #require(document.subviews.first { $0.identifier?.rawValue == "settings-advanced" } as? NSButton)
        func findCap(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, field.accessibilityLabel() == "视频上限 (kbps)" {
                return field
            }
            for child in view.subviews {
                if let cap = findCap(in: child) { return cap }
            }
            return nil
        }
        let cap = try #require(findCap(in: document))
        try #require(disclosure.sendAction(disclosure.action, to: disclosure.target))
        cap.stringValue = "abc"
        try #require(disclosure.sendAction(disclosure.action, to: disclosure.target))
        #expect(cap.isHiddenOrHasHiddenAncestor)
        controller.select(.display)
        #expect(throws: SettingsIssue.badRate) { try controller.draft() }
        controller.revealInvalidSetting(.badRate)
        #expect(scroll.documentView === document && !cap.isHiddenOrHasHiddenAncestor)
        #expect(scroll.documentVisibleRect.contains(cap.convert(cap.bounds, to: document)))
        #expect(cap.stringValue == "abc" && controller.hasChanges)
        #expect(!FileManager.default.fileExists(atPath: store.file.path))
    }
}

extension SettingsWindowTests {
    @Test func nativeTitleBarKeepsWindowControlsClearAndTracksEachPane() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SettingsStore(file: directory.appendingPathComponent("settings.json"))
        let controller = try SettingsWindowController(store: store)
        defer { controller.close() }
        let window = try #require(controller.window)
        let split = try #require(window.contentViewController as? NSSplitViewController)
        let rail = try #require(split.splitViewItems.first)
        let sidebar = rail.viewController.view
        let brand = try #require(sidebar.subviews.first { $0 is BrandHeader })
        let toolbar = try #require(window.toolbar)
        #expect(rail.behavior == .sidebar && window.toolbarStyle == .unified)
        #expect(window.titleVisibility == .visible && !window.titlebarAppearsTransparent)
        #expect(toolbar.items.contains { $0.itemIdentifier == .toggleSidebar })
        for size in [window.frame.size, window.minSize] {
            window.setFrame(NSRect(origin: .zero, size: size), display: false)
            for pane in SettingsPane.allCases {
                controller.select(pane)
                window.display()
                #expect(window.title == pane.info.0)
                let pageItems = toolbar.items.filter { $0.target === controller }
                let expected: [String] = switch pane {
                case .server: ["导入文件…", "粘贴配置码"]
                case .display: ["推荐 60 帧设置"]
                default: []
                }
                #expect(pageItems.map(\.label) == expected)
                #expect(pageItems.allSatisfy { $0.action != nil && $0.toolTip?.isEmpty == false })
                let logo = brand.convert(brand.bounds, to: nil)
                #expect(window.contentLayoutRect.contains(logo))
                for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                    let button = try #require(window.standardWindowButton(kind))
                    let rect = button.convert(button.bounds, to: nil)
                    #expect(rect.minY >= window.contentLayoutRect.maxY)
                    #expect(rect.minY > logo.maxY)
                    #expect(rect.minX > 10 && window.frame.height - rect.maxY > 10)
                }
            }
        }
        #expect(!controller.hasChanges)
        controller.select(.display)
        let preset = try #require(toolbar.items.first { $0.action == #selector(SettingsWindowController.prepare60FPS) })
        let action = try #require(preset.action)
        try #require(NSApp.sendAction(action, to: preset.target, from: preset))
        for collapsed in [true, false] {
            rail.isCollapsed = collapsed
            window.display()
            #expect(controller.panelFits && controller.hasChanges)
            #expect(try controller.draft().display.maxFPS == 60)
        }
        #expect(!FileManager.default.fileExists(atPath: store.file.path))
    }
}

extension SettingsWindowTests {
    @Test func automaticUpdateDefaultsPreserveOldSettingsAndStayOutOfServerExports() throws {
        let current = try ClientSettings.defaults()
        let bytes = try SettingsJSON.encode(current)
        var json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(current.automaticUpdates && json["automaticUpdates"] as? Bool == true)
        json.removeValue(forKey: "automaticUpdates")
        let earlier = try ClientSettings.parse(JSONSerialization.data(withJSONObject: json))
        #expect(earlier.automaticUpdates)
        var original = earlier
        original.automaticUpdates = true
        let encoded = try SettingsJSON.encode(original)
        let legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(legacy["automaticUpdates"] == nil)
        original.server = .init(idServer: "desk.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        let share = try original.shareServer()
        original.automaticUpdates = false
        #expect(try !ClientSettings.parse(SettingsJSON.encode(original)).automaticUpdates)
        #expect(try original.shareServer() == share)
        json["automaticUpdates"] = "true"
        #expect(throws: SettingsIssue.format) { try ClientSettings.parse(JSONSerialization.data(withJSONObject: json)) }
    }

    @Test(arguments: [true, false])
    func automaticUpdatePreferenceFollowsDraftAndDoesNotEnableAnUnavailableSource(available: Bool) throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(file: folder.appendingPathComponent("settings.json"))
        var saved = try ClientSettings.defaults()
        saved.server = .init(idServer: "desk.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        try store.save(saved)
        let panel = try SettingsWindowController(store: store, updatesAvailable: available)
        defer { panel.close() }
        panel.select(.general)
        let root = try #require(panel.window?.contentView)
        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }
        let controls = descendants(root)
        let toggle = try #require(controls.compactMap { $0 as? WorkspaceSwitch }.first { $0.accessibilityLabel() == "自动更新" })
        let undo = try #require(controls.compactMap { $0 as? NSButton }.first { $0.title == "撤销更改" })
        let notes = try #require(toggle.superview?.subviews.compactMap { $0 as? NSTextField })
        #expect(toggle.isEnabled == available && toggle.state == .on && !panel.hasChanges)
        if !available {
            #expect(notes.contains { $0.stringValue.contains("此版本不支持") })
            panel.prepare60FPS()
            try panel.persist()
            #expect(try store.load().automaticUpdates)
            return
        }
        #expect(notes.contains { $0.stringValue.contains("退出时安装") })
        toggle.state = .off
        try #require(toggle.sendAction(toggle.action, to: toggle.target))
        #expect(try panel.hasChanges && !panel.draft().automaticUpdates && store.load() == saved)
        try #require(undo.sendAction(undo.action, to: undo.target))
        #expect(toggle.state == .on && !panel.hasChanges)
        toggle.state = .off
        try #require(toggle.sendAction(toggle.action, to: toggle.target))
        try panel.persist()
        let updated = try store.load()
        #expect(!updated.automaticUpdates && !panel.hasChanges)
        #expect(SettingsDiff.describe(from: saved, to: updated) == "自动更新　开 → 关")
        try panel.previewPrevious(saved)
        #expect(try panel.draft() == saved && panel.hasChanges)
        try #require(undo.sendAction(undo.action, to: undo.target))
        #expect(toggle.state == .off && !panel.hasChanges)
        panel.preview(nil)
        #expect(notes.contains { $0.stringValue.contains("不检查") })
        try panel.persist()
        #expect(try store.load().server == nil && !store.load().automaticUpdates)
    }
}
