import CryptoKit
import Darwin
import Foundation

enum SettingsIssue: Error, LocalizedError, Equatable {
    case noServer, invalidAddress(String), invalidKey, version, format, badFPS, badRate, badScreen
    case incompatibleCodec, proxyPort, invalidName, changedOnDisk

    var errorDescription: String? {
        switch self {
        case .noServer: "请先配置自己的 ID 服务器和公钥。"
        case .invalidAddress(let name): "\(name)地址无效。请填写域名或 IP，可附加端口。"
        case .invalidKey: "请填写服务器的 32 字节 Base64 公钥（id_ed25519.pub），不要填写私钥。"
        case .version: "配置版本不受支持。原文件未修改。"
        case .format: "配置内容或格式不正确。请检查文件类型和字段。"
        case .badFPS: "帧率上限应为 1 到 120 之间的整数。"
        case .badRate: "码率应为非负整数，0 表示自动。"
        case .badScreen: "显示器编号应为非负整数，0 表示自动。"
        case .incompatibleCodec: "4:4:4 需要搭配自动、VP9 或 AV1 编码。"
        case .proxyPort: "SOCKS5 需要填写主机和端口。请勿在此输入账户或密码。"
        case .invalidName: "设备名称不能包含控制字符，最长 80 个字符。"
        case .changedOnDisk: "配置已更新，请核对当前设置后再继续。"
        }
    }
}

private func validEndpoint(_ address: String, portRequired: Bool = false) -> Bool {
    func isIPv6(_ s: String) -> Bool {
        var value = in6_addr()
        return inet_pton(AF_INET6, s, &value) == 1
    }
    guard !address.isEmpty, address.utf8.count <= 260,
          address.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else { return false }

    var port: String?
    if address.first == "[" {
        guard let end = address.firstIndex(of: "]"),
              isIPv6(String(address[address.index(after: address.startIndex)..<end])) else { return false }
        let suffix = address[address.index(after: end)...]
        if !suffix.isEmpty {
            guard suffix.first == ":" else { return false }
            port = String(suffix.dropFirst())
        }
    } else if isIPv6(address) {
        return !portRequired
    } else {
        let pair = address.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let host = String(pair[0])
        guard !host.isEmpty, host.count <= 253 else { return false }
        if pair.count == 2 { port = String(pair[1]) }
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            var ip = in_addr()
            guard inet_pton(AF_INET, host, &ip) == 1 else { return false }
        } else {
            for label in host.split(separator: ".", omittingEmptySubsequences: false) {
                guard (1...63).contains(label.count), label.first != "-", label.last != "-",
                      label.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return false }
            }
        }
    }
    guard let port else { return !portRequired }
    guard let number = UInt16(port), number > 0 else { return false }
    return String(number) == port
}

struct ServerProfile: Codable, Equatable {
    var idServer: String
    var relayServer: String
    var publicKey: String
    // Absence preserves existing profiles' mandatory encrypted TCP registration.
    // OSS 1.1.16 uses UDP registration and directory-signed device identities.
    enum DirectoryProtocol: String, Codable, Sendable { case rustDeskOSS }
    var directoryProtocol: DirectoryProtocol? = nil
    // Optional deployment hint, in decimal kilobits per second. The user's
    // lower local cap takes precedence. Never affects a direct stream.
    var relayVideoKbps: Int? = nil
    var protocolName: String {
        directoryProtocol == .rustDeskOSS ? "RustDesk 开源版（UDP）" : "加密注册（TCP）"
    }

    // A visual comparison of the complete, portable configuration only.
    // Never used to authenticate a server or decide whether to change routes.
    var comparisonCode: String {
        guard (try? validate()) != nil, let data = try? SettingsJSON.encode(self) else { return "—" }
        let text = SHA256.hash(data: data).prefix(6).map { String(format: "%02X", $0) }.joined()
        return [text.prefix(4), text.dropFirst(4).prefix(4), text.suffix(4)].joined(separator: "-")
    }
    var registrationBadge: String { directoryProtocol == .rustDeskOSS ? "OSS UDP" : "加密 TCP" }
    var relayLimitLabel: String { relayVideoKbps.map { "\($0) kbps" } ?? "跟随本机" }
    var checkSummary: String {
        "\(protocolName) · 中转 \(relayLimitLabel) · 配置核对码 \(comparisonCode)"
    }

    func validate() throws {
        if let relayVideoKbps, !(1...Int(Int32.max)).contains(relayVideoKbps) {
            throw SettingsIssue.badRate
        }
        guard validEndpoint(idServer) else { throw SettingsIssue.invalidAddress("ID 服务器") }
        guard relayServer.isEmpty || validEndpoint(relayServer) else {
            throw SettingsIssue.invalidAddress("中转服务器")
        }
        guard let key = Data(base64Encoded: publicKey), key.count == 32,
              key.base64EncodedString() == publicKey, key.contains(where: { $0 != 0 }) else {
            throw SettingsIssue.invalidKey
        }
    }

    var fingerprint: String {
        guard let bytes = Data(base64Encoded: publicKey), bytes.count == 32 else { return "—" }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    fileprivate struct Share: Codable {
        let version: Int
        let server: ServerProfile
    }

    static func preview(_ data: Data) throws -> Self {
        let share = try SettingsJSON.decode(Share.self, data)
        try share.server.validate()
        return share.server
    }
}

struct ClientSettings: Codable, Equatable {
    enum Strategy: String, Codable, CaseIterable { case preferDirect, directOnly, forceRelay }
    enum Proxy: String, Codable, CaseIterable { case direct, system, socks5 }
    enum Quality: String, Codable, CaseIterable { case balanced, sharp, smooth, economy }
    enum Codec: String, Codable, CaseIterable { case automatic, h264, h265, vp8, vp9, av1 }
    enum Scale: String, Codable, CaseIterable { case fit, actual }
    enum LogLevel: String, Codable, CaseIterable { case error, warning, info, debug }

    struct Connection: Codable, Equatable {
        var strategy: Strategy
        var ipv6: Bool
        var reconnect: Bool
        var proxy: Proxy
        var socks5: String
    }
    struct Display: Codable, Equatable {
        var quality: Quality
        var codec: Codec
        var maxFPS: Int
        var maxKbps: Int
        var chroma444: Bool
        var scale: Scale
        var screen: Int
        // Keep missing keys absent when round-tripping an older profile.
        var h264LowLatency: Bool? = nil
        var prefersH264LowLatency: Bool { h264LowLatency ?? true }
        var autoHideBars: Bool? = nil
        var prefersHiddenBars: Bool { autoHideBars ?? true }
        var smoothPlayback: Bool? = nil
        var prefersSmoothPlayback: Bool { smoothPlayback ?? false }
    }
    struct Access: Codable, Equatable {
        var input: Bool
        var clipboard: Bool
        var files: Bool
        var audio: Bool
        // Missing keys in existing profiles confer no new permissions.
        var autoClipboard: Bool? = false
        var pairedAudio: Bool? = false
        var exchangesText: Bool { input && clipboard }
        var syncsText: Bool { exchangesText && autoClipboard == true }
        // Default request on a paired shortcut. A user can also request sound
        // for one visit in the desktop sheet, subject to the system audio switch.
        var playsPairedAudio: Bool { audio && pairedAudio == true }

        // Presets are shortcuts for editing the existing viewer switches. A
        // saved profile never grants anything based on a second mode field.
        enum Preset: Int, CaseIterable {
            case viewOnly, office, full

            var access: Access {
                Access(input: self != .viewOnly, clipboard: self != .viewOnly, files: self != .viewOnly,
                       audio: self == .full, autoClipboard: self == .full, pairedAudio: self == .full)
            }
        }

        var preset: Preset? {
            // Older files omit both optional permissions. Classify those as
            // off without writing a new value when the user visits this page.
            var normalized = self
            normalized.autoClipboard = autoClipboard ?? false
            normalized.pairedAudio = pairedAudio ?? false
            return Preset.allCases.first { $0.access == normalized }
        }
    }

    let version: Int
    var server: ServerProfile?
    var deviceName: String
    var connection: Connection
    var display: Display
    var access: Access
    var logLevel: LogLevel
    // Older profiles must still encode without the new field so that the
    // strict settings decoder can round-trip them without changing the file.
    private var updatePreference: Bool?
    var automaticUpdates: Bool {
        get { updatePreference ?? true }
        set { if newValue != automaticUpdates { updatePreference = newValue } }
    }

    private enum CodingKeys: String, CodingKey {
        case version, server, deviceName, connection, display, access, logLevel
        case updatePreference = "automaticUpdates"
    }

    static func defaults() throws -> Self {
        #if SWIFT_PACKAGE
        let resources = Bundle.module
        #else
        let resources = Bundle.main
        #endif
        guard let url = resources.url(forResource: "Defaults", withExtension: "json") else {
            throw SettingsIssue.format
        }
        let settings = try parse(Data(contentsOf: url))
        guard settings.server == nil else { throw SettingsIssue.format }
        return settings
    }

    static func parse(_ bytes: Data) throws -> Self {
        let settings = try SettingsJSON.decode(Self.self, bytes)
        try settings.validate()
        return settings
    }

    func validate() throws {
        guard version == SettingsJSON.version else { throw SettingsIssue.version }
        try server?.validate()
        guard deviceName.count <= 80, deviceName.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw SettingsIssue.invalidName
        }
        if connection.proxy == .socks5 || !connection.socks5.isEmpty {
            guard validEndpoint(connection.socks5, portRequired: true) else { throw SettingsIssue.proxyPort }
        }
        guard (1...120).contains(display.maxFPS) else { throw SettingsIssue.badFPS }
        guard (0...Int(Int32.max)).contains(display.maxKbps) else { throw SettingsIssue.badRate }
        guard (0...Int(Int32.max)).contains(display.screen) else { throw SettingsIssue.badScreen }
        if display.chroma444 && ![.automatic, .vp9, .av1].contains(display.codec) {
            throw SettingsIssue.incompatibleCodec
        }
    }

    func displayForStream(direct: Bool) -> Display {
        var value = display
        if !direct, let cap = server?.relayVideoKbps {
            value.maxKbps = value.maxKbps == 0 ? cap : min(value.maxKbps, cap)
        }
        return value
    }

    func shareServer() throws -> Data {
        guard let server else { throw SettingsIssue.noServer }
        try server.validate()
        return try SettingsJSON.encode(ServerProfile.Share(version: SettingsJSON.version, server: server))
    }
}

enum SettingsJSON {
    static let version = 1

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func decode<T: Codable>(_ type: T.Type, _ bytes: Data) throws -> T {
        guard bytes.count <= 64 * 1024,
              let object = try? JSONSerialization.jsonObject(with: bytes) as? NSDictionary else {
            throw SettingsIssue.format
        }
        guard object["version"] as? Int == version else { throw SettingsIssue.version }
        // Reject unexpected fields, including secrets in a share or a local settings file.
        guard let decoded = try? JSONDecoder().decode(type, from: bytes),
              let canonical = try JSONSerialization.jsonObject(with: encode(decoded)) as? NSDictionary,
              object.isEqual(canonical) else { throw SettingsIssue.format }
        return decoded
    }
}

struct SettingsStore {
    let file: URL

    static func local() throws -> Self {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: false)
        return SettingsStore(file: root.appendingPathComponent("Lingju/settings.json"))
    }

    func load() throws -> ClientSettings {
        guard FileManager.default.fileExists(atPath: file.path) else { return try .defaults() }
        return try .parse(Self.read(file))
    }

    static func read(_ url: URL) throws -> Data {
        // Drag-and-drop may point at a pipe, a link, or a file that changes as we read it.
        // Check and read the same descriptor, even if the directory entry is replaced.
        guard url.isFileURL else { throw SettingsIssue.format }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ELOOP { throw SettingsIssue.format }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        let limit = 64 * 1024
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_size >= 0, before.st_size <= limit else { throw SettingsIssue.format }
        let bytes = try handle.read(upToCount: Int(before.st_size) + 1) ?? Data()
        var after = stat()
        guard bytes.count == before.st_size, fstat(fd, &after) == 0,
              before.st_size == after.st_size, before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw SettingsIssue.changedOnDisk }
        return bytes
    }

    static func write(_ bytes: Data, to file: URL) throws {
        guard bytes.count <= 64 * 1024 else { throw SettingsIssue.format }
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temp = folder.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
        guard FileManager.default.createFile(atPath: temp.path, contents: bytes,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temp.path, file.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
