import AppKit
import Testing

@testable import LingjuNative

@MainActor
struct WorkspaceEntryTests {
    private func makeStore() throws -> SettingsStore {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SettingsStore(file: directory.appendingPathComponent("settings.json"))
        var settings = try store.load()
        settings.server = .init(idServer: "id.example.test", relayServer: "relay.example.test",
                                publicKey: Data(1...32).base64EncodedString())
        settings.access = ClientSettings.Access.Preset.office.access
        try store.save(settings)
        return store
    }

    @Test func deviceIDEditingAndReturnShareTheSameValidation() throws {
        let store = try makeStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let window = try #require(home.window)
        let ui = home.workspace
        for page in [WorkspacePage.desktop, .transfer] {
            home.select(page)
            #expect(!ui.primary.isEnabled && ui.primary.bezelColor == nil)
            try #require(window.makeFirstResponder(ui.deviceID))
            let editor = try #require(ui.deviceID.currentEditor() as? NSTextView)
            for (text, valid) in [("  ", false), ("123", false), ("123 456 789", true),
                                  ("studioMac", true), ("1234?", false), ("", false)] {
                editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                #expect(ui.primary.isEnabled == valid)
                #expect(ui.primary.bezelColor == (valid ? WorkspaceStyle.accent : nil))
                if !valid {
                    _ = ui.deviceID.sendAction(ui.deviceID.action, to: ui.deviceID.target)
                    #expect(window.attachedSheet == nil)
                }
            }
            #expect(ui.title.textColor == .labelColor)
        }
    }

    @Test func oneBookmarkShowsStatusContextAndFileSelectionOnlyFillsTheForm() throws {
        let store = try makeStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let server = try #require(store.load().server)
        let device = try Device(id: "123456789", alias: "测试设备")
        try DeviceBook(store: store, server: server).add(device)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let window = try #require(home.window)
        let ui = home.workspace
        window.setContentSize(window.minSize)
        for page in WorkspacePage.allCases {
            home.select(page)
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(window.title != page.title)
            let commands = try #require(window.toolbar?.items.dropFirst(3))
            #expect(!commands.isEmpty && commands.allSatisfy { !$0.title.isEmpty && $0.image != nil })
            #expect(ui.direct.isBordered && ui.permissions.isBordered)
            #expect(!ui.notes.isHidden && !ui.notes.frame.intersects(ui.access.frame))
            #expect(!ui.notes.frame.intersects(ui.scroll.frame))
            let labels = ui.notes.subviews.compactMap { $0 as? NSTextField }
            home.updatePresence(.online, device: device, server: server, trusted: true)
            #expect(labels.contains { $0.stringValue.contains("已验证") })
            home.updatePresence(.unknown, device: device, server: server, trusted: false)
            #expect(!labels.contains { $0.stringValue.contains("已验证") })
            if page == .transfer {
                #expect(ui.incoming.isEnabled && ui.incoming.bezelColor == WorkspaceStyle.accent)
                ui.table.selectRowIndexes([0], byExtendingSelection: false)
                #expect(ui.primary.isEnabled && window.attachedSheet == nil)
                let cell = try #require(ui.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? DeviceCell)
                cell.layoutSubtreeIfNeeded()
                #expect(!cell.status.isHidden && !cell.pairing.isHidden)
                #expect(!cell.status.frame.intersects(cell.pairing.frame))
                #expect(cell.bounds.contains(cell.status.frame) && cell.bounds.contains(cell.pairing.frame))
                ui.search.stringValue = "另一台"
                home.applySearch()
                #expect(!ui.primary.isEnabled && ui.deviceID.stringValue.isEmpty)
                home.resetSearch()
                #expect(!ui.primary.isEnabled)
            }
        }
    }
}
