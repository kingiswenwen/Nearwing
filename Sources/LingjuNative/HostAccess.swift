import CryptoKit
import Foundation
import LocalAuthentication
import Security

enum HostIssue: Error, LocalizedError, Equatable {
    case invalidIdentity, weakSecret, mismatch, keychain, keychainLocked, displayUnavailable, noScreenAccess
    case noInputAccess, cancelled, interrupted, collision, refused, unsupported, busy, noFrames, anotherHost

    var errorDescription: String? {
        switch self {
        case .invalidIdentity: "被控身份与当前配置不匹配。请重新确认本机被控设置。"
        case .weakSecret: "请使用 16–128 位独立访问密码，至少包含 8 种不同字符，或使用随机生成的密码。"
        case .mismatch: "两次填写的远程访问密码不一致。"
        case .keychainLocked: "钥匙串暂不可用。解锁后才能核对原授权，当前未接收连接。"
        case .keychain: "无法访问本机钥匙串。请解锁后在「允许访问此 Mac」中重试。"
        case .displayUnavailable: "所选显示器不可用。请重新选择共享的屏幕。"
        case .noScreenAccess: "需要屏幕录制权限。请在系统设置中允许\(Identity.chinese)录制屏幕，再重新打开应用。"
        case .noInputAccess: "需要系统允许键鼠操作。也可关闭键鼠，仅共享画面。"
        case .cancelled: "已取消本机验证。"
        case .interrupted: "被控连接已停止，请检查设置后重试。"
        case .collision: "这个设备 ID 已被占用。请重置本机被控身份后再试。"
        case .refused: "服务器未允许注册此设备。请核对服务器配置。"
        case .unsupported: "当前需要支持 H.264 或 H.265 的控制端。"
        case .busy: "本机正在处理另一个请求。"
        case .anotherHost: "另一份\(Identity.chinese)已在管理本机被控。请先在原窗口停止被控或退出，再试一次。"
        case .noFrames: "无法获取共享屏幕的画面，连接已结束。"
        }
    }
}

enum HostMode: String, Codable, Sendable { case ask, unattended, files }

struct HostExchange: Codable, Equatable, Sendable {
    var clipboard = false
    var files = false
    // Missing fields in older identities confer no additional access.
    var audio: Bool? = false
    var autoClipboard: Bool? = false
    var unattendedAudio: Bool? = false
    var requested: Bool { clipboard || files || audio == true || autoClipboard == true || unattendedAudio == true }
}

struct HostOptions: Codable, Equatable, Sendable {
    var version = 1
    var mode: HostMode = .ask
    var input = false
    var resume = false
    var keepAwake = false
    var resolution: HostResolution = .automatic
    var displayUUID: String?
    var additionalDisplays: [String]?
    // Optional so records written by 0.4.0 decode without new privileges.
    var exchange: HostExchange? = HostExchange()
    var allowsDesktop: Bool { mode != .files }
    var allowsClipboard: Bool { allowsDesktop && input && exchange?.clipboard == true }
    var allowsAutoClipboard: Bool { allowsClipboard && exchange?.autoClipboard == true }
    var allowsAudio: Bool {
        switch mode {
        case .ask: exchange?.audio == true
        case .unattended: exchange?.unattendedAudio == true
        case .files: false
        }
    }
    var allowsFiles: Bool { exchange?.files == true }

    static func defaults() throws -> Self {
        #if SWIFT_PACKAGE
            let bundle = Bundle.module
        #else
            let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: "HostDefaults", withExtension: "json") else {
            throw SettingsIssue.format
        }
        let options = try SettingsJSON.decode(Self.self, Data(contentsOf: url))
        guard options == Self() else { throw SettingsIssue.format }
        return options
    }
}

enum HostPassword {
    static func generate() -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789")
        var result = ""
        repeat {
            result = String((0..<24).compactMap { _ in alphabet.randomElement() })
        } while Set(result).count < 8
        return result
    }
    static func check(_ value: String, confirmation: String) throws {
        guard value.utf8.elementsEqual(confirmation.utf8) else { throw HostIssue.mismatch }
        guard (16...128).contains(value.count), value.utf8.count <= 512, Set(value).count >= 8,
            !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
            value.trimmingCharacters(in: .whitespaces) == value
        else { throw HostIssue.weakSecret }
    }
}

/// Stored only as a user-local Keychain item, outside normal preferences and exports.
struct HostRecord: Codable, Sendable {
    let version: Int
    let scope, id, uuid: String
    let seed: Data
    var salt: String
    var verifier: Data?
    var options: HostOptions
    var generation: UUID
    var trustedViewer: Data?
    // Keep the old record readable for local replacement or revocation.
    // Only the effective key may reach a live or restored session.
    var needsPairingRepair: Bool { trustedViewer == ViewerPair.obsoletePublicKey }
    var activeTrustedViewer: Data? { needsPairingRepair ? nil : trustedViewer }

    static func scope(for settings: ClientSettings) throws -> String {
        try settings.validate()
        guard let server = settings.server else { throw SettingsIssue.noServer }
        let key = server.idServer.lowercased() + "|" + server.fingerprint
            + (server.directoryProtocol.map { "|" + $0.rawValue } ?? "")
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func create(for settings: ClientSettings, options: HostOptions? = nil) throws -> Self {
        Self(
            version: 1, scope: try scope(for: settings),
            id: String(Int.random(in: 100_000_000...999_999_999)), uuid: UUID().uuidString,
            seed: Curve25519.Signing.PrivateKey().rawRepresentation, salt: UUID().uuidString,
            verifier: nil, options: try options ?? HostOptions.defaults(), generation: UUID())
    }

    func validate(_ settings: ClientSettings, direct: Bool = false) throws {
        try options.validateDisplays()
        let expected = direct ? PeerIdentity.scope : try Self.scope(for: settings)
        if direct {
            let attended = options.exchange?.requested == true
            guard options.mode == (attended ? .ask : .unattended), !options.resume, !options.keepAwake,
                options.exchange?.clipboard != true || options.input,
                options.exchange?.unattendedAudio != true,
                options.additionalDisplays?.isEmpty != false else { throw HostIssue.invalidIdentity }
        }
        if let trustedViewer {
            guard !direct, options.mode == .unattended, trustedViewer.count == 32,
                trustedViewer.contains(where: { $0 != 0 }) else { throw HostIssue.invalidIdentity }
        }
        guard version == 1, options.version == 1, scope == expected,
            seed.count == 32, seed.contains(where: { $0 != 0 }),
            UUID(uuidString: uuid) != nil, UUID(uuidString: salt) != nil,
            id.utf8.count == 9, id.utf8.allSatisfy({ (48...57).contains($0) }),
            (direct || options.mode == .unattended) ? verifier?.count == 32 : verifier == nil,
            options.mode == .ask || options.exchange?.audio != true,
            options.mode == .unattended || options.exchange?.unattendedAudio != true,
            options.exchange?.autoClipboard != true || options.allowsClipboard,
            options.allowsDesktop
                || (options.allowsFiles && !options.input && options.exchange?.clipboard != true
                    && options.displayUUID == nil),
            options.displayUUID.map({ UUID(uuidString: $0) != nil }) ?? true
        else { throw HostIssue.invalidIdentity }
    }

    mutating func configure(mode: HostMode, secret: String, confirmation: String) throws {
        if mode == .unattended {
            if secret.isEmpty && confirmation.isEmpty && options.mode == .unattended && verifier?.count == 32 {
                return
            }
            try HostPassword.check(secret, confirmation: confirmation)
            let next = UUID().uuidString
            // RustDesk password challenge format. Only the per-device salted
            // verifier is retained. Never use a macOS account password here.
            var hasher = SHA256()
            hasher.update(data: Data(secret.utf8))
            hasher.update(data: Data(next.utf8))
            verifier = Data(hasher.finalize())
            salt = next
        } else {
            verifier = nil
            salt = UUID().uuidString
        }
        trustedViewer = nil
        if mode != .ask { options.exchange?.audio = false }
        if mode != .unattended { options.exchange?.unattendedAudio = false }
        if mode == .files { options.exchange?.autoClipboard = false }
        options.mode = mode
        generation = UUID()
    }
}

struct HostBootstrap: Encodable, Sendable {
    let route: ViewerRequest
    let trustedViewer: [UInt8]?
    // This is local flow control, never part of a remote login or a peer invitation.
    let relayVideoKbps: Int?
    let uuid, salt: String
    let unattended, allowDesktop, allowInput, allowClipboard, allowAutoClipboard, allowFiles, allowAudio: Bool

    init(settings: ClientSettings, record: HostRecord, listener: PeerEndpoint? = nil) throws {
        try record.validate(settings, direct: listener != nil)
        if let listener {
            guard listener.role == .listen else { throw PeerIssue.address }
            route = try ViewerRequest(peer: listener, identity: PeerIdentity(record: record), settings: settings, exchange: record.options.exchange ?? HostExchange())
        } else {
            let device = try Device(id: record.id, alias: "本机")
            route = try ViewerRequest(device, settings)
        }
        relayVideoKbps = listener == nil && record.options.allowsDesktop && settings.server?.relayVideoKbps != nil
            ? settings.displayForStream(direct: false).maxKbps : nil
        trustedViewer = record.activeTrustedViewer.map(Array.init)
        uuid = record.uuid
        salt = record.salt
        unattended = record.options.mode == .unattended
        allowDesktop = record.options.allowsDesktop
        allowInput = record.options.input
        allowClipboard = record.options.allowsClipboard
        allowAutoClipboard = record.options.allowsAutoClipboard
        allowFiles = record.options.allowsFiles
        allowAudio = record.options.allowsAudio
    }

    func initialFrame(_ record: HostRecord) throws -> Data {
        guard trustedViewer == record.activeTrustedViewer.map(Array.init), record.id == route.id, record.seed.count == 32, uuid == record.uuid, salt == record.salt,
            record.options.allowsClipboard == allowClipboard, record.options.allowsFiles == allowFiles,
            record.options.allowsAutoClipboard == allowAutoClipboard,
            record.options.allowsAudio == allowAudio,
            record.options.allowsDesktop == allowDesktop, record.options.input == allowInput,
            unattended == (record.options.mode == .unattended),
            (route.peer != nil || unattended) ? record.verifier?.count == 32 : record.verifier == nil
        else { throw HostIssue.invalidIdentity }
        if route.peer != nil, try PeerIdentity(record: record).key != route.publicKey { throw HostIssue.invalidIdentity }
        let json = try JSONEncoder().encode(self)
        guard (1...8192).contains(json.count) else { throw ViewerError.protocolViolation }
        var n = UInt32(json.count).bigEndian
        var message = Data(capacity: 4 + json.count + 64)
        withUnsafeBytes(of: &n) { message.append(contentsOf: $0) }
        message.append(json)
        message.append(record.seed)
        if let verifier = record.verifier { message.append(verifier) }
        return message
    }
}

protocol HostSecrets {
    func load(_ key: String, interactive: Bool) throws -> Data?
    func save(_ value: Data, key: String) throws
    func remove(_ key: String) throws
}

struct HostKeychain: HostSecrets {
    private func query(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Lingju.macOS.desktop-sharing.v1",
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: false
        ]
    }

    // A list row needs only the existence of the item. Never return the
    // secret, request authentication or accept this as proof of peer trust.
    func contains(_ key: String) throws -> Bool {
        var request = query(key)
        let context = LAContext()
        context.interactionNotAllowed = true
        request[kSecUseAuthenticationContext as String] = context
        switch SecItemCopyMatching(request as CFDictionary, nil) {
        case errSecSuccess: return true
        case errSecItemNotFound: return false
        default: throw HostIssue.keychain
        }
    }

    func load(_ key: String, interactive: Bool) throws -> Data? {
        var query = query(key)
        let context = LAContext()
        context.interactionNotAllowed = !interactive
        query[kSecUseAuthenticationContext as String] = context
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        if !interactive && status == errSecInteractionNotAllowed { throw HostIssue.keychainLocked }
        guard status == errSecSuccess, let data = result as? Data else { throw HostIssue.keychain }
        return data
    }

    func save(_ value: Data, key: String) throws {
        var all = query(key)
        all[kSecAttrLabel as String] = key.hasPrefix("viewer-v1-") ? "\(Identity.name) · 控制端配对" : "\(Identity.name) · 此 Mac 的被控身份"
        all[kSecValueData as String] = value
        all[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(all as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let changes = [kSecValueData as String: value]
            guard SecItemUpdate(query(key) as CFDictionary, changes as CFDictionary) == errSecSuccess else {
                throw HostIssue.keychain
            }
        } else if status != errSecSuccess {
            throw HostIssue.keychain
        }
    }

    func remove(_ key: String) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw HostIssue.keychain }
    }
}

/// Resume requires the owner's Keychain grant plus a non-secret local marker.
/// Reading an empty profile must never trigger a system authentication prompt.
struct HostStore {
    private struct Marker: Codable {
        let version: Int
        let profile: String
        let generation: UUID
    }
    let store: SettingsStore
    let secrets: any HostSecrets

    var marker: URL { store.resumeMarker }

    private func fingerprint(_ settings: ClientSettings) throws -> String {
        SHA256.hash(data: try SettingsJSON.encode(settings)).map { String(format: "%02x", $0) }.joined()
    }

    func record(for settings: ClientSettings, interactive: Bool) throws -> HostRecord? {
        let scope = try HostRecord.scope(for: settings)
        guard var data = try secrets.load(scope, interactive: interactive) else { return nil }
        defer { data.resetBytes(in: 0..<data.count) }
        let record = try SettingsJSON.decode(HostRecord.self, data)
        try record.validate(settings)
        return record
    }

    func restoreGeneration(_ settings: ClientSettings) throws -> UUID? {
        guard settings.server != nil, FileManager.default.fileExists(atPath: marker.path) else { return nil }
        let intent = try SettingsJSON.decode(Marker.self, SettingsStore.read(marker))
        guard intent.version == 1, intent.profile == (try fingerprint(settings)) else { return nil }
        return intent.generation
    }

    func restored(_ settings: ClientSettings) throws -> HostRecord? {
        guard let generation = try restoreGeneration(settings),
            let record = try record(for: settings, interactive: false), record.options.resume,
            record.generation == generation
        else { return nil }
        return record
    }

    func commit(_ record: HostRecord, settings: ClientSettings) throws {
        try record.validate(settings)
        try stop()
        var data = try SettingsJSON.encode(record)
        defer { data.resetBytes(in: 0..<data.count) }
        try secrets.save(data, key: record.scope)
        if record.options.resume {
            let intent = Marker(version: 1, profile: try fingerprint(settings), generation: record.generation)
            try SettingsStore.write(SettingsJSON.encode(intent), to: marker)
        }
    }

    // A stale helper or a delayed authentication result cannot revoke the
    // newer owner's restart choice. Explicit reset still clears the marker.
    func stop(ifCurrent generation: UUID? = nil) throws {
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        if let generation {
            let value = try SettingsJSON.decode(Marker.self, SettingsStore.read(marker))
            guard value.generation == generation else { return }
        }
        try FileManager.default.removeItem(at: marker)
    }

    func reset(for settings: ClientSettings) throws {
        try stop()
        try secrets.remove(HostRecord.scope(for: settings))
    }
}
