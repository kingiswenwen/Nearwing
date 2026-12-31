import AppKit
import Testing

@testable import LingjuNative

struct DeviceBookTests {
    private func store() -> SettingsStore {
        .init(
            file: FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathComponent("settings.json"))
    }

    @Test func addRenameSearchAndRemove() throws {
        let settings = store()
        defer { try? FileManager.default.removeItem(at: settings.file.deletingLastPathComponent()) }
        let data = DeviceBook(store: settings, server: nil)
        let desk = try Device(id: "123 456 789", alias: "设计室")
        try data.add(desk)
        #expect(try data.list().first?.id == "123456789")
        #expect(throws: DeviceIssue.duplicate) { try data.add(desk) }
        let laptop = try Device(id: "123456789", alias: "Office")
        try data.replace(desk, with: laptop)
        #expect(laptop.matches("off"))
        #expect(laptop.matches("456 789"))
        #expect(!laptop.matches("设计室"))
        #expect(throws: DeviceIssue.stale) { try data.replace(desk, with: nil) }
        try data.replace(laptop, with: nil)
        #expect(try data.list().isEmpty)
    }

    @Test func distinctUsersAndPublicKeysDoNotShareIDs() throws {
        let one = store()
        let two = store()
        defer { try? FileManager.default.removeItem(at: one.file.deletingLastPathComponent()) }
        var server = ServerProfile(
            idServer: "desk.example.test", relayServer: "",
            publicKey: Data(0..<32).base64EncodedString())
        let original = DeviceBook(store: one, server: server)
        try original.add(Device(id: "123456789", alias: "家"))
        #expect(try DeviceBook(store: two, server: server).list().isEmpty)
        #expect(try DeviceBook(store: one, server: nil).list().isEmpty)
        server.publicKey = Data(1...32).base64EncodedString()
        #expect(try DeviceBook(store: one, server: server).list().isEmpty)
        #expect(try original.list().count == 1)
    }

    @Test func rejectsNetworkOverridesAndControlCharacters() {
        for value in ["", "0", "10.0.0.1", "other@host", "a/b", "x:21116", "123456\n9", "host?key=x"] {
            #expect(throws: DeviceIssue.self) { try Device(id: value, alias: "Mac") }
        }
        #expect(throws: DeviceIssue.self) { try Device(id: "123456789", alias: "x\ny") }
    }

    @MainActor @Test func homeDoesNotStartACaptureOrConnectOnLaunch() throws {
        _ = NSApplication.shared
        let local = store()
        let controller = try HomeWindowController(store: local)
        #expect(!controller.hasPreview)
        #expect(controller.visibleDevices.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: local.file.deletingLastPathComponent().path))
        controller.close()
    }
}

extension DeviceBookTests {
    @Test func connectionTimesCoverMoreThanTheQuickMenuAndStayLocalToTheLaunch() throws {
        let server = ServerProfile(
            idServer: "desk.example.test", relayServer: "",
            publicKey: Data(0..<32).base64EncodedString())
        let saved = try (1...6).map { try Device(id: "10000\($0)", alias: "设备 \($0)") }
        var access = QuickAccess()
        access.update(server: server, bookmarks: saved)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for (index, device) in saved.enumerated() {
            access.connected(device, server: server, at: start.addingTimeInterval(Double(index)))
        }
        #expect(access.recent == Array(saved.reversed().prefix(5)))
        #expect(access.lastConnections.count == saved.count)
        #expect(access.lastConnections[saved[0].id] == start)

        let later = start.addingTimeInterval(60)
        access.connected(saved[0], server: server, desktop: false, at: later)
        #expect(access.lastConnections[saved[0].id] == later)
        #expect(access.lastDesktop == saved.last)
        var relaunched = QuickAccess()
        relaunched.update(server: server, bookmarks: saved)
        #expect(relaunched.lastConnections.isEmpty)
    }

    @Test func connectionTimesRejectStaleTargetsAndClearOnRemovalOrProfileChange() throws {
        let server = ServerProfile(
            idServer: "desk.example.test", relayServer: "",
            publicKey: Data(0..<32).base64EncodedString())
        var other = server
        other.publicKey = Data(1...32).base64EncodedString()
        let saved = try Device(id: "987654321", alias: "A")
        let renamed = try Device(id: saved.id, alias: "B")
        let temporary = try Device(id: "123456789", alias: "临时设备")
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        var access = QuickAccess()
        access.update(server: server, bookmarks: [saved])
        access.connected(temporary, server: server)
        access.connected(saved, server: other)
        #expect(access.lastConnections.isEmpty)
        access.connected(saved, server: server, at: first)
        access.update(server: server, bookmarks: [renamed])
        access.connected(saved, server: server, at: first.addingTimeInterval(60))
        #expect(access.lastConnections == [renamed.id: first])
        access.update(server: server, bookmarks: [])
        access.connected(renamed, server: server)
        access.update(server: server, bookmarks: [renamed])
        #expect(access.lastConnections.isEmpty)
        access.connected(renamed, server: server)
        access.update(server: other, bookmarks: [renamed])
        access.connected(renamed, server: server)
        #expect(access.lastConnections.isEmpty)
    }

    @Test func quickAccessIsScopedToLiveBookmarksAndTheCurrentProfile() throws {
        let first = try Device(id: "123456789", alias: "A")
        let second = try Device(id: "987654321", alias: "B")
        var access = QuickAccess()
        let server = ServerProfile(
            idServer: "desk.example.test", relayServer: "",
            publicKey: Data(0..<32).base64EncodedString())
        access.update(server: nil, bookmarks: [first])
        #expect(access.shortcuts.isEmpty)
        access.update(server: server, bookmarks: [first, second])
        access.connected(second, server: server)
        access.connected(second, server: server)
        #expect(access.recent == [second])
        #expect(access.lastDesktop == second)
        #expect(access.shortcuts == [second, first])
        access.update(server: server, bookmarks: [first])
        access.connected(second, server: server)
        #expect(access.recent.isEmpty && access.shortcuts == [first] && access.lastDesktop == nil)
        access.connected(first, server: server)
        var replacement = server
        replacement.publicKey = Data(1...32).base64EncodedString()
        access.update(server: replacement, bookmarks: [first])
        access.connected(first, server: server)
        #expect(access.recent.isEmpty && access.lastDesktop == nil)
    }

    @MainActor @Test func connectingFromTheMenuRequiresAConfiguredBookmarkAndDoesNotDialOnPopulation() throws {
        _ = NSApplication.shared
        let local = store()
        defer { try? FileManager.default.removeItem(at: local.file.deletingLastPathComponent()) }
        let menu = NSMenu()
        let empty = try HomeWindowController(store: local)
        empty.populateQuickAccess(menu)
        #expect(menu.numberOfItems == 1 && menu.items[0].action == nil)
        empty.close()
        var settings = try ClientSettings.defaults()
        settings.server = .init(
            idServer: "id.example.test", relayServer: "",
            publicKey: Data(1...32).base64EncodedString())
        try local.save(settings)
        let desk = try Device(id: "123456789", alias: "工作室")
        let book = DeviceBook(store: local, server: settings.server)
        try book.add(desk)
        let original = try Data(contentsOf: book.file)
        let home = try HomeWindowController(store: local)
        home.populateQuickAccess(menu)
        #expect(menu.items.contains { $0.title.contains(desk.alias) && $0.action != nil })
        let server = try #require(settings.server)
        home.recordApproved(desk, server: server, desktop: false)
        home.populateQuickAccess(menu)
        #expect(!menu.items.contains { $0.title.hasPrefix("重新连接") })
        home.recordApproved(desk, server: server, desktop: true)
        #expect(try Data(contentsOf: book.file) == original)
        home.populateQuickAccess(menu)
        #expect(menu.items.contains { $0.title == "重新连接“工作室”…" && $0.action != nil })
        #expect(!home.hasPreview)
        try DeviceBook(store: local, server: settings.server).replace(desk, with: nil)
        home.populateQuickAccess(menu)
        #expect(!menu.items.contains { $0.title.contains(desk.alias) })
        home.close()
    }
}

extension DeviceBookTests {
    @MainActor @Test func typeAnIDWithoutSavingOrDialingAndRejectAChangedAuthority() throws {
        _ = NSApplication.shared
        let local = store()
        defer { try? FileManager.default.removeItem(at: local.file.deletingLastPathComponent()) }
        let offline = try HomeWindowController(store: local)
        #expect(!offline.canDialByID)
        #expect(throws: SettingsIssue.noServer) { try offline.resolveTarget("123456789") }
        offline.close()
        var settings = try ClientSettings.defaults()
        settings.server = .init(
            idServer: "room.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        try local.save(settings)
        let saved = try Device(id: "987654321", alias: "工作设备")
        let book = DeviceBook(store: local, server: settings.server)
        try book.add(saved)
        let home = try HomeWindowController(store: local)
        defer { home.close() }
        #expect(home.canDialByID)
        let temporary = try home.resolveTarget("123 456 789")
        #expect(temporary.device.id == "123456789" && !temporary.saved)
        #expect(try home.resolveTarget(saved.id).device == saved)
        #expect(try home.resolveTarget(saved.id).saved)
        #expect(try book.list() == [saved])
        for value in ["123456@evil.test", "10.0.0.1", "id:21116", "https://host.test", "name/key"] {
            #expect(throws: DeviceIssue.id) { try home.resolveTarget(value) }
        }
        try book.replace(saved, with: nil)
        #expect(throws: DeviceIssue.stale) {
            try home.verifyTarget(device: saved, server: settings.server!, saved: true)
        }
        settings.server?.publicKey = Data(2...33).base64EncodedString()
        try local.save(settings)
        #expect(throws: SettingsIssue.changedOnDisk) { try home.resolveTarget("123456789") }
        #expect(!home.hasPreview)
    }
}
