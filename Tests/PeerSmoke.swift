import AppKit
import Darwin
import Foundation

/// Two independently launched shipping transport processes. The executable
/// can only bind loopback, never a public interface or an actual screen.
@main @MainActor enum PeerSmoke {
    enum Fault: Error { case failed(Int) }
    static func check(_ value: Bool, _ line: Int = #line) throws {
        if !value { throw Fault.failed(line) }
    }
    static func trial(_ family: PeerFamily, port: String) async throws {
        let local = family == .ipv6 ? "::1" : "127.0.0.1"
        let bind = try PeerEndpoint(.listen, address: local, port: port, family: family)
        let name = try PeerEndpoint(.connect, address: "localhost", port: port, family: family)
        var settings = try ClientSettings.defaults()
        settings.display.codec = .h264
        settings.display.maxFPS = 60
        let exerciseInput = family == .ipv6
        settings.access.input = exerciseInput
        settings.access.clipboard = exerciseInput
        let exchange = HostExchange(clipboard: exerciseInput)
        let secret = HostPassword.generate()
        let record = try HostRecord.forDirectAccess(secret, confirm: secret, input: exerciseInput, exchange: exchange)
        let pin = try PeerIdentity(record: record)
        let host = try HostProcess(settings: settings, record: record, listener: bind)
        defer { host.stop() }
        var gate = HostSessionGate(options: record.options)
        let first = try await host.next()
        try check(first.kind == .listening)
        _ = try gate.receive(first)
        try check(gate.registered)
        // A conflicting local listener must never silently choose a different
        // port or issue another readiness event.
        let collision = try HostProcess(settings: settings, record: record, listener: bind)
        defer { collision.stop() }
        try check(try await collision.next().kind == .listenFailed)
        collision.stop()
        let other = HostPassword.generate()
        let otherRecord = try HostRecord.forDirectAccess(other, confirm: other)
        let unauthorized = try PeerIdentity(record: otherRecord)
        let bad = try ViewerRequest(peer: name, identity: unauthorized, settings: settings)
        let wrong = try ViewerProcess(request: bad)
        defer { wrong.stop() }
        do {
            _ = try await wrong.reader.next()
            throw Fault.failed(#line)
        } catch ViewerError.peerIdentity {}
        wrong.stop()
        try check(try await host.next().kind == .ended)

        let request = try ViewerRequest(peer: name, identity: pin, settings: settings, control: true, exchange: exchange)
        try check(request.idServer.isEmpty && request.relayServer.isEmpty && request.usePassword)
        for valid in [false, true] {
            let viewer = try ViewerProcess(request: request)
            defer { viewer.stop() }
            guard case .waiting = try await viewer.reader.next(),
                case .credential(second: false) = try await viewer.reader.next()
            else { throw Fault.failed(#line) }
            if valid {
                let busy = try ViewerProcess(request: request)
                defer { busy.stop() }
                do {
                    _ = try await busy.reader.next()
                    throw Fault.failed(#line)
                } catch ViewerError.peerBusy {}
            }
            try viewer.answer(valid ? secret : other, second: false)
            if !valid {
                do {
                    _ = try await viewer.reader.next()
                    throw Fault.failed(#line)
                } catch ViewerError.authenticationFailed {}
                try check(try await host.next().kind == .ended)
                continue
            }
            let offer = try await host.next()
            guard case .offer(let request) = try gate.receive(offer),
                request.automatic == !exerciseInput && request.direct && request.input == exerciseInput && !request.audio
                    && request.clipboard == exerciseInput
            else { throw Fault.failed(#line) }
            let response = try gate.approve(token: request.token, width: 640, height: 360, input: exerciseInput)
            host.send(try response.frame())
            guard case .open(let grant) = try await gate.receive(host.next()) else { throw Fault.failed(#line) }
            let encoder = try FrameEncoder(width: 640, height: 360, fps: 60, kbps: 1400, codec: grant.offer.codec)
            let chart = CalibrationBoard(dimensions: .init(width: 640, height: 360))
            var approved = false
            var capabilities = false
            var epoch: UInt64 = 0
            for n in 0..<3 {
                let pixel = try encoder.buffer()
                try chart.paint(pixel, time: Double(n) / 60)
                let packet = try encoder.compress(pixel, pts: Int64(n * 17))
                try check(gate.reserveFrame(token: grant.frameToken))
                host.sendVideo(try HostCommand.videoParts(packet, token: grant.frameToken))
                let sent = try await host.next()
                try check(sent.kind == .sent)
                _ = try gate.receive(sent)
                var received = false
                while !received {
                    switch try await viewer.reader.next() {
                    case .approved(let direct):
                        try check(direct && !approved)
                        approved = true
                    case .capabilities(let scope):
                        try check(scope.keyboard == exerciseInput && scope.clipboard == exerciseInput && approved)
                        epoch = scope.epoch
                        capabilities = true
                    case .picture(let picture, let codec):
                        try check(approved && capabilities && codec == .h264 && picture.size == chart.dimensions)
                        try check(picture.sourcePTS == Int64(n * 17))
                        received = true
                    case .statistics, .cursor: continue
                    default: throw Fault.failed(#line)
                    }
                }
            }
            if exerciseInput {
                // Consume the authorized wire events in the gate only. There
                // is deliberately no MacInputSink or actual system event.
                try check(epoch > 0)
                try viewer.writer.send(
                    .init(
                        kind: .pointer, epoch: epoch, mask: 0, x: 320, y: 180,
                        width: 640, height: 360, modifiers: 0))
                try viewer.writer.send(.init(kind: .key, epoch: epoch, code: 55, down: true))
                try viewer.writer.send(.init(kind: .release, epoch: epoch))
                try viewer.writer.send(.init(kind: .text, epoch: epoch, text: "合成直连"))
                let mouse = try await host.next()
                let down = try await host.next()
                let up = try await host.next()
                let text = try await host.next()
                guard case .input(.pointer(mask: 0, x: 320, y: 180, flags: 0)) = try gate.receive(mouse),
                    case .input(.key(code: 55, down: true, press: false)) = try gate.receive(down),
                    case .input(.key(code: 55, down: false, press: false)) = try gate.receive(up),
                    case .input(.text("合成直连")) = try gate.receive(text)
                else { throw Fault.failed(#line) }
                try viewer.writer.send(.init(kind: .clipboard, epoch: epoch, text: "直连文本"))
                guard case .clipboard("直连文本") = try await gate.receive(host.next()) else { throw Fault.failed(#line) }
                print("Approved mouse, key press/release, text and clipboard received by recording substitute only")
            }
            host.send(try gate.close(token: grant.token).frame())
            try check(try await host.next().kind == .ended)
        }
        host.stop()
        print(
            "\(family.label) localhost: bind conflict, busy peer, identity before password, wrong password, encrypted H.264 3/3, stopped"
        )
    }

    private final class NoSecrets: HostSecrets {
        func load(_ key: String, interactive: Bool) throws -> Data? { throw Fault.failed(#line) }
        func save(_ value: Data, key: String) throws { throw Fault.failed(#line) }
        func remove(_ key: String) throws { throw Fault.failed(#line) }
    }

    // Drive only the native viewer we just created. No keyboard automation,
    // public listener, real password, user window, capture or accessibility.
    static func throughViewer(
        _ request: ViewerRequest, settings: ClientSettings,
        host: HostCoordinator, password: String, family: PeerFamily
    ) async throws {
        func views(_ parent: NSView) -> [NSView] {
            [parent] + parent.subviews.flatMap { views($0) }
        }
        func wait(_ until: () -> Bool, _ line: Int = #line) async throws {
            for _ in 0..<600 {
                if until() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw Fault.failed(line)
        }
        for valid in [false, true] {
            let panel = try SessionWindowController(session: NativeSession(settings: settings, direct: request))
            guard let owner = panel.window, let base = owner.contentView else { throw Fault.failed(#line) }
            defer { panel.close() }
            owner.animationBehavior = .none
            owner.alphaValue = 0
            owner.ignoresMouseEvents = true
            owner.setFrameOrigin(NSPoint(x: -32_000, y: -32_000))
            owner.orderFront(nil)
            panel.onConnectionAction = { _ in }
            try panel.start(request, alias: "本机直连验证")
            try await wait { owner.attachedSheet != nil || !panel.hasLiveSession }
            guard let sheet = owner.attachedSheet, let root = sheet.contentView,
                let input = views(root).compactMap({ $0 as? NSSecureTextField }).first
            else {
                throw Fault.failed(#line)
            }
            try check(!panel.diagnostics.approved && panel.scope == nil && host.active == nil)
            try check(
                views(root).compactMap({ $0 as? NSTextField }).contains {
                    $0.stringValue.contains("直连主机校验通过")
                })
            sheet.animationBehavior = .none
            input.stringValue = valid ? password : HostPassword.generate()
            owner.endSheet(sheet, returnCode: .alertFirstButtonReturn)
            try await wait { panel.diagnostics.submitted > 0 || !panel.hasLiveSession }
            try check(input.stringValue.isEmpty && owner.attachedSheet == nil)
            if !valid {
                let issue = views(base).compactMap { $0 as? ConnectionProblem }.first
                try check(issue?.problem.title == "直连密码错误" && !panel.hasLiveSession)
                try check(!panel.diagnostics.approved && host.active == nil && host.registered)
                continue
            }
            try await wait { panel.diagnostics.rttSamples >= 1 }
            let received = panel.diagnostics
            try check(received.approved && received.pictureMS != nil && received.linkMS != nil)
            try check(received.route == "地址直连 · " + family.label + " TCP")
            try check(received.submitted >= 1 && received.skipped == 0 && received.recoveries == 0)
            try check(panel.scope?.keyboard == false && panel.scope?.clipboard == false && !panel.controlling)
            try check(host.testingPeer && host.active?.input == false)
            try check(!received.resolution.isEmpty)
            host.disconnect()
            try await wait { !panel.hasLiveSession }
            try check(!host.enabled && !host.registered && host.listener == nil)
            print(
                "\(family.label) AppKit: secure prompt after host verification, password error, test image submitted, RTT reply, stopped from host"
            )
        }
    }

    static func throughCoordinator(family: PeerFamily, port: String, native: Bool = false) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(file: folder.appendingPathComponent("settings.json"))
        let preferences = try ClientSettings.defaults()
        let secrets = HostStore(store: store, secrets: NoSecrets())
        var realCapture = false
        var visible = 0
        let host = HostCoordinator(
            storage: secrets,
            environment: HostEnvironment(
                displays: { [] }, screenAccess: { false }, inputAccess: { false },
                authenticate: { throw Fault.failed(#line) }, connect: { _, _ in throw Fault.failed(#line) },
                capture: {
                    realCapture = true
                    return PeerTestImage()
                }))
        host.showSession = { offer in
            visible += 1
            return offer.direct && offer.automatic && !offer.input && !offer.audio && !offer.clipboard
        }
        host.sessionVisible = { true }
        defer { host.stop() }
        let local = family == .ipv6 ? "::1" : "127.0.0.1"
        let bind = try PeerEndpoint(.listen, address: local, port: port, family: family)
        let password = HostPassword.generate()
        let record = try HostRecord.forDirectAccess(password, confirm: password)
        try await host.enable(record: record, settings: preferences, listener: bind, testMinutes: 1)
        for _ in 0..<500 where !host.registered && host.running {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard host.registered, let identity = host.peerID else { throw Fault.failed(#line) }
        let target = try PeerEndpoint(.connect, address: native ? local : "localhost", port: port, family: family)
        let request = try ViewerRequest(
            peer: target, identity: PeerIdentity(code: identity.code),
            settings: preferences, control: true)
        if native {
            try await throughViewer(request, settings: preferences, host: host, password: password, family: family)
            try check(!realCapture && visible > 0 && !host.enabled && !host.running)
            try check(!FileManager.default.fileExists(atPath: store.file.path))
            try check(!FileManager.default.fileExists(atPath: secrets.marker.path))
            return
        }
        let view = try ViewerProcess(request: request)
        defer { view.stop() }
        var approved = false
        var verified = false
        var created = false
        while !created {
            switch try await view.reader.next() {
            case .waiting: verified = true
            case .credential(let second):
                try check(verified && !second)
                try view.answer(password, second: false)
            case .approved(let direct): approved = direct
            case .capabilities(let scope): try check(!scope.keyboard && !scope.clipboard)
            case .picture(let image, _):
                try check(approved && verified && image.size == CGSize(width: 1280, height: 720))
                created = true
            case .statistics, .cursor: continue
            default: throw Fault.failed(#line)
            }
        }
        try check(!realCapture && visible > 0 && host.testingPeer && host.active?.input == false)
        view.stop()
        for _ in 0..<600 where host.enabled { try await Task.sleep(for: .milliseconds(10)) }
        try check(!host.enabled && !host.running && !host.registered && host.listener == nil)
        try check(
            !FileManager.default.fileExists(atPath: store.file.path)
                && !FileManager.default.fileExists(atPath: secrets.marker.path))
        print(
            "\(family.label) application coordinator: encrypted 1280x720 verification image, no screen/input/keychain, disconnected and listener stopped"
        )
    }

    // Use two shipping helpers, a private loopback socket and the production
    // approval clock. Neither refusal nor expiry may start screen/input work.
    static func decision(_ family: PeerFamily, port: String, waitForExpiry: Bool) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let settings = try ClientSettings.defaults()
        let store = SettingsStore(file: dir.appendingPathComponent("settings.json"))
        let screen = HostDisplay(id: 1, uuid: UUID().uuidString, name: "临时屏幕",
            bounds: CGRect(x: 0, y: 0, width: 640, height: 360), pixels: CGSize(width: 640, height: 360))
        let host = HostCoordinator(storage: HostStore(store: store, secrets: NoSecrets()),
            environment: HostEnvironment(displays: { [screen] }, screenAccess: { true }, inputAccess: { false },
                authenticate: {}, connect: { _, _ in throw Fault.failed(#line) },
                capture: { preconditionFailure() }, input: { preconditionFailure() }))
        host.showSession = { !$0.automatic && $0.direct }
        host.sessionVisible = { true }
        defer { host.stop() }
        let address = family == .ipv6 ? "::1" : "127.0.0.1"
        let listener = try PeerEndpoint(.listen, address: address, port: port, family: family)
        let password = HostPassword.generate()
        let record = try HostRecord.forDirectAccess(password, confirm: password, display: screen.uuid,
            exchange: HostExchange(files: true))
        try await host.enable(record: record, settings: settings, listener: listener)
        for _ in 0..<500 where !host.registered { try await Task.sleep(for: .milliseconds(10)) }
        guard host.registered, let identity = host.peerID else { throw Fault.failed(#line) }
        let endpoint = try PeerEndpoint(.connect, address: address, port: port, family: family)
        let viewer = try ViewerProcess(request: ViewerRequest(peer: endpoint, identity: identity, settings: settings))
        defer { viewer.stop() }
        guard case .waiting = try await viewer.reader.next(),
            case .credential(second: false) = try await viewer.reader.next() else { throw Fault.failed(#line) }
        try viewer.answer(password, second: false)
        for _ in 0..<500 where host.pending == nil { try await Task.sleep(for: .milliseconds(10)) }
        try check(host.pending != nil)
        let start = ContinuousClock.now
        if !waitForExpiry { host.decline() }
        do {
            _ = try await viewer.reader.next()
            throw Fault.failed(#line)
        } catch let error as ViewerError {
            try check(error == (waitForExpiry ? .approvalExpired : .approvalDeclined))
        }
        let elapsed = start.duration(to: .now)
        if waitForExpiry { try check(elapsed >= .seconds(29) && elapsed < .seconds(40)) }
        for _ in 0..<400 where host.enabled { try await Task.sleep(for: .milliseconds(10)) }
        try check(!host.enabled && host.active == nil && host.pending == nil)
        print("Encrypted approval: \(waitForExpiry ? "expired" : "declined") in \(elapsed), listener stopped")
    }

    static func main() async {
        NSApplication.shared.setActivationPolicy(.prohibited)
        do {
            guard CommandLine.arguments.count == 9 else { throw Fault.failed(#line) }
            try await trial(.ipv6, port: CommandLine.arguments[1])
            try await trial(.ipv4, port: CommandLine.arguments[2])
            try await throughCoordinator(family: .ipv6, port: CommandLine.arguments[3])
            try await throughCoordinator(family: .ipv4, port: CommandLine.arguments[4])
            try await throughCoordinator(family: .ipv6, port: CommandLine.arguments[5], native: true)
            try await throughCoordinator(family: .ipv4, port: CommandLine.arguments[6], native: true)
            try await decision(.ipv6, port: CommandLine.arguments[7], waitForExpiry: false)
            try await decision(.ipv4, port: CommandLine.arguments[8], waitForExpiry: true)
        } catch {
            print("Local peer check failed", error)
            exit(1)
        }
    }
}
