import AppKit
import CryptoKit
import Testing

@testable import LingjuNative

struct FileTransferTests {
    @MainActor @Test func favoriteFilesDefaultToPairingAndTemporaryFilesNeverReadKeys() throws {
        _ = NSApplication.shared
        let target = try Device(id: "123456789", alias: "已收藏的测试设备")
        var settings = try ClientSettings.defaults()
        settings.server = .init(idServer: "id.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        settings.access = .init(input: true, clipboard: true, files: true, audio: true, autoClipboard: true, pairedAudio: true)
        let vault = MemorySecrets()
        func choice(saved: Bool = true) throws -> FileAccessChoice {
            try FileAccessChoice(to: WorkspaceAlert(), device: target, saved: saved, settings: settings, secrets: vault)
        }
        let unpaired = try choice()
        #expect(unpaired.method.numberOfItems == 2 && unpaired.method.indexOfSelectedItem == 0)
        _ = try ViewerPair(settings, id: target.id, secrets: vault).issue()
        let reads = vault.reads
        let temporary = try choice(saved: false)
        #expect(temporary.method.numberOfItems == 2 && vault.reads == reads)
        let file = try choice()
        #expect(file.method.titleOfSelectedItem?.contains("设备配对") == true)
        for method in [2, 0, 1, 2] {
            file.method.selectItem(at: method)
            let request = try file.request()
            #expect(request.files && request.trusted == (method == 2) && request.usePassword == (method != 0))
            #expect(!request.control && !request.clipboard && !request.autoClipboard && !request.audio)
        }
        vault.locked = true
        let locked = try choice()
        #expect(throws: ViewerError.pairingUnavailable) { try locked.request() }
        locked.method.selectItem(at: 0)
        #expect(try !locked.request().usePassword)
        vault.locked = false
        settings.access.files = false
        #expect(throws: ViewerError.filesDisabled) { try choice() }
    }

    @Test func fileProofIsBoundToTheSavedTargetAndCannotAuthorizeTheDesktop() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SettingsStore(file: root.appendingPathComponent("settings.json"))
        var settings = try ClientSettings.defaults()
        settings.server = .init(idServer: "id.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        settings.access.files = true
        try store.save(settings)
        let target = try Device(id: "123456789", alias: "文件测试")
        let book = DeviceBook(store: store, server: settings.server)
        try book.add(target)
        let secrets = MemorySecrets()
        let pair = try ViewerPair(settings, id: target.id, secrets: secrets)
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: ViewerPair.parse(pair.issue(), for: target.id))
        let request = try #require(try ViewerPair.shortcut(target, settings: settings, files: true, secrets: secrets))
        let binding = Data(1...64)
        func prove() throws -> Data {
            try ViewerPair.proof(binding, for: request, alias: target.alias, settings: settings, store: store,
                                 secrets: secrets)
        }
        let proof = try prove()
        #expect(key.isValidSignature(proof, for: Data("Nearwing/files/v1\0".utf8) + binding))
        #expect(!key.isValidSignature(proof, for: Data("Nearwing/desktop/v1\0".utf8) + binding))
        try pair.forget()
        #expect(throws: ViewerError.pairingUnavailable) { try prove() }
        _ = try pair.issue()
        var disabled = settings
        disabled.access.files = false
        try store.save(disabled)
        #expect(throws: DeviceIssue.stale) { try prove() }
        try store.save(settings)
        try book.replace(target, with: nil)
        #expect(throws: DeviceIssue.stale) { try prove() }
    }

    @Test func pairedFileLoginAcceptsOnlyOneChallengeAndNoDesktopMedia() throws {
        var settings = try ClientSettings.defaults()
        settings.server = .init(idServer: "id.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        settings.access = .init(input: true, clipboard: true, files: true, audio: true, autoClipboard: true, pairedAudio: true)
        let target = try Device(id: "123456789", alias: "文件测试")
        let request = try ViewerRequest(target, settings, control: true, clipboard: true, files: true,
                                        usePassword: true, audio: true, trusted: true)
        #expect(request.files && request.trusted && !request.control && !request.audio)
        #expect(!request.clipboard && !request.autoClipboard)
        #expect(throws: ViewerError.protocolViolation) { try ViewerRequest(target, settings, files: true, trusted: true) }
        var gate = ViewerGate(files: true, usePassword: true, trusted: true)
        try gate.accept(kind: 1, size: 0)
        for type: UInt8 in [2, 3, 9, 10, 16] {
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: type, size: 0) }
        }
        try gate.accept(kind: 44, size: 64)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 44, size: 64) }
        var unavailable = gate
        #expect(throws: ViewerError.fileAccessDeclined) { try unavailable.accept(kind: 19, size: 0) }
        let reason = ConnectionProblemDescription(ViewerError.fileAccessDeclined)
        #expect(reason.detail.contains("单文件传输") && !reason.detail.contains("密码"))
        var rejected = gate
        #expect(throws: ViewerError.pairingRejected) { try rejected.accept(kind: 11, size: 0) }
        try gate.accept(kind: 3, size: 0)
        try gate.accept(kind: 8, size: 42)
        for type: UInt8 in [4, 6, 7, 22, 23] {
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: type, size: 5) }
        }
    }

    @Test func fileConnectionIsSeparateAndRequiresOptIn() throws {
        var settings = try ClientSettings.defaults()
        settings.server = .init(
            idServer: "id.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        let device = try Device(id: "123456789", alias: "Mac")
        #expect(throws: ViewerError.filesDisabled) { try ViewerRequest(device, settings, files: true) }
        settings.access.files = true
        settings.access.input = true
        settings.access.clipboard = true
        let files = try ViewerRequest(device, settings, control: true, clipboard: true, files: true)
        #expect(files.files && !files.control && !files.clipboard)
        #expect(try !ViewerRequest(device, settings, control: true).files)
    }

    @Test func listingRejectsBadNamesAndBadProgress() throws {
        let page = Data(
            #"{"state":"list","epoch":2,"directory":"/folder","atRoot":true,"entries":[{"name":"常用文档","directory":true,"size":0}]}"#
                .utf8)
        let notice = try TransferNotice.parse(page)
        #expect(notice.entries?.first?.name == "常用文档")
        for invalid in ["../bad", ".private", "a/b", "bad:name"] {
            let malformed = String(decoding: page, as: UTF8.self).replacingOccurrences(of: "常用文档", with: invalid)
            #expect(throws: ViewerError.self) { try TransferNotice.parse(Data(malformed.utf8)) }
        }
        #expect(throws: ViewerError.self) {
            try TransferNotice.parse(Data(#"{"state":"progress","completed":11,"total":10}"#.utf8))
        }
    }

    @Test func fileMessagesCannotCrossDesktopChannel() throws {
        var gate = ViewerGate()
        try gate.accept(kind: 1, size: 0)
        try gate.accept(kind: 2, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 8, size: 20) }
        var files = ViewerGate(files: true)
        #expect(throws: ViewerError.protocolViolation) { try files.accept(kind: 8, size: 20) }
        try files.accept(kind: 1, size: 0)
        try files.accept(kind: 3, size: 0)
        try files.accept(kind: 8, size: 100)
        for type: UInt8 in [4, 6, 7] {
            #expect(throws: ViewerError.protocolViolation) { try files.accept(kind: type, size: 100) }
        }
    }

    @Test func onlyAValidFinalReceiptCanReportChecksumSuccess() throws {
        let digest = String(repeating: "0123456789abcdef", count: 4)
        let checked = Data(#"{"state":"done","sha256":"\#(digest)"}"#.utf8)
        #expect(try TransferNotice.parse(checked).sha256 == digest)
        #expect(try TransferNotice.parse(Data(#"{"state":"done"}"#.utf8)).sha256 == nil)
        let failure = Data(#"{"state":"failed","checksumFailed":true}"#.utf8)
        #expect(try TransferNotice.parse(failure).checksumFailed == true)
        for invalid in [
            #"{"state":"progress","completed":1,"total":1,"sha256":"\#(digest)"}"#,
            #"{"state":"failed","sha256":"\#(digest)"}"#,
            #"{"state":"done","checksumFailed":true}"#,
            #"{"state":"done","sha256":"too short"}"#,
            #"{"state":"done","sha256":"\#(String(repeating: "x", count: 64))"}"#
        ] {
            #expect(throws: ViewerError.protocolViolation) { try TransferNotice.parse(Data(invalid.utf8)) }
        }
    }

    @Test func destinationRejectsDanglingLinksAndSourceRejectsHiddenFiles() throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let link = folder.appendingPathComponent("incoming.txt")
        try manager.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("missing"))
        #expect(throws: ViewerError.existingFile) {
            try SharedFilePolicy.destination(folder: folder, name: "incoming.txt", size: 0)
        }
        let hidden = folder.appendingPathComponent(".private")
        try Data().write(to: hidden)
        #expect(throws: ViewerError.invalidFile) { try SharedFilePolicy.source(hidden) }
    }

    @MainActor @Test func transferWindowClearsNamesAndStateOnClose() throws {
        _ = NSApplication.shared
        let window = TransferWindowController(alias: "Mac")
        let page = Data(
            #"{"state":"list","epoch":1,"directory":"/folder","atRoot":true,"entries":[{"name":"file.txt","directory":false,"size":5}]}"#
                .utf8)
        try window.update(.files(TransferNotice.parse(page)))
        #expect(window.entryCount == 1)
        window.close()
        #expect(window.entryCount == 0)
    }

    @MainActor @Test func oneFileWindowIdentifiesWhoCancelledInEitherDirection() throws {
        _ = NSApplication.shared
        for uploading in [true, false] {
            let direction = uploading ? "upload" : "download"
            let items = uploading ? "[]" : #"[{"name":"file.txt","directory":false,"size":5}]"#
            let page = #"{"state":"list","epoch":1,"directory":"/Lingju","atRoot":true,"direction":"\#(direction)","entries":\#(items)}"#
            for (state, text) in [
                ("cancelled", uploading ? "发送方已取消" : "接收方已取消"),
                ("peerCancelled", uploading ? "接收方已取消" : "发送方已取消"),
                ("expired", "已过期"),
                ("failed", "未完成")
            ] {
                let window = TransferWindowController(alias: "测试")
                defer { window.close() }
                try window.update(.files(TransferNotice.parse(Data(page.utf8))))
                let result = #"{"state":"\#(state)"}"#
                try window.update(.files(TransferNotice.parse(Data(result.utf8))))
                #expect(window.entryCount == 0)
                #expect(window.statusText.contains(text))
            }
        }
    }
}
