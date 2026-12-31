import AppKit
import Testing
@testable import LingjuNative

struct InteractionTests {
    @Test func modifierStateFollowsAggregateFlagsEvenAcrossFocusAndDualShift() {
        var state = MacInput()
        #expect(state.syncModifiers(8).isEmpty)
        state.enable(epoch: 2)
        let first = state.syncModifiers(9)
        #expect(first.compactMap(\.code) == [56, 55])
        #expect(first.allSatisfy { $0.down == true && $0.epoch == 2 })
        #expect(state.syncModifiers(9).isEmpty)
        let released = state.syncModifiers(8)
        #expect(released.count == 1 && released.first?.code == 56 && released.first?.down == false)
        #expect(state.syncModifiers(0).first?.code == 55)
        #expect(state.syncModifiers(0).isEmpty)
        _ = state.disable()
        #expect(state.syncModifiers(15).isEmpty)
    }

    @Test func routeSummaryDistinguishesFallbackFromForcedRelay() throws {
        var metrics = SessionMetrics(start: 0)
        metrics.approve(direct: false, at: 4)
        let sample = try LinkSample.parse(Data(#"{"videoKbps":100,"transport":"Relay","routeCause":"noGreeting","directMs":3840}"#.utf8))
        metrics.measure(sample, at: 5)
        #expect(metrics.snapshot(at: 5).route.contains("中转"))
        #expect(metrics.snapshot(at: 5).text.contains("直连握手无响应"))
        #expect(metrics.snapshot(at: 5).text.contains("3840 ms"))
        #expect(throws: ViewerError.protocolViolation) {
            try LinkSample.parse(Data(#"{"videoKbps":0,"routeCause":"private-server-name"}"#.utf8))
        }
    }

    private func configured() throws -> ClientSettings {
        var settings = try ClientSettings.defaults()
        settings.server = .init(idServer: "id.example.test", relayServer: "",
                                publicKey: Data(0..<32).base64EncodedString())
        return settings
    }

    @Test func requestingControlNeedsPerSessionAndPersistentConsent() throws {
        let device = try Device(id: "123456789", alias: "Mac")
        var settings = try configured()
        let blocked = try ViewerRequest(device, settings, control: true, clipboard: true)
        #expect(!blocked.control && !blocked.clipboard)
        settings.access.input = true
        settings.access.clipboard = true
        let readOnly = try ViewerRequest(device, settings)
        #expect(!readOnly.control && !readOnly.clipboard)
        let active = try ViewerRequest(device, settings, control: true)
        #expect(active.control && !active.clipboard)
        let sharing = try ViewerRequest(device, settings, control: true, clipboard: true)
        #expect(sharing.control && sharing.clipboard)
        #expect(sharing.screen == 0)
    }

    @Test func validatesPermissionEpochsAndDisplayMetadata() throws {
        let valid = Data(#"{"keyboard":true,"clipboard":false,"epoch":1,"current":0,"screens":[{"index":0,"width":1920,"height":1080}]}"#.utf8)
        let scope = try ViewerCapabilities.parse(valid, after: nil)
        #expect(scope.keyboard)
        #expect(scope.screens.first?.width == 1920)
        #expect(throws: ViewerError.protocolViolation) { try ViewerCapabilities.parse(valid, after: scope) }
        for bad in [#"{"keyboard":false,"clipboard":true,"epoch":1,"current":0,"screens":[]}"#,
                    #"{"keyboard":true,"clipboard":true,"epoch":1,"current":0,"screens":[{"index":0,"width":0,"height":1080}]}"#,
                    #"{"keyboard":true,"clipboard":false,"epoch":1,"current":2,"screens":[{"index":0,"width":50,"height":50}]}"#] {
            #expect(throws: ViewerError.protocolViolation) { try ViewerCapabilities.parse(Data(bad.utf8), after:nil) }
        }
        var gate = ViewerGate()
        #expect(throws: ViewerError.protocolViolation) {try gate.accept(kind:6,size:128)}
        try gate.accept(kind:1,size:0)
        try gate.accept(kind:2,size:0)
        try gate.accept(kind:6,size:128)
        try gate.accept(kind:7,size:1024)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind:7,size:65537) }
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind:6,size:16385) }
    }

    @Test func outgoingFramesAreLengthDelimitedAndMovesCoalesce() throws {
        var buffer = CommandBuffer()
        for x in 0..<300 {
            try buffer.push(.init(kind: .pointer, epoch: 1, mask: 0, x: x, y: 1, width: 640, height: 480, modifiers: 0))
        }
        try buffer.push(.init(kind: .key, epoch: 1, code: 55, down: true))
        try buffer.push(.init(kind: .release, epoch: 1))
        #expect(buffer.count == 3)
        let frames = (0..<3).compactMap { _ in buffer.pop() }
        try #require(frames.count == 3)
        let objects = try frames.map { data in
            let size = data.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            #expect(size == data.count - 4)
            return try #require(JSONSerialization.jsonObject(with: data.dropFirst(4)) as? [String:Any])
        }
        #expect(objects[0]["x"] as? Int == 299)
        #expect(objects[1]["down"] as? Bool == true)
        #expect(objects[2]["kind"] as? String == "release")
        #expect(buffer.count == 0)
    }

    private func pointer(_ mask: Int, _ x: Int, _ y: Int = 120, epoch: UInt64 = 1) -> ViewerCommand {
        .init(kind: .pointer, epoch: epoch, mask: mask, x: x, y: y, width: 2560, height: 1440, modifiers: 0)
    }

    @Test func queuedDragRetainsFirstDisplacementAndLatestPositionForEitherButton() throws {
        for down in [9, 17] {
            var buffer = CommandBuffer()
            try buffer.push(pointer(down, 240))
            // The writer may have drained the press before the motion burst.
            if down == 17 { _ = buffer.pop() }
            try buffer.push(pointer(0, 240))
            try buffer.push(pointer(0, 240, 141))
            for x in 241...1240 { try buffer.push(pointer(0, x, 141)) }
            try buffer.push(pointer(0, 240))
            try buffer.push(pointer(down + 1, 240))
            var points = [[Int]]()
            while let frame = buffer.pop() {
                let event = try #require(JSONSerialization.jsonObject(with: frame.dropFirst(4)) as? [String: Any])
                points.append(["mask", "x", "y"].compactMap { event[$0] as? Int })
            }
            let prefix = down == 9 ? [[down, 240, 120]] : []
            #expect(points == prefix + [[0, 240, 141], [0, 240, 120], [down + 1, 240, 120]])
        }
    }

    @Test func dragProtectionEndsAtReleaseSwitchOrEpochChangeAndRemainsBounded() throws {
        for end in [pointer(10, 240), ViewerCommand(kind: .release, epoch: 1),
                    ViewerCommand(kind: .switch, epoch: 1, index: 1), pointer(0, 100, epoch: 2)] {
            var buffer = CommandBuffer()
            try buffer.push(pointer(9, 240))
            try buffer.push(end)
            try buffer.push(pointer(0, 300, epoch: end.epoch))
            try buffer.push(pointer(0, 400, epoch: end.epoch))
            #expect(buffer.count == (end.motionOnly ? 2 : 3))
        }
        var full = CommandBuffer()
        for _ in 0..<124 { try full.push(.init(kind: .refresh, epoch: 1)) }
        try full.push(pointer(9, 100))
        for x in 101...500 { try full.push(pointer(0, x)) }
        try full.push(pointer(10, 500))
        #expect(full.count == 128)
        #expect(throws: ViewerError.busy) { try full.push(.init(kind: .refresh, epoch: 1)) }
    }

    @Test func freshClipboardNeedsConsentAndExpires() {
        var offer = TextOffer()
        offer.receive("你好", epoch: 1, now: 0)
        #expect(offer.take(epoch:2, now:1) == nil)
        offer.receive("你好", epoch: 2, now: 0)
        #expect(offer.take(epoch:2, now:5) == "你好")
        #expect(offer.take(epoch:2, now:6) == nil)
        offer.receive("别复制", epoch: 2, now: 0)
        #expect(offer.take(epoch:2, now:120) == nil)
    }
}

extension InteractionTests {
    @Test func shortcutAndModifierReleaseIsScopedToTheSurface() {
        var input = MacInput()
        #expect(input.key(code: 8, down: true).isEmpty)
        input.enable(epoch: 4)
        #expect(input.key(code: 55, down: true).first?.code == 55)
        #expect(input.key(code: 8, down: true).first?.down == true)
        #expect(input.key(code: 8, down: false).first?.down == false)
        #expect(input.key(code: 8, down: false).isEmpty)
        #expect(input.key(code: 131, down: true).isEmpty)
        #expect(input.disable()?.kind == .release)
        #expect(input.disable() == nil)
        #expect(input.key(code: 55, down: false).isEmpty)
        input.enable(epoch: 8)
        #expect(input.key(code: 0, down: true).first?.epoch == 8)
    }

    @Test func writerPreservesOrderAndEndsWithEOF() throws {
        let pipe = Pipe()
        let sender = CommandWriter(pipe.fileHandleForWriting)
        try sender.send(.init(kind: .key, epoch: 1, code: 36, down: true))
        try sender.send(.init(kind: .release, epoch: 1))
        sender.finish()
        #expect(throws: ViewerError.ended) { try sender.send(.init(kind: .refresh, epoch: 1)) }
        let data = try #require(try pipe.fileHandleForReading.readToEnd())
        var position = 0
        var kinds = [String]()
        while position < data.count {
            let count = data[position..<(position+4)].reduce(0) { $0 * 256 + Int($1) }
            position += 4
            let packet = try #require(JSONSerialization.jsonObject(with: data[position..<(position + count)]) as? [String:Any])
            kinds.append(try #require(packet["kind"] as? String))
            position += count
        }
        #expect(kinds == ["key","release"])
    }
}

extension InteractionTests {
    @Test func aResetForHeldInputIsFinalAndOnlyValidDuringDesktopSessions() throws {
        for files in [false, true] {
            var gate = ViewerGate(files: files)
            try gate.accept(kind: 1, size: 0)
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 12, size: 0) }
            try gate.accept(kind: 2, size: 0)
            #expect(throws: files ? ViewerError.protocolViolation : ViewerError.revoked) {
                try gate.accept(kind: 12, size: 0)
            }
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 4, size: 1) }
        }
    }
}

extension InteractionTests {
    @Test func actualSizeUsesPhysicalPixelsAndPansWithoutChangingRemoteResolution() {
        let viewport = CGRect(x: 0, y: 0, width: 800, height: 500)
        let source = CGSize(width: 2560, height: 1440)
        let native = PictureGeometry(source: source, bounds: viewport, scale: .actual, backing: 2)
        #expect(native.area == CGRect(x: -240, y: -110, width: 1280, height: 720))
        #expect(native.point(CGPoint(x: 400, y: 250)) == CGPoint(x: 1280, y: 720))
        let edge = PictureGeometry(source: source, bounds: viewport, scale: .actual, backing: 2,
                                   pan: CGPoint(x: 1_000, y: -1_000))
        #expect(edge.area.minX == 0 && edge.area.maxY == 500)
        #expect(edge.point(.zero) == CGPoint(x: 0, y: 440))
        let small = PictureGeometry(source: CGSize(width: 640, height: 480), bounds: viewport,
                                   scale: .actual, backing: 2, pan: CGPoint(x: 90, y: 90))
        #expect(small.area == CGRect(x: 240, y: 130, width: 320, height: 240))
        #expect(small.point(.zero) == nil)
        #expect(PictureGeometry(source: source, bounds: viewport, scale: .fit, backing: 2).area.width == 800)
    }
}

extension InteractionTests {
    @Test func recoveryIsOnceOnlyReadOnlyAndChecksTheSavedProfileAndBookmark() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(file: folder.appendingPathComponent("settings.json"))
        let device = try Device(id: "123456789", alias: "示例")
        var settings = try configured()
        settings.access.input = true
        settings.access.clipboard = true
        settings.connection.reconnect = true
        try store.save(settings)
        let book = DeviceBook(store: store, server: settings.server)
        try book.add(device)
        let original = try ViewerRequest(device, settings, control: true, clipboard: true, usePassword: true)
        var retry = SessionRecovery()
        for error: ViewerError in [.authenticationFailed, .ended, .protocolViolation, .revoked, .cancelled] {
            let reserved = retry.reserve(after: error, enabled: true, approved: true)
            #expect(!reserved)
        }
        let disabled = retry.reserve(after: ViewerError.interrupted, enabled: false, approved: true)
        let unapproved = retry.reserve(after: ViewerError.interrupted, enabled: true, approved: false)
        let first = retry.reserve(after: ViewerError.interrupted, enabled: true, approved: true)
        let repeated = retry.reserve(after: ViewerError.interrupted, enabled: true, approved: true)
        #expect(!disabled && !unapproved && first && !repeated)
        let fresh = try SessionRecovery.revalidate(original, alias: device.alias, snapshot: settings, store: store)
        #expect(fresh.usePassword && !fresh.files && !fresh.control && !fresh.clipboard)
        #expect(fresh.id == device.id && fresh.idServer == original.idServer)
        var changed = settings
        changed.server = nil
        try store.save(changed)
        #expect(throws: SettingsIssue.changedOnDisk) {
            try SessionRecovery.revalidate(original, alias: device.alias, snapshot: settings, store: store)
        }
        try store.save(settings)
        try book.replace(device, with: nil)
        #expect(throws: DeviceIssue.stale) {
            try SessionRecovery.revalidate(original, alias: device.alias, snapshot: settings, store: store)
        }
    }

    @Test func pairedRecoveryRetriesOnlyNetworkErrorsAndResetsOnNewPicture() {
        var retry = SessionRecovery()
        #expect(retry.pairedDelay(after: ViewerError.ended, approved: true) == nil)
        #expect(retry.pairedDelay(after: ViewerError.offlineDevice, approved: false) == nil)
        #expect(retry.pairedDelay(after: ViewerError.interrupted, approved: true) == 2)
        for error: ViewerError in [.revoked, .authenticationFailed, .unverified, .cancelled, .declined, .ended] {
            #expect(retry.pairedDelay(after: error, approved: false) == nil)
        }
        for expected in [4, 8, 12] {
            #expect(retry.pairedDelay(after: ViewerError.directoryUnavailable, approved: false) == expected)
        }
        #expect(retry.pairedDelay(after: ViewerError.offlineDevice, approved: false) == nil)
        retry.pairedPicture()
        #expect(retry.pairedDelay(after: ViewerError.interrupted, approved: true) == 2)
    }

    @Test func fileOrUnauthenticatedSessionsCannotSignalARecovery() throws {
        for files in [false, true] {
            var gate = ViewerGate(files: files)
            try gate.accept(kind: 1, size: 0)
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 15, size: 0) }
            try gate.accept(kind: 2, size: 0)
            #expect(throws: files ? ViewerError.protocolViolation : ViewerError.interrupted) {
                try gate.accept(kind: 15, size: 0)
            }
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 4, size: 100) }
        }
    }
}

extension InteractionTests {
    @Test func cancellationDiscardsUnsentKeysAndClipboardEvenIfTheWriterIsBlocked() throws {
        let pipe = Pipe()
        let queue = DispatchQueue(label: "Lingju.test.suspendedPipe")
        let sender = CommandWriter(pipe.fileHandleForWriting, queue: queue)
        queue.suspend()
        do {
            defer { queue.resume() }
            try sender.send(.init(kind: .key, epoch: 1, code: 36, down: true))
            try sender.send(.init(kind: .clipboard, epoch: 1, text: "不应送出"))
            sender.cancel()
            sender.cancel()
        }
        let bytes = try pipe.fileHandleForReading.readToEnd() ?? Data()
        #expect(bytes.isEmpty)
        #expect(throws: ViewerError.ended) { try sender.send(.init(kind: .refresh, epoch: 1)) }
    }
}

extension InteractionTests {
    @Test func legacyPermissionsDoNotEnableSyncOrPairedAudioAndAreStableOnReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(file: folder.appendingPathComponent("settings.json"))
        var settings = try configured()
        #expect(settings.access.autoClipboard == false && settings.access.pairedAudio == false)
        settings.access = .init(input: true, clipboard: true, files: true, audio: true,
                                autoClipboard: nil, pairedAudio: nil)
        try store.save(settings)
        let disk = try store.load()
        #expect(disk == settings)
        let device = try Device(id: "123456789", alias: "示例")
        let legacy = try ViewerRequest.paired(device, settings: disk)
        #expect(legacy.trusted && legacy.control && legacy.clipboard && !legacy.autoClipboard && !legacy.audio)
        let manual = try ViewerRequest(device, disk, control: true, clipboard: true)
        #expect(manual.clipboard && !manual.autoClipboard)
    }

    @Test func pairedShortcutRequestsOnlyExplicitExtrasAndRetriesNeverRestartSharing() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = SettingsStore(file: folder.appendingPathComponent("settings.json"))
        let target = try Device(id: "987654321", alias: "测试设备")
        var settings = try configured()
        settings.access = .init(input: true, clipboard: true, files: true, audio: true,
                                autoClipboard: true, pairedAudio: true)
        try store.save(settings)
        let favorites = DeviceBook(store: store, server: settings.server)
        try favorites.add(target)
        let request = try ViewerRequest.paired(target, settings: store.load())
        #expect(request.control && request.clipboard && request.autoClipboard && request.audio && !request.files)
        let viewer = try ViewerRequest(target, settings, control: false, clipboard: true)
        #expect(!viewer.autoClipboard && !viewer.clipboard && !viewer.audio)
        let secrets = MemorySecrets()
        _ = try ViewerPair(settings, id: target.id, secrets: secrets).issue()
        let retry = try SessionRecovery.revalidate(request, alias: target.alias, snapshot: settings, store: store,
                                                   secrets: secrets)
        #expect(retry.trusted && retry.control && !retry.autoClipboard && !retry.clipboard && !retry.audio)
        try favorites.replace(target, with: nil)
        #expect(throws: DeviceIssue.stale) {
            try SessionRecovery.revalidate(request, alias: target.alias, snapshot: settings, store: store,
                                           secrets: secrets)
        }
        let fileRequest = try ViewerRequest(target, settings, files: true, usePassword: true, trusted: true)
        #expect(throws: SettingsIssue.changedOnDisk) {
            try SessionRecovery.revalidate(fileRequest, alias: target.alias, snapshot: settings, store: store,
                                           secrets: secrets)
        }
    }

    @Test func automaticClipboardCannotExceedTheNegotiatedControlAndClipboardScope() throws {
        let grant = #"{"keyboard":true,"clipboard":true,"autoClipboard":true,"epoch":1,"current":0,"screens":[{"index":0,"width":640,"height":480}]}"#
        let scope = try ViewerCapabilities.parse(Data(grant.utf8), after: nil)
        #expect(scope.autoClipboard == true)
        let disabled = grant.replacingOccurrences(of: #""clipboard":true"#, with: #""clipboard":false"#)
        #expect(throws: ViewerError.protocolViolation) {
            try ViewerCapabilities.parse(Data(disabled.utf8), after: nil)
        }
        let offer = #"{"kind":"offer","token":4,"input":true,"clipboard":true,"autoClipboard":true,"direct":false,"peer":"测试","automatic":false,"fps":30,"codec":"h264","quality":"balanced"}"#
        for auto in [false, true] {
            var options = HostOptions()
            options.input = true
            options.exchange = .init(clipboard: true, autoClipboard: auto)
            var gate = HostSessionGate(options: options)
            _ = try gate.receive(HostNotice.parse(Data(#"{"kind":"registered"}"#.utf8)))
            let notice = try HostNotice.parse(Data(offer.utf8))
            if !auto {
                #expect(throws: ViewerError.protocolViolation) { try gate.receive(notice) }
                continue
            }
            _ = try gate.receive(notice)
            let command = try gate.approve(token: 4, width: 640, height: 480, input: false)
            #expect(command.autoClipboard == false)
            let escalation = #"{"kind":"active","token":4,"input":false,"clipboard":false,"autoClipboard":true}"#
            #expect(throws: ViewerError.protocolViolation) { try gate.receive(HostNotice.parse(Data(escalation.utf8))) }
        }
    }
}
