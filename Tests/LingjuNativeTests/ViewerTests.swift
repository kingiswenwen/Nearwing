import AppKit
import Testing

@testable import LingjuNative

struct ViewerTests {
    @MainActor @Test func pairedReviewStartsFromSavedPreferencesAndDiscardsOneOffChanges() throws {
        _ = NSApplication.shared
        var settings = try ClientSettings.defaults()
        settings.server = .init(idServer: "id.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        settings.access = .init(input: true, clipboard: true, files: true, audio: true, autoClipboard: true, pairedAudio: true)
        let device = try Device(id: "123456789", alias: "测试")
        let choice = AuthenticationPrompt.attachDesktopChoice(to: WorkspaceAlert(), access: settings.access, pairedDevice: device)
        let view = try choice.request(device, settings: settings, control: false)
        #expect(view.trusted && view.usePassword && !view.control && view.audio && !view.clipboard)
        let initial = try choice.request(device, settings: settings, control: true)
        #expect(initial.trusted && initial.control && initial.autoClipboard && initial.audio)
        #expect(choice.method.titleOfSelectedItem?.contains("配对") == true)
        choice.clipboard.selectItem(at: 1)
        choice.audio.state = .on
        let control = try choice.request(device, settings: settings, control: true)
        #expect(control.trusted && control.control && control.clipboard && !control.autoClipboard && control.audio)
        let other = try Device(id: "987654321", alias: "其他")
        #expect(throws: DeviceIssue.stale) { try choice.request(other, settings: settings, control: true) }
        for index in [1, 0, 2] {
            choice.method.selectItem(at: index)
            choice.syncChoice()
            let next = try choice.request(device, settings: settings, control: true)
            #expect(next.trusted == (index == 2) && next.usePassword == (index != 0))
            #expect(next.clipboard == (index == 2) && next.autoClipboard == (index == 2) && next.audio == (index == 2))
        }
        settings.access.pairedAudio = false
        let limited = AuthenticationPrompt.attachDesktopChoice(to: WorkspaceAlert(), access: settings.access, pairedDevice: device)
        #expect(limited.audio.isEnabled && !limited.requestsAudio)
        limited.audio.state = .on
        #expect(try limited.request(device, settings: settings, control: true).audio)
        #expect(try !ViewerRequest.paired(device, settings: settings).audio)
        #expect(AuthenticationPrompt.attachChoice(to: WorkspaceAlert()).numberOfItems == 2)
        let ordinary = AuthenticationPrompt.attachDesktopChoice(to: WorkspaceAlert(), access: settings.access)
        #expect(ordinary.method.numberOfItems == 2 && ordinary.method.indexOfSelectedItem == 0)
        #expect(try !ordinary.request(device, settings: settings, control: true).trusted)
    }

    @MainActor @Test func pairedSheetAndShortcutAgreeAcrossSavedPermissionCombinations() throws {
        _ = NSApplication.shared
        var settings = try ClientSettings.defaults()
        settings.server = .init(idServer: "id.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        let target = try Device(id: "123456789", alias: "测试设备")
        let vault = MemorySecrets()
        _ = try ViewerPair(settings, id: target.id, secrets: vault).issue()
        for bits in 0..<32 {
            let keyboard = bits & 1 != 0, clipboard = bits & 2 != 0, sync = bits & 4 != 0
            let sound = bits & 8 != 0, paired = bits & 16 != 0
            settings.access = .init(input: keyboard, clipboard: clipboard, files: true, audio: sound,
                                    autoClipboard: sync, pairedAudio: paired)
            let shortcut = try #require(try ViewerPair.shortcut(target, settings: settings, secrets: vault))
            let sheet = AuthenticationPrompt.attachDesktopChoice(to: WorkspaceAlert(), access: settings.access, pairedDevice: target)
            let reviewed = try sheet.request(target, settings: settings, control: true)
            for request in [shortcut, reviewed] {
                #expect(request.trusted && request.usePassword && !request.files)
                #expect(request.control == keyboard)
                #expect(request.clipboard == (keyboard && clipboard))
                #expect(request.autoClipboard == (keyboard && clipboard && sync))
                #expect(request.audio == (sound && paired))
            }
        }
    }

    @MainActor @Test func clipboardChoiceIsScopedToThisControlRequest() throws {
        _ = NSApplication.shared
        var settings = try ClientSettings.defaults()
        settings.server = .init(idServer: "id.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        settings.access = .init(input: true, clipboard: true, files: false, audio: true, autoClipboard: true)
        let device = try Device(id: "123456789", alias: "测试")
        let alert = WorkspaceAlert()
        let choice = AuthenticationPrompt.attachDesktopChoice(to: alert, access: settings.access)
        func request(_ control: Bool = true) throws -> ViewerRequest {
            try choice.request(device, settings: settings, control: control)
        }
        #expect(try !request().clipboard)
        choice.clipboard.selectItem(at: 1)
        let manual = try request()
        #expect(manual.clipboard && !manual.autoClipboard && !manual.audio)
        choice.clipboard.selectItem(at: 2)
        #expect(try request().autoClipboard)
        #expect(try !request(false).clipboard)
        choice.method.selectItem(at: 1)
        choice.syncChoice()
        #expect(try !request().clipboard)
        #expect(try request().usePassword)
        #expect(settings.access.syncsText)
        settings.access.autoClipboard = false
        let limited = AuthenticationPrompt.attachDesktopChoice(to: WorkspaceAlert(), access: settings.access)
        #expect(limited.clipboard.item(at: 2)?.isEnabled == false)
        limited.clipboard.selectItem(at: 2)
        #expect(try !limited.request(device, settings: settings, control: true).clipboard)
        settings.access.clipboard = false
        let disabled = AuthenticationPrompt.attachDesktopChoice(to: WorkspaceAlert(), access: settings.access)
        #expect(!disabled.clipboard.isEnabled)
        disabled.clipboard.selectItem(at: 1)
        #expect(try !disabled.request(device, settings: settings, control: true).clipboard)
    }

    @Test func requestRejectsMissingProfileOrUnsupportedRouting() throws {
        var settings = try ClientSettings.defaults()
        let device = try Device(id: "123456789", alias: "测试")
        #expect(throws: SettingsIssue.noServer) { try ViewerRequest(device, settings) }
        settings.server = ServerProfile(
            idServer: "private.example.test:30116",
            relayServer: "relay.example.test:30117", publicKey: Data(1...32).base64EncodedString())
        settings.connection.proxy = .system
        #expect(throws: ViewerError.proxy) { try ViewerRequest(device, settings) }
        settings.connection.proxy = .direct
        settings.display.codec = .vp9
        settings.display.chroma444 = true
        let high = try ViewerRequest(device, settings)
        #expect(high.codec == "vp9" && high.chroma444)
        settings.display.codec = .automatic
        settings.connection.strategy = .directOnly
        let request = try ViewerRequest(device, settings)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        #expect(json["id"] as? String == device.id)
        #expect(json["strategy"] as? String == "directOnly")
        #expect(json["idServer"] as? String == settings.server?.idServer)
        #expect(json["password"] == nil)
        #expect(json["access"] == nil)
    }

    @Test func beforeApprovalAndAfterDenialNoVideoIsAccepted() throws {
        var gate = ViewerGate()
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 4, size: 1) }
        try gate.accept(kind: 1, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 4, size: 1) }
        #expect(throws: ViewerError.approvalLost) { try gate.accept(kind: 5, size: 0) }
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 2, size: 0) }
    }

    @Test func disconnectReportsHowFarTheConnectionGotWithoutGuessingAtTheCause() throws {
        var gate = ViewerGate()
        #expect(throws: ViewerError.setupLost) { try gate.accept(kind: 5, size: 0) }
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 1, size: 0) }
        var active = ViewerGate()
        try active.accept(kind: 1, size: 0)
        try active.accept(kind: 3, size: 0)
        #expect(throws: ViewerError.ended) { try active.accept(kind: 5, size: 0) }
        #expect(ConnectionProblemDescription(ViewerError.approvalLost).action == .review)
    }

    @Test func headerLimitsAndStateChanges() throws {
        var gate = ViewerGate()
        try gate.accept(kind: 1, size: 0)
        try gate.accept(kind: 3, size: 0)
        try gate.accept(kind: 4, size: 32)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 4, size: 8_388_609) }
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 4, size: 0) }
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 1, size: 0) }
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 99, size: 0) }
    }
}

extension ViewerTests {
    private func packet(_ tag: UInt8, payload: Data = Data()) -> Data {
        var result = Data([tag])
        var size = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &size) { result.append(contentsOf: $0) }
        result.append(payload)
        return result
    }

    @Test func clipboardFramesRemainExactIncludingLeadingSignatureAndRejectInvalidUTF8() async throws {
        let pipe = Pipe()
        let reader = ViewerReader(output: pipe.fileHandleForReading)
        let scope = Data(
            #"{"epoch":1,"keyboard":true,"clipboard":true,"current":0,"screens":[{"index":0,"width":640,"height":480}]}"#.utf8)
        let source = Data("\u{FEFF}家庭 → 公司 👩🏽‍💻\t e\u{301}\r\n  ".utf8)
        var frames = packet(1) + packet(2) + packet(6, payload: scope)
        frames += packet(7, payload: source) + packet(7, payload: Data([0xff]))
        try pipe.fileHandleForWriting.write(contentsOf: frames)
        try pipe.fileHandleForWriting.close()
        for _ in 0..<3 { _ = try await reader.next() }
        guard case .clipboard(let text, 1) = try await reader.next() else {
            Issue.record("Missing clipboard offer")
            return
        }
        #expect(Data(text.utf8) == source)
        await #expect(throws: ViewerError.protocolViolation) { _ = try await reader.next() }
    }

    @Test func videoReaderDecodesOnlyAfterApprovalThroughAPrivatePipe() async throws {
        let engine = try FrameEncoder(width: 160, height: 90, fps: 30, kbps: 1200, codec: .h264)
        let frame = try engine.buffer()
        try CalibrationBoard(dimensions: CGSize(width: 160, height: 90)).paint(frame, time: 0)
        let wire = try engine.compress(frame, pts: 0).encoded()
        let pipe = Pipe()
        let reader = ViewerReader(output: pipe.fileHandleForReading)
        let bytes = packet(1) + packet(2) + packet(4, payload: wire) + packet(5)
        let writer = Task.detached {
            try pipe.fileHandleForWriting.write(contentsOf: bytes.prefix(3))
            try pipe.fileHandleForWriting.write(contentsOf: bytes.dropFirst(3))
            try pipe.fileHandleForWriting.close()
        }
        guard case .waiting = try await reader.next() else {
            Issue.record("Missing approval")
            return
        }
        guard case .approved(true) = try await reader.next() else {
            Issue.record("Missing route")
            return
        }
        guard case .picture(let image, .h264) = try await reader.next() else {
            Issue.record("Missing frame")
            return
        }
        #expect(image.size == CGSize(width: 160, height: 90))
        await #expect(throws: ViewerError.ended) { _ = try await reader.next() }
        try await writer.value
    }

    @Test func malformedTransportIsRejectedBeforePayloadAllocation() async throws {
        for bytes in [Data([4, 0xff, 0xff, 0xff, 0xff]), Data([4, 0, 0, 0, 1]), Data([1, 0, 0, 0, 5])] {
            let pipe = Pipe()
            try pipe.fileHandleForWriting.write(contentsOf: bytes)
            try pipe.fileHandleForWriting.close()
            let reader = ViewerReader(output: pipe.fileHandleForReading)
            await #expect(throws: ViewerError.protocolViolation) { _ = try await reader.next() }
        }
    }
}

extension ViewerTests {
    @Test func missingReferenceWaitsForAKeyframeInsteadOfClosing() async throws {
        let pipe = Pipe()
        let reader = ViewerReader(output: pipe.fileHandleForReading)
        let delta = try DeskPacket.video(
            codec: .h264, display: 0, pts: 0, key: false,
            data: Data([0, 0, 0, 1, 0x41, 0x88])
        ).encoded()
        let red = try #require(Data(base64Encoded: "okmDQgAAfgBewAcEg4MJQAAGYAAAXkf//w5iAf////3FNj3////qx1hdAA=="))
        let key = try DeskPacket.video(codec: .vp9, display: 0, pts: 1, key: true, data: red).encoded()
        let payload = packet(1) + packet(3) + packet(4, payload: delta) + packet(4, payload: key)
        try pipe.fileHandleForWriting.write(contentsOf: payload)
        try pipe.fileHandleForWriting.close()
        _ = try await reader.next()
        _ = try await reader.next()
        guard case .recovering = try await reader.next() else {
            Issue.record("Should wait for sync")
            return
        }
        guard case .picture(let image, .vp9) = try await reader.next() else {
            Issue.record("Keyframe lost")
            return
        }
        #expect(image.size == CGSize(width: 64, height: 48))
    }
}

extension ViewerTests {
    @Test func authenticationChoiceIsOnlyPerSession() throws {
        var settings = try ClientSettings.defaults()
        settings.server = ServerProfile(
            idServer: "id.example.test:21116",
            relayServer: "relay.example.test:21117", publicKey: Data(1...32).base64EncodedString())
        let device = try Device(id: "123456789", alias: "示例")
        let manual = try ViewerRequest(device, settings)
        let explicit = try ViewerRequest(device, settings, usePassword: true)
        #expect(!manual.usePassword)
        let json = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(explicit)) as? [String: Any])
        #expect(json["usePassword"] as? Bool == true)
        #expect(json["password"] == nil)
        #expect(json["code"] == nil)
        #expect(!String(decoding: try JSONEncoder().encode(settings), as: UTF8.self).contains("usePassword"))
    }

    @Test func unsolicitedOrRepeatedChallengesFailClosed() throws {
        var manual = ViewerGate()
        try manual.accept(kind: 1, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try manual.accept(kind: 9, size: 0) }
        try manual.accept(kind: 10, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try manual.accept(kind: 10, size: 0) }
        var gate = ViewerGate(files: true, usePassword: true)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 9, size: 0) }
        try gate.accept(kind: 1, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 10, size: 0) }
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 2, size: 0) }
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 9, size: 8) }
        try gate.accept(kind: 9, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 9, size: 0) }
        try gate.accept(kind: 10, size: 0)
        try gate.accept(kind: 3, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 10, size: 0) }
        try gate.accept(kind: 8, size: 1)
    }

    @Test func deniedCredentialEndsThePipeWithoutRetry() async throws {
        let pipe = Pipe()
        let reader = ViewerReader(output: pipe.fileHandleForReading, usePassword: true)
        try pipe.fileHandleForWriting.write(contentsOf: packet(1) + packet(9) + packet(10) + packet(11) + packet(2))
        try pipe.fileHandleForWriting.close()
        guard case .waiting = try await reader.next(), case .credential(false) = try await reader.next(),
            case .credential(true) = try await reader.next()
        else {
            Issue.record("Challenge lost")
            return
        }
        await #expect(throws: ViewerError.authenticationFailed) { _ = try await reader.next() }
        await #expect(throws: ViewerError.protocolViolation) { _ = try await reader.next() }
    }

    @Test func credentialsHaveABoundedDedicatedBinaryFrame() throws {
        try CredentialFrame.withBytes("示例", second: false) { bytes in
            #expect(bytes == Data([0, 0, 0, 7, 0]) + Data("示例".utf8))
        }
        try CredentialFrame.withBytes("001234", second: true) { bytes in
            #expect(bytes == Data([0, 0, 0, 7, 1]) + Data("001234".utf8))
        }
        for (value, second) in [
            ("", false), ("\0", false), (String(repeating: "x", count: 1025), false),
            ("12345", true), ("1234a6", true), ("１２３４５６", true)
        ] {
            #expect(throws: ViewerError.invalidCredential) {
                try CredentialFrame.withBytes(value, second: second) { _ in Issue.record("Invalid credential") }
            }
        }
    }
}

extension ViewerTests {
    @Test func measuresOnlyApprovedVideoAndRejectsInvalidCursorPositions() async throws {
        let pipe = Pipe()
        let reader = ViewerReader(output: pipe.fileHandleForReading)
        let capabilities = Data(
            #"{"epoch":1,"keyboard":false,"clipboard":false,"current":0,"screens":[{"index":0,"width":640,"height":480}]}"#
                .utf8)
        var data = packet(1) + packet(2) + packet(6, payload: capabilities)
        data += packet(13, payload: Data(#"{"videoKbps":3400,"rttMs":null}"#.utf8))
        data += packet(14, payload: Data([0, 0, 1, 64, 0, 0, 0, 240])) + packet(14)
        data += packet(14, payload: Data([0, 0, 2, 128, 0, 0, 0, 240]))
        try pipe.fileHandleForWriting.write(contentsOf: data)
        try pipe.fileHandleForWriting.close()
        for _ in 0..<3 { _ = try await reader.next() }
        guard case .statistics(let sample) = try await reader.next() else {
            Issue.record("Missing stats")
            return
        }
        #expect(sample.videoKbps == 3400 && sample.rttMs == nil)
        guard case .cursor(let position) = try await reader.next() else {
            Issue.record("Missing position")
            return
        }
        #expect(position == CGPoint(x: 0.5, y: 0.5))
        guard case .cursor(nil) = try await reader.next() else {
            Issue.record("Stale position")
            return
        }
        await #expect(throws: ViewerError.protocolViolation) { _ = try await reader.next() }
        for bytes in [#"{"videoKbps":-8,"rttMs":3}"#, #"{"videoKbps":400,"rttMs":60000}"#] {
            #expect(throws: ViewerError.protocolViolation) { try LinkSample.parse(Data(bytes.utf8)) }
        }
    }

    @Test func rejectsDiagnosticsOutsideDesktopMode() throws {
        for files in [true, false] {
            var gate = ViewerGate(files: files)
            try gate.accept(kind: 1, size: 0)
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 13, size: 32) }
            try gate.accept(kind: 2, size: 0)
            if files {
                #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 13, size: 32) }
                #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 14, size: 8) }
            }
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 14, size: 7) }
            if !files { try gate.accept(kind: 13, size: 215) }
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 13, size: 257) }
        }
    }
}

extension ViewerTests {
    @Test func specificFailuresEndAnAttemptAndCannotBeSentAfterApproval() throws {
        for (tag, reason) in [
            (UInt8(17), ViewerError.unverified), (18, .timedOut), (19, .declined), (20, .policyRejected),
            (25, .unknownDevice), (26, .offlineDevice), (27, .directoryUnavailable), (28, .directoryIdentity),
            (29, .directoryRejected), (30, .relayUnavailable), (31, .directUnavailable)
        ] {
            var gate = ViewerGate()
            if tag == 19 { try gate.accept(kind: 1, size: 0) }
            var fileGate = ViewerGate(files: true)
            #expect(throws: ViewerError.protocolViolation) { try fileGate.accept(kind: tag, size: 1) }
            #expect(throws: reason) { try fileGate.accept(kind: tag, size: 0) }
            #expect(throws: reason) { try gate.accept(kind: tag, size: 0) }
            #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 1, size: 0) }
            var active = ViewerGate()
            try active.accept(kind: 1, size: 0)
            try active.accept(kind: 3, size: 0)
            #expect(throws: ViewerError.protocolViolation) { try active.accept(kind: tag, size: 0) }
        }
    }
    @Test func refreshRequestsAreBoundedAndResetAfterAValidFrame() {
        var recovery = KeyframeRequests()
        let attempts = [0.0, 0.01, 0.4, 1.9, 2.0, 2.01, 4.0, 6.0, 9.0].map { recovery.shouldRefresh(now: $0) }
        #expect(attempts == [true, false, false, false, true, false, true, false, false])
        recovery.recovered()
        let again = recovery.shouldRefresh(now: 9.01)
        #expect(again)
    }
    @Test func aStalledLinkRevokesInputUntilANewPictureArrives() {
        var status = LiveInputPolicy()
        #expect(!status.ready)
        status.picture()
        #expect(status.ready)
        status.heartbeat(idleMS: 8000)
        #expect(!status.ready)
        status.heartbeat(idleMS: 70)
        #expect(!status.ready)
        status.picture()
        #expect(status.ready)
        status.waitForFrame()
        #expect(!status.ready)
    }
}

extension ViewerTests {
    @Test func largePrivateFramesStaySeparateAcrossShortReadsAndAnEarlyClose() async throws {
        let pipe = Pipe()
        let data = Data((0..<1_048_624).map { UInt8(truncatingIfNeeded: $0) })
        let writer = Task.detached {
            var n = 0
            while n < data.count {
                let end = min(n + 7919, data.count)
                try pipe.fileHandleForWriting.write(contentsOf: data[n..<end])
                n = end
            }
            try pipe.fileHandleForWriting.write(contentsOf: Data([13, 14, 15]))
            try pipe.fileHandleForWriting.close()
        }
        defer { try? pipe.fileHandleForReading.close() }
        let buffer = try SharedPipe.readExactly(
            data.count, from: pipe.fileHandleForReading, onEOF: ViewerError.ended)
        #expect(buffer == data)
        #expect(
            try SharedPipe.readExactly(1, from: pipe.fileHandleForReading, onEOF: ViewerError.ended) == Data([13]))
        #expect(throws: HostIssue.interrupted) {
            try SharedPipe.readExactly(3, from: pipe.fileHandleForReading, onEOF: HostIssue.interrupted)
        }
        #expect(throws: ViewerError.protocolViolation) {
            try SharedPipe.readExactly(8_388_609, from: pipe.fileHandleForReading, onEOF: ViewerError.ended)
        }
        try await writer.value
    }
}

extension ViewerTests {
    @MainActor @Test func connectionChoicesExplainEachOptionAndKeepControlsSeparate() throws {
        _ = NSApplication.shared
        let target = try Device(id: "123456789", alias: "测试")
        for paired in [false, true] {
            for audio in [false, true] {
                let alert = WorkspaceAlert()
                let permissions = ClientSettings.Access(input: true, clipboard: true, files: false, audio: audio)
                let choice = AuthenticationPrompt.attachDesktopChoice(to: alert, access: permissions,
                                                                        pairedDevice: paired ? target : nil)
                let visible = choice.subviews.filter { !$0.isHidden }
                for (index, view) in visible.enumerated() {
                    let hint = try #require(view.toolTip)
                    #expect(!hint.isEmpty && view.accessibilityHelp() == hint)
                    #expect(choice.bounds.contains(view.frame))
                    #expect(!visible.prefix(index).contains { $0.frame.intersects(view.frame) })
                }
                for popup in [choice.method, choice.clipboard] {
                    #expect(popup.itemArray.allSatisfy { $0.toolTip != nil })
                }
                #expect(!choice.requestsAudio && choice.audio.isHidden == !audio)
            }
        }
    }
}
