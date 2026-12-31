import Foundation
import Testing

@testable import LingjuNative

struct PeerTests {
    @Test func defaultsAndCodesDoNotActivateListenersOrExposeCredentials() throws {
        let defaults = try PeerPreferences.defaults()
        #expect(defaults.family == .ipv4 && defaults.privateOnly && defaults.testOnly && !defaults.input)
        #expect(defaults.localPort.isEmpty && defaults.remotePort.isEmpty && defaults.address.isEmpty)
        let password = HostPassword.generate()
        let a = try HostRecord.forDirectAccess(password, confirm: password)
        let b = try HostRecord.forDirectAccess(password, confirm: password)
        let identity = try PeerIdentity(record: a)
        #expect(try PeerIdentity(code: identity.code) == identity)
        #expect(try PeerIdentity(record: b) != identity)
        #expect(!identity.code.contains(password) && !identity.code.contains(a.seed.base64EncodedString()))
        #expect(throws: HostIssue.weakSecret) { try HostRecord.forDirectAccess("abc", confirm: "abc") }
        for value in ["", identity.code + ".", "NW0.a.b", "NW1.123456789." + Data(count: 32).base64EncodedString()] {
            #expect(throws: PeerIssue.pin) { try PeerIdentity(code: value) }
        }
        let settings = try ClientSettings.defaults()
        let target = try PeerEndpoint(.connect, address: "Demo.example.test", port: "45110", family: .ipv6)
        let request = try ViewerRequest(peer: target, identity: identity, settings: settings, control: true)
        #expect(request.usePassword && !request.files && !request.control && !request.audio && !request.clipboard)
        #expect(request.idServer.isEmpty && request.relayServer.isEmpty && request.strategy == .directOnly)
        #expect(target.address == "demo.example.test")
        let encoded = try request.initialFrame().dropFirst(4)
        #expect(!encoded.contains(a.seed) && !encoded.contains(Data(password.utf8)))
        #expect(throws: SettingsIssue.noServer) { try HostBootstrap(settings: settings, record: a) }
        #expect(throws: PeerIssue.address) { try HostBootstrap(settings: settings, record: a, listener: target) }
    }

    @Test func familiesPortsAndTransportPoliciesAreExplicit() throws {
        let v6 = try PeerEndpoint(.connect, address: "[::1]", port: "5051", family: .ipv6)
        #expect(v6.address == "::1" && v6.port == 5051)
        for addr in [
            "0.0.0.0", "localhost:99", "2001:db8::4", "::ffff:127.0.0.1",
            "127.0.0.1", "https://host", "urn:example", "/tmp", "", ".", "host@domain", "fc00::1%en0",
        ] {
            #expect(throws: PeerIssue.self) { try PeerEndpoint(.connect, address: addr, port: "42000", family: .ipv6) }
        }
        for port in ["0", "-1", "65536", "09000", "22", "", "4.5"] {
            #expect(throws: PeerIssue.port) { try PeerEndpoint(.listen, address: "::1", port: port, family: .ipv6) }
        }
        #expect(throws: PeerIssue.address) {
            try PeerEndpoint(.listen, address: "mac.example.test", port: "42000", family: .ipv6)
        }
        var settings = try ClientSettings.defaults()
        settings.connection.strategy = .forceRelay
        #expect(throws: PeerIssue.policy) { try v6.check(settings) }
        settings.connection.strategy = .preferDirect
        settings.connection.ipv6 = false
        #expect(throws: PeerIssue.policy) { try v6.check(settings) }
        settings.connection.ipv6 = true
        settings.connection.proxy = .system
        #expect(throws: PeerIssue.proxy) { try v6.check(settings) }
    }

    @Test func errorsBeforeVerificationCannotBeTakenForRejectedPasswords() throws {
        let types: [ViewerError] = [
            .peerDNS, .peerPort, .peerVersion, .peerIdentity, .peerBusy,
            .peerLimited, .peerFamily, .peerSynthetic, .peerNoRoute, .peerTimeout, .peerHandshake, .peerOutsidePrivate,
        ]
        for (index, error) in types.enumerated() {
            var idSession = ViewerGate(usePassword: true)
            #expect(throws: ViewerError.protocolViolation) {
                try idSession.accept(kind: UInt8(index + 32), size: 0)
            }
            var gate = ViewerGate(usePassword: true, peerOnly: true)
            #expect(throws: error) { try gate.accept(kind: UInt8(index + 32), size: 0) }
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 1, size: 0) }
            var approved = ViewerGate(usePassword: true, peerOnly: true)
            try approved.accept(kind: 1, size: 0)
            #expect(throws: ViewerError.protocolViolation) { try approved.accept(kind: UInt8(index + 32), size: 0) }
        }
    }
}

extension PeerTests {
    @Test func peerGateForbidsRelayAndExtraCredentialRequests() throws {
        for kind: UInt8 in [3, 10] {
            var gate = ViewerGate(usePassword: true, peerOnly: true)
            try gate.accept(kind: 1, size: 0)
            try gate.accept(kind: 9, size: 0)
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: kind, size: 0) }
        }
    }
    @Test func directSelectionNeverCopiesAConfiguredServerOrRetainsProfilePermissions() throws {
        var settings = try ClientSettings.defaults()
        settings.server = .init(
            idServer: "directory.example.test", relayServer: "relay.example.test",
            publicKey: Data(1...32).base64EncodedString())
        settings.access.input = true
        settings.access.audio = true
        settings.access.clipboard = true
        settings.access.files = true
        let endpoint = try PeerEndpoint(.connect, address: "viewer.test", port: "27000", family: .ipv4)
        let p = HostPassword.generate()
        let id = try PeerIdentity(record: HostRecord.forDirectAccess(p, confirm: p))
        let a = try ViewerRequest(peer: endpoint, identity: id, settings: settings, control: true)
        #expect(!a.ipv6 && !a.audio && !a.files && !a.clipboard && a.control && a.usePassword)
        let text = String(decoding: try a.initialFrame().dropFirst(4), as: UTF8.self)
        #expect(!text.contains("directory.example.test") && !text.contains("relay.example.test"))
        #expect(!text.contains(Data(1...32).base64EncodedString()))
    }
}

extension PeerTests {
    @Test func addressSessionReportsFamilyOnlyAfterAuthorization() {
        for family in PeerFamily.allCases {
            var stats = SessionMetrics(start: 0, peerFamily: family)
            #expect(stats.snapshot(at: 0).route == "待确认")
            stats.approve(direct: true, at: 1)
            #expect(stats.snapshot(at: 1).route == "地址直连 · " + family.label + " TCP")
        }
    }
}

extension PeerTests {
    @Test func unsupportedIdentityVersionIsDistinctFromMalformedInput() throws {
        let p = HostPassword.generate()
        let identity = try PeerIdentity(record: HostRecord.forDirectAccess(p, confirm: p))
        let payload = String(identity.code.dropFirst(3))
        #expect(throws: PeerIssue.pinVersion) { try PeerIdentity(code: "NW2" + payload) }
        #expect(throws: PeerIssue.pin) { try PeerIdentity(code: "NWX" + payload) }
        #expect(throws: PeerIssue.pin) { try PeerIdentity(code: "NW2.bad.identity") }
        #expect(PeerIssue.pinVersion.localizedDescription.contains("版本不兼容"))
    }

    @Test func directHostCannotCarryAStartupGrantOrElevatePermissions() throws {
        let settings = try ClientSettings.defaults()
        let password = HostPassword.generate()
        let bind = try PeerEndpoint(.listen, address: "::1", port: "41111", family: .ipv6)
        let record = try HostRecord.forDirectAccess(password, confirm: password)
        for alteration in 0..<6 {
            var next = record
            switch alteration {
            case 0: next.options.resume = true
            case 1: next.options.keepAwake = true
            case 2: next.options.exchange?.audio = true
            case 3: next.options.exchange?.clipboard = true
            case 4: next.options.exchange?.files = true
            default: next.verifier = nil
            }
            #expect(throws: HostIssue.invalidIdentity) {
                try HostBootstrap(settings: settings, record: next, listener: bind)
            }
        }
        let profile = try HostBootstrap(settings: settings, record: record, listener: bind)
        #expect(profile.unattended && profile.allowDesktop && !profile.allowInput && !profile.allowFiles)
        #expect(!profile.allowClipboard && !profile.allowAudio)
        #expect(profile.route.idServer.isEmpty && profile.route.relayServer.isEmpty)
    }

    @Test func desktopAndSyntheticHistoryDoNotSharePermissionMessages() {
        var history = HostHistory()
        history.configure(.info)
        history.record(.directStart)
        history.record(.directListening)
        history.record(.directTest)
        history.failure(PeerIssue.expired)
        history.failure(PeerIssue.listen)
        #expect(
            history.entries.map(\.event) == [
                .directStart, .directListening, .directTest, .directExpired, .directBindFailure,
            ])
        #expect(history.summary.contains("未共享桌面") && !history.summary.contains("异常"))
    }
}

extension PeerTests {
    @Test func connectingThroughAnAddressNeverSuggestsADirectoryForRouteFailure() {
        let cases: [(ViewerError, String)] = [
            (.peerOutsidePrivate, "没有可用的私网地址"), (.peerNoRoute, "没有可用路由"), (.peerPort, "目标端口不通"),
            (.peerTimeout, "目标端口连接超时"), (.peerHandshake, "直连握手未完成"),
            (.peerVersion, "直连协议不兼容"), (.peerPassword, "直连密码错误"),
        ]
        for (error, title) in cases {
            let problem = ConnectionProblemDescription(error)
            #expect(problem.title == title)
            #expect(problem.action == .review)
            #expect(!problem.detail.contains("服务器"))
        }
        for kind: UInt8 in 25...31 {
            var direct = ViewerGate(usePassword: true, peerOnly: true)
            #expect(throws: ViewerError.protocolViolation) { try direct.accept(kind: kind, size: 0) }
        }
    }
}

extension PeerTests {
    @Test func directAddressScopeNeverPromisesAPublicRoute() {
        let rows: [(String, PeerEndpoint.Interface.Scope?)] = [
            ("10.0.0.1", .privateV4), ("10.255.255.254", .privateV4), ("11.0.0.1", nil),
            ("172.15.255.255", nil), ("172.16.0.1", .privateV4), ("172.31.255.254", .privateV4),
            ("172.32.0.1", nil), ("192.168.0.1", .privateV4), ("192.169.0.1", nil),
            ("100.63.255.255", nil), ("100.64.0.1", .sharedV4), ("100.127.255.254", .sharedV4),
            ("100.128.0.1", nil), ("fc00::1", .localV6), ("fd7f::1", .localV6),
            ("2001:db8::17", nil), ("::1", nil),
        ]
        for (address, expected) in rows {
            let row = PeerEndpoint.Interface(name: "en1", address: address)
            #expect(row.scope == expected)
            #expect(row.title.contains(address))
            if let expected { #expect(row.title.contains(expected.rawValue)) }
            #expect(!row.title.contains("公网可达"))
        }
    }
}

extension PeerTests {
    @Test func privateCandidatesCanBePointToPointAndNeverIncludeAStaleAddress() throws {
        typealias Row = PeerEndpoint.Interface
        let flags = UInt32(IFF_UP | IFF_POINTOPOINT)
        func candidate(_ ip: String, _ flags: UInt32, _ kind: Int32 = 1) -> Row? {
            PeerEndpoint.candidate(
                name: "utun4", address: ip, flags: flags, family: ip.contains(":") ? .ipv6 : .ipv4, kind: kind)
        }
        let vpn = try #require(candidate("100.70.0.3", flags))
        #expect(vpn.virtual && vpn.scope == .sharedV4)
        #expect(candidate("fd00::2", flags)?.scope == .localV6)
        #expect(candidate("fe80::1%utun4", flags) == nil)
        #expect(candidate("fd00::2", flags, -1) == nil)
        #expect(candidate("fd00::2", flags, 0) == nil)
        #expect(candidate("198.18.0.1", flags) == nil)
        #expect(candidate("10.1.0.1", 0) == nil)
        #expect(candidate("10.1.0.1", UInt32(IFF_UP | IFF_LOOPBACK)) == nil)
        let selected = try PeerEndpoint(
            .listen, address: vpn.address, port: "49000", family: .ipv4, privateOnly: true, interfaceName: vpn.name)
        #expect(selected.isPresent(in: [vpn]))
        #expect(!selected.isPresent(in: [Row(name: "utun5", address: vpn.address)]))
        #expect(!selected.isPresent(in: [Row(name: vpn.name, address: "100.70.0.4")]))
        let frame = String(decoding: try JSONEncoder().encode(selected), as: UTF8.self)
        #expect(frame.contains("\"privateOnly\":true") && !frame.contains("utun4"))
        var metrics = SessionMetrics(start: 0, peerFamily: .ipv4, privateOnly: true)
        #expect(metrics.snapshot(at: 0).route == "待确认")
        metrics.approve(direct: true, at: 1)
        #expect(metrics.snapshot(at: 1).route == "私网 · IPv4 TCP")
    }

    @Test func privateInvitationOnlyContainsTheEphemeralEndpointAndItsPublicIdentity() throws {
        let pass = HostPassword.generate()
        let record = try HostRecord.forDirectAccess(pass, confirm: pass)
        let pin = try PeerIdentity(record: record)
        for address in ["192.168.5.2", "10.42.0.4", "100.80.23.6", "fd17:11::1"] {
            let binding = try PeerEndpoint(
                .listen, address: address, port: "54321", family: address.contains(":") ? .ipv6 : .ipv4,
                privateOnly: true, interfaceName: "tun123")
            let share = try PrivateInvitation(listener: binding, identity: pin)
            let parsed = try PrivateInvitation(text: share.text)
            #expect(share == parsed && parsed.target.privateOnly && parsed.target.role == .connect)
            #expect(!share.text.contains("tun123") && !share.text.contains(pass))
            #expect(!share.text.contains(record.seed.base64EncodedString()))
            #expect(!share.text.contains(record.uuid) && !share.text.contains(record.salt))
        }
        for addr in ["localhost", "127.0.0.1", "8.8.8.8", "::1", "2606:4700::9"] {
            #expect(throws: PeerIssue.privateScope) {
                try PeerEndpoint(.connect, address: addr, port: "5000",
                                 family: addr.contains(":") ? .ipv6 : .ipv4, privateOnly: true)
            }
        }
        for invalid in [
            "NWLAN2|ipv4|10.0.1.1|5000", "NWLAN1|ipv4|1.1.1.1|5000",
            "NWLAN1|ipv4|10.1.1.1|22", "NWLAN1|ipv6|::1|5555", "NWLAN1|ipv4|desk.test|5050",
            "NWLAN1|ipv4|10.1.1.2|5050|extra", "NWLAN1|ipv4|10.1.1.2|5050\n",
        ] {
            #expect(throws: PeerIssue.self) { try PrivateInvitation(text: invalid + "|" + pin.code) }
        }
    }
}


struct NetworkCheckTests {
    @Test func wanCategoriesNeverExposeTheAddressOrPromiseInbound() {
        for (address, expected) in [
            ("100.64.0.1", "共享地址段"), ("100.127.255.255", "共享地址段"),
            ("10.0.0.1", "私有地址"), ("172.31.5.4", "私有地址"), ("192.168.1.1", "私有地址"),
            ("0.0.0.0", "未知"), ("198.18.1.1", "保留或特殊地址"),
            ("203.0.113.1", "保留或特殊地址"), ("1.1.1.1", "公网地址段")
        ] {
            #expect(NetworkCheck.category(inet_addr(address)) == expected)
        }
    }
}

extension PeerTests {
    @Test func officeDirectRequiresPasswordAndSeparateOnSiteApproval() throws {
        let password = HostPassword.generate()
        let listen = try PeerEndpoint(.listen, address: "::1", port: "42012", family: .ipv6)
        let connect = try PeerEndpoint(.connect, address: "::1", port: "42012", family: .ipv6)
        let exchange = HostExchange(clipboard: true, files: true, audio: true)
        var record = try HostRecord.forDirectAccess(password, confirm: password, input: true, exchange: exchange)
        var settings = try ClientSettings.defaults()
        let profile = try HostBootstrap(settings: settings, record: record, listener: listen)
        #expect(!profile.unattended && profile.allowAudio && profile.allowFiles && profile.allowClipboard)
        #expect(record.verifier?.count == 32)
        _ = try profile.initialFrame(record)
        let pin = try PeerIdentity(record: record)
        #expect(throws: ViewerError.filesDisabled) {
            try ViewerRequest(peer: connect, identity: pin, settings: settings, exchange: exchange)
        }
        settings.access.files = true
        settings.access.input = true
        settings.access.audio = true
        settings.access.clipboard = true
        let file = try ViewerRequest(peer: connect, identity: pin, settings: settings, control: true, exchange: exchange)
        #expect(file.files && file.usePassword && !file.control && !file.clipboard && !file.audio)
        var gate = ViewerGate(files: true, usePassword: true, peerOnly: true)
        try gate.accept(kind: 1, size: 0)
        try gate.accept(kind: 9, size: 0)
        try gate.accept(kind: 2, size: 0)
        try gate.accept(kind: 8, size: 96)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 4, size: 10) }
        let desktop = try ViewerRequest(peer: connect, identity: pin, settings: settings, control: true,
                                        exchange: .init(clipboard: true, audio: true))
        #expect(desktop.usePassword && desktop.control && desktop.clipboard && desktop.audio && !desktop.files)
        record.verifier = nil
        #expect(throws: HostIssue.invalidIdentity) { try HostBootstrap(settings: settings, record: record, listener: listen) }
    }
}
