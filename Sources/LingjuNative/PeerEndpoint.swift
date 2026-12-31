import CLingju
import CryptoKit
import Darwin
import Foundation

enum PeerFamily: String, Codable, CaseIterable, Sendable {
    case ipv6, ipv4
    var label: String { self == .ipv6 ? "IPv6" : "IPv4" }
    var socketFamily: Int32 { self == .ipv6 ? AF_INET6 : AF_INET }
}

enum PeerIssue: Error, LocalizedError, Equatable {
    case address, family, port, pin, pinVersion, invitation, local, listen, proxy, codec, policy, expired, privateScope, changedInterface

    var errorDescription: String? {
        switch self {
        case .address: "请填写对方 Mac 的域名或 IP 地址，端口号填在「连接端口」。"
        case .family: "所填地址与选择的地址类型不符，或无法用于直连。请核对 IP 地址和 IPv4、IPv6 选项。"
        case .port: "请检查连接端口。允许连接本机时填 1024–65535，连接另一台 Mac 时填 1–65535。"
        case .invitation: "请复制被控 Mac 的完整私网连接信息。也可以分别填写地址、端口和校验码。"
        case .pin: "请从对方 Mac 的按地址连接窗口复制「本次校验码」。不要在这里填写密码。"
        case .pinVersion: "校验码版本不兼容。请核对两台 Mac 上的\(Identity.chinese)版本。"
        case .privateScope: "当前仅接受局域网或虚拟网络内的地址。请核对对方地址和所选网络。"
        case .changedInterface: "所选网卡或地址已失效，本次直连已停止。请重新连接网络并刷新本机地址。"
        case .local: "没有找到可用的本机地址，请检查当前网络和地址类型。"
        case .listen: "无法开启直连。请刷新本机地址，并检查端口是否被其他程序占用。"
        case .proxy: "直连不使用应用代理。请先检查「连接与网络」中的代理设置。"
        case .codec: "直连桌面需要自动、H.264 或 H.265 编码，请关闭 4:4:4 后再试。"
        case .policy: "当前连接偏好不允许此路径。请核对「仅中转」和 IPv6 选项。"
        case .expired: "本次直连验证已结束，对方无法再使用本次校验码连接。"
        }
    }
}

/// Only public material crosses between the two owners. The code identifies
/// one local enablement and is never obtained from the socket being checked.
struct PeerIdentity: Equatable, Sendable {
    let id: String
    let key: String
    var code: String { "NW1.\(id).\(key)" }

    init(record: HostRecord) throws {
        guard record.scope == Self.scope else { throw PeerIssue.pin }
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: record.seed)
        id = record.id
        key = privateKey.publicKey.rawRepresentation.base64EncodedString()
    }

    init(code: String) throws {
        guard code.utf8.count <= 72 else { throw PeerIssue.pin }
        let parts = code.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].hasPrefix("NW"), parts[0].count > 2,
            parts[0].dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) }), parts[1].utf8.count == 9,
            parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
            let data = Data(base64Encoded: String(parts[2])), data.count == 32,
            data.contains(where: { $0 != 0 }), data.base64EncodedString() == parts[2]
        else { throw PeerIssue.pin }
        guard parts[0] == "NW1" else { throw PeerIssue.pinVersion }
        id = String(parts[1])
        key = String(parts[2])
    }

    static let scope = "nearwing.direct.temporary.v1"
}

struct PeerEndpoint: Encodable, Equatable, Sendable {
    enum Role: String, Encodable, Sendable { case listen, connect }
    let role: Role
    let address: String
    let port: UInt16
    // Encoded as the existing per-route ipv6 field. It is exclusive here.
    let family: PeerFamily
    let privateOnly: Bool
    // Local selection used to revoke listening after a network change.
    // A peer never needs the interface name.
    let interfaceName: String?
    var routeLabel: String { privateOnly ? "私网" : "地址直连" }
    enum CodingKeys: String, CodingKey { case role, address, port, privateOnly }

    init(
        _ role: Role, address: String, port: String, family: PeerFamily,
        privateOnly: Bool = false, interfaceName: String? = nil
    ) throws {
        guard let n = UInt16(port), String(n) == port, n > 0,
            role != .listen || n >= 1024
        else { throw PeerIssue.port }
        self.role = role
        self.port = n
        self.family = family
        let normalized = try Self.normalize(address, role: role, family: family)
        if privateOnly {
            // Resolve hostnames only inside the transport. It filters every
            // answer independently before connecting, including split DNS.
            let literal = normalized.contains(":") || normalized.allSatisfy { $0.isNumber || $0 == "." }
            guard (!literal && role == .connect && normalized != "localhost")
                || Interface(name: "", address: normalized).scope != nil
            else { throw PeerIssue.privateScope }
        }
        self.address = normalized
        self.privateOnly = privateOnly
        self.interfaceName = interfaceName
    }

    func isPresent(in rows: [Interface]) -> Bool {
        guard let interfaceName else { return true }
        return rows.contains { $0.name == interfaceName && $0.address == address && (!privateOnly || $0.scope != nil) }
    }

    private static func normalize(_ address: String, role: Role, family: PeerFamily) throws -> String {
        var text = address
        let bracketed = text.hasPrefix("[") && text.hasSuffix("]")
        if bracketed { text = String(text.dropFirst().dropLast()) }
        guard !text.isEmpty, text.utf8.count <= 253, !text.contains("%"),
            text.utf8.allSatisfy({ $0 > 32 && $0 < 127 })
        else { throw PeerIssue.address }
        var v6 = in6_addr()
        var v4 = in_addr()
        if inet_pton(AF_INET6, text, &v6) == 1 {
            let b = withUnsafeBytes(of: &v6) { Array($0) }
            let loopback = b.prefix(15).allSatisfy { $0 == 0 } && b.last == 1
            guard family == .ipv6, loopback || b[0] & 0xe0 == 0x20 || b[0] & 0xfe == 0xfc,
                !b.starts(with: [0x20, 1, 0x0d, 0xb8]), !b.starts(with: [0x20, 1, 0, 2, 0, 0])
            else { throw PeerIssue.family }
        } else if inet_pton(AF_INET, text, &v4) == 1 {
            let b = withUnsafeBytes(of: &v4) { Array($0) }
            guard !bracketed, family == .ipv4, (1...223).contains(b[0]),
                !(b[0] == 198 && (18...19).contains(b[1])), !b.starts(with: [169, 254]),
                !b.starts(with: [192, 0, 2]), !b.starts(with: [198, 51, 100]), !b.starts(with: [203, 0, 113])
            else { throw PeerIssue.family }
        } else {
            guard role == .connect, !bracketed, !text.contains(":"),
                !text.allSatisfy({ $0.isNumber || $0 == "." })
            else { throw PeerIssue.address }
            for part in text.split(separator: ".", omittingEmptySubsequences: false) {
                guard (1...63).contains(part.utf8.count), part.first != "-", part.last != "-",
                    part.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" })
                else { throw PeerIssue.address }
            }
        }
        return text.lowercased()
    }

    func check(_ settings: ClientSettings) throws {
        try settings.validate()
        guard settings.connection.proxy == .direct else { throw PeerIssue.proxy }
        guard settings.connection.strategy != .forceRelay, family != .ipv6 || settings.connection.ipv6 else {
            throw PeerIssue.policy
        }
        guard !settings.display.chroma444, [.automatic, .h264, .h265].contains(settings.display.codec)
        else { throw PeerIssue.codec }
    }

    struct Interface: Equatable {
        let name, address: String
        var temporary = false
        var virtual = false
        var publicIPv6: Bool {
            address.contains(":") && (address.hasPrefix("2") || address.hasPrefix("3"))
        }
        // Scope is a property of this interface address. Never infer a
        // provider's NAT, a public WAN address or a working port mapping.
        enum Scope: String {
            case privateV4 = "内网"
            case sharedV4 = "共享地址"
            case localV6 = "本地 IPv6"
            var hint: String {
                switch self {
                case .privateV4: "这是内网 IPv4。仅填写域名无法从外网连接，请确认外网能访问这台 Mac 的端口。"
                case .sharedV4: "这是共享 IPv4 地址，外网无法直接访问。可尝试让两台 Mac 加入同一虚拟网络。"
                case .localV6: "这是本地 IPv6 地址，外网直连需要双方都能使用公网 IPv6。"
                }
            }
        }
        var scope: Scope? {
            var v4 = in_addr()
            if inet_pton(AF_INET, address, &v4) == 1 {
                let pair = UInt32(bigEndian: v4.s_addr) >> 16
                switch pair {
                case 0x0a00...0x0aff, 0xac10...0xac1f, 0xc0a8: return .privateV4
                case 0x6440...0x647f: return .sharedV4
                default: return nil
                }
            }
            var v6 = in6_addr()
            if inet_pton(AF_INET6, address, &v6) == 1,
                withUnsafeBytes(of: &v6, { $0[0] & 0xfe == 0xfc })
            {
                return .localV6
            }
            return nil
        }
        var title: String {
            let label = scope.map { " · " + $0.rawValue } ?? ""
            return name + (virtual ? " · 虚拟网卡" : "") + label + (temporary ? " · 临时" : "") + "   " + address
        }
        var rank: Int { (publicIPv6 ? 0 : 4) + (temporary ? 2 : 0) + (name.hasPrefix("en") ? 0 : 1) }
    }

    static func candidate(
        name: String, address: String, flags: UInt32, family: PeerFamily, kind: Int32
    ) -> Interface? {
        guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_LOOPBACK) == 0, kind > 0,
            let ip = try? normalize(address, role: .listen, family: family),
            ip != "::1", !ip.hasPrefix("127.")
        else { return nil }
        // A point-to-point device can be a usable VPN. The label is a hint,
        // never a trust decision or a claim about the underlying path.
        let virtual = flags & UInt32(IFF_POINTOPOINT) != 0
            || ["utun", "tun", "tap", "wg", "zt", "feth"].contains { name.hasPrefix($0) }
        return Interface(name: name, address: ip, temporary: kind == 2, virtual: virtual)
    }

    static func interfaces(_ family: PeerFamily) -> [Interface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(first) }
        var values = [Interface]()
        var item: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = item {
            let info = pointer.pointee
            item = info.ifa_next
            guard let addr = info.ifa_addr, Int32(addr.pointee.sa_family) == family.socketFamily
            else { continue }
            let name = String(cString: info.ifa_name)
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard
                getnameinfo(
                    addr, socklen_t(addr.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0,
                    NI_NUMERICHOST) == 0
            else { continue }
            let address = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            let kind = family == .ipv6 ? lj_ipv6_address_kind(info.ifa_name, addr) : 1
            // A failed lifetime lookup cannot establish that the address is
            // ready or stable enough to offer as the DDNS destination.
            guard let row = candidate(
                name: name, address: address, flags: info.ifa_flags, family: family, kind: kind
            ) else { continue }
            if !values.contains(row) { values.append(row) }
        }
        return values.sorted { ($0.rank, $0.name, $0.address) < ($1.rank, $1.name, $1.address) }
    }
}

extension HostRecord {
    static func forDirectAccess(
        _ secret: String, confirm: String, input: Bool = false, display: String? = nil,
        resolution: HostResolution = .automatic, exchange: HostExchange = HostExchange()
    ) throws -> HostRecord {
        var options = HostOptions()
        options.input = input
        options.displayUUID = display
        options.resolution = resolution
        var value = HostRecord(
            version: 1, scope: PeerIdentity.scope, id: String(Int.random(in: 100_000_000...999_999_999)),
            uuid: UUID().uuidString, seed: Curve25519.Signing.PrivateKey().rawRepresentation,
            salt: UUID().uuidString, verifier: nil, options: options, generation: UUID())
        try value.configure(mode: .unattended, secret: secret, confirmation: confirm)
        if exchange.requested {
            guard !exchange.clipboard || input else { throw HostIssue.invalidIdentity }
            value.options.mode = .ask
            value.options.exchange = exchange
        }
        return value
    }
}

/// Session-only UI choices. No peer key, password or enabled flag is
/// serialized. Closing the direct window forgets all of its fields.
struct PeerPreferences: Codable, Equatable, Sendable {
    let version: Int
    var family: PeerFamily
    var privateOnly: Bool
    var address, remotePort, localPort: String
    var testOnly: Bool
    var testMinutes: Int
    var input: Bool
    var resolution: HostResolution

    static func defaults() throws -> Self {
        #if SWIFT_PACKAGE
            let bundle = Bundle.module
        #else
            let bundle = Bundle.main
        #endif
        guard let url = bundle.url(forResource: "PeerDefaults", withExtension: "json") else {
            throw SettingsIssue.format
        }
        let result = try SettingsJSON.decode(Self.self, Data(contentsOf: url))
        guard result.version == SettingsJSON.version, result.privateOnly, result.address.isEmpty, result.localPort.isEmpty,
            result.remotePort.isEmpty, !result.input, result.testOnly, (1...10).contains(result.testMinutes)
        else { throw SettingsIssue.format }
        return result
    }
}

/// Deliberately narrower than a general deep link. This text carries a
/// numeric private endpoint and its public pin. Pasting only fills a form.
struct PrivateInvitation: Equatable {
    let target: PeerEndpoint
    let identity: PeerIdentity

    init(listener: PeerEndpoint, identity: PeerIdentity) throws {
        guard listener.role == .listen, listener.privateOnly else { throw PeerIssue.invitation }
        target = try PeerEndpoint(
            .connect, address: listener.address, port: String(listener.port),
            family: listener.family, privateOnly: true)
        self.identity = identity
    }

    var text: String {
        ["NWLAN1", target.family.rawValue, target.address, String(target.port), identity.code]
            .joined(separator: "|")
    }

    init(text: String) throws {
        guard text.utf8.count <= 164, text.utf8.allSatisfy({ $0 > 32 && $0 < 127 }) else {
            throw PeerIssue.invitation
        }
        let parts = text.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 5, parts[0] == "NWLAN1", let family = PeerFamily(rawValue: parts[1]) else {
            throw PeerIssue.invitation
        }
        // The listening role rejects URLs, DNS names and low ports.
        let binding = try PeerEndpoint(
            .listen, address: parts[2], port: parts[3], family: family, privateOnly: true)
        try self.init(listener: binding, identity: PeerIdentity(code: parts[4]))
    }
}

