import Darwin
import Foundation
import SystemConfiguration
import dnssd

/// Only called from the explicit network check. No remote address lookup,
/// port mappings, packet capture, list of neighboring clients or saved logs.
enum NetworkCheck {
    static func category(_ raw: UInt32) -> String {
        let v = UInt32(bigEndian: raw)
        guard v != 0 else { return "未知" }
        switch v {
        case 0x64400000...0x647fffff: return "共享地址段"
        case 0x0a000000...0x0affffff, 0xac100000...0xac1fffff, 0xc0a80000...0xc0a8ffff: return "私有地址"
        case 0...0x00ffffff, 0x7f000000...0x7fffffff, 0xa9fe0000...0xa9feffff,
             0xc0000000...0xc00000ff, 0xc0000200...0xc00002ff, 0xc0586300...0xc05863ff,
             0xc6120000...0xc613ffff, 0xc6336400...0xc63364ff, 0xcb007100...0xcb0071ff,
             0xe0000000...UInt32.max: return "保留或特殊地址"
        default: return "公网地址段"
        }
    }

    // dns_sd.h: protocol, both ports and TTL all zero means address-only.
    // Only process callbacks synchronously and discard the value on return.
    private static func wan(_ index: UInt32) -> String {
        var ref: DNSServiceRef?
        var address: UInt32 = 0
        return withUnsafeMutablePointer(to: &address) { result in
            let status = DNSServiceNATPortMappingCreate(&ref, 0, index, 0, 0, 0, 0, {
                _, _, _, error, ip, _, _, _, _, data in
                if error == 0 { data?.assumingMemoryBound(to: UInt32.self).pointee = ip }
            }, result)
            guard status == 0, let ref else { return "未知" }
            defer { DNSServiceRefDeallocate(ref) }
            var fd = pollfd(fd: DNSServiceRefSockFD(ref), events: Int16(POLLIN), revents: 0)
            if fd.fd >= 0, poll(&fd, 1, 4000) == 1, fd.revents & Int16(POLLIN) != 0 {
                _ = DNSServiceProcessResult(ref)
            }
            return category(result.pointee)
        }
    }

    private static func gatewayResponds(local: String, router: String) -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var source = in_addr(s_addr: inet_addr(local))
        let gateway = inet_addr(router)
        guard source.s_addr != INADDR_NONE, gateway != INADDR_NONE, gateway != 0,
            setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &source, socklen_t(MemoryLayout<in_addr>.size)) == 0
        else { return false }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(1900).bigEndian
        addr.sin_addr.s_addr = inet_addr("239.255.255.250")
        let request = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n"
        let sent = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { destination in
                request.withCString { sendto(fd, $0, request.utf8.count, 0, destination, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        guard sent == request.utf8.count else { return false }
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 4096)
        let end = ProcessInfo.processInfo.systemUptime + 2
        for _ in 0..<12 {
            let left = end - ProcessInfo.processInfo.systemUptime
            guard left > 0, poll(&descriptor, 1, Int32(left * 1000)) > 0 else { break }
            var peer = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &peer) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, 4096, MSG_DONTWAIT, $0, &size) }
            }
            guard count > 0, peer.sin_addr.s_addr == gateway else { continue }
            let response = String(decoding: buffer.prefix(count), as: UTF8.self).lowercased()
            if response.hasPrefix("http/1.1 200") && response.contains(":internetgatewaydevice:") { return true }
        }
        return false
    }

    static func summary() -> String {
        guard let store = SCDynamicStoreCreate(nil, "Nearwing" as CFString, nil, nil),
            let services = SCDynamicStoreCopyMultiple(store, nil, ["State:/Network/Service/[^/]+/IPv4"] as CFArray)
                as? [String: [String: Any]] else { return "无法读取本机网络。请检查 Wi-Fi 或网线连接后重试。" }
        let v6 = PeerEndpoint.interfaces(.ipv6).filter { !$0.virtual && $0.publicIPv6 }
        var reports = [String]()
        for service in services.values {
            guard let name = service["InterfaceName"] as? String, name.hasPrefix("en"),
                name.dropFirst(2).allSatisfy(\.isNumber), let router = service["Router"] as? String,
                let local = (service["Addresses"] as? [String])?.first,
                let iface = PeerEndpoint.interfaces(.ipv4).first(where: { $0.name == name && $0.address == local && !$0.virtual }),
                let scope = iface.scope, if_nametoindex(name) != 0 else { continue }
            let igd = gatewayResponds(local: local, router: router) ? "已回应" : "未回应"
            let address = wan(if_nametoindex(name))
            let count = v6.filter { $0.name == name }.count
            reports.append("\(name) · 本机 IPv4（\(scope.rawValue)） · 公网 IPv6 地址 \(count) 个\n路由器\(igd) UPnP 查询 · 系统报告的外网 IPv4（\(address)）")
            if reports.count == 2 { break }
        }
        return reports.isEmpty ? "未找到可检查的内网连接。请确认这台 Mac 已通过 Wi-Fi 或网线接入路由器。" : reports.sorted().joined(separator: "\n\n")
    }
}
