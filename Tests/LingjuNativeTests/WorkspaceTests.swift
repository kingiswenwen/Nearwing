import AppKit
import Darwin
import Testing

@testable import LingjuNative

private func publicProfile() -> ServerProfile {
    .init(
        idServer: "desk.example.test:24992", relayServer: "[2001:db8::1]:24993",
        publicKey: Data(1...32).base64EncodedString())
}

private func freshStore() -> SettingsStore {
    .init(
        file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("settings.json"))
}

struct ServerExchangeTests {
    @Test func codesAndFilesContainOnlyTheSavedPublicServer() throws {
        var original = try ClientSettings.defaults()
        #expect(throws: SettingsIssue.noServer) { try ServerExchange.code(original) }
        original.server = publicProfile()
        let minimal = try ServerExchange.code(original)
        original.deviceName = "only-in-local-profile"
        original.access = .init(input: true, clipboard: true, files: true, audio: true)
        original.display.maxFPS = 60
        original.connection.socks5 = "private.example.test:1080"
        let code = try ServerExchange.code(original)
        #expect(code == minimal)
        #expect(code.hasPrefix("lingju-v1."))
        #expect(!code.contains("=") && !code.contains("+") && !code.contains("/"))
        #expect(try ServerExchange.decode(" \n" + code + "\n") == publicProfile())
        let data = try original.shareServer()
        #expect(try ServerExchange.decode(String(decoding: data, as: UTF8.self)) == original.server)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(root.keys) == ["version", "server"])
        let identity = try #require(root["server"] as? [String: String])
        #expect(Set(identity.keys) == ["idServer", "relayServer", "publicKey"])
    }

    @Test func refusesOtherVersionsMalformedURLsNoncanonicalCodesAndPrivatePreferences() throws {
        var settings = try ClientSettings.defaults()
        settings.server = publicProfile()
        let full = try SettingsJSON.encode(settings)
        let share = try settings.shareServer()
        let code = try ServerExchange.code(settings)
        let bad = [
            "", "lingju-v2.abc", "lingju-v1.", "lingju-v1.-", "lingju-v1.AAAA",
            code + "=", code + "%", "https://example.test/" + code, code + "\0",
            "lingju-v1." + String(repeating: "a", count: 65536),
            String(decoding: full, as: UTF8.self),
            String(decoding: share, as: UTF8.self).replacingOccurrences(
                of: "\"server\"",
                with: "\"password\":\"example-only\", \"server\""),
        ]
        for value in bad { #expect(throws: (any Error).self) { try ServerExchange.decode(value) } }
        let invalid = String(decoding: share, as: UTF8.self)
            .replacingOccurrences(
                of: publicProfile().publicKey, with: Data(repeating: 0, count: 32).base64EncodedString())
        #expect(throws: SettingsIssue.invalidKey) { try ServerExchange.decode(invalid) }
    }

    @Test func openOnlyOneRegularLocalProfileWithinTheSizeLimit() throws {
        let store = freshStore()
        let folder = store.file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var settings = try ClientSettings.defaults()
        settings.server = publicProfile()
        let profile = folder.appendingPathComponent("One.LINGJU")
        let json = folder.appendingPathComponent("Two.json")
        let data = try settings.shareServer()
        try data.write(to: profile)
        try data.write(to: json)
        #expect(try ServerExchange.read(profile) == publicProfile())
        #expect(try ServerExchange.read(json) == publicProfile())
        #expect(try store.load().server == nil)
        let alternate = folder.appendingPathComponent("Three.txt")
        try data.write(to: alternate)
        let link = folder.appendingPathComponent("Four.lingju")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: profile)
        let pipe = folder.appendingPathComponent("Five.lingju")
        try #require(mkfifo(pipe.path, 0o600) == 0)
        let directory = folder.appendingPathComponent("Six.lingju")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let oversized = folder.appendingPathComponent("Seven.lingju")
        try (data + Data(repeating: 32, count: 65537)).write(to: oversized)
        let remote = try #require(URL(string: "https://example.test/route.lingju"))
        let fileServer = try #require(URL(string: "file://external.example.test/remote.lingju"))
        for url in [alternate, link, pipe, directory, oversized, remote, fileServer] {
            #expect(throws: SettingsIssue.format) { try ServerExchange.read(url) }
        }
        #expect(!FileManager.default.fileExists(atPath: store.file.path))
    }
}

struct WorkspaceBookTests {
    @Test func explicitCopyDoesNotOverwriteCurrentNamesOrRemoveOfflineEntries() throws {
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let original = DeviceBook(store: store, server: nil)
        let a = try Device(id: "431 296 007", alias: "Mac mini")
        let b = try Device(id: "studioMac", alias: "工作室")
        let c = try Device(id: "StudioMac", alias: "保留的名称")
        try original.add(a)
        try original.add(b)
        var configuration = try store.load()
        configuration.server = publicProfile()
        try store.save(configuration)
        let destination = DeviceBook(store: store, server: configuration.server)
        #expect(try destination.list().isEmpty)
        try destination.add(c)
        #expect(try destination.localCandidates(from: store) == [a])
        #expect(throws: DeviceIssue.stale) { try destination.importLocal([a, b], from: store) }
        try destination.importLocal([a], from: store)
        #expect(try original.list() == [b, a])
        #expect(try destination.list() == [c, a])
        #expect(try destination.localCandidates(from: store).isEmpty)
        #expect(throws: DeviceIssue.stale) { try destination.importLocal([a], from: store) }
        #expect(try store.load() == configuration)
    }

    @Test func confirmedListCannotBeReusedAfterLocalEditOrTrustChange() throws {
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let original = DeviceBook(store: store, server: nil)
        let desk = try Device(id: "723516840", alias: "办公室")
        let edited = try Device(id: desk.id, alias: "其他名称")
        try original.add(desk)
        var configuration = try store.load()
        configuration.server = publicProfile()
        try store.save(configuration)
        let scoped = DeviceBook(store: store, server: configuration.server)
        let snapshot = try scoped.localCandidates(from: store)
        try original.replace(desk, with: edited)
        #expect(throws: DeviceIssue.stale) { try scoped.importLocal(snapshot, from: store) }
        configuration.server?.publicKey = Data(2...33).base64EncodedString()
        try store.save(configuration)
        #expect(throws: SettingsIssue.changedOnDisk) { try scoped.importLocal([edited], from: store) }
        #expect(try scoped.list().isEmpty)
        #expect(try original.list() == [edited])
    }

    @Test func normalizeIDsBeforeCheckingStoredDuplicates() throws {
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let book = DeviceBook(store: store, server: nil)
        let malformed =
            #"{"version":1,"devices":[{"id":"123 456 789","alias":"one"},{"id":"123456789","alias":"two"}]}"#
        try SettingsStore.write(Data(malformed.utf8), to: book.file)
        #expect(throws: DeviceIssue.duplicate) { try book.list() }
        #expect(Device.prettyID("123456789") == "123 456 789")
        #expect(Device.prettyID("StudioMac") == "StudioMac")
        #expect(Device.prettyID("1234567890") == "1234567890")
    }
}

@MainActor
struct WorkspaceTests {
    @Test func offlineLaunchAndBookmarksNeverEnableADialOrStartCapture() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let ui = home.workspace
        #expect(home.page == .desktop && home.intent == .setup && !home.canDialByID)
        #expect(ui.primary.title == "按地址连接" && ui.secondary.title == "设置服务器" && ui.deviceID.isHidden)
        var openings = 0
        home.openPeer = { openings += 1 }
        ui.primary.performClick(nil)
        #expect(openings == 1 && !home.canDialByID)
        #expect(!ui.emptyTitle.isHidden && ui.search.isHidden && !home.hasPreview)
        #expect(!ui.access.isHidden && ui.access.stop.isHidden && ui.access.copy.isHidden)
        home.select(.transfer)
        #expect(home.intent == .setup && ui.hero.files && ui.deviceID.isHidden)
        home.select(.devices)
        #expect(home.intent == .devices && ui.hero.isHidden && !ui.access.isHidden && ui.localImport.isHidden)
        #expect(!FileManager.default.fileExists(atPath: store.file.deletingLastPathComponent().path))
        let saved = try Device(id: "671538904", alias: "书房")
        try DeviceBook(store: store, server: nil).add(saved)
        try home.refreshIfNeeded()
        #expect(home.visibleDevices == [saved] && !ui.search.isHidden && ui.emptyTitle.isHidden)
        home.select(.desktop)
        #expect(home.intent == .setup && !home.canDialByID && !home.hasPreview)
        #expect(!FileManager.default.fileExists(atPath: store.file.path))
    }

    @Test func transferAndNetworkBlockersAreActionableAndFollowSavedSettings() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        var config = try store.load()
        config.server = publicProfile()
        try store.save(config)
        try home.refreshIfNeeded()
        #expect(home.intent == .desktop && !home.workspace.deviceID.isHidden)
        home.select(.transfer)
        #expect(home.intent == .permissions && home.workspace.primary.title == "访问权限")
        #expect(home.workspace.deviceID.isHidden)
        config.access.files = true
        try store.save(config)
        try home.refreshIfNeeded()
        #expect(home.intent == .files && home.workspace.primary.title == "请求传输")
        #expect(!home.workspace.deviceID.isHidden)
        config.connection.proxy = .system
        try store.save(config)
        try home.refreshIfNeeded()
        #expect(home.intent == .network && !home.canDialByID)
        home.select(.desktop)
        #expect(home.intent == .network && home.workspace.primary.title == "调整网络")
        #expect(!home.hasPreview && !home.access.enabled)
    }

    @Test func searchIsPreservedOnRefreshAndClearedAcrossTrustChanges() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var config = try store.load()
        config.server = publicProfile()
        try store.save(config)
        let desk = try Device(id: "728615094", alias: "办公室")
        let book = DeviceBook(store: store, server: config.server)
        try book.add(desk)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let ui = home.workspace
        ui.search.stringValue = "615 094"
        ui.deviceID.stringValue = "748209361"
        home.applySearch()
        #expect(home.visibleDevices == [desk])
        try book.add(Device(id: "438720951", alias: "家里"))
        try home.refreshIfNeeded()
        #expect(ui.search.stringValue == "615 094" && home.visibleDevices == [desk])
        ui.search.stringValue = "missing"
        home.applySearch()
        #expect(home.visibleDevices.isEmpty && !ui.clearSearch.isHidden && ui.scroll.isHidden)
        home.resetSearch()
        #expect(home.visibleDevices.count == 2 && ui.clearSearch.isHidden)
        home.updateHost(LocalAccess(id: "746053291", enabled: true, listening: true))
        config.server?.publicKey = Data(2...33).base64EncodedString()
        try store.save(config)
        try home.refreshIfNeeded()
        #expect(ui.search.stringValue.isEmpty && ui.deviceID.stringValue.isEmpty)
        #expect(home.visibleDevices.isEmpty && home.access == LocalAccess())
        #expect(ui.access.stop.isHidden && ui.access.copy.isHidden)
        config.server = nil
        try store.save(config)
        try home.refreshIfNeeded()
        #expect(home.intent == .setup && !home.hasPreview)
    }

    @Test func deviceMenusAreBoundToTheOriginalBookmarkAndServer() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var config = try store.load()
        config.server = publicProfile()
        try store.save(config)
        let desk = try Device(id: "728615094", alias: "工作室")
        let other = try Device(id: "488395712", alias: "客厅")
        let book = DeviceBook(store: store, server: config.server)
        try book.add(other)
        try book.add(desk)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let table = home.workspace.table
        #expect(table.context?(-1) == nil && table.context?(2) == nil)
        let menu = try #require(table.context?(0))
        let item = try #require(menu.items.first(where: { $0.title == "复制设备 ID" }))
        table.selectRowIndexes([1], byExtendingSelection: false)
        #expect(try home.checkedMenuDevice(item) == desk)
        try book.replace(desk, with: nil)
        #expect(throws: DeviceIssue.stale) { try home.checkedMenuDevice(item) }
        try book.add(desk)
        config.server?.idServer = "other.example.test"
        try store.save(config)
        try DeviceBook(store: store, server: config.server).add(desk)
        try home.refreshIfNeeded()
        #expect(throws: DeviceIssue.stale) { try home.checkedMenuDevice(item) }
        #expect(!home.hasPreview)
    }

    @Test func bookmarkManagementIsVisibleAndRightClickTargetsTheClickedRow() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var settings = try store.load()
        settings.server = publicProfile()
        try store.save(settings)
        let book = DeviceBook(store: store, server: settings.server)
        let clicked = try Device(id: "728615094", alias: "工作室")
        let other = try Device(id: "488395712", alias: "工作室")
        try book.add(clicked)
        try book.add(other)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let ui = home.workspace
        let table = ui.table
        for page in WorkspacePage.allCases {
            home.select(page)
            ui.layoutSubtreeIfNeeded()
            let cell = try #require(home.tableView(table, viewFor: table.tableColumns.first, row: 1) as? DeviceCell)
            cell.frame = NSRect(x: 0, y: 0, width: 550, height: table.rowHeight)
            cell.layoutSubtreeIfNeeded()
            #expect(cell.more.title == "管理" && !cell.more.isHidden && cell.more.action != nil)
            #expect(cell.bounds.contains(cell.more.frame) && !cell.open.frame.intersects(cell.more.frame))
            #expect(cell.more.toolTip?.contains("移除收藏") == true)
            table.selectRowIndexes([0], byExtendingSelection: false)
            let row = table.rect(ofRow: 1)
            let location = table.convert(NSPoint(x: row.midX, y: row.midY), to: nil)
            let event = try #require(NSEvent.mouseEvent(
                with: .rightMouseDown, location: location, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
            let menu = try #require(table.menu(for: event))
            let remove = try #require(menu.item(withTitle: "移除收藏…"))
            #expect(menu.title == "管理收藏" && !remove.isHidden && table.selectedRow == 1)
            #expect(try home.checkedMenuDevice(remove) == clicked)
        }
        #expect(try book.list() == [other, clicked])
    }

    @Test func mountedManagementButtonOpensTheClickedRowsMenuInsideEveryPage() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var settings = try store.load()
        settings.server = publicProfile()
        settings.access.files = false
        try store.save(settings)
        let book = DeviceBook(store: store, server: settings.server)
        let target = try Device(id: "728615094", alias: "工作室")
        try book.add(target)
        try book.add(Device(id: "488395712", alias: "工作室"))
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let window = try #require(home.window)
        let ui = home.workspace
        let table = ui.table
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(appearance == .aqua ? window.minSize : WorkspaceView.initialSize)
            for page in WorkspacePage.allCases {
                home.select(page)
                ui.layoutSubtreeIfNeeded()
                table.selectRowIndexes([0], byExtendingSelection: false)
                let cell = try #require(table.view(atColumn: 0, row: 1, makeIfNecessary: true) as? DeviceCell)
                cell.layoutSubtreeIfNeeded()
                try #require(cell.device == target && cell.more.window === window)
                let anchor = cell.more.convert(cell.more.bounds, to: ui)
                try #require(cell.more.accessibilityPerformPress())
                let menu = try #require(ui.deviceMenu)
                ui.layoutSubtreeIfNeeded()
                #expect(table.selectedRowIndexes == IndexSet(integer: 1))
                #expect(menu.window === window && ui.bounds.contains(menu.panel.frame))
                #expect(!menu.panel.frame.intersects(anchor))
                #expect(menu.buttons.allSatisfy { $0.image != nil })
                #expect(menu.buttons.map(\.title) == [
                    "连接桌面…", "配对这台 Mac…", "文件传输…", "复制设备 ID", "编辑设备…", "移除收藏…",
                ])
                #expect(menu.buttons.map(\.isEnabled) == [true, true, false, true, true, false])
                for button in menu.buttons {
                    #expect(button.accessibilityRole() == .menuItem)
                    let rect = button.convert(button.bounds, to: menu)
                    #expect(!rect.isEmpty && menu.panel.frame.contains(rect))
                }
                menu.dismiss()
                #expect(ui.deviceMenu == nil && menu.superview == nil)
            }
        }
    }

    @Test func accessibilityShowMenuClosesWhenFilteringReplacesTheRow() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let book = DeviceBook(store: store, server: nil)
        let kept = try Device(id: "728615094", alias: "工作室")
        let filtered = try Device(id: "488395712", alias: "客厅")
        try book.add(kept)
        try book.add(filtered)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let ui = home.workspace
        ui.layoutSubtreeIfNeeded()
        let cell = try #require(ui.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? DeviceCell)
        try #require(cell.device == filtered && cell.more.accessibilityPerformShowMenu())
        let menu = try #require(ui.deviceMenu)
        #expect(menu.buttons.map(\.title) == ["复制设备 ID", "编辑设备…", "移除收藏…"])
        ui.search.stringValue = kept.alias
        home.applySearch()
        #expect(home.visibleDevices == [kept] && ui.deviceMenu == nil)
        #expect(menu.superview == nil && ui.table.selectedRow == -1)
        #expect(try book.list() == [filtered, kept])
    }

    @Test func controlReturnNavigatesManagementWithoutOpeningTheDevice() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let book = DeviceBook(store: store, server: nil)
        try book.add(Device(id: "728615094", alias: "工作室"))
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let ui = home.workspace
        let table = ui.table
        ui.layoutSubtreeIfNeeded()
        _ = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? DeviceCell)
        table.selectRowIndexes([0], byExtendingSelection: false)
        try #require(home.window?.makeFirstResponder(table) == true)
        var openings = 0
        table.openRow = { openings += 1 }
        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        table.keyDown(with: try key(36, "\r", .control))
        let menu = try #require(ui.deviceMenu)
        #expect(openings == 0)
        menu.keyDown(with: try key(125, "\u{f701}"))
        let down = try #require(menu.buttons.first { $0.chosen })
        #expect(down.isEnabled)
        menu.keyDown(with: try key(126, "\u{f700}"))
        let up = try #require(menu.buttons.first { $0.chosen })
        #expect(up !== down && up.isEnabled && menu.buttons.filter(\.chosen).count == 1)
        menu.keyDown(with: try key(53, "\u{1b}"))
        #expect(ui.deviceMenu == nil && openings == 0 && table.selectedRow == 0)
        table.keyDown(with: try key(36, "\r"))
        #expect(openings == 1 && ui.deviceMenu == nil)
    }

    @Test func editorOffersRemovalOnlyForAnExistingForegroundBookmark() throws {
        _ = NSApplication.shared
        let desk = try Device(id: "728615094", alias: "工作室")
        let add = BookmarkEditorPanel(device: nil, canRemove: true)
        #expect(add.saveButton.title == "保存" && add.cancelButton.title == "取消")
        #expect(add.removeButton.isHidden && !add.removeButton.isEnabled)
        for allowed in [false, true] {
            let editor = BookmarkEditorPanel(device: desk, canRemove: allowed)
            editor.contentView?.layoutSubtreeIfNeeded()
            let remove = editor.removeButton
            #expect(remove.title == "移除收藏…")
            #expect(remove.isEnabled == allowed && !remove.isHidden)
            #expect(remove.hasDestructiveAction && remove.keyEquivalent.isEmpty)
            #expect(remove.cell !== editor.defaultButtonCell)
        }
    }

    @Test func removingBookmarksRequiresTheFrontWindowAndAnExplicitChoice() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let desk = try Device(id: "728615094", alias: "工作室")
        let book = DeviceBook(store: store, server: nil)
        try book.add(desk)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let table = home.workspace.table
        table.selectRowIndexes([0], byExtendingSelection: false)
        let menu = try #require(table.context?(0))
        let remove = try #require(menu.items.last)
        #expect(remove.title == "移除收藏…" && !remove.isEnabled)
        #expect(menu.items.dropLast().last?.isSeparatorItem == true)
        #expect(menu.item(withTitle: "编辑设备…")?.isEnabled == true)
        table.deleteRow?()
        #expect(home.window?.attachedSheet == nil)

        // Exercise keyboard handling locally without posting any system events.
        var prompts = 0
        table.deleteRow = { prompts += 1 }
        func pressDelete(repeated: Bool) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}",
                isARepeat: repeated, keyCode: 51))
            table.keyDown(with: event)
        }
        home.window?.makeFirstResponder(nil)
        try pressDelete(repeated: false)
        try #require(home.window?.makeFirstResponder(table) == true)
        try pressDelete(repeated: true)
        #expect(prompts == 0)
        try pressDelete(repeated: false)
        #expect(prompts == 1)

        let alert = BookmarkRemovalPanel(device: desk)
        let cancel = alert.cancelButton
        let confirm = alert.removeButton
        #expect(alert.message.stringValue.contains(desk.alias))
        #expect(alert.detail.stringValue.contains(Device.prettyID(desk.id)))
        #expect(cancel.title == "取消" && cancel.keyEquivalent == "\r")
        #expect(cancel.cell === alert.defaultButtonCell)
        #expect(cancel.bezelColor == nil && confirm.bezelColor == WorkspaceStyle.danger)
        #expect(alert.accessibilityCancelButton() as? NSButton === cancel)
        #expect(cancel.acceptsFirstMouse(for: nil))
        #expect(confirm.hasDestructiveAction && confirm.keyEquivalent.isEmpty && !confirm.acceptsFirstMouse(for: nil))
        #expect(confirm.cell !== alert.defaultButtonCell)
        for choice in [NSApplication.ModalResponse.abort, .cancel, .alertFirstButtonReturn] {
            try home.finishRemoval(choice, device: desk, snapshot: store.load())
        }
        #expect(try book.list() == [desk])
    }

    @Test func bookmarkCancellationActuallyDismissesTheSheetAndKeepsTheSelection() async throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let device = try Device(id: "728615094", alias: String(repeating: "家", count: 60))
        let book = DeviceBook(store: store, server: nil)
        try book.add(device)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let owner = try #require(home.window)
        owner.alphaValue = 0
        owner.orderBack(nil)
        home.workspace.table.selectRowIndexes([0], byExtendingSelection: false)
        let original = try Data(contentsOf: book.file)
        for action in ["click", "AXPress", "cancelOperation", "Return", "Space", "Esc"] {
            let panel = BookmarkRemovalPanel(device: device)
            panel.alphaValue = 0
            panel.animationBehavior = .none
            var responses: [NSApplication.ModalResponse] = []
            owner.beginSheet(panel) { responses.append($0) }
            for _ in 0..<100 where owner.attachedSheet == nil { try await Task.sleep(for: .milliseconds(10)) }
            try #require(owner.attachedSheet === panel)
            let button = panel.cancelButton
            let root = try #require(panel.contentView)
            root.layoutSubtreeIfNeeded()
            let rect = button.convert(button.bounds, to: root)
            #expect(!rect.isEmpty && root.bounds.contains(rect))
            #expect(!rect.intersects(panel.removeButton.convert(panel.removeButton.bounds, to: root)))
            switch action {
            case "click": button.performClick(nil)
            case "AXPress": #expect(button.accessibilityPerformPress())
            case "cancelOperation": panel.cancelOperation(nil)
            default:
                let (code, key): (UInt16, String) = switch action {
                case "Return": (36, "\r")
                case "Space": (49, " ")
                default: (53, "\u{1b}")
                }
                let event = try #require(NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                    context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
                #expect(panel.performKeyEquivalent(with: event))
            }
            for _ in 0..<100 where responses.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            try #require(owner.attachedSheet == nil)
            panel.cancelOperation(nil) // A late repeat cannot deliver a second result.
            #expect(responses == [.cancel])
            for response in responses {
                try home.finishRemoval(response, device: device, snapshot: store.load())
            }
            #expect(home.workspace.table.selectedRow == 0)
            #expect(try Data(contentsOf: book.file) == original)
        }
    }

    @Test func bookmarkRemovalCannotFollowSelectionOrServerChanges() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let original = try store.load()
        let desk = try Device(id: "728615094", alias: "工作室")
        let other = try Device(id: "488395712", alias: "工作室")
        let offline = DeviceBook(store: store, server: nil)
        try offline.add(other)
        try offline.add(desk)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let table = home.workspace.table
        table.selectRowIndexes([1], byExtendingSelection: false)
        #expect(throws: DeviceIssue.stale) {
            try home.finishRemoval(.alertSecondButtonReturn, device: desk, snapshot: original)
        }
        table.selectRowIndexes([0], byExtendingSelection: false)
        var current = original
        current.server = publicProfile()
        let online = DeviceBook(store: store, server: current.server)
        try online.add(desk)
        try store.save(current)
        #expect(throws: SettingsIssue.changedOnDisk) {
            try home.finishRemoval(.alertSecondButtonReturn, device: desk, snapshot: original)
        }
        try home.refreshIfNeeded()
        table.selectRowIndexes([0], byExtendingSelection: false)
        #expect(throws: SettingsIssue.changedOnDisk) {
            try home.finishRemoval(.alertSecondButtonReturn, device: desk, snapshot: original)
        }
        #expect(try online.list() == [desk])
        try home.finishRemoval(.alertSecondButtonReturn, device: desk, snapshot: current)
        #expect(try online.list().isEmpty)
        #expect(try offline.list() == [desk, other])
        #expect(home.visibleDevices.isEmpty)
    }

    @Test func accessStripIsDrivenByActualAvailabilityAndRefusesSelfConnections() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var config = try store.load()
        config.server = publicProfile()
        try store.save(config)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let strip = home.workspace.access
        var state = LocalAccess(id: "967382405", enabled: true, status: "正在注册", detail: "测试")
        home.updateHost(state)
        #expect(strip.copy.isHidden && !strip.stop.isHidden && strip.stop.title == "停止被控")
        state.listening = true
        home.updateHost(state)
        #expect(!strip.copy.isHidden && strip.detail.stringValue.contains("967 382 405"))
        #expect(throws: DeviceIssue.thisMac) { try home.resolveTarget("967 382 405") }
        let me = try Device(id: "967382405", alias: "本机")
        #expect(throws: DeviceIssue.thisMac) {
            try home.verifyTarget(device: me, server: publicProfile(), saved: false)
        }
        var stopped = 0
        var disconnected = 0
        home.stopHost = { stopped += 1 }
        home.disconnectHost = { disconnected += 1 }
        strip.stop.performClick(nil)
        state.connected = true
        state.awaiting = true
        home.updateHost(state)
        #expect(strip.stop.title == "拒绝请求")
        strip.stop.performClick(nil)
        state.awaiting = false
        home.updateHost(state)
        #expect(strip.stop.title == "立即断开")
        strip.stop.performClick(nil)
        home.updateHost(LocalAccess())
        #expect(stopped == 1 && disconnected == 2 && strip.copy.isHidden && strip.stop.isHidden)
    }

    @Test func darkAndLightLayoutKeepsAllPrimaryActionsInsideTheWindow() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var config = try store.load()
        config.server = publicProfile()
        config.access.files = true
        config.deviceName = String(repeating: "长", count: 80)
        try store.save(config)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let win = try #require(home.window)
        let ui = home.workspace
        home.updateHost(
            LocalAccess(id: "9876554327065870", enabled: true, listening: true, connected: true, status: "正在共享屏幕"))
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            win.appearance = NSAppearance(named: appearance)
            for size in [win.minSize, NSSize(width: 924, height: 658), NSSize(width: 1190, height: 795)] {
                win.setContentSize(size)
                for page in WorkspacePage.allCases {
                    home.select(page)
                    ui.layoutSubtreeIfNeeded()
                    #expect(win.toolbarStyle == .unified && win.toolbar?.isVisible == true)
                    #expect(ui.bounds.contains(ui.scroll.frame))
                    #expect(ui.bounds.contains(ui.add.frame))
                    #expect(!ui.section.frame.intersects(ui.meter.frame))
                    #expect(ui.navigation.filter(\.chosen).count == 1)
                    if page == .devices { continue }
                    #expect(ui.hero.bounds.contains(ui.deviceID.frame))
                    #expect(!ui.deviceID.frame.intersects(ui.primary.frame))
                    #expect(ui.hero.bounds.contains(ui.primary.frame))
                    #expect(!ui.access.copy.frame.intersects(ui.access.stop.frame))
                    #expect(!ui.access.state.frame.intersects(ui.access.stop.frame))
                    #expect(!ui.hero.frame.intersects(ui.access.frame))
                }
            }
        }
    }

    @Test func draftIsNeverDiscardedByAnExternalUpdateAnd60FPSRequiresSaving() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var config = try store.load()
        config.server = publicProfile()
        config.deviceName = "我的工作站"
        config.display.codec = .vp9
        config.display.maxKbps = 5000
        config.display.chroma444 = true
        config.display.h264LowLatency = false
        try store.save(config)
        let preferences = try SettingsWindowController(store: store)
        defer { preferences.close() }
        preferences.select(.display)
        preferences.prepare60FPS()
        let draft = try preferences.draft()
        #expect(draft.display.maxFPS == 60 && draft.display.maxKbps == 0)
        #expect(
            draft.display.codec == .automatic && draft.display.prefersH264LowLatency && !draft.display.chroma444)
        #expect(
            draft.server == config.server && draft.access == config.access && draft.deviceName == config.deviceName)
        #expect(try store.load() == config)
        config.deviceName = "外部更新"
        try store.save(config)
        preferences.reloadIfClean()
        #expect(try preferences.draft() == draft)
        #expect(throws: SettingsIssue.changedOnDisk) { try preferences.persist() }
        let clean = try SettingsWindowController(store: store)
        defer { clean.close() }
        config.display.maxFPS = 45
        try store.save(config)
        clean.reloadIfClean()
        #expect(try clean.draft() == config && !clean.hasChanges)
        clean.prepare60FPS()
        try clean.persist()
        #expect(try store.load().display.maxFPS == 60)
    }
}

extension WorkspaceTests {
    @Test func connectionHelpOnlyRoutesToLocalReviewAndNeverRunsOnAppearance() throws {
        _ = NSApplication.shared
        let cases: [(ViewerError, ConnectionAction)] = [
            (.directoryIdentity, .server), (.unverified, .server), (.unknownDevice, .editID),
            (.directoryUnavailable, .server), (.offlineDevice, .review), (.policyRejected, .network),
            (.relayUnavailable, .server), (.directUnavailable, .network), (.authenticationFailed, .review),
            (.declined, .home), (.revoked, .home), (.cancelled, .home),
        ]
        for (error, destination) in cases {
            let panel = ConnectionProblem(error: error)
            var chosen: ConnectionAction?
            panel.onChoose = { chosen = $0 }
            panel.frame = NSRect(x: 0, y: 0, width: 570, height: 199)
            panel.layoutSubtreeIfNeeded()
            #expect(chosen == nil && panel.problem.action == destination)
            #expect(panel.bounds.contains(panel.actionButton.frame))
            #expect(panel.problem.detail == error.localizedDescription)
            panel.actionButton.performClick(nil)
            #expect(chosen == destination)
        }
        let issue = ConnectionProblem(
            error: NSError(
                domain: "private.example.test", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "credential-not-for-display"]))
        #expect(!issue.problem.detail.contains("credential-not-for-display"))
    }

    @Test func closingHomeDoesNotDiscardWorkOrLeaveStaleSearchResults() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let book = DeviceBook(store: store, server: nil)
        let desk = try Device(id: "934172006", alias: "书房")
        try book.add(desk)
        let home = try HomeWindowController(store: store)
        home.workspace.search.stringValue = "绝对没有的名字"
        home.applySearch()
        #expect(home.visibleDevices.isEmpty)
        home.close()
        #expect(home.visibleDevices == [desk] && home.workspace.search.stringValue.isEmpty)
        #expect(try book.list() == [desk])
        #expect(!FileManager.default.fileExists(atPath: store.file.path))
    }
}

extension WorkspaceTests {
    @Test func theOneClickPreviewUsesOnlyAGenerated1080pBoardAndNeverChangesPreferences() async throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        #expect(!home.workspace.fastPreview.isHidden && home.workspace.hint.isHidden && !home.hasPreview)
        home.select(.transfer)
        #expect(home.workspace.fastPreview.isHidden && !home.workspace.hint.isHidden)
        let settings = try store.load()
        let preview = PreviewWindowController(settings: settings)
        defer { preview.close() }
        preview.startFullHD()
        for _ in 0..<200 where preview.pictureSize == .zero {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(preview.pictureSize == CGSize(width: 1920, height: 1080))
        #expect(preview.requestedFPS == 60)
        preview.stop()
        #expect(preview.pictureSize == .zero && !preview.running)
        #expect(try store.load() == settings)
        #expect(!FileManager.default.fileExists(atPath: store.file.deletingLastPathComponent().path))
    }
}

extension WorkspaceTests {
    @Test func closedHomeReleasesItsBackingAndKeepsAnUpdatedOfflineModel() async throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let book = DeviceBook(store: store, server: nil)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        home.select(.devices)
        weak var oldWindow: NSWindow?
        weak var oldContents: WorkspaceView?
        let size = NSSize(width: 870, height: 642)
        try autoreleasepool {
            let window = try #require(home.window)
            window.setContentSize(size)
            window.contentView?.layoutSubtreeIfNeeded()
            oldWindow = window
            oldContents = home.workspace
            home.workspace.search.stringValue = "即将关闭的窗口"
            home.close()
        }
        for _ in 0..<100 where home.window != nil || oldWindow != nil || oldContents != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(oldWindow == nil)
        #expect(oldContents == nil)
        try #require(home.window == nil)
        let desk = try Device(id: "925406100", alias: "新的收藏")
        try book.add(desk)
        try home.refreshIfNeeded()
        home.updateHost(.init(enabled: true, listening: false, status: "等待显示器"))
        let entries = NSMenu()
        home.populateQuickAccess(entries)
        #expect(home.window == nil && home.visibleDevices == [desk])
        #expect(!home.canDialByID && !home.hasPreview)
        let restoredContent = home.workspace
        let restored = try #require(home.window)
        restoredContent.layoutSubtreeIfNeeded()
        #expect(restoredContent.window === restored && restored.delegate === home)
        #expect(restored.contentView?.bounds.size == size && home.workspace.search.stringValue.isEmpty)
        #expect(home.page == .devices && home.workspace.hero.isHidden && home.visibleDevices == [desk])
        #expect(home.workspace.table.numberOfRows == 1 && home.access.status == "等待显示器")
        #expect(!FileManager.default.fileExists(atPath: store.file.path))
    }
}

extension WorkspaceTests {
    @Test func nativeSidebarAndToolbarKeepTheListCompactWithoutDisclosingAddresses() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var settings = try store.load()
        let server = publicProfile()
        settings.server = server
        settings.access = ClientSettings.Access.Preset.office.access
        try store.save(settings)
        let book = DeviceBook(store: store, server: server)
        try book.add(Device(id: "100000001", alias: "书房"))
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let window = try #require(home.window)
        let content = home.workspace
        let split = try #require(window.contentViewController as? NSSplitViewController)
        #expect(split.splitViewItems.first?.behavior == .sidebar)
        #expect(window.toolbar?.items.contains(where: { $0.itemIdentifier == .toggleSidebar }) == true)
        func labels(_ view: NSView) -> [String] {
            [view.toolTip, (view as? NSTextField)?.stringValue, (view as? NSButton)?.title].compactMap { $0 }
                + view.subviews.flatMap(labels)
        }
        for width in [804, 924, 1190] {
            window.setContentSize(.init(width: width, height: 650))
            for page in WorkspacePage.allCases {
                home.select(page)
                window.contentView?.layoutSubtreeIfNeeded()
                #expect(content.scroll.frame.height == content.table.rowHeight)
                #expect(content.table.rowHeight == 72)
                #expect(content.header.isHidden && !content.notes.isHidden)
                #expect(content.primary.kind == .primary)
                #expect(window.toolbar?.items.contains { $0.title.contains("日常办公") } == true)
                let displayed = labels(content) + labels(content.sidebar)
                    + (window.toolbar?.items.flatMap { [$0.label, $0.toolTip ?? ""] } ?? [])
                for value in [server.idServer, server.relayServer, server.publicKey] {
                    #expect(!displayed.contains { $0.contains(value) })
                }
                content.access.updateLayer()
                let status = content.access.layer?.sublayers?.count
                for _ in 0..<4 { content.access.updateLayer() }
                #expect(content.access.layer?.sublayers?.count == status)
            }
        }
    }

    @Test func statusAndPairingReflectSeparateEvidenceAndClearOnServerChange() async throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var settings = try store.load()
        let server = publicProfile()
        let desk = try Device(id: "728615094", alias: "书房")
        settings.server = server
        try store.save(settings)
        try DeviceBook(store: store, server: server).add(desk)
        let home = try HomeWindowController(store: store, pairLookup: { settings, id in
            settings.server == server && id == desk.id
        })
        defer { home.close() }
        let table = home.workspace.table
        func row() throws -> DeviceCell {
            home.window?.contentView?.layoutSubtreeIfNeeded()
            return try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? DeviceCell)
        }
        let cell = try row()
        for _ in 0..<100 where cell.pairing.stringValue == "待确认" {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(cell.pairing.stringValue == "有密钥" && cell.status.stringValue == "未知")
        home.updatePresence(.connecting, device: desk, server: server, trusted: true)
        #expect(cell.status.stringValue == "连接中" && cell.recent.stringValue == "—")
        home.updatePresence(.online, device: desk, server: server, trusted: true)
        home.recordApproved(desk, server: server, desktop: true)
        #expect(cell.status.stringValue == "在线" && cell.pairing.stringValue == "已验证")
        #expect(cell.recent.stringValue != "—")
        home.updatePresence(.offline, device: desk, server: server, trusted: true)
        #expect(cell.status.stringValue == "上次离线" && cell.pairing.stringValue == "有密钥")
        settings.server?.idServer = "other.example.test"
        try store.save(settings)
        try DeviceBook(store: store, server: settings.server).add(desk)
        try home.refreshIfNeeded()
        home.updatePresence(.online, device: desk, server: server, trusted: true)
        let changed = try row()
        #expect(changed.status.stringValue == "未知" && changed.recent.stringValue == "—")
        #expect(changed.pairing.stringValue != "已验证")
    }
}

extension WorkspaceTests {
    @Test func oldProfileAndPermissionSwitchesNeverSilentlyGrantSynchronization() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var config = try store.load()
        config.access.autoClipboard = nil
        config.access.pairedAudio = nil
        try store.save(config)
        let panel = try SettingsWindowController(store: store)
        defer { panel.close() }
        panel.select(.permissions)
        let content = try #require(panel.window?.contentView)
        content.layoutSubtreeIfNeeded()
        func switches(_ view: NSView) -> [NSSwitch] {
            view.subviews.compactMap { $0 as? NSSwitch } + view.subviews.flatMap(switches)
        }
        let items = switches(content)
        func toggle(_ label: String) throws -> NSSwitch {
            try #require(items.first { $0.accessibilityLabel() == label })
        }
        let keyboard = try toggle("键盘与鼠标")
        let clipboard = try toggle("共享剪贴板")
        let sync = try toggle("双向自动同步文本")
        let audio = try toggle("系统音频")
        let paired = try toggle("配对连接请求声音")
        #expect(!panel.hasChanges && !sync.isEnabled && !paired.isEnabled)
        for button in [keyboard, clipboard, audio] {
            button.state = .on
            _ = button.sendAction(button.action, to: button.target)
        }
        #expect(sync.isEnabled && paired.isEnabled && sync.state == .off && paired.state == .on)
        paired.state = .off
        _ = paired.sendAction(paired.action, to: paired.target)
        #expect(try !panel.draft().access.playsPairedAudio)
        sync.state = .on
        paired.state = .on
        let enabled = try panel.draft()
        #expect(enabled.access.syncsText && enabled.access.playsPairedAudio)
        for button in [keyboard, clipboard, audio] {
            button.state = .off
            _ = button.sendAction(button.action, to: button.target)
        }
        #expect(!panel.hasChanges && sync.state == .off && paired.state == .off)
        #expect(try store.load() == config)
    }
}

extension WorkspaceTests {
    @Test func fileRequestIsAnOwnedCancellableSheetBeforeAnyConnection() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var settings = try store.load()
        settings.server = publicProfile()
        settings.access.files = true
        try store.save(settings)
        let home = try HomeWindowController(store: store)
        let owner = try #require(home.window)
        owner.alphaValue = 0
        defer { home.close() }
        home.select(.transfer)
        home.workspace.deviceID.stringValue = "998877665"
        let primary = home.workspace.primary
        _ = primary.sendAction(primary.action, to: primary.target)
        let sheet = try #require(owner.attachedSheet)
        func allButtons(in view: NSView) -> [NSButton] {
            view.subviews.compactMap { $0 as? NSButton } + view.subviews.flatMap { allButtons(in: $0) }
        }
        let buttons = allButtons(in: try #require(sheet.contentView))
        let request = try #require(buttons.first(where: { $0.title == "请求传输" }))
        // AppKit may move Return from the button to the sheet's default cell.
        #expect(request.isEnabled)
        #expect(request.cell === sheet.defaultButtonCell || request.keyEquivalent == "\r")
        #expect(sheet.sheetParent === owner)
        owner.endSheet(sheet, returnCode: .abort)
        #expect(!home.access.enabled && home.visibleDevices.isEmpty)
    }
}

extension WorkspaceTests {
    @Test func localNameAndIDFitBeforeCopyAndDisconnectAtMinimumWidth() throws {
        _ = NSApplication.shared
        let strip = AccessStrip(frame: NSRect(x: 0, y: 0, width: 576, height: 72))
        for device in ["", "我的 MacBook Pro", "这台 Mac"] {
            for id in [nil, "682304175", "9876554327065870"] {
                let active = id != nil
                strip.show(.init(id: id, enabled: active, listening: active, connected: active, status: "正在共享屏幕"),
                           device: device, hasServer: true)
                strip.layoutSubtreeIfNeeded()
                for field in [strip.name, strip.detail, strip.state] {
                    // Room for AppKit's cell insets even on a scaled display.
                    #expect(field.bounds.width >= ceil(field.intrinsicContentSize.width) + 8)
                }
                #expect(strip.name.frame.maxX < strip.state.frame.minX)
                if active {
                    #expect(strip.detail.frame.maxX < strip.copy.frame.minX)
                    #expect(!strip.state.frame.intersects(strip.copy.frame))
                    #expect(strip.copy.frame.maxX < strip.stop.frame.minX)
                }
            }
        }
    }

    @Test func sidebarsAndPrimaryActionsStayAnchoredAcrossSizeAndHostChanges() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var settings = try store.load()
        settings.server = publicProfile()
        settings.access.files = true
        try store.save(settings)
        let home = try HomeWindowController(store: store)
        let preferences = try SettingsWindowController(store: store)
        defer { home.close(); preferences.close() }
        let window = try #require(home.window)
        let ui = home.workspace
        ui.layoutSubtreeIfNeeded()
        let nav = ui.navigation[0].frame
        #expect(ui.scroll.isHidden && ui.header.isHidden)
        let split = try #require(preferences.window?.contentViewController as? NSSplitViewController)
        let rail = try #require(split.splitViewItems.first?.viewController.view)
        let panes = rail.subviews.compactMap { $0 as? WorkspaceButton }
        #expect(panes.count == SettingsPane.allCases.count)
        for pane in panes {
            #expect(pane.frame.height == nav.height)
            pane.performClick(nil)
            #expect(panes.filter(\.chosen) == [pane])
            #expect(pane.accessibilityLabel() == SettingsPane(rawValue: pane.tag)?.info.0)
            #expect(!preferences.hasChanges)
        }
        for width: CGFloat in [828, 880, 881, 924, 1190] {
            window.setContentSize(.init(width: width, height: 584))
            home.select(.desktop)
            home.updateHost(.init())
            ui.layoutSubtreeIfNeeded()
            #expect(ui.navigation[0].frame == nav && ui.hero.frame.minX == ui.access.frame.minX)
            let edit = ui.access.edit.frame
            #expect(ui.primary.frame.maxY <= ui.hero.bounds.height)
            home.updateHost(.init(id: "987654321", enabled: true, listening: true, status: "等待连接"))
            home.select(.transfer)
            ui.layoutSubtreeIfNeeded()
            #expect(ui.hero.frame.minX == ui.access.frame.minX && ui.hero.frame.maxY <= ui.scroll.frame.minY)
            #expect(ui.hero.bounds.contains(ui.primary.frame) && ui.access.frame.width > 540)
            #expect(ui.access.edit.frame == edit)
            #expect(ui.access.stop.frame.maxX + 8 <= edit.minX)
            #expect(ui.access.copy.frame.maxX < ui.access.stop.frame.minX)
            #expect(ui.access.edit.action != nil && ui.access.stop.action != nil)
        }
    }
}

extension WorkspaceTests {
    @Test func sidebarAndToolbarUseOneGuideWithoutStartingEitherSideOfAConnection() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let window = try #require(home.window)
        window.setContentSize(window.minSize)
        window.contentView?.layoutSubtreeIfNeeded()
        let sidebar = home.workspace.sidebar
        let buttons = sidebar.subviews.compactMap { $0 as? WorkspaceButton }
        #expect(buttons.filter { $0.title == "使用指南" } == [sidebar.guide])
        #expect(sidebar.guide.symbol == "book" && sidebar.guide.shortcut == "⌘?")
        #expect(!buttons.contains { $0.symbol == "questionmark.circle" })
        #expect(sidebar.preferences.frame.width == sidebar.guide.frame.width && sidebar.guide.frame.width > 0)
        let item = try #require(window.toolbar?.items.first { $0.itemIdentifier.rawValue == "Nearwing.help" })
        let action = try #require(item.action)
        #expect(item.label == "使用指南" && item.image != nil)
        #expect(item.target === home && sidebar.guide.target === home)
        #expect(sidebar.guide.action == action)
        var guides = 0, direct = 0, sharing = 0
        home.openGuide = { guides += 1 }
        home.openPeer = { direct += 1 }
        home.openPeerForSharing = { sharing += 1 }
        sidebar.guide.performClick(nil)
        #expect(NSApp.sendAction(action, to: item.target, from: item))
        #expect(guides == 2 && direct == 0 && sharing == 0)
        home.navigateFromGuide(.shareByAddress)
        #expect(sharing == 1 && direct == 0)
        home.navigateFromGuide(.direct)
        #expect(sharing == 1 && direct == 1)
        #expect(!home.canDialByID && !home.access.enabled && !window.isVisible)
        #expect(!FileManager.default.fileExists(atPath: store.file.path))
    }

    @Test func firstStepsAreLocalAndAccessibleAtMinimumSize() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let ui = home.workspace
        let window = try #require(home.window)
        window.setContentSize(window.minSize)
        var guides = 0, direct = 0
        home.openGuide = { guides += 1 }
        home.openPeer = { direct += 1 }
        ui.guide.performClick(nil)
        home.navigateFromGuide(.direct)
        #expect(guides == 1 && direct == 1 && !home.canDialByID && !home.access.enabled)
        #expect(!FileManager.default.fileExists(atPath: store.file.path))

        for configured in [false, true] {
            if configured {
                var settings = try store.load()
                settings.server = publicProfile()
                settings.access.files = true
                try store.save(settings)
                try DeviceBook(store: store, server: settings.server).add(Device(id: "100000001", alias: "测试"))
                try home.refreshIfNeeded()
                home.updateHost(.init(id: "100000002", enabled: true, listening: true, status: "等待连接"))
            }
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                window.appearance = NSAppearance(named: appearance)
                for page in WorkspacePage.allCases {
                    home.select(page)
                    ui.layoutSubtreeIfNeeded()
                    for group in [ui as NSView, ui.sidebar, ui.hero, ui.access] where !group.isHidden {
                        let visible = group.subviews.filter { !$0.isHidden && $0 is NSControl }
                        for (offset, view) in visible.enumerated() {
                            #expect(group.bounds.contains(view.frame) && !view.frame.isEmpty)
                            let other = visible.dropFirst(offset + 1)
                            #expect(!other.contains { view.frame.intersects($0.frame) })
                            if view is NSButton || (view as? NSTextField)?.isEditable == true {
                                #expect(view.toolTip?.isEmpty == false && view.accessibilityHelp() == view.toolTip)
                            }
                        }
                    }
                    if !ui.hero.isHidden {
                        #expect(!ui.hero.frame.intersects(ui.scroll.frame))
                        #expect(!ui.scroll.frame.intersects(ui.access.frame))
                    }
                    if configured {
                        let menu = try #require(ui.table.context?(0))
                        #expect(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.toolTip?.isEmpty == false })
                    }
                }
            }
        }
    }
}

extension WorkspaceTests {
    @Test func fileSelectionOnlyFillsTheRequestAndClearsWhenFilteredOut() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var settings = try store.load()
        settings.access = ClientSettings.Access.Preset.office.access
        settings.server = publicProfile()
        try store.save(settings)
        let desk = try Device(id: "456123789", alias: "书房")
        try DeviceBook(store: store, server: settings.server).add(desk)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let ui = home.workspace
        home.select(.transfer)
        ui.table.selectRowIndexes([0], byExtendingSelection: false)
        #expect(ui.deviceID.stringValue == Device.prettyID(desk.id))
        #expect(home.window?.attachedSheet == nil && !home.access.enabled)
        ui.search.stringValue = "其他设备"
        home.applySearch()
        #expect(ui.deviceID.stringValue.isEmpty && ui.table.selectedRow == -1)
        home.resetSearch()
        var opened = 0
        home.openFileRequest = { opened += 1 }
        ui.table.selectRowIndexes([0], byExtendingSelection: false)
        home.prepareIDReview(try Device(id: "987654321", alias: "临时设备"))
        home.applySearch()
        #expect(ui.deviceID.stringValue == "987 654 321" && ui.table.selectedRow == -1)
        #expect(ui.incoming.title == "设置文件接收")
        home.updateHost(.init(enabled: true, connected: true, awaiting: true, hasIncomingFile: true))
        ui.incoming.performClick(nil)
        #expect(ui.incoming.title == "查看来访请求" && opened == 1)
        #expect(try store.load() == settings)
    }
}

extension WorkspaceTests {
    // Measure the actual painted line. An oversized AppKit edit rect can be
    // perfectly centered while its placeholder and insertion point hug the top.
    private func inkOffset(in field: NSTextField) throws -> CGFloat {
        let image = try #require(field.bitmapImageRepForCachingDisplay(in: field.bounds))
        field.effectiveAppearance.performAsCurrentDrawingAppearance {
            field.cacheDisplay(in: field.bounds, to: image)
        }
        let scale = CGFloat(image.pixelsHigh) / field.bounds.height
        let inset = Int(12 * scale)
        var rows = IndexSet()
        for y in Int(3 * scale)..<(image.pixelsHigh - Int(3 * scale)) {
            // A sample in the empty trailing area accounts for both appearances.
            let background = try #require(image.colorAt(x: image.pixelsWide - inset, y: y))
            var hits = 0
            for x in inset..<Int(108 * scale) {
                guard let ink = image.colorAt(x: x, y: y),
                      abs(ink.greenComponent - background.greenComponent) > 0.15 else { continue }
                hits += 1
                if hits == 3 { rows.insert(y); break }
            }
        }
        let top = try #require(rows.first)
        let bottom = try #require(rows.last)
        return CGFloat(top + bottom + 1 - image.pixelsHigh) / (2 * scale)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func deviceEntryStaysCenteredWhileEditingAndSwitchingPages(appearance: NSAppearance.Name) throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var settings = try store.load()
        settings.server = publicProfile()
        settings.access.files = true
        try store.save(settings)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let ui = home.workspace
        let field = ui.deviceID
        let window = try #require(home.window)
        window.appearance = NSAppearance(named: appearance)
        for size in [WorkspaceView.initialSize, window.minSize] {
            window.setContentSize(size)
            for page in [WorkspacePage.desktop, .transfer] {
                home.select(page)
                window.makeFirstResponder(nil)
                field.stringValue = ""
                window.display()
                if page == .desktop {
                    #expect(field.frame.midY == ui.primary.frame.midY)
                    #expect(field.frame.midY == ui.direct.frame.midY)
                }
                let empty = try inkOffset(in: field)
                #expect(abs(empty) <= 1.5)
                try #require(window.makeFirstResponder(field))
                let editor = try #require(field.currentEditor() as? NSTextView)
                let line = field.convert(editor.visibleRect, from: editor)
                #expect(abs(line.midY - field.bounds.midY) <= 0.5)
                #expect(line.minX >= 8 && field.bounds.maxX - line.maxX >= 8)
                #expect(abs(try inkOffset(in: field) - empty) <= 1)
                let text = "123 456 789"
                editor.insertText(text, replacementRange: .init(location: NSNotFound, length: 0))
                let typed = try inkOffset(in: field)
                #expect(abs(typed) <= 1.5)
                editor.selectAll(nil)
                #expect(editor.selectedRange().length == text.utf16.count)
                #expect(field.convert(editor.visibleRect, from: editor).midY == line.midY)
                window.makeFirstResponder(nil)
                #expect(field.stringValue == text)
                #expect(abs(try inkOffset(in: field) - typed) <= 1)
            }
        }
    }

    @Test func passwordAndCodeUseNativeSecureFieldsAtTheirFittingHeight() throws {
        _ = NSApplication.shared
        let alert = WorkspaceAlert()
        for second in [false, true] {
            let field = AuthenticationPrompt.credentialField(second: second)
            alert.accessoryView = field
            alert.layout()
            #expect(field.cell is NSSecureTextFieldCell)
            #expect(field.bounds.height == field.intrinsicContentSize.height)
            #expect(abs(try inkOffset(in: field)) <= 1.5)
            alert.accessoryView = nil
        }
        alert.window.close()
    }

    @Test func deviceHeaderAndRowsShareColumnsAtMinimumWidth() throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var settings = try store.load()
        settings.server = publicProfile()
        try store.save(settings)
        let book = DeviceBook(store: store, server: settings.server)
        for index in 1...4 { try book.add(Device(id: "10000000\(index)", alias: "收藏 \(index)")) }
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        let window = try #require(home.window)
        let ui = home.workspace
        for size in [window.minSize, WorkspaceView.initialSize] {
            window.setContentSize(size)
            window.display()
            let row = try #require(ui.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? DeviceCell)
            row.layoutSubtreeIfNeeded()
            let columns = ui.header.subviews.compactMap { $0 as? NSTextField }
            for (heading, value) in [("在线状态", row.status), ("设备配对", row.pairing), ("最近连接", row.recent)] {
                let label = try #require(columns.first { $0.stringValue == heading })
                let start = label.convert(label.bounds, to: ui).minX
                #expect(abs(start - value.convert(value.bounds, to: ui).minX) <= 0.5)
            }
            #expect(ui.scroll.contentSize.height >= 4 * ui.table.rowHeight)
            #expect(row.more.imagePosition == .imageTrailing && row.more.imageHugsTitle)
            #expect(ui.incoming.imageHugsTitle && ui.direct.imageHugsTitle)
        }
    }
}

extension WorkspaceTests {
    @Test func nativeButtonRolesKeepShortcutsAndClearDisabledTint() {
        _ = NSApplication.shared
        let button = WorkspaceButton("连接", symbol: "arrow.right", kind: .primary)
        button.keyEquivalent = "k"
        button.keyEquivalentModifierMask = [.command]
        for role in [WorkspaceButton.Style.primary, .secondary, .danger, .plain, .link, .quiet, .primary] {
            WorkspaceStyle.apply(role, to: button)
            let tint: NSColor? = role == .danger ? WorkspaceStyle.danger : role == .primary ? WorkspaceStyle.accent : nil
            #expect(button.kind == role && button.bezelStyle == .push && button.imageHugsTitle)
            #expect(button.isBordered == (role != .link && role != .quiet))
            #expect(button.hasDestructiveAction == (role == .danger))
            #expect(button.bezelColor == tint)
            if #available(macOS 26, *) {
                #expect(button.borderShape == .capsule)
                #expect(button.tintProminence == (tint == nil ? .none : .primary))
            }
            button.highlight(true)
            #expect(button.isHighlighted && button.bezelColor == tint)
            button.highlight(false)
            button.isEnabled = false
            #expect(button.bezelColor == nil)
            if #available(macOS 26, *) { #expect(button.tintProminence == .none) }
            button.isEnabled = true
            #expect(button.bezelColor == tint && button.keyEquivalent == "k")
            #expect(button.keyEquivalentModifierMask == [.command])
        }
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func sidebarAndSelectedDeviceUseTheSameAccentAndRestoreStatus(appearance: NSAppearance.Name) throws {
        _ = NSApplication.shared
        let store = freshStore()
        defer { try? FileManager.default.removeItem(at: store.file.deletingLastPathComponent()) }
        var config = try store.load()
        let server = publicProfile()
        config.server = server
        config.access = ClientSettings.Access.Preset.office.access
        try store.save(config)
        let book = DeviceBook(store: store, server: server)
        let desk = try Device(id: "100000001", alias: "书房")
        try book.add(desk)
        let home = try HomeWindowController(store: store)
        let prefs = try SettingsWindowController(store: store)
        defer { prefs.close(); home.close() }
        let window = try #require(home.window)
        window.appearance = NSAppearance(named: appearance)
        let settings = try #require(prefs.window)
        settings.appearance = window.appearance
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            let fill = WorkspaceStyle.inactiveSelection.usingColorSpace(.sRGB)
            let surface = WorkspaceStyle.surface.usingColorSpace(.sRGB)
            let difference = (fill?.redComponent ?? 0) - (surface?.redComponent ?? 0)
            #expect(appearance == .darkAqua ? difference > 0.1 : difference < -0.1)
        }
        let ui = home.workspace
        prefs.select(.permissions)
        let split = try #require(settings.contentViewController as? NSSplitViewController)
        let rail = try #require(split.splitViewItems.first?.viewController.view as? SettingsSidebar)
        let pane = try #require(rail.buttons.first { $0.chosen })
        let detail = try #require(split.splitViewItems.last?.viewController.view)
        let save = try #require(detail.subviews.compactMap { $0 as? WorkspaceButton }.first { $0.kind == .primary })
        #expect(!save.isEnabled && save.bezelColor == nil)
        prefs.prepare60FPS()
        prefs.select(.permissions)
        #expect(save.isEnabled && save.bezelColor == WorkspaceStyle.accent)
        #expect(save.frame.height == WorkspaceStyle.actionHeight)
        #expect(WorkspaceStyle.selection == WorkspaceStyle.accent)
        #expect(pane.contentTintColor == WorkspaceStyle.selectedText)
        home.updatePresence(.online, device: desk, server: server, trusted: true)
        for page in WorkspacePage.allCases {
            home.select(page)
            window.display()
            let nav = try #require(ui.navigation.first { $0.chosen })
            #expect(nav.contentTintColor == pane.contentTintColor && nav.frame.height == pane.frame.height)
            if page != .devices {
                #expect(!ui.primary.isEnabled && ui.primary.bezelColor == nil)
                home.prepareIDReview(desk)
                #expect(ui.primary.isEnabled)
                #expect(ui.primary.bezelColor == save.bezelColor && ui.primary.frame.height == save.frame.height)
            }
            let cell = try #require(ui.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? DeviceCell)
            ui.table.selectRowIndexes([0], byExtendingSelection: false)
            window.display()
            #expect(cell.backgroundStyle == .emphasized)
            #expect(cell.singleDevice && cell.status.isHidden && cell.pairing.isHidden && !ui.notes.isHidden)
            #expect(!cell.open.isHidden && cell.open.bezelColor == .white)
            #expect(cell.open.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .black)
            #expect(cell.status.textColor == WorkspaceStyle.selectedText)
            #expect(cell.pairing.textColor == WorkspaceStyle.selectedText)
            #expect(cell.more.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == WorkspaceStyle.selectedText)
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            #expect(ui.table.selectedRow == 0 && cell.backgroundStyle == .normal)
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            #expect(ui.table.selectedRow == 0 && cell.status.textColor == WorkspaceStyle.selectedText)
            ui.table.deselectAll(nil)
            window.display()
            #expect(cell.status.textColor == WorkspaceStyle.positive && cell.pairing.textColor == WorkspaceStyle.positive)
            #expect(cell.more.contentTintColor == .secondaryLabelColor && cell.open.bezelColor == WorkspaceStyle.accent)
        }
        #expect(try store.load() == config)
    }
}

extension WorkspaceTests {
    @Test func recipientTableKeepsStatusClearOfActionsWithPersistentScrollbars() throws {
        _ = NSApplication.shared
        let cell = DeviceCell(frame: NSRect(x: 0, y: 0, width: 533, height: 48))
        cell.populate(try Device(id: "123456789", alias: "书房"), presence: .unknown,
                      pair: .unknown, last: nil, action: "收发")
        cell.layoutSubtreeIfNeeded()
        for label in [cell.status, cell.pairing] {
            #expect(cell.bounds.contains(label.frame) && label.intrinsicContentSize.width <= label.frame.width)
            #expect(!label.frame.intersects(cell.more.frame) && !label.frame.intersects(cell.open.frame))
        }
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func hoverPressAndDisableLeaveNoStaleHighlight(appearance: NSAppearance.Name) throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 180, height: 80),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.appearance = NSAppearance(named: appearance)
        let button = WorkspaceButton("文件传输", symbol: "folder", kind: .navigation)
        button.frame = NSRect(x: 0, y: 0, width: 180, height: WorkspaceStyle.navigationHeight)
        window.contentView?.addSubview(button)
        let toggle = WorkspaceSwitch()
        toggle.sizeToFit()
        toggle.setFrameOrigin(NSPoint(x: 4, y: 44))
        window.contentView?.addSubview(toggle)
        window.display()
        let entry = try #require(NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, trackingNumber: 0, userData: nil))
        func rendered() throws -> Data {
            let bitmap = try #require(button.bitmapImageRepForCachingDisplay(in: button.bounds))
            button.cacheDisplay(in: button.bounds, to: bitmap)
            return try #require(bitmap.representation(using: .png, properties: [:]))
        }
        let normal = try rendered()
        button.mouseEntered(with: entry)
        let hovered = try rendered()
        #expect(hovered != normal)
        button.highlight(true)
        #expect(try rendered() != hovered)
        button.highlight(false)
        button.isEnabled = false
        button.mouseEntered(with: entry)
        button.isEnabled = true
        #expect(try rendered() == normal)
        button.mouseEntered(with: entry)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        #expect(try rendered() == normal)
        let layer = try #require(toggle.layer)
        let off = try #require(layer.backgroundColor)
        #expect(off.alpha > 0.25)
        toggle.state = .on
        #expect(layer.backgroundColor == nil)
        toggle.state = .off
        #expect(layer.backgroundColor == off)
        let picker = NSSegmentedControl(labels: ["连接", "允许连接"], trackingMode: .selectOne, target: nil, action: nil)
        WorkspaceStyle.configure(picker)
        #expect(picker.selectedSegmentBezelColor == WorkspaceStyle.selection)
        if #available(macOS 27, *) { #expect(picker.role == .valueSelection) }
    }
}
