import CryptoKit
import Foundation

enum DeviceIssue: Error, LocalizedError, Equatable {
    case id, name, duplicate, stale, thisMac
    var errorDescription: String? {
        switch self {
        case .id: "请填写设备 ID。支持 6–16 位数字或以字母开头的自定义 ID，不接受 IP、端口或服务器地址。"
        case .name: "请填写不超过 60 字的设备名称。"
        case .duplicate: "该设备已收藏，可直接编辑名称。"
        case .stale: "设备记录已更改，请刷新后再试。"
        case .thisMac: "这是当前 Mac 的设备 ID。请填写另一台设备的 ID。"
        }
    }
}

struct Device: Codable, Equatable {
    let id: String
    let alias: String

    init(id: String, alias: String) throws {
        let compact = id.replacingOccurrences(of: " ", with: "")
        let name = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard compact.utf8.count <= 32,
              compact.wholeMatch(of: /(?:[0-9]{6,16}|[a-zA-Z][a-zA-Z0-9_-]{5,15})/) != nil else {
            throw DeviceIssue.id
        }
        guard !name.isEmpty, name.count <= 60,
              name.rangeOfCharacter(from: .controlCharacters) == nil else { throw DeviceIssue.name }
        self.id = compact
        self.alias = name
    }

    static func prettyID(_ value: String) -> String {
        guard value.count == 9, value.allSatisfy(\.isNumber) else { return value }
        return "\(value.prefix(3)) \(value.dropFirst(3).prefix(3)) \(value.suffix(3))"
    }

    func matches(_ query: String) -> Bool {
        let filter = query.trimmingCharacters(in: .whitespaces)
        return filter.isEmpty || alias.localizedCaseInsensitiveContains(filter)
            || id.localizedCaseInsensitiveContains(filter.replacingOccurrences(of: " ", with: ""))
    }
}

/// Bookmarks never convey authority. A changed trust root selects a different book.
struct DeviceBook {
    private struct Document: Codable {
        let version: Int
        let devices: [Device]
    }
    let file: URL
    private let profile: ServerProfile?

    init(store: SettingsStore, server: ServerProfile?) {
        profile = server
        let scope = server.map { profile in
            let identity = profile.idServer.lowercased() + "|" + profile.fingerprint
                + (profile.directoryProtocol.map { "|" + $0.rawValue } ?? "")
            return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        } ?? "local"
        file = store.file.deletingLastPathComponent().appendingPathComponent("devices-\(scope).json")
    }

    func list() throws -> [Device] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let doc = try SettingsJSON.decode(Document.self, SettingsStore.read(file))
        let valid = try doc.devices.map { try Device(id: $0.id, alias: $0.alias) }
        guard Set(valid.map { $0.id.lowercased() }).count == valid.count else {
            throw DeviceIssue.duplicate
        }
        return valid
    }

    func add(_ device: Device) throws { try replace(nil, with: device) }

    /// A copy requires an explicit confirmation in the destination profile.
    /// Keep both the local book and any existing aliases intact.
    func localCandidates(from store: SettingsStore) throws -> [Device] {
        guard let profile, try store.load().server == profile else { throw SettingsIssue.changedOnDisk }
        let existing = Set(try list().map { $0.id.lowercased() })
        return try DeviceBook(store: store, server: nil).list().filter {
            !existing.contains($0.id.lowercased())
        }
    }

    func importLocal(_ confirmed: [Device], from store: SettingsStore) throws {
        let previous = try list()
        guard !confirmed.isEmpty, try localCandidates(from: store) == confirmed, previous == (try list())
        else { throw DeviceIssue.stale }
        let bytes = try SettingsJSON.encode(Document(version: SettingsJSON.version, devices: previous + confirmed))
        guard try store.load().server == profile else { throw SettingsIssue.changedOnDisk }
        try SettingsStore.write(bytes, to: file)
    }

    func replace(_ prior: Device?, with next: Device?) throws {
        var all = try list()
        if let prior {
            guard let index = all.firstIndex(of: prior) else { throw DeviceIssue.stale }
            all.remove(at: index)
        }
        if let next {
            guard !all.contains(where: { $0.id.caseInsensitiveCompare(next.id) == .orderedSame }) else {
                throw DeviceIssue.duplicate
            }
            all.insert(next, at: 0)
        }
        let document = Document(version: SettingsJSON.version, devices: all)
        try SettingsStore.write(SettingsJSON.encode(document), to: file)
    }
}

/// Recent activity is per launch and per server. Nothing is appended to the
/// bookmarks file and a menu item never acts as an authorization token.
struct QuickAccess {
    private var server: ServerProfile?
    private var devices: [Device] = []
    private(set) var recent: [Device] = []
    // The menu is capped at five. Rows retain one time per saved ID until
    // that bookmark is removed, the profile changes or the app quits.
    private(set) var lastConnections: [String: Date] = [:]
    private(set) var lastDesktop: Device?
    var shortcuts: [Device] {
        guard server != nil else { return [] }
        return Array((recent + devices.filter { !recent.contains($0) }).prefix(10))
    }

    mutating func update(server: ServerProfile?, bookmarks: [Device]) {
        if self.server != server {
            recent.removeAll()
            lastConnections.removeAll()
            lastDesktop = nil
        } else if !lastConnections.isEmpty {
            let ids = Set(bookmarks.map(\.id))
            lastConnections = lastConnections.filter { ids.contains($0.key) }
        }
        self.server = server
        devices = bookmarks
        recent.removeAll { !devices.contains($0) }
        if let lastDesktop, !devices.contains(lastDesktop) { self.lastDesktop = nil }
    }

    mutating func connected(_ device: Device, server: ServerProfile, desktop: Bool = true, at date: Date = Date()) {
        guard self.server == server, devices.contains(device) else { return }
        lastConnections[device.id] = date
        if desktop { lastDesktop = device }
        recent.removeAll { $0 == device }
        recent.insert(device, at: 0)
        if recent.count > 5 { recent.removeLast() }
    }
}
