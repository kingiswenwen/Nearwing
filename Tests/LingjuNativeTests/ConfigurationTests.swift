import Foundation
import Testing
@testable import LingjuNative

private let first = ServerProfile(idServer: "id.example.test:32116",
                                  relayServer: "relay.example.test:32117",
                                  publicKey: Data(0..<32).base64EncodedString())
private let second = ServerProfile(idServer: "other.example.test", relayServer: "",
                                   publicKey: Data(1...32).base64EncodedString())

private func temporaryStores(_ run: (SettingsStore, SettingsStore) throws -> Void) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try run(SettingsStore(file: folder.appendingPathComponent("one/settings.json")),
            SettingsStore(file: folder.appendingPathComponent("two/settings.json")))
}

struct ConfigurationTests {
    @Test @MainActor func newUserIsOfflineAndCannotCreateASession() throws {
        let empty = try ClientSettings.defaults()
        #expect(empty.server == nil)
        #expect(empty.connection.strategy == .preferDirect)
        #expect(!empty.access.clipboard && !empty.access.files && !empty.access.input)
        #expect(throws: SettingsIssue.noServer) { try NativeSession(settings: empty) }
    }

    @Test func switchingClearingAndSeparatingUsers() throws {
        try temporaryStores { one, two in
            var settings = try one.load()
            settings.server = first
            settings.deviceName = "Office"
            settings.display.maxFPS = 60
            try one.save(settings)
            #expect(try one.load() == settings)
            #expect(try two.load().server == nil)
            var other = try two.load()
            other.server = second
            try two.save(other)
            settings.server = second
            try one.save(settings)
            #expect(try one.load().server == second)
            settings.server = nil
            try one.save(settings)
            #expect(try one.load().server == nil)
            #expect(try one.load().display.maxFPS == 60)
            #expect(try two.load().server == second)
            let attrs = try FileManager.default.attributesOfItem(atPath: one.file.path)
            #expect(attrs[.posixPermissions] as? Int == 0o600)
        }
    }

    @Test func shareDoesNotTransmitLocalPreferencesOrChangeSettingsBeforeSave() throws {
        try temporaryStores { one, two in
            var source = try one.load()
            source.deviceName = "private-device"
            source.access.input = true
            source.connection.proxy = .socks5
            source.connection.socks5 = "proxy.example.test:1080"
            source.server = first
            try one.save(source)
            let bytes = try source.shareServer()
            let text = String(decoding: bytes, as: UTF8.self)
            for field in ["private-device", "proxy.example.test", "access", "password", "deviceName"] {
                #expect(!text.contains(field))
            }
            var preview = try two.load()
            preview.server = try ServerProfile.preview(bytes)
            #expect(try two.load().server == nil)
            #expect(!preview.access.input && preview.connection.proxy == .direct)
            try two.save(preview)
            #expect(try two.load().server == first)
        }
    }

    @Test func rejectCorruptOrUntrustedSettingsWithoutOverwriting() throws {
        try temporaryStores { one, _ in
            var settings = try one.load()
            settings.server = first
            try one.save(settings)
            let original = try Data(contentsOf: one.file)
            settings.display.maxFPS = 0
            #expect(throws: SettingsIssue.self) { try one.save(settings) }
            #expect(try Data(contentsOf: one.file) == original)
            var json = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
            json["version"] = 999
            let future = try JSONSerialization.data(withJSONObject: json)
            try future.write(to: one.file)
            #expect(throws: SettingsIssue.self) { try one.load() }
            #expect(try Data(contentsOf: one.file) == future)
            #expect(throws: SettingsIssue.self) { try ServerProfile.preview(original) }
            #expect(throws: SettingsIssue.self) { try ServerProfile.preview(Data()) }
        }
    }

    @Test func validateEndpointsAndKey() throws {
        for endpoint in ["host.local:31310", "192.0.2.2", "[2001:db8::1]:32116", "2001:db8::2"] {
            var value = first
            value.idServer = endpoint
            try value.validate()
        }
        for invalid in ["", "host:0", "host:65536", "x:abc", "bad host", "host,other",
                        "https://example.test", "user:pass@host", "site/path", "999.1.1.1",
                        ".broken.test", "[::1]:-1", "foo\nbar", "localhost:01"] {
            var value = first
            value.idServer = invalid
            #expect(throws: SettingsIssue.self) { try value.validate() }
        }
        var value = first
        value.publicKey = Data(repeating: 1, count: 64).base64EncodedString()
        #expect(throws: SettingsIssue.self) { try value.validate() }
    }

    @Test func networkAndQualityAreConfigurableAndValidated() throws {
        var settings = try ClientSettings.defaults()
        settings.server = first
        settings.connection.strategy = .forceRelay
        settings.connection.proxy = .socks5
        #expect(throws: SettingsIssue.self) { try settings.validate() }
        settings.connection.socks5 = "localhost:1080"
        settings.display.codec = .h264
        settings.display.chroma444 = true
        #expect(throws: SettingsIssue.self) { try settings.validate() }
        settings.display.codec = .vp9
        try settings.validate()
    }

    @Test @MainActor func nativeAttemptUsesOnlyTheCurrentSnapshot() throws {
        var settings = try ClientSettings.defaults()
        settings.server = first
        let old = try NativeSession(settings: settings)
        settings.server = second
        settings.display.maxFPS = 47
        let current = try NativeSession(settings: settings)
        #expect(old.settings?.server == first)
        #expect(current.settings == settings)
        settings.server = nil
        #expect(throws: SettingsIssue.noServer) { try NativeSession(settings: settings) }
    }

    @Test func rejectsSecretFieldsAndUnsupportedVersions() throws {
        var settings = try ClientSettings.defaults()
        settings.server = first
        let data = try settings.shareServer()
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["password"] = "not-a-real-password"
        let extra = try JSONSerialization.data(withJSONObject: json)
        #expect(throws: SettingsIssue.format) { try ServerProfile.preview(extra) }
        json.removeValue(forKey: "password")
        json["version"] = 999
        let future = try JSONSerialization.data(withJSONObject: json)
        #expect(throws: SettingsIssue.version) { try ServerProfile.preview(future) }
    }
}

extension ConfigurationTests {
    @Test func classicRegistrationIsExplicitAndKeepsAnIndependentHostIdentity() throws {
        var strict = try ClientSettings.defaults()
        strict.server = first
        var custom = strict
        custom.server?.directoryProtocol = .rustDeskOSS
        custom.server?.relayVideoKbps = 900
        let share = try custom.shareServer()
        let profile = try ServerProfile.preview(share)
        #expect(profile == custom.server)
        #expect(try ServerExchange.decode(ServerExchange.code(custom)) == profile)
        #expect(try ClientSettings.parse(SettingsJSON.encode(custom)) == custom)
        #expect(try HostRecord.scope(for: custom) != HostRecord.scope(for: strict))
        #expect(SettingsDiff.describe(from: strict, to: custom).contains("注册方式"))
        #expect(SettingsDiff.describe(from: strict, to: custom).contains("900"))
        let record = try HostRecord.create(for: strict)
        #expect(throws: HostIssue.invalidIdentity) { try HostBootstrap(settings: custom, record: record) }
        let one = try HostRecord.create(for: custom)
        let boot = try HostBootstrap(settings: custom, record: one)
        #expect(boot.route.directoryProtocol == .rustDeskOSS)
        let framed = try boot.initialFrame(one)
        let raw = try #require(String(bytes: framed.dropFirst(4).dropLast(32), encoding: .utf8))
        #expect(raw.contains("rustDeskOSS") && boot.relayVideoKbps == 900)
        #expect(!String(decoding: try boot.route.initialFrame().dropFirst(4), as: UTF8.self).contains("relayVideoKbps"))
        let old = String(decoding: try strict.shareServer(), as: UTF8.self)
        #expect(!old.contains("directoryProtocol") && !old.contains("relayVideoKbps"))
        let wrong = String(decoding: share, as: UTF8.self).replacingOccurrences(of: "rustDeskOSS", with: "auto")
        #expect(throws: SettingsIssue.self) { try ServerProfile.preview(Data(wrong.utf8)) }
        let secret = HostPassword.generate()
        let id = try PeerIdentity(record: HostRecord.forDirectAccess(secret, confirm: secret))
        let target = try PeerEndpoint(.connect, address: "100.70.20.3", port: "5555", family: .ipv4, privateOnly: true)
        let direct = try ViewerRequest(peer: target, identity: id, settings: custom)
        #expect(direct.directoryProtocol == nil && direct.idServer.isEmpty && direct.relayServer.isEmpty)
        #expect(!String(decoding: try direct.initialFrame().dropFirst(4), as: UTF8.self).contains("rustDeskOSS"))
    }

    @Test func relayBitratePreservesDirectQualityAndLocalLowerLimits() throws {
        var config = try ClientSettings.defaults()
        config.server = first
        config.server?.relayVideoKbps = 900
        for (user, limit) in [(0, 900), (500, 500), (12000, 900)] {
            config.display.maxKbps = user
            #expect(config.displayForStream(direct: true).maxKbps == user)
            #expect(config.displayForStream(direct: false).maxKbps == limit)
        }
        config.server?.relayVideoKbps = nil
        #expect(config.displayForStream(direct: false).maxKbps == 12000)
        for invalid in [0, -1, Int(Int32.max) + 1] {
            config.server?.relayVideoKbps = invalid
            #expect(throws: SettingsIssue.badRate) { try config.validate() }
        }
    }
}


extension ConfigurationTests {
    @Test func comparisonSeparatesTheFivePortableServerFieldsWithoutLeakingTheKey() throws {
        var codes = Set([first.comparisonCode])
        for i in 0..<5 {
            var profile = first
            switch i {
            case 0: profile.directoryProtocol = .rustDeskOSS
            case 1: profile.relayVideoKbps = 900
            case 2: profile.idServer = second.idServer
            case 3: profile.relayServer = second.relayServer
            default: profile.publicKey = second.publicKey
            }
            #expect(profile.comparisonCode != "—")
            #expect(!profile.checkSummary.contains(profile.publicKey))
            #expect(codes.insert(profile.comparisonCode).inserted)
            if i != 4 { #expect(profile.fingerprint == first.fingerprint) }
        }
        var invalid = first
        invalid.publicKey = ""
        #expect(invalid.comparisonCode == "—")
    }

    @Test func identityFailureNamesActualRegistrationWithoutChangingTheRequest() throws {
        var profile = try ClientSettings.defaults()
        profile.server = first
        let device = try Device(id: "723516840", alias: "测试")
        for oss in [false, true] {
            profile.server?.directoryProtocol = oss ? .rustDeskOSS : nil
            let request = try ViewerRequest(device, profile)
            let summary = ConnectionProblemDescription(ViewerError.directoryIdentity,
                                                        registration: request.registrationDiagnostic)
            #expect(summary.action == .server)
            #expect(summary.detail.contains(oss ? "服务器签发" : "TCP"))
            #expect(!summary.detail.contains(first.publicKey) && !summary.detail.contains(device.id))
            let offline = ConnectionProblemDescription(ViewerError.offlineDevice,
                                                        registration: request.registrationDiagnostic)
            #expect(offline.detail == ViewerError.offlineDevice.localizedDescription)
            #expect(try String(decoding: request.initialFrame().dropFirst(4), as: UTF8.self)
                .contains("rustDeskOSS") == oss)
        }
    }
}
