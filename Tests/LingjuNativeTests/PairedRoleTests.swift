import CryptoKit
import Foundation
import Testing

@testable import LingjuNative

struct PairedRoleTests {
    // Two independent bookmarks and in-memory keychains. A viewer and a
    // host on the same Mac share that Mac's store across role changes.
    private struct Endpoint {
        let file: URL
        let vault = MemorySecrets()
        var store: SettingsStore { SettingsStore(file: file) }
        var host: HostStore { HostStore(store: store, secrets: vault) }

        func reopened() -> Endpoint {
            let next = Endpoint(file: file)
            next.vault.entries = vault.entries.mapValues { Data(Array($0)) }
            return next
        }

        func prepare(requestExtras: Bool, allowExtras: Bool) throws -> Device {
            var settings = try ClientSettings.defaults()
            settings.server = .init(idServer: "id.example.test", relayServer: "",
                                    publicKey: Data(1...32).base64EncodedString())
            settings.access = .init(input: true, clipboard: true, files: true, audio: true,
                                    autoClipboard: requestExtras, pairedAudio: requestExtras)
            try store.save(settings)
            var record = try HostRecord.create(for: settings)
            let secret = HostPassword.generate()
            try record.configure(mode: .unattended, secret: secret, confirmation: secret)
            record.options.input = true
            record.options.exchange = HostExchange(clipboard: true, files: true,
                                                   autoClipboard: allowExtras, unattendedAudio: allowExtras)
            try host.commit(record, settings: settings)
            return try Device(id: record.id, alias: file.deletingLastPathComponent().lastPathComponent)
        }

        func pair(to peer: Endpoint) throws {
            let settings = try store.load()
            let target = try #require(try DeviceBook(store: store, server: settings.server).list().first)
            let code = try ViewerPair(settings, id: target.id, secrets: vault).issue()
            let remote = try peer.store.load()
            var record = try #require(try peer.host.record(for: remote, interactive: false))
            record.trustedViewer = try ViewerPair.parse(code, for: record.id)
            try peer.host.commit(record, settings: remote)
        }

        func verify(to peer: Endpoint, automatic: Bool) throws {
            let settings = try store.load()
            let target = try #require(try DeviceBook(store: store, server: settings.server).list().first)
            let remote = try peer.store.load()
            let record = try #require(try peer.host.record(for: remote, interactive: false))
            let grant = try HostBootstrap(settings: remote, record: record)
            #expect(grant.route.id == target.id && grant.allowInput && grant.allowClipboard && grant.allowFiles)
            #expect(grant.allowAutoClipboard == automatic && grant.allowAudio == automatic)
            let key = try Curve25519.Signing.PublicKey(rawRepresentation: #require(record.activeTrustedViewer))
            for files in [false, true] {
                let request = try #require(try ViewerPair.shortcut(target, settings: settings, files: files, secrets: vault))
                #expect(request.trusted && request.files == files && request.control == !files && request.clipboard == !files)
                #expect(request.autoClipboard == (automatic && !files) && request.audio == (automatic && !files))
                let challenge = Data(SHA512.hash(data: Data(UUID().uuidString.utf8)))
                let signature = try ViewerPair.proof(challenge, for: request, alias: target.alias,
                                                     settings: settings, store: store, secrets: vault)
                let purpose = files ? "Nearwing/files/v1\0" : "Nearwing/desktop/v1\0"
                #expect(key.isValidSignature(signature, for: Data(purpose.utf8) + challenge))
            }
        }
    }

    @Test func originalFavoritesReopenInBothDirectionsWithIndependentGrants() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = Endpoint(file: root.appendingPathComponent("first/settings.json"))
        let second = Endpoint(file: root.appendingPathComponent("second/settings.json"))
        // Only the first → second direction opts into auto text and sound.
        let a = try first.prepare(requestExtras: true, allowExtras: false)
        let b = try second.prepare(requestExtras: false, allowExtras: true)
        let settings = try second.store.load()
        try DeviceBook(store: first.store, server: settings.server).add(b)
        try DeviceBook(store: second.store, server: settings.server).add(a)
        try first.pair(to: second)
        #expect(try ViewerPair.shortcut(a, settings: settings, secrets: second.vault) == nil)
        try second.pair(to: first)

        let left = first.reopened()
        let right = second.reopened()
        try left.verify(to: right, automatic: true)
        try right.verify(to: left, automatic: false)
        #expect(left.vault.interactiveReads == 0 && right.vault.interactiveReads == 0)
    }
}
