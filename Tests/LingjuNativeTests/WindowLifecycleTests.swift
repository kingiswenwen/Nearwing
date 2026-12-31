import AppKit
import CLingju
import Testing
@testable import LingjuNative

@MainActor
struct WindowLifecycleTests {
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func mediaWindowsKeepControlsExplainedAndOutsideThePicture(appearance: NSAppearance.Name) throws {
        _ = NSApplication.shared
        let viewer = SessionWindowController(session: try NativeSession())
        let preview = PreviewWindowController(settings: try ClientSettings.defaults())
        let benchmark = LocalCheckWindowController {
            AppMemory(main: .observed(12 * 1_048_576), viewer: .inactive, host: .inactive, transfer: .inactive)
        }
        defer { viewer.close(); preview.close(); benchmark.close() }
        try viewer.update(.approved(direct: true))
        try viewer.update(.capabilities(.init(epoch: 1, keyboard: false, clipboard: false, current: 0,
                                             screens: [.init(index: 0, width: 1920, height: 1080)])))
        for controller: NSWindowController in [viewer, preview, benchmark] {
            let window = try #require(controller.window)
            window.appearance = NSAppearance(named: appearance)
            if window.styleMask.contains(.resizable) {
                window.setFrame(.init(origin: .zero, size: window.minSize), display: false)
            }
            let root = try #require(window.contentView)
            root.layoutSubtreeIfNeeded()
            let stacks = root.subviews.compactMap { $0 as? NSStackView }
            let controls = (root.subviews + stacks.flatMap(\.arrangedSubviews)).compactMap { $0 as? NSControl }
                .filter { $0 is NSButton || $0 is NSSwitch || ($0 as? NSTextField)?.isEditable == true }
            #expect(!controls.isEmpty)
            let video = root.subviews.first { $0 is VideoSurface }
            var rects = [NSRect]()
            for control in controls {
                #expect(control.toolTip?.isEmpty == false)
                #expect(control.accessibilityHelp()?.isEmpty == false)
                if let picker = control as? NSPopUpButton {
                    for item in picker.itemArray where !item.isSeparatorItem {
                        #expect(item.toolTip?.isEmpty == false)
                    }
                }
                if control.isHidden { continue }
                let frame = control.convert(control.alignmentRect(forFrame: control.bounds), to: root)
                #expect(!frame.isEmpty && root.bounds.contains(frame))
                #expect(video?.frame.intersects(frame) != true)
                #expect(!rects.contains { $0.intersects(frame) })
                rects.append(frame)
            }
        }
        #expect(!preview.running && !benchmark.testing && !benchmark.polling)
    }

    @Test(arguments: [true, false])
    func disconnectReleasesTheDesktopBeforeOfferingManualReview(direct: Bool) throws {
        _ = NSApplication.shared
        let panel = SessionWindowController(session: try NativeSession())
        let root = try #require(panel.window?.contentView)
        let handle = panel.session.handle
        var choices = [ConnectionAction]()
        var closed = false
        panel.onClose = { closed = true }
        panel.onConnectionAction = { choices.append($0) }
        panel.onDesktopAction = { _ in Issue.record("unexpected desktop action") }
        panel.onAvailable = { Issue.record("unexpected picture") }
        try panel.update(.waiting)
        try panel.update(.approved(direct: direct))
        try panel.update(.capabilities(.init(epoch: 1, keyboard: true, clipboard: true, current: 0,
                                             screens: [.init(index: 0, width: 320, height: 180)])))
        let buttons = root.subviews.compactMap { $0 as? NSButton }
        let end = try #require(buttons.first { $0.title == "断开" })
        end.performClick(nil)
        #expect(!closed && choices.isEmpty && end.title == "关闭")
        #expect(panel.session.stage == .closed && lj_session_stage(handle) == 0)
        #expect(!panel.hasLiveSession && panel.targetID == nil && panel.scope == nil && !panel.controlling)
        #expect(panel.onAvailable == nil && panel.onDesktopAction == nil)
        let notice = try #require(root.subviews.compactMap { $0 as? ConnectionProblem }.first)
        root.layoutSubtreeIfNeeded()
        #expect(notice.problem.title == "连接已结束" && notice.actionButton.title == "重新连接…")
        #expect(notice.actionButton.toolTip?.contains("授权") == true)
        #expect(!notice.isHidden && notice.bounds.contains(notice.actionButton.frame))
        let delayed = try #require(notice.onChoose)
        notice.actionButton.performClick(nil)
        #expect(choices == [.review] && panel.session.handle == 0)
        end.performClick(nil)
        #expect(closed && panel.onConnectionAction == nil && notice.superview == nil)
        delayed(.review)
        #expect(choices == [.review])
    }

    @Test(arguments: [true, false])
    func cancellingAnAttemptOrClosingAnApprovedWindowDoesNotOfferAnotherSession(approved: Bool) throws {
        _ = NSApplication.shared
        let panel = SessionWindowController(session: try NativeSession())
        let root = try #require(panel.window?.contentView)
        var closed = false
        panel.onClose = { closed = true }
        panel.onConnectionAction = { _ in Issue.record("unexpected review") }
        try panel.update(.waiting)
        if approved {
            try panel.update(.approved(direct: false))
            panel.window?.close()
        } else {
            let cancel = try #require(root.subviews.compactMap { $0 as? NSButton }.first { $0.title == "取消" })
            cancel.performClick(nil)
        }
        #expect(closed && panel.session.stage == .closed && panel.onConnectionAction == nil)
        #expect(!root.subviews.contains { $0 is ConnectionProblem })
    }

    @Test func reverseControlNeedsALivePictureAndCannotFollowAClosedSession() async throws {
        _ = NSApplication.shared
        let panel = SessionWindowController(session: try NativeSession())
        defer { panel.close() }
        var actions = [SessionWindowController.DesktopAction]()
        panel.onDesktopAction = { actions.append($0) }
        let root = try #require(panel.window?.contentView)
        let bar = try #require(root.subviews.compactMap { $0 as? NSStackView }.first)
        let tag = SessionWindowController.DesktopAction.reverse.rawValue
        let matching = bar.arrangedSubviews.compactMap { ($0 as? NSPopUpButton)?.menu?.item(withTag: tag) }
        let item = try #require(matching.first)
        let action = try #require(item.action)
        try panel.update(.waiting)
        try panel.update(.approved(direct: false))
        try panel.update(.capabilities(.init(epoch: 1, keyboard: true, clipboard: true, current: 0,
                                             screens: [.init(index: 0, width: 320, height: 180)])))
        #expect(!item.isHidden && !item.isEnabled)
        let media = LocalMedia(codec: .h264, fps: 30, kbps: 800)
        let board = CalibrationBoard(dimensions: CGSize(width: 320, height: 180))
        let frame = try await media.render(board: board, source: nil, pts: 0)
        try await panel.consume(.picture(frame.frame, .h264))
        #expect(!item.isHidden && item.isEnabled && item.target === panel)
        try panel.update(.recovering)
        #expect(!item.isEnabled)
        panel.close()
        #expect(panel.scope == nil && !panel.controlling && panel.onDesktopAction == nil)
        _ = NSApp.sendAction(action, to: panel, from: item)
        #expect(actions.isEmpty && panel.session.stage == .closed)
    }

    @Test func closingWindowRetiresHandleBeforeQueuedCallback() async throws {
        _ = NSApplication.shared
        let controller = SessionWindowController(session: try NativeSession())
        let handle = controller.session.handle
        let delayed = Task { @MainActor in lj_fixture_frame(handle, 55) }
        let window = try #require(controller.window)
        #expect(!window.isVisible)
        window.close()
        #expect(controller.session.stage == .closed)
        #expect(await delayed.value == false)
        #expect(lj_session_stage(handle) == 0)
    }

    @Test func queuedPixelsDoNotFollowReopenedWindow() throws {
        _ = NSApplication.shared
        let first = SessionWindowController(session: try NativeSession())
        let second = SessionWindowController(session: try NativeSession())
        #expect(lj_fixture_frame(first.session.handle, 23))
        let window = try #require(first.window)
        window.close()
        #expect(first.session.stage == .closed)
        #expect(second.session.stage == .connecting)
        #expect(!second.session.readFrame { _, _, _, _ in Issue.record("other window's frame") })
        second.close()
    }
}
