import AppKit
import Testing

@testable import LingjuNative

struct SettingsRecoveryTests {
    private func scratch(_ run: (SettingsStore, ClientSettings, ClientSettings) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(file: folder.appendingPathComponent("settings.json"))
        var first = try ClientSettings.defaults()
        first.server = ServerProfile(
            idServer: "local.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        first.access.input = true
        first.display.maxFPS = 60
        var second = first
        second.server?.publicKey = Data(2...33).base64EncodedString()
        second.access.input = false
        second.display.maxFPS = 30
        try run(store, first, second)
    }

    @Test func previousRevisionIsPrivateAndNeverUsedWithoutAnExplicitChoice() throws {
        try scratch { store, first, second in
            try store.save(first)
            #expect(try store.previous() == nil)
            try store.save(second, replacing: first)
            #expect(try store.previous() == first)
            #expect(try store.load() == second)
            let attrs = try FileManager.default.attributesOfItem(atPath: store.previousFile.path)
            #expect(attrs[.posixPermissions] as? Int == 0o600)
            #expect(throws: SettingsIssue.changedOnDisk) { try store.save(first, replacing: first) }
            #expect(try store.previous() == first)
            var offline = second
            offline.server = nil
            try store.save(offline, replacing: second)
            #expect(try store.previous() == nil)
            #expect(try store.load().server == nil)
            #expect(!FileManager.default.fileExists(atPath: store.previousFile.path))
        }
    }
    @Test func manualStartupRepairPreservesBytesAndNeverRestartsHosting() throws {
        try scratch { store, first, second in
            try store.save(first)
            try store.save(second, replacing: first)
            let raw = Data("{bad input".utf8)
            try raw.write(to: store.file)
            try Data("not an authority".utf8).write(to: store.resumeMarker)
            let plan = try #require(try StartupRepair.inspect(store))
            #expect(plan.kind == .settings)
            #expect(plan.previous?.server == first.server)
            #expect(try Data(contentsOf: store.file) == raw)
            let archived = try plan.repair(restore: true)
            #expect(try Data(contentsOf: archived) == raw)
            let restored = try store.load()
            #expect(restored.server == first.server && !restored.access.input && !restored.access.files)
            #expect(!FileManager.default.fileExists(atPath: store.resumeMarker.path))
            #expect(try StartupRepair.inspect(store) == nil)
        }
    }
    @Test func invalidBackupCannotBeRestoredAndAChangedFileCannotBeOverwritten() throws {
        try scratch { store, first, _ in
            try store.save(first)
            try Data("{bad".utf8).write(to: store.file)
            try Data(#"{"version":999}"#.utf8).write(to: store.previousFile)
            let plan = try #require(try StartupRepair.inspect(store))
            #expect(plan.previous == nil)
            #expect(throws: SettingsIssue.self) { try plan.repair(restore: true) }
            try Data("{new".utf8).write(to: store.file)
            #expect(throws: SettingsIssue.changedOnDisk) { try plan.repair(restore: false) }
            let newer = try #require(try StartupRepair.inspect(store))
            _ = try newer.repair(restore: false)
            #expect(try store.load() == ClientSettings.defaults())
            #expect(try store.previous() == nil)
        }
    }
    @Test func damagedBookmarksCanBeIsolatedWithoutTouchingOtherProfilesOrSettings() throws {
        try scratch { store, first, second in
            try store.save(first)
            let a = DeviceBook(store: store, server: first.server)
            let b = DeviceBook(store: store, server: second.server)
            try b.add(Device(id: "123456789", alias: "保留"))
            let corrupt = Data("invalid book".utf8)
            try corrupt.write(to: a.file)
            let plan = try #require(try StartupRepair.inspect(store))
            #expect(plan.kind == .bookmarks)
            let saved = try plan.repair(restore: false)
            #expect(try Data(contentsOf: saved) == corrupt)
            #expect(try store.load() == first)
            #expect(try a.list().isEmpty)
            #expect(try b.list().count == 1)
        }
    }
    @Test func previewingARollbackDoesNotWriteOrRevealASecret() throws {
        try scratch { store, first, second in
            try store.save(first)
            try store.save(second, replacing: first)
            let text = SettingsDiff.describe(from: second, to: first)
            #expect(text.contains("公钥") && text.contains("60") && text.contains("键盘"))
            #expect(!text.contains(first.server!.publicKey) && !text.contains(second.server!.publicKey))
            #expect(try store.load() == second)
        }
    }
    @Test func symlinkSettingsAndBackupsRemainUntouched() throws {
        try scratch { store, first, second in
            try store.save(first)
            let protected = store.file.deletingLastPathComponent().appendingPathComponent("keep.txt")
            let content = Data("keep".utf8)
            try content.write(to: protected)
            try FileManager.default.createSymbolicLink(at: store.previousFile, withDestinationURL: protected)
            #expect(throws: SettingsIssue.self) { try store.save(second, replacing: first) }
            #expect(try store.load() == first)
            #expect(try Data(contentsOf: protected) == content)
        }
    }
}

extension SettingsRecoveryTests {
    @Test func exportedProfilesCannotClobberPreferencesOrCredentials() throws {
        try scratch { store, first, _ in
            try store.save(first)
            for url in [
                store.file, store.previousFile, store.resumeMarker,
                DeviceBook(store: store, server: first.server).file
            ] {
                #expect(!store.permitsExport(to: url))
            }
            #expect(
                store.permitsExport(to: store.file.deletingLastPathComponent().appendingPathComponent("share.json"))
            )
        }
    }
}
