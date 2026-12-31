import Foundation
import Testing

@testable import LingjuNative

struct HostSessionTests {
    func event(_ json: String) throws -> HostNotice { try HostNotice.parse(Data(json.utf8)) }
    let offer =
        #"{"kind":"offer","token":91,"automatic":false,"input":true,"codec":"h264","direct":true,"fps":30,"peer":"示例","quality":"balanced"}"#
    let online = #"{"kind":"registered"}"#
    let active = #"{"kind":"active","token":91,"input":true}"#
    let pointer = #"{"kind":"pointer","token":91,"mask":0,"flags":0,"x":42,"y":20}"#
    let closed = #"{"kind":"ended","cooldown":false}"#
    let sent = #"{"kind":"sent","token":91}"#
    var allowed: HostOptions {
        var v = HostOptions()
        v.input = true
        return v
    }

    @Test func grantRequiresRegistrationCurrentTokenAndLocalApproval() throws {
        var gate = HostSessionGate(options: allowed)
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(offer)) }
        _ = try gate.receive(event(online))
        guard case .offer(let request) = try gate.receive(event(offer)) else {
            Issue.record("no offer")
            return
        }
        #expect(request.peer == "示例" && request.input && !request.automatic)
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(active)) }
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(pointer)) }
        #expect(throws: ViewerError.protocolViolation) {
            try gate.approve(token: 92, width: 640, height: 360, input: true)
        }
        _ = try gate.approve(token: 91, width: 640, height: 360, input: false)
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(active)) }
        _ = try gate.receive(event(#"{"kind":"active","token":91,"input":false}"#))
        #expect(gate.active?.input == false)
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(pointer)) }
    }
    @Test func localRetirementCancelsPendingCallbacksAndReleasesFrameCapacity() throws {
        var gate = HostSessionGate(options: allowed)
        _ = try gate.receive(event(online))
        _ = try gate.receive(event(offer))
        _ = try gate.approve(token: 91, width: 640, height: 360, input: true)
        _ = try gate.receive(event(active))
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(pointer)) }
        let first = gate.reserveFrame(token: 91)
        let second = gate.reserveFrame(token: 91)
        #expect(first && !second)
        _ = try gate.receive(event(sent))
        guard case .input(let op) = try gate.receive(event(pointer)) else {
            Issue.record("no input")
            return
        }
        #expect(op == .pointer(mask: 0, x: 42, y: 20, flags: 0))
        _ = try gate.receive(event(#"{"kind":"readOnly","token":91}"#))
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(pointer)) }
        _ = try gate.close(token: 91)
        _ = try gate.receive(event(sent))
        #expect(gate.active == nil)
        _ = try gate.receive(event(closed))
        #expect(gate.offer == nil && gate.active == nil)
        let stale = gate.reserveFrame(token: 91)
        #expect(!stale)
    }
    @Test func automaticRequestsRequireExplicitLocalModeAndMatchingPermissions() throws {
        var gate = HostSessionGate(options: HostOptions())
        _ = try gate.receive(event(online))
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(offer)) }
        let auto = offer.replacingOccurrences(of: "false", with: "true")
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(auto)) }
        var options = allowed
        options.mode = .unattended
        var unattended = HostSessionGate(options: options)
        _ = try unattended.receive(event(online))
        #expect(throws: ViewerError.protocolViolation) { try unattended.receive(event(offer)) }
        guard case .offer(let r) = try unattended.receive(event(auto)) else {
            Issue.record("missing")
            return
        }
        #expect(r.automatic)
        _ = try unattended.receive(event(#"{"kind":"offline","retry":4}"#))
        #expect(!unattended.registered)
    }

    @Test func pairingRequiresTrustedStandbyAndActiveProofOnEveryVisit() throws {
        let paired = #"{"kind":"active","token":91,"input":true,"paired":true}"#
        for unattended in [false, true] {
            for trusted in [false, true] {
                var options = allowed
                if unattended { options.mode = .unattended }
                var gate = HostSessionGate(options: options, hasTrustedViewer: trusted)
                _ = try gate.receive(event(online))
                let request = unattended ? offer.replacingOccurrences(of: "false", with: "true") : offer
                _ = try gate.receive(event(request))
                _ = try gate.approve(token: 91, width: 640, height: 360, input: true)
                if trusted && unattended {
                    _ = try gate.receive(event(paired))
                    #expect(gate.active?.paired == true)
                    _ = try gate.receive(event(closed))
                    #expect(gate.active == nil)
                    // An unverified next visit cannot inherit the previous
                    // visit's pairing, even if the worker reuses a token.
                    _ = try gate.receive(event(request))
                    _ = try gate.approve(token: 91, width: 640, height: 360, input: true)
                } else {
                    #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(paired)) }
                }
                _ = try gate.receive(event(active))
                #expect(gate.active?.paired == false)
            }
        }
    }
    @Test func malformedAndConflictingNoticesFailClosed() throws {
        for text in ["{}", #"{"kind":"terminal"}"#, #"{"kind":"offer","token":0}"#] {
            #expect(throws: ViewerError.protocolViolation) {
                var gate = HostSessionGate(options: allowed)
                _ = try gate.receive(event(text))
            }
        }
        var gate = HostSessionGate(options: allowed)
        _ = try gate.receive(event(online))
        _ = try gate.receive(event(offer))
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(offer)) }
        #expect(throws: ViewerError.protocolViolation) {
            try gate.approve(token: 91, width: 639, height: 360, input: false)
        }
        #expect(throws: ViewerError.protocolViolation) {
            try gate.approve(token: 91, width: 10_000, height: 720, input: false)
        }
    }
    @Test func invalidPipeHeadersAreRejectedBeforeAllocatingBuffers() async throws {
        for data in [Data([1, 0, 0, 0, 1]), Data([21, 255, 255, 255, 255]), Data([21, 0, 0, 0, 0])] {
            let pipe = Pipe()
            try pipe.fileHandleForWriting.write(contentsOf: data)
            try pipe.fileHandleForWriting.close()
            let reader = HostReader(file: pipe.fileHandleForReading)
            await #expect(throws: ViewerError.protocolViolation) { _ = try await reader.next() }
        }
    }
}

extension HostSessionTests {
    @Test func passwordRequiredEndsAManualConnectionWithoutOpeningACredentialPrompt() throws {
        var gate = ViewerGate()
        try gate.accept(kind: 1, size: 0)
        #expect(throws: ViewerError.passwordRequired) { try gate.accept(kind: 16, size: 0) }
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 9, size: 0) }
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 2, size: 0) }
    }
}

extension HostSessionTests {
    @Test func v040SharingOptionsMigrateWithoutSharingAnything() throws {
        let old = Data(
            #"{"version":1,"mode":"unattended","input":true,"resume":true,"keepAwake":true,"resolution":"automatic"}"#
                .utf8)
        let options = try SettingsJSON.decode(HostOptions.self, old)
        #expect(!options.allowsClipboard && !options.allowsFiles)
        let defaults = try HostOptions.defaults()
        #expect(!defaults.allowsClipboard && !defaults.allowsFiles)
    }
    @Test func clipboardNeedsSeparateNegotiationPictureAndLiveControl() throws {
        let withClipboard = offer.replacingOccurrences(
            of: #""input":true"#, with: #""input":true,"clipboard":true"#)
        let withActive = active.replacingOccurrences(of: #""input":true"#, with: #""input":true,"clipboard":true"#)
        let text = #"{"kind":"clipboard","token":91,"text":"本机示例"}"#
        var denied = HostSessionGate(options: allowed)
        _ = try denied.receive(event(online))
        #expect(throws: ViewerError.protocolViolation) { try denied.receive(event(withClipboard)) }
        var options = allowed
        options.exchange = HostExchange(clipboard: true, files: false)
        var gate = HostSessionGate(options: options)
        _ = try gate.receive(event(online))
        _ = try gate.receive(event(withClipboard))
        _ = try gate.approve(token: 91, width: 640, height: 360, input: true)
        _ = try gate.receive(event(withActive))
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(text)) }
        let reserved = gate.reserveFrame(token: 91)
        #expect(reserved)
        _ = try gate.receive(event(sent))
        guard case .clipboard(let received) = try gate.receive(event(text)) else {
            Issue.record("missing text")
            return
        }
        #expect(received == "本机示例")
        _ = try gate.receive(event(#"{"kind":"clipboardOff","token":91}"#))
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(event(text)) }
        #expect(gate.active?.input == true && gate.active?.clipboard == false)
    }
    @Test func hostClipboardBinaryFramesRejectInvalidPayloads() throws {
        let wire = try HostCommand.clipboard("示例", token: 92)
        #expect(wire == Data([0, 0, 0, 15, 1, 0, 0, 0, 0, 0, 0, 0, 92]) + Data("示例".utf8))
        for text in ["", "a\0b", String(repeating: "a", count: 65537)] {
            #expect(throws: ViewerError.protocolViolation) { try HostCommand.clipboard(text, token: 92) }
        }
    }
}
