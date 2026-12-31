import CryptoKit
import Foundation

/// Only public material is copied between Macs. The dedicated Ed25519 key
/// is separate from the incoming desktop identity and scoped to a bookmark.
struct ViewerPair {
    // B51 could export the same invalid public key for unrelated first-time
    // pairings. Never import it or pass it to a sharing worker after upgrade.
    static let obsoletePublicKey = Data(base64Encoded: "O2onvM62pC1io6jQKm8Nc2UyFXcd4kOmOsBIoYtZ2ik=")!
    private let account: String
    private let id: String
    private let secrets: any HostSecrets

    init(_ settings: ClientSettings, id: String, secrets: any HostSecrets = HostKeychain()) throws {
        let scope = try HostRecord.scope(for: settings)
        self.id = id
        self.secrets = secrets
        account = "viewer-v1-" + SHA256.hash(data: Data((scope + "|" + id).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    private func load(interactive: Bool) throws -> Curve25519.Signing.PrivateKey? {
        guard var data = try secrets.load(account, interactive: interactive) else { return nil }
        defer { data.resetBytes(in: 0..<data.count) }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: data)
        guard key.publicKey.rawRepresentation != Self.obsoletePublicKey else { throw ViewerError.pairingUnavailable }
        return key
    }
    private func shortcutKey() throws -> Curve25519.Signing.PrivateKey? {
        do { return try load(interactive: false) }
        catch { throw ViewerError.pairingUnavailable }
    }

    static func hasLocalRecord(_ settings: ClientSettings, id: String) throws -> Bool {
        let keychain = HostKeychain()
        let pair = try ViewerPair(settings, id: id, secrets: keychain)
        return try keychain.contains(pair.account)
    }

    func exists() throws -> Bool { try shortcutKey() != nil }

    // Only a missing key should open the ordinary connection dialog.
    // A locked or unreadable item must not silently change login methods.
    static func shortcut(_ device: Device, settings: ClientSettings, files: Bool = false,
                         secrets: any HostSecrets = HostKeychain()) throws -> ViewerRequest? {
        guard try ViewerPair(settings, id: device.id, secrets: secrets).exists() else { return nil }
        if files { return try ViewerRequest(device, settings, files: true, usePassword: true, trusted: true) }
        return try ViewerRequest.paired(device, settings: settings)
    }

    func forget() throws { try secrets.remove(account) }

    func issue() throws -> String {
        let existing = try load(interactive: true)
        let key = existing ?? Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation
        if existing == nil {
            // rawRepresentation may share CryptoKit's backing memory. Scrub
            // only an independent buffer, then verify the actual signing path.
            var bytes = key.rawRepresentation.withUnsafeBytes { Data($0) }
            defer { bytes.resetBytes(in: 0..<bytes.count) }
            try secrets.save(bytes, key: account)
        }
        guard let restored = try shortcutKey(), restored.publicKey.rawRepresentation == publicKey
        else { throw ViewerError.pairingUnavailable }
        return "NWPAIR1." + id + "." + publicKey.base64EncodedString()
    }

    static func parse(_ code: String, for id: String) throws -> Data {
        let fields = code.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0] == "NWPAIR1", fields[1] == id, fields[2].count == 44,
            let bytes = Data(base64Encoded: String(fields[2])), bytes.count == 32,
            bytes.contains(where: { $0 != 0 }), bytes != obsoletePublicKey, bytes.base64EncodedString() == fields[2]
        else { throw HostIssue.invalidIdentity }
        return bytes
    }

    static func fingerprint(_ key: Data) -> String {
        SHA256.hash(data: key).prefix(12).map { String(format: "%02X", $0) }.joined()
    }

    // Recheck the saved target when the challenge arrives, even if the
    // connection sheet was confirmed before the bookmark or server changed.
    static func proof(_ binding: Data, for request: ViewerRequest, alias: String,
                      settings: ClientSettings, store: SettingsStore,
                      secrets: any HostSecrets = HostKeychain()) throws -> Data {
        guard request.trusted, request.peer == nil, try store.load() == settings,
              let server = settings.server, request.idServer == server.idServer,
              request.publicKey == server.publicKey, request.directoryProtocol == server.directoryProtocol,
              request.relayServer == server.relayServer, !request.files || settings.access.files,
              try DeviceBook(store: store, server: server).list().contains(Device(id: request.id, alias: alias))
        else { throw DeviceIssue.stale }
        return try ViewerPair(settings, id: request.id, secrets: secrets).proof(binding, files: request.files)
    }

    func proof(_ binding: Data, files: Bool = false) throws -> Data {
        guard binding.count == 64 else { throw ViewerError.protocolViolation }
        guard let key = try shortcutKey() else { throw ViewerError.pairingUnavailable }
        let purpose = files ? "Nearwing/files/v1\0" : "Nearwing/desktop/v1\0"
        return try key.signature(for: Data(purpose.utf8) + binding)
    }
}
