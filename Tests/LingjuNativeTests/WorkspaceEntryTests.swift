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
            #expect(ui.direct.isBordered && commands.contains { $0.action == #selector(HomeWindowController.showPermissions) })
            #expect(commands.suffix(2).map(\.title) == ["使用指南", "设置"])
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
                #expect(cell.singleDevice && cell.status.isHidden && cell.pairing.isHidden)
                #expect(!cell.open.isHidden && cell.open.title == "收发")
                #expect(cell.bounds.contains(cell.open.frame) && !cell.open.frame.intersects(cell.more.frame))
                #expect(labels.contains { $0.stringValue.hasPrefix("在线状态") })
                #expect(labels.contains { $0.stringValue.hasPrefix("设备配对") })
                ui.search.stringValue = "另一台"
                home.applySearch()
                #expect(!ui.primary.isEnabled && ui.deviceID.stringValue.isEmpty)
                home.resetSearch()
                #expect(!ui.primary.isEnabled)
            }
        }
    }
}

extension WorkspaceEntryTests {
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func statusFollowsFilteredDeviceInsteadOfWindowHeight(appearance: NSAppearance.Name) throws {
        let store = try makeStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let server = try #require(store.load().server)
        let devices = DeviceBook(store: store, server: server)
        let target = try Device(id: "100000001", alias: "公司 Mac")
        try devices.add(target)
        try devices.add(Device(id: "100000002", alias: "家中 Mac"))
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let window = try #require(home.window)
        let ui = home.workspace
        window.appearance = NSAppearance(named: appearance)
        ui.scroll.scrollerStyle = .legacy
        ui.scroll.autohidesScrollers = false
        let sizes = [NSSize(width: 804, height: 536), WorkspaceView.initialSize,
                     NSSize(width: 1146, height: 727), NSSize(width: 1146, height: 960)]
        for page in WorkspacePage.allCases {
            home.select(page)
            home.updateHost(.init())
            ui.search.stringValue = "公司"
            home.applySearch()
            var gap: CGFloat?
            for size in sizes {
                window.setFrame(NSRect(origin: .zero, size: size), display: false)
                window.contentView?.layoutSubtreeIfNeeded()
                let cell = try #require(ui.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? DeviceCell)
                cell.layoutSubtreeIfNeeded()
                #expect(cell.device == target && cell.singleDevice && ui.header.isHidden && !ui.notes.isHidden)
                #expect(!cell.open.isHidden && !cell.open.frame.intersects(cell.more.frame))
                #expect(cell.open.title == (page == .transfer ? "收发" : "连接"))
                let fields = ui.notes.subviews.compactMap { $0 as? NSTextField }
                let titles = fields.filter { $0.stringValue.hasPrefix("在线状态") || $0.stringValue.hasPrefix("设备配对") }
                try #require(titles.count == 2)
                let row = ui.table.convert(ui.table.rect(ofRow: 0), to: ui)
                let titleY = titles[0].convert(titles[0].bounds, to: ui).minY
                let distance = titleY - row.maxY
                #expect((10...18).contains(distance))
                if let gap { #expect(abs(gap - distance) <= 0.5) }
                gap = distance
                #expect(titles[0].frame.minY == titles[1].frame.minY)
                #expect(titles[0].frame.maxX < titles[1].frame.minX)
                for field in fields {
                    let height = field.cell?.cellSize(forBounds: field.bounds).height ?? 0
                    #expect(ui.notes.bounds.contains(field.frame) && height <= field.frame.height + 0.5)
                }
                #expect(ui.access.frame.minY - ui.notes.frame.maxY <= 20)
                #expect(!ui.notes.frame.intersects(ui.access.frame))
                if page != .devices {
                    let alternate = page == .desktop ? ui.direct : ui.incoming
                    #expect(!alternate.isHidden && alternate.frame.midY == ui.primary.frame.midY)
                    #expect(ui.hero.frame.maxY < row.minY)
                }
            }
            home.updateHost(.init(id: "100000003", enabled: true, listening: true))
            ui.layoutSubtreeIfNeeded()
            let pinned = ui.access.frame
            home.resetSearch()
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(ui.access.frame == pinned && !ui.access.stop.isHidden)
            #expect(!ui.header.isHidden && ui.notes.isHidden && ui.table.rowHeight == 48)
            let row = try #require(ui.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? DeviceCell)
            #expect(!row.singleDevice && !row.status.isHidden && !row.pairing.isHidden)
            #expect(ui.deviceID.stringValue.isEmpty && window.attachedSheet == nil)
        }
    }
}
