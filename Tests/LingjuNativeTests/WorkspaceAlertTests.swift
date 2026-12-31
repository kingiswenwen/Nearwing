import AppKit
import Testing
@testable import LingjuNative

@MainActor
struct WorkspaceAlertTests {
    @Test func inputConfirmationWaitsForBothFieldsAndTabNeverSubmits() throws {
        _ = NSApplication.shared
        let prompt = WorkspaceStyle.alert("key")
        defer { prompt.window.close() }
        let first = NSSecureTextField()
        let second = NSSecureTextField()
        let form = NSStackView(views: [first, second])
        form.orientation = .vertical
        form.frame = NSRect(x: 0, y: 0, width: 396, height: 74)
        prompt.accessoryView = form
        let accept = prompt.addButton(withTitle: "使用密码")
        let cancel = prompt.addButton(withTitle: "取消")
        prompt.requireInput([first, second])
        prompt.layout()
        #expect(!accept.isEnabled && cancel.isEnabled)
        for field in [first, second] {
            #expect(field.target === prompt && field.action != nil && field.cell?.sendsActionOnEndEditing == false)
            field.stringValue = "示例"
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
            #expect(accept.isEnabled == (field === second))
        }
        second.stringValue = ""
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: second)
        #expect(!accept.isEnabled && cancel.isEnabled)
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func longNoticesKeepAllActionsVisible(appearance: NSAppearance.Name) throws {
        _ = NSApplication.shared
        let prompt = WorkspaceStyle.alert("lock.shield", warning: true)
        prompt.window.appearance = NSAppearance(named: appearance)
        defer { prompt.window.close() }
        prompt.messageText = "恢复上一版设置？"
        prompt.informativeText = String(repeating: "设备设置更改后，需要重新核对各项权限。\n", count: 60)
        for title in ["保留原件并重建", "退出", "查看上一版…", "在访达中查看"] {
            prompt.addButton(withTitle: title)
        }
        prompt.layout()
        let root = try #require(prompt.window.contentView)
        let scroll = try #require(root.subviews.compactMap { $0 as? NSScrollView }.first)
        let note = try #require(scroll.documentView as? NSTextField)
        #expect(note.stringValue == prompt.informativeText && note.frame.height > scroll.contentSize.height)
        #expect(prompt.window.frame.width == 444 && prompt.window.frame.height <= 480)
        for (index, button) in prompt.buttons.enumerated() {
            #expect(root.bounds.contains(button.frame) && !scroll.frame.intersects(button.frame))
            #expect(button.frame.width >= button.intrinsicContentSize.width)
            #expect(!prompt.buttons.prefix(index).contains { $0.frame.intersects(button.frame) })
        }
        prompt.informativeText = "已保留原件。"
        prompt.layout()
        #expect(root.subviews.allSatisfy { !($0 is NSScrollView) })
        #expect(note.superview === root && note.stringValue == prompt.informativeText)
    }

    @Test func defaultAndEscapeKeepDestructiveOperationsExplicit() throws {
        _ = NSApplication.shared
        let prompt = WorkspaceStyle.alert("trash", warning: true)
        defer { prompt.window.close() }
        let discard = prompt.addButton(withTitle: "放弃更改")
        discard.hasDestructiveAction = true
        let cancel = prompt.addButton(withTitle: "取消")
        for _ in 0..<2 {
            prompt.layout()
            #expect(discard.hasDestructiveAction && discard.keyEquivalent.isEmpty)
            #expect(prompt.window.defaultButtonCell === cancel.cell)
            #expect(prompt.window.accessibilityCancelButton() as? NSButton === cancel)
            #expect(prompt.buttons == [discard, cancel])
        }
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func connectionHelpKeepsBothMacsAndTheirActionsTogether(appearance: NSAppearance.Name) throws {
        _ = NSApplication.shared
        let help = HomeWindowController.connectionHelp()
        defer { help.window.close() }
        help.window.appearance = NSAppearance(named: appearance)
        help.layout()
        let view = try #require(help.accessoryView as? ConnectionHelp)
        let tabs = try #require(view.subviews.compactMap { $0 as? NSSegmentedControl }.first)
        let routes: [(ConnectionHelp.Destination, ConnectionHelp.Destination)] = [
            (.host, .connect), (.shareByAddress, .direct), (.host, .devices),
        ]
        #expect(tabs.segmentCount == routes.count && tabs.selectedSegment == 0)
        for index in [0, 1, 2, 0] {
            tabs.selectedSegment = index
            #expect(tabs.sendAction(tabs.action, to: tabs.target))
            let (left, right) = routes[index]
            #expect(help.window.frame.width <= 804 && help.window.frame.height <= 480)
            #expect(help.buttons.map(\.title) == ["完成", right.title, left.title])
            #expect(help.window.defaultButtonCell === help.buttons.first?.cell)
            #expect(help.window.accessibilityCancelButton() as? NSButton === help.buttons.first)
            #expect(view.destination(for: .alertFirstButtonReturn) == nil)
            #expect(view.destination(for: .cancel) == nil)
            #expect(view.destination(for: .alertSecondButtonReturn) == right)
            #expect(view.destination(for: .alertThirdButtonReturn) == left)
            for field in view.subviews.compactMap({ $0 as? NSTextField }) {
                let space = NSRect(x: 0, y: 0, width: field.frame.width, height: 1000)
                let size = try #require(field.cell?.cellSize(forBounds: space))
                #expect(size.height <= field.frame.height && size.width <= field.frame.width)
            }
            for (position, button) in help.buttons.enumerated() {
                #expect(button.frame.width >= button.intrinsicContentSize.width)
                #expect(!help.buttons.prefix(position).contains { $0.frame.intersects(button.frame) })
                #expect(button.toolTip != nil)
            }
        }
    }

    @Test func aboutCreditsLinkToSourceAndLicenses() {
        let credits = Identity.aboutCredits()
        var links: [String] = []
        credits.enumerateAttribute(.link, in: NSRange(location: 0, length: credits.length)) { value, _, _ in
            if let url = value as? URL { links.append(url.absoluteString) }
        }
        let repository = "https://github.com/kingiswenwen/Nearwing"
        #expect(links == [repository, repository + "/blob/main/LICENSE", repository + "/blob/main/THIRD_PARTY_NOTICES.md"])
    }

    @Test func sheetKeepsItsTargetAliveAndOnlyRepliesOnce() async throws {
        _ = NSApplication.shared
        let owner = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 804, height: 536),
                             styleMask: .titled, backing: .buffered, defer: false)
        owner.alphaValue = 0
        owner.isReleasedWhenClosed = false
        owner.animationBehavior = .none
        owner.orderBack(nil)
        defer { owner.close() }
        for (index, expected) in [NSApplication.ModalResponse.alertFirstButtonReturn, .alertSecondButtonReturn,
                                  .alertThirdButtonReturn].enumerated() {
            weak var weakPrompt: WorkspaceAlert?
            var responses = [NSApplication.ModalResponse]()
            do {
                let prompt = WorkspaceStyle.alert("display")
                prompt.window.alphaValue = 0
                prompt.window.animationBehavior = .none
                HomeWindowController.addDesktopActions(to: prompt, allowControl: true)
                weakPrompt = prompt
                prompt.beginSheetModal(for: owner) { responses.append($0) }
            }
            let alert = try #require(weakPrompt)
            try #require(owner.attachedSheet === alert.window)
            if index == 2 { alert.window.cancelOperation(nil) }
            else { alert.buttons[index].performClick(nil) }
            alert.buttons[0].performClick(nil)
            for _ in 0..<100 where responses.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            #expect(responses == [expected] && owner.attachedSheet == nil)
        }
    }
}
