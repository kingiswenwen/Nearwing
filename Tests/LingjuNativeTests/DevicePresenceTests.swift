import AppKit
import Testing
@testable import LingjuNative

@MainActor
struct DevicePresenceTests {
    @Test func onlyAnExplicitDirectoryReplyIndicatesOffline() {
        #expect(DevicePresence(after: ViewerError.offlineDevice) == .offline)
        for error: ViewerError? in [nil, .timedOut, .unknownDevice, .directoryUnavailable,
                                    .declined, .pairingRejected, .interrupted, .revoked, .ended] {
            #expect(DevicePresence(after: error) == .unknown)
        }
    }

    @Test func desktopRequiresApprovalAndWithdrawsOnlineWhileStalled() throws {
        _ = NSApplication.shared
        let panel = SessionWindowController(session: try NativeSession())
        var states: [DevicePresence] = []
        panel.onPresence = { states.append($0) }
        panel.onConnectionAction = { _ in Issue.record("Unexpected connection request") }
        try panel.update(.waiting)
        #expect(states.isEmpty)
        try panel.update(.approved(direct: true))
        for idle in [0, 7999, 8000, 9000, 0, 0] {
            try panel.update(.statistics(.init(videoKbps: 0, rttMs: nil, idleMs: idle)))
        }
        #expect(states == [.online, .unknown, .online])
        let root = try #require(panel.window?.contentView)
        let end = try #require(root.subviews.compactMap { $0 as? NSButton }.first { $0.title == "断开" })
        end.performClick(nil)
        #expect(states.last == .unknown && panel.onPresence == nil)
        states.append(.connecting)
        panel.close()
        #expect(states.last == .connecting)
    }

    @Test func singleFileCompletionReleasesPresenceBeforeWindowCloses() throws {
        _ = NSApplication.shared
        let panel = TransferWindowController(alias: "测试")
        var states: [DevicePresence] = []
        panel.onPresence = { states.append($0) }
        try panel.update(.waiting)
        #expect(states.isEmpty)
        try panel.update(.approved(direct: false))
        let page = #"{"state":"list","epoch":1,"directory":"/","atRoot":true,"direction":"upload","entries":[]}"#
        try panel.update(.files(TransferNotice.parse(Data(page.utf8))))
        #expect(states == [.online])
        try panel.update(.files(TransferNotice.parse(Data(#"{"state":"done"}"#.utf8))))
        #expect(states == [.online, .unknown] && panel.onPresence == nil)
        states.append(.connecting)
        panel.close()
        #expect(states.last == .connecting)
    }
}
