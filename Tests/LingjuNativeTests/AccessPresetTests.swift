import AppKit
import Testing

@testable import LingjuNative

@MainActor
struct AccessPresetTests {
    private typealias Access = ClientSettings.Access
    private typealias Preset = Access.Preset

    private func controls(in view: NSView) -> [NSControl] {
        view.subviews.compactMap { $0 as? NSControl } + view.subviews.flatMap { controls(in: $0) }
    }

    private func picker(in panel: SettingsWindowController) throws -> NSSegmentedControl {
        panel.select(.permissions)
        let root = try #require(panel.window?.contentView)
        return try #require(controls(in: root).first { $0.identifier?.rawValue == "access-preset" } as? NSSegmentedControl)
    }

    private func choose(_ preset: Preset, in picker: NSSegmentedControl) throws {
        picker.selectedSegment = preset.rawValue
        try #require(picker.sendAction(picker.action, to: picker.target))
    }

    @Test func builtInChoicesMatchPairedDesktopRequestsAndKeepFilesSeparate() throws {
        var settings = try ClientSettings.defaults()
        #expect(settings.access == Preset.viewOnly.access)
        #expect(Preset.viewOnly.access == Access(input: false, clipboard: false, files: false, audio: false))
        #expect(Preset.office.access == Access(input: true, clipboard: true, files: true, audio: false,
                                               autoClipboard: false, pairedAudio: false))
        #expect(Preset.full.access == Access(input: true, clipboard: true, files: true, audio: true,
                                             autoClipboard: true, pairedAudio: true))
        settings.server = ServerProfile(idServer: "id.example.test", relayServer: "",
                                        publicKey: Data(1...32).base64EncodedString())
        let device = try Device(id: "123456789", alias: "测试")
        for preset in Preset.allCases {
            settings.access = preset.access
            #expect(settings.access.preset == preset)
            let request = try ViewerRequest.paired(device, settings: settings)
            #expect(request.control == (preset != .viewOnly))
            #expect(request.clipboard == (preset != .viewOnly))
            #expect(request.autoClipboard == (preset == .full))
            #expect(request.audio == (preset == .full))
            #expect(!request.files)
        }
    }

    @Test func selectingPresetsEditsOnlyTheDraftAndUndoRestoresTheLastSave() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(file: dir.appendingPathComponent("settings.json"))
        var saved = try ClientSettings.defaults()
        saved.deviceName = "测试设备"
        saved.display.maxFPS = 45
        saved.connection.strategy = .directOnly
        try store.save(saved)
        let panel = try SettingsWindowController(store: store)
        defer { panel.close() }
        let choices = try picker(in: panel)
        let labels = (0..<choices.segmentCount).compactMap { choices.label(forSegment: $0) }
        #expect(labels == ["仅查看", "日常办公", "完整控制"])
        #expect(choices.selectedSegment == Preset.viewOnly.rawValue)
        var draft = saved
        draft.server = ServerProfile(idServer: "desk.example.test", relayServer: "",
                                     publicKey: Data(1...32).base64EncodedString())
        panel.preview(draft.server)
        for preset in [Preset.full, .viewOnly, .office] {
            try choose(preset, in: choices)
            draft.access = preset.access
            #expect(try panel.draft() == draft)
            #expect(try store.load() == saved)
        }
        try panel.persist()
        #expect(try store.load() == draft)
        try choose(.full, in: choices)
        let root = try #require(panel.window?.contentView)
        let undo = try #require(controls(in: root).compactMap { $0 as? NSButton }.first { $0.title == "撤销更改" })
        try #require(undo.isEnabled)
        try #require(undo.sendAction(undo.action, to: undo.target))
        #expect(!panel.hasChanges && choices.selectedSegment == Preset.office.rawValue)
        #expect(try panel.draft() == draft)
        let reopened = try SettingsWindowController(store: store)
        defer { reopened.close() }
        #expect(try picker(in: reopened).selectedSegment == Preset.office.rawValue)
    }

    @Test func legacyOfficeProfileKeepsMissingKeysOnRoundTrip() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(file: dir.appendingPathComponent("settings.json"))
        var saved = try ClientSettings.defaults()
        saved.access = Access(input: true, clipboard: true, files: true, audio: false,
                              autoClipboard: nil, pairedAudio: nil)
        try store.save(saved)
        let panel = try SettingsWindowController(store: store)
        defer { panel.close() }
        let choices = try picker(in: panel)
        #expect(choices.selectedSegment == Preset.office.rawValue && !panel.hasChanges)
        try choose(.full, in: choices)
        #expect(try panel.draft().access == Preset.full.access)
        try choose(.office, in: choices)
        #expect(!panel.hasChanges)
        #expect(try SettingsJSON.encode(panel.draft()) == SettingsJSON.encode(saved))
    }

    @Test func individualEditsShowCustomAndClearDependentRequests() throws {
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SettingsStore(file: dir.appendingPathComponent("settings.json"))
        let panel = try SettingsWindowController(store: store)
        defer { panel.close() }
        let choices = try picker(in: panel)
        let root = try #require(panel.window?.contentView)
        let switches = controls(in: root).compactMap { $0 as? NSSwitch }
        func toggle(_ name: String) throws -> NSSwitch {
            try #require(switches.first { $0.accessibilityLabel() == name })
        }
        try choose(.full, in: choices)
        let sync = try toggle("双向自动同步文本")
        let paired = try toggle("配对连接请求声音")
        #expect(sync.isEnabled && sync.state == .on && paired.isEnabled && paired.state == .on)
        for name in ["共享剪贴板", "系统音频"] {
            let item = try toggle(name)
            item.state = .off
            try #require(item.sendAction(item.action, to: item.target))
            #expect(choices.selectedSegment == -1)
            #expect(try panel.draft().access.preset == nil)
        }
        #expect(!sync.isEnabled && sync.state == .off && !paired.isEnabled && paired.state == .off)
        let clipboard = try toggle("共享剪贴板")
        clipboard.state = .on
        try #require(clipboard.sendAction(clipboard.action, to: clipboard.target))
        #expect(sync.isEnabled && sync.state == .off)
        #expect(choices.selectedSegment == Preset.office.rawValue)
        #expect(try panel.draft().access == Preset.office.access)
        #expect(!FileManager.default.fileExists(atPath: store.file.path))
    }
}
