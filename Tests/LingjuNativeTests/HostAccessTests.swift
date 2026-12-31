import CryptoKit
import Foundation
import Testing

@testable import LingjuNative

final class MemorySecrets: HostSecrets {
    var entries: [String: Data] = [:]
    var reads = 0
    var locked = false
    var interactiveReads = 0
    func load(_ key: String, interactive: Bool) throws -> Data? {
        reads += 1
        if interactive { interactiveReads += 1 }
        if locked { throw HostIssue.keychainLocked }
        return entries[key]
    }
    func save(_ value: Data, key: String) throws { entries[key] = value }
    func remove(_ key: String) throws { entries.removeValue(forKey: key) }
}

// Like a keychain round trip, the saved bytes must outlive the caller's
// temporary Data without sharing its copy-on-write storage.
private final class DetachedSecrets: HostSecrets {
    var entries: [String: [UInt8]] = [:]
    var dropWrites = false
    func load(_ key: String, interactive: Bool) throws -> Data? {
        entries[key].map { Data($0) }
    }
    func save(_ value: Data, key: String) throws {
        if !dropWrites { entries[key] = Array(value) }
    }
    func remove(_ key: String) throws { entries[key] = nil }
}

struct HostAccessTests {
    private func profile() throws -> ClientSettings {
        var settings = try ClientSettings.defaults()
        settings.server = .init(
            idServer: "private.example.test:21116", relayServer: "",
            publicKey: Data(1...32).base64EncodedString())
        return settings
    }
    private func temporary(_ work: (HostStore, MemorySecrets) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let secrets = MemorySecrets()
        try work(
            HostStore(store: .init(file: folder.appendingPathComponent("settings.json")), secrets: secrets), secrets
        )
    }

    @Test func offlineDefaultsNeverContactKeychainOrEnableAnIncomingSession() throws {
        try temporary { store, secrets in
            let defaults = try HostOptions.defaults()
            #expect(defaults.mode == .ask && !defaults.resume && !defaults.input && !defaults.keepAwake)
            #expect(!defaults.allowsAutoClipboard && !defaults.allowsAudio && defaults.exchange?.requested != true)
            let settings = try ClientSettings.defaults()
            #expect(try store.restored(settings) == nil)
            #expect(try store.restored(profile()) == nil)
            #expect(secrets.reads == 0)
            #expect(!FileManager.default.fileExists(atPath: store.marker.path))
            #expect(throws: SettingsIssue.noServer) { try HostRecord.create(for: settings) }
        }
    }
    @Test func hostPermissionsAreSeparateAndAccessDataIsNeverShared() throws {
        var config = try profile()
        config.access.input = true
        config.access.files = true
        config.access.clipboard = true
        var record = try HostRecord.create(for: config)
        #expect(!record.options.input && record.verifier == nil)
        let password = HostPassword.generate()
        #expect(password.utf8.count >= 20)
        try record.configure(mode: .unattended, secret: password, confirmation: password)
        #expect(record.verifier?.count == 32)
        let old = record.verifier
        try record.configure(mode: .unattended, secret: password, confirmation: password)
        #expect(old != record.verifier)
        let setup = try HostBootstrap(settings: config, record: record)
        let json = try JSONEncoder().encode(setup)
        #expect(!String(decoding: json, as: UTF8.self).contains(password))
        #expect(!String(decoding: json, as: UTF8.self).contains(record.seed.base64EncodedString()))
        #expect(!String(decoding: try JSONEncoder().encode(config), as: UTF8.self).contains(record.id))
        let wire = try setup.initialFrame(record)
        #expect(wire.count == 4 + json.count + 64)
        #expect(!wire.contains(Data(password.utf8)))
        try record.configure(mode: .ask, secret: "", confirmation: "")
        #expect(record.verifier == nil)
        #expect(throws: HostIssue.invalidIdentity) { try setup.initialFrame(record) }
    }
    @Test func rejectShortMismatchedAndMissingSecrets() throws {
        var record = try HostRecord.create(for: profile())
        for (p, c) in [
            ("", ""), ("simple", "simple"), ("1234567890123456789", "different"),
            (String(repeating: "x", count: 23), String(repeating: "x", count: 23))
        ] {
            #expect(throws: HostIssue.self) {
                try record.configure(mode: .unattended, secret: p, confirmation: c)
            }
        }
        #expect(record.verifier == nil && record.options.mode == .ask)
    }
    @Test func restartNeedsAnExplicitBoundGrantAndBothStorageLayers() throws {
        try temporary { store, secrets in
            let config = try profile()
            var record = try HostRecord.create(for: config)
            try store.commit(record, settings: config)
            #expect(try store.restored(config) == nil)
            record.options.resume = true
            let pw = HostPassword.generate()
            try record.configure(mode: .unattended, secret: pw, confirmation: pw)
            try store.commit(record, settings: config)
            #expect(try store.restored(config)?.id == record.id)
            let saved = try Data(contentsOf: store.marker)
            #expect(!saved.contains(Data(pw.utf8)))
            #expect(!saved.contains(Data(record.seed.base64EncodedString().utf8)))
            #expect(!saved.contains(Data("private.example.test".utf8)))
            var second = config
            second.server?.publicKey = Data(2...33).base64EncodedString()
            #expect(try store.restored(second) == nil)
            #expect(throws: HostIssue.invalidIdentity) { try HostBootstrap(settings: second, record: record) }
            #expect(try store.record(for: second, interactive: false) == nil)
            try store.stop()
            #expect(try store.restored(config) == nil)
            try store.commit(record, settings: config)
            secrets.entries.removeAll()
            #expect(try store.restored(config) == nil)
            try store.reset(for: config)
            #expect(!FileManager.default.fileExists(atPath: store.marker.path))
        }
    }
}

extension HostAccessTests {
    @Test func pairedShortcutDistinguishesMissingAndLockedKeysAcrossLaunches() throws {
        try temporary { store, secrets in
            var settings = try profile()
            settings.access.input = true
            try store.store.save(settings)
            let device = try Device(id: "123456789", alias: "测试 Mac")
            let book = DeviceBook(store: store.store, server: settings.server)
            try book.add(device)
            #expect(try ViewerPair.shortcut(device, settings: settings, secrets: secrets) == nil)
            let pair = try ViewerPair(settings, id: device.id, secrets: secrets)
            _ = try pair.issue()
            let firstReads = secrets.interactiveReads
            let restored = try store.store.load()
            let target = try #require(try DeviceBook(store: store.store, server: restored.server).list().first)
            let request = try #require(try ViewerPair.shortcut(target, settings: restored, secrets: secrets))
            #expect(request.trusted && request.control && !request.files)
            var other = restored
            other.server?.idServer = "another.example.test:21116"
            #expect(try ViewerPair.shortcut(target, settings: other, secrets: secrets) == nil)
            secrets.locked = true
            #expect(throws: ViewerError.pairingUnavailable) {
                try ViewerPair.shortcut(target, settings: restored, secrets: secrets)
            }
            secrets.locked = false
            try pair.forget()
            #expect(try ViewerPair.shortcut(target, settings: restored, secrets: secrets) == nil)
            #expect(throws: ViewerError.pairingUnavailable) {
                try SessionRecovery.revalidate(request, alias: target.alias, snapshot: restored,
                                               store: store.store, secrets: secrets)
            }
            #expect(secrets.interactiveReads == firstReads && secrets.entries.isEmpty)
        }
    }

    @Test func upgradingAnOlderIdentityNeverOptsItInToNewServices() throws {
        for original in [4, 7] {
            for unattended in [true, false] {
                try temporary { store, secrets in
                    var config = try profile()
                    config.access.audio = true
                    if original == 4 { config.display.autoHideBars = nil }
                    var record = try HostRecord.create(for: config)
                    if unattended {
                        let password = HostPassword.generate()
                        try record.configure(mode: .unattended, secret: password, confirmation: password)
                    }
                    record.options.displayUUID = UUID().uuidString
                    record.options.input = true
                    record.options.resume = true
                    record.options.exchange =
                        original == 4 ? nil : HostExchange(clipboard: true, files: true, audio: nil,
                                                         autoClipboard: nil, unattendedAudio: nil)
                    if original == 7 { record.options.additionalDisplays = [UUID().uuidString] }
                    try store.commit(record, settings: config)
                    let data = try #require(secrets.entries[record.scope])
                    #expect(!String(decoding: data, as: UTF8.self).contains("\"audio\""))
                    let saved = try store.restored(config)
                    let restored = try #require(saved)
                    #expect(restored.generation == record.generation && restored.id == record.id)
                    #expect(restored.seed == record.seed && restored.verifier == record.verifier)
                    #expect(restored.options.displayIDs == record.options.displayIDs)
                    #expect(restored.options.allowsClipboard == (original == 7))
                    #expect(restored.options.allowsFiles == (original == 7))
                    let bootstrap = try HostBootstrap(settings: config, record: restored)
                    #expect(!bootstrap.allowAudio && !bootstrap.route.audio && !bootstrap.allowAutoClipboard)
                    #expect(try SettingsJSON.encode(restored) == data)
                }
            }
        }
    }

    @Test func changeToUnattendedRevokesAudioAndRejectsManuallyInsertedFlags() throws {
        let settings = try profile()
        var record = try HostRecord.create(for: settings)
        record.options.exchange = HostExchange(audio: true)
        let secret = HostPassword.generate()
        try record.configure(mode: .unattended, secret: secret, confirmation: secret)
        #expect(record.options.exchange?.audio == false)
        let setup = try HostBootstrap(settings: settings, record: record)
        #expect(!setup.allowAudio)
        record.options.exchange?.audio = true
        #expect(throws: HostIssue.invalidIdentity) { try HostBootstrap(settings: settings, record: record) }
    }

    @Test func unattendedAudioAndClipboardSyncRequireDistinctOwnerChoices() throws {
        let settings = try profile()
        var record = try HostRecord.create(for: settings)
        record.options.exchange = HostExchange(clipboard: true, autoClipboard: true, unattendedAudio: true)
        #expect(throws: HostIssue.invalidIdentity) { try HostBootstrap(settings: settings, record: record) }
        let secret = HostPassword.generate()
        try record.configure(mode: .unattended, secret: secret, confirmation: secret)
        #expect(throws: HostIssue.invalidIdentity) { try HostBootstrap(settings: settings, record: record) }
        record.options.input = true
        let boot = try HostBootstrap(settings: settings, record: record)
        #expect(boot.allowAudio && boot.allowAutoClipboard && boot.allowClipboard)
        record.options.exchange?.autoClipboard = false
        #expect(throws: HostIssue.invalidIdentity) { try boot.initialFrame(record) }
        record.options.exchange?.autoClipboard = true
        record.options.exchange?.clipboard = false
        #expect(throws: HostIssue.invalidIdentity) { try HostBootstrap(settings: settings, record: record) }
        try record.configure(mode: .ask, secret: "", confirmation: "")
        #expect(record.options.exchange?.unattendedAudio == false && !record.options.allowsAudio)
    }
}

extension HostAccessTests {
    @Test func firstPairCodeVerifiesAfterAnIndependentKeychainRead() throws {
        let settings = try profile()
        let id = "123456789"
        var keys = Set<Data>()
        for _ in 0..<4 {
            let vault = DetachedSecrets()
            let original = try ViewerPair(settings, id: id, secrets: vault).issue()
            let publicBytes = try ViewerPair.parse(original, for: id)
            let key = try Curve25519.Signing.PublicKey(rawRepresentation: publicBytes)
            let relaunched = try ViewerPair(settings, id: id, secrets: vault)
            let challenge = Data(1...64)
            let signature = try relaunched.proof(challenge)
            #expect(key.isValidSignature(signature, for: Data("Nearwing/desktop/v1\0".utf8) + challenge))
            #expect(try relaunched.issue() == original)
            keys.insert(publicBytes)
        }
        #expect(keys.count == 4)
    }

    @Test func pairCodeIsNotShownIfStorageDoesNotRetainTheKey() throws {
        let vault = DetachedSecrets()
        vault.dropWrites = true
        let pair = try ViewerPair(profile(), id: "123456789", secrets: vault)
        #expect(throws: ViewerError.pairingUnavailable) { try pair.issue() }
    }

    @Test func obsoleteFirstIssuePublicKeyCannotAuthorizeAnyDesktop() throws {
        let settings = try profile()
        var record = try HostRecord.create(for: settings)
        let secret = HostPassword.generate()
        try record.configure(mode: .unattended, secret: secret, confirmation: secret)
        // Public-only fixture captured from independent B51 synthetic issuers.
        let legacy = "O2onvM62pC1io6jQKm8Nc2UyFXcd4kOmOsBIoYtZ2ik="
        record.trustedViewer = Data(base64Encoded: legacy)
        let code = "NWPAIR1." + record.id + "." + legacy
        #expect(throws: HostIssue.invalidIdentity) { try ViewerPair.parse(code, for: record.id) }
        try temporary { store, _ in
            record.options.resume = true
            try store.commit(record, settings: settings)
            let old = try #require(try store.restored(settings))
            let boot = try HostBootstrap(settings: settings, record: old)
            #expect(boot.trustedViewer == nil && boot.unattended)
            _ = try boot.initialFrame(old)
        }
    }

    @Test func pairingRequiresOneLocalKeyAndBindsTheTarget() throws {
        let settings = try profile()
        let secrets = MemorySecrets()
        var host = try HostRecord.create(for: settings)
        let key = try ViewerPair(settings, id: host.id, secrets: secrets)
        #expect(try !key.exists())
        let code = try key.issue()
        let publicKey = try ViewerPair.parse(code, for: host.id)
        #expect(publicKey.count == 32)
        #expect(throws: HostIssue.invalidIdentity) { try ViewerPair.parse(code, for: host.id + "1") }
        #expect(try key.issue() == code)
        #expect(try !ViewerPair(settings, id: "1234567890", secrets: secrets).exists())
        let signature = try key.proof(Data(repeating: 17, count: 64))
        #expect(signature.count == 64)
        #expect(throws: ViewerError.protocolViolation) { try key.proof(Data(repeating: 17, count: 63)) }
        host.trustedViewer = publicKey
        #expect(throws: HostIssue.invalidIdentity) { try host.validate(settings) }
        let password = HostPassword.generate()
        try host.configure(mode: .unattended, secret: password, confirmation: password)
        #expect(host.trustedViewer == nil)
        host.trustedViewer = publicKey
        try host.validate(settings)
        try host.configure(mode: .ask, secret: "", confirmation: "")
        #expect(host.trustedViewer == nil)
        try key.forget()
        #expect(try !key.exists())
        #expect(throws: ViewerError.pairingUnavailable) { try key.proof(Data(repeating: 17, count: 64)) }
    }

    @Test func desktopProofIsSingleUseAndRequiresPairing() throws {
        var ordinary = ViewerGate(usePassword: true)
        try ordinary.accept(kind: 1, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try ordinary.accept(kind: 44, size: 64) }
        var paired = ViewerGate(usePassword: true, trusted: true)
        try paired.accept(kind: 1, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try paired.accept(kind: 9, size: 0) }
        try paired.accept(kind: 44, size: 64)
        #expect(throws: ViewerError.protocolViolation) { try paired.accept(kind: 44, size: 64) }
        try paired.accept(kind: 3, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try paired.accept(kind: 44, size: 64) }
    }
}
