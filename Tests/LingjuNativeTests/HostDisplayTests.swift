import AppKit
import Testing

@testable import LingjuNative

struct HostDisplayTests {
    func screen(_ id: UInt32, _ w: Int, _ h: Int) -> HostDisplay {
        .init(
            id: id, uuid: UUID().uuidString, name: "显示器",
            bounds: CGRect(x: -Int(id) * w, y: 0, width: w, height: h),
            pixels: CGSize(width: w, height: h))
    }
    @Test func onlyRememberedDisplaysMayBeSharedAcrossReorderingOrHotplug() throws {
        let a = screen(1, 1920, 1080)
        let b = screen(2, 1080, 1920)
        let c = screen(3, 1280, 720)
        var options = HostOptions()
        options.displayUUID = a.uuid
        #expect(try options.screens(in: [c, a, b]) == [a])
        options.additionalDisplays = [b.uuid]
        #expect(try options.screens(in: [c, b, a]) == [a, b])
        #expect(throws: HostIssue.displayUnavailable) { try options.screens(in: [a, c]) }
        options.additionalDisplays = [a.uuid]
        #expect(throws: HostIssue.invalidIdentity) { try options.screens(in: [a, b, c]) }
        options.additionalDisplays = [UUID().uuidString]
        #expect(throws: HostIssue.displayUnavailable) { try options.screens(in: [b, a, c]) }
    }

    @Test func switchingDisplayStartsANewMediaEpochAndDropsEarlyKeys() throws {
        var options = HostOptions()
        options.input = true
        options.displayUUID = UUID().uuidString
        options.additionalDisplays = [UUID().uuidString]
        var gate = HostSessionGate(options: options)
        func accept(_ json: String) throws -> HostEffect { try gate.receive(HostNotice.parse(Data(json.utf8))) }
        _ = try accept(#"{"kind":"registered"}"#)
        _ = try accept(
            #"{"kind":"offer","token":19,"input":true,"peer":"Mac","direct":true,"automatic":false,"fps":30,"codec":"h264","quality":"balanced"}"#
        )
        _ = try gate.approve(
            token: 19, width: 640, height: 360, input: true, others: [.init(width: 360, height: 640)])
        _ = try accept(#"{"kind":"active","token":19,"input":true}"#)
        let first = gate.reserveFrame(token: 19)
        #expect(first)
        #expect(throws: ViewerError.protocolViolation) {
            try accept(#"{"kind":"display","token":19,"stream":120,"index":2}"#)
        }
        guard case .display(let next) = try accept(#"{"kind":"display","token":19,"stream":120,"index":1}"#) else {
            Issue.record("Display change missing")
            return
        }
        #expect(next.width == 360 && next.height == 640 && next.index == 1 && next.frameToken == 120)
        let old = gate.reserveFrame(token: 19)
        let fresh = gate.reserveFrame(token: 120)
        #expect(!old && fresh)
        _ = try accept(#"{"kind":"sent","token":19,"stream":19}"#)
        let key = #"{"kind":"key","token":19,"code":55,"down":true,"press":false}"#
        #expect(throws: ViewerError.protocolViolation) { try accept(key) }
        _ = try accept(#"{"kind":"sent","token":19,"stream":120}"#)
        guard case .input(.key(_, true, false)) = try accept(key) else {
            Issue.record("No key after new frame")
            return
        }
        #expect(throws: ViewerError.protocolViolation) {
            try accept(#"{"kind":"display","token":19,"stream":120,"index":0}"#)
        }
    }

    @Test func secondDisplayIsEncodedWithItsOwnIndex() async throws {
        let o = HostOffer(
            token: 2, peer: "Mac", input: false, automatic: false, direct: true, codec: .h264, fps: 30,
            quality: .balanced)
        var g = HostGrant(offer: o, width: 640, height: 360, input: false)
        g.index = 1
        let encoder = HostEncoder(grant: g, maxKbps: 0)
        let buffer = try FrameEncoder(width: 640, height: 360, fps: 30, kbps: 1500, codec: .h264).buffer()
        try CalibrationBoard(dimensions: .init(width: 640, height: 360)).paint(buffer, time: 1)
        let picture = try await encoder.encode(.init(pixel: buffer), pts: 0, refresh: true, quality: .balanced)
        let wire = try HostCommand.video(picture, token: 1).dropFirst(13)
        guard case .video(.h264, 1, _, true, _) = try DeskPacket.unpack(wire).first else {
            Issue.record("Wrong display metadata")
            return
        }
    }
}
