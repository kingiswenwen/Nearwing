import AppKit
import Testing
@testable import LingjuNative

/// Tests never touch the general pasteboard.
@MainActor final class SyntheticSyncBoard: SyncTextBoard {
    var revision = 0
    var text = "连接前的内容"
    var reads = 0
    var writes: [String] = []
    var permission = ClipboardSync.Permission.ready
    var sent: [String] = []
    var stops = 0
    var duringRead: (() -> Void)?
    var afterVerification: (() -> Void)?
    var readIssue: TextExchangeIssue?
    var failWrite = false

    func copy(_ value: String) {
        text = value
        revision += 1
    }
    func readForSync() throws -> SyncRead {
        reads += 1
        let value = text
        duringRead?()
        if let readIssue { throw readIssue }
        return .text(value)
    }
    func writeFromSync(_ value: String) throws -> Int {
        if failWrite { throw TextExchangeIssue.failed }
        writes.append(value)
        copy(value)
        let verified = revision
        afterVerification?()
        return verified
    }
    func connect() -> ClipboardSync? {
        ClipboardSync(board: self, permission: { self.permission },
            send: { self.sent.append($0) }, revoke: { self.stops += 1 })
    }
}

@MainActor struct ClipboardSyncTests {
    @Test(arguments: [810, 960])
    func everyMediaStateFitsInTheFooterWithActiveInput(width: Int) throws {
        _ = NSApplication.shared
        let controller = SessionWindowController(session: try NativeSession())
        defer { controller.close() }
        let window = try #require(controller.window)
        window.setContentSize(.init(width: CGFloat(width), height: window.minSize.height))
        let root = try #require(window.contentView)
        let bar = try #require(root.subviews.compactMap { $0 as? NSStackView }.first)
        let buttons = root.subviews.compactMap { $0 as? NSButton }
        let clipboard = try #require(buttons.first { $0.accessibilityIdentifier() == "session-clipboard" })
        let sound = try #require(buttons.first { $0.accessibilityIdentifier() == "session-stop-audio" })
        #expect(!sound.isEnabled && !clipboard.isEnabled)
        try controller.update(.approved(direct: true))
        try controller.update(.capabilities(.init(epoch: 1, keyboard: true, clipboard: false, current: 0,
            screens: [.init(index: 0, width: 320, height: 180)])))
        #expect(sound.isEnabled && sound.title == SessionSoundStatus.off.buttonTitle)
        #expect(sound.toolTip == SessionSoundStatus.off.help && sound.target === controller)
        let disconnect = try #require(buttons.first { $0.title == "断开" })
        let statusText = try #require(bar.arrangedSubviews.compactMap { $0 as? NSTextField }.first)
        statusText.stringValue = String(repeating: "已加密 · 60 FPS · ", count: 12)
        for button in buttons { button.isHidden = false }
        for status in ViewerClipboardStatus.allCases {
            clipboard.title = status.title
            for audio in SessionSoundStatus.allCases {
                sound.title = audio.buttonTitle
                root.layoutSubtreeIfNeeded()
                for button in [clipboard, sound] {
                    #expect(!button.isHidden && button.window === window)
                    #expect(button.frame.width >= button.intrinsicContentSize.width - 1)
                    #expect(root.bounds.contains(button.frame))
                    #expect(abs(button.frame.midY - disconnect.frame.midY) < 1)
                    let rect = button.alignmentRect(forFrame: button.frame)
                    #expect(!buttons.contains { $0 !== button && $0.alignmentRect(forFrame: $0.frame).intersects(rect) })
                }
            }
        }
        #expect(!statusText.isHidden && statusText.window === window && statusText.frame.width > 90)
    }

    @Test func viewerAlwaysNamesClipboardAndExplainsMissingPermissions() {
        for status in ViewerClipboardStatus.allCases {
            #expect(status.title.contains("剪贴板"))
            #expect(!status.help.isEmpty)
        }
        #expect(ViewerClipboardStatus.unrequested.help.contains("请求控制"))
        #expect(ViewerClipboardStatus.unavailable.help.contains("允许文本收发"))
        #expect(ViewerClipboardStatus.incoming.title.contains("新文本"))
        #expect(ViewerClipboardStatus.syncing.title.contains("自动同步"))
        #expect(ViewerClipboardStatus.syncing.title.contains("停止"))
        #expect(ViewerClipboardStatus.stopped.title != ViewerClipboardStatus.unrequested.title)
    }

    @Test func automaticExchangeFallingBackToManualIsExplicitEvenWithAPendingOffer() {
        for incoming in [false, true] {
            let fallback = ViewerClipboardStatus.manualExchange(incoming: incoming, syncDeclined: true)
            #expect(fallback.title.contains("同步未获准") && fallback.help.contains("被控设置"))
            #expect(fallback.title.contains(incoming ? "新文本" : "手动"))
            let manual = ViewerClipboardStatus.manualExchange(incoming: incoming, syncDeclined: false)
            #expect(!manual.title.contains("同步"))
            #expect(manual == (incoming ? .incoming : .manual))
        }
    }

    @Test func manualRetriesReuseTheSameTwoItemsAndBlockNestedTracking() throws {
        _ = NSApplication.shared
        let popup = ManualClipboardMenu()
        var menus = Set<ObjectIdentifier>()
        var actions = Set<ObjectIdentifier>()
        for index in 0..<100 {
            let incoming = index % 2 == 0
            let status = ViewerClipboardStatus.manualExchange(incoming: incoming, syncDeclined: index % 4 < 2)
            let chosen = popup.choose(status) { menu in
                menus.insert(ObjectIdentifier(menu))
                let items = menu.items.filter { $0.action != nil }
                #expect(items.count == 2)
                guard items.count == 2 else { return }
                for item in items { actions.insert(ObjectIdentifier(item)) }
                #expect(items[0].isEnabled && items[0].title.contains("发送"))
                #expect(items[1].isEnabled == incoming)
                #expect(items[1].title == (incoming ? "取回新文本…" : "暂无新文本"))
                let nested = popup.choose(status) { _ in Issue.record("Unexpected nested menu") }
                #expect(nested == nil)
                menu.performActionForItem(at: menu.index(of: items[incoming ? 1 : 0]))
                if index % 5 == 0 { popup.cancel() }
            }
            if index % 5 == 0 { #expect(chosen == nil) }
            else { #expect(chosen == (incoming ? .receive : .send)) }
        }
        #expect(menus.count == 1 && actions.count == 2)
        for status: ViewerClipboardStatus in [.unavailable, .stopped, .waiting, .syncing] {
            #expect(popup.choose(status) { _ in Issue.record("Unexpected pop-up") } == nil)
        }
    }

    @Test func manualDecisionsKeepOnlyRetryableOffers() throws {
        let board = ManualTestBoard()
        let offer = ViewerTextOffer("等待复制", epoch: 3, now: 0)
        func receive(_ response: NSApplication.ModalResponse) throws -> Bool {
            try offer.copy(to: board, epoch: 3, now: { 59 }, authorized: { true }) { _ in
                try ManualTextPrompt.decision(response, sending: false)
            }
        }
        #expect(try !receive(.alertSecondButtonReturn))
        #expect(throws: TextExchangeIssue.interrupted) { try receive(.abort) }
        #expect(throws: TextExchangeIssue.rejected) { try receive(.alertThirdButtonReturn) }
        #expect(try !receive(.alertFirstButtonReturn))
        #expect(board.writes.isEmpty)
        for error in [TextExchangeIssue.authorizationDenied, .denied, .rejected] {
            #expect(error.localizedDescription.contains("拒绝") && !error.localizedDescription.contains("取消"))
        }
        let cancel = ManualTextPrompt.result(sending: false, completed: false)
        #expect(cancel.contains("取消") && cancel.contains("重试") && !cancel.contains("拒绝"))
        #expect(TextExchangeIssue.failed.localizedDescription.contains("重试"))
        let fresh = ViewerTextOffer("新的文本", epoch: 3, now: 59)
        #expect(try fresh.copy(to: board, epoch: 3, now: { 60 }, authorized: { true }) { _ in true })
        #expect(board.writes == ["新的文本"])
    }

    @Test func manualAppKitRoundTripIsByteExactAndCannotEcho() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let board = MacTextBoard(pasteboard: pasteboard)
        for value in ["\u{FEFF}开头\r\n\t  ", "公司到家 🖥️ e\u{301} 👩🏽‍💻\r\n\t  \n", String(repeating: "界", count: 21_845) + "x"] {
            try board.write(value)
            let text = try #require(try board.read())
            #expect(text.utf8.elementsEqual(value.utf8))
            #expect(try board.readForSync() == .skipped(.remote))
        }
    }

    @Test func manualSendAndReceiptKeepExactBytesAndExplainCancellationAndDenial() throws {
        let board = ManualTestBoard()
        var sent: [String] = []
        var allowed = true
        func send(_ confirm: (Int) -> Bool) throws -> Bool {
            try ViewerTextOffer.send(from: board, authorized: { allowed }, confirm: confirm) { sent.append($0) }
        }
        board.value = "反向 👩🏽‍💻 e\u{301}\r\n第二行\t  "
        #expect(try !send { _ in false })
        #expect(sent.isEmpty)
        board.denied = true
        #expect(throws: TextExchangeIssue.denied) { try send { _ in true } }
        #expect(TextExchangeIssue.denied.localizedDescription.contains("拒绝"))
        board.denied = false
        #expect(throws: TextExchangeIssue.changed) { try send { _ in board.revision += 1; return true } }
        #expect(throws: TextExchangeIssue.unavailable) { try send { _ in allowed = false; return true } }
        #expect(sent.isEmpty)
        allowed = true
        #expect(try send { $0 == board.value.count })
        #expect(sent.map { Data($0.utf8) } == [Data(board.value.utf8)])
        let reply = "正向 🖥️\n  新文本\t\n"
        let offer = ViewerTextOffer(reply, epoch: 8, now: 0)
        for confirm in [false, true] {
            let copied = try offer.copy(to: board, epoch: 8, now: { 30 }, authorized: { true }) { _ in confirm }
            #expect(copied == confirm)
            #expect(board.writes.map { Data($0.utf8) } == (confirm ? [Data(reply.utf8)] : []))
        }
    }

    @Test func manualReceiptNeedsApprovalOfTheSameUnexpiredOffer() throws {
        let board = ManualTestBoard()
        let offer = ViewerTextOffer("新文稿", epoch: 7, now: 10)
        var now = 10.0
        var authorized = true
        func receive(_ confirm: (Int) -> Bool) throws -> Bool {
            try offer.copy(to: board, epoch: 7, now: { now }, authorized: { authorized }, confirm: confirm)
        }
        let cancelled = try receive { count in
            #expect(count == 3)
            return false
        }
        #expect(!cancelled && board.writes.isEmpty)
        let replaced = try receive { _ in authorized = false; return true }
        #expect(!replaced && board.writes.isEmpty)
        authorized = true
        let expired = try receive { _ in now = 70; return true }
        #expect(!expired && board.writes.isEmpty)
    }

    @Test func manualReceiptCanRetryWriteFailureAndCannotReplay() throws {
        let board = ManualTestBoard()
        let offer = ViewerTextOffer("确认后复制", epoch: 2, now: 1)
        func receive(epoch: UInt64) throws -> Bool {
            try offer.copy(to: board, epoch: epoch, now: { 3 }, authorized: { true }, confirm: { _ in true })
        }
        let wrongEpoch = try receive(epoch: 3)
        #expect(!wrongEpoch)
        board.failWrite = true
        #expect(throws: TextExchangeIssue.self) { try receive(epoch: 2) }
        board.failWrite = false
        let copied = try receive(epoch: 2)
        let repeated = try receive(epoch: 2)
        #expect(copied && !repeated && board.writes == ["确认后复制"])
    }

    @Test func receivedTextIsPasteableButNeverForwardedByAnotherWatcher() throws {
        let item = try MacTextBoard.remoteItem("中文 + English 🖥️")
        #expect(item.string(forType: .string) == "中文 + English 🖥️")
        #expect(!MacTextBoard.shareable(item.types))
    }

    @Test func aWriterCanPublishTextAfterAdvancingTheChangeCountOnlyOnce() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let board = MacTextBoard(pasteboard: pasteboard)
        var sent = [Data]()
        let watcher = try #require(ClipboardSync(board: board, permission: { .ready },
            send: { sent.append(Data($0.utf8)) }, revoke: { Issue.record("Unexpected revocation") }))
        defer { watcher.stop() }
        let value = "新的文本 🖥️ e\u{301}\r\n\t  "
        let revision = pasteboard.prepareForNewContents(with: .currentHostOnly)
        watcher.flush()
        #expect(watcher.activity == .reading && sent.isEmpty)
        #expect(pasteboard.setString(value, forType: .string))
        #expect(board.revision == revision)
        watcher.flush()
        watcher.flush()
        #expect(sent == [Data(value.utf8)] && watcher.activity == .submitted(value.utf8.count))
        let reply = "回复\n\t  "
        watcher.receive(reply)
        watcher.flush()
        #expect(watcher.activity == .received(reply.utf8.count))
        #expect(try board.read()?.utf8.elementsEqual(reply.utf8) == true)
        #expect(try board.readForSync() == .skipped(.remote))
        #expect(sent.count == 1)
    }

    @Test func pendingReadRechecksAllExclusionsBeforeReadingPromisedText() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let board = MacTextBoard(pasteboard: pasteboard)
        let watcher = try #require(ClipboardSync(board: board, permission: { .ready },
            send: { _ in Issue.record("Filtered content escaped") }, revoke: { Issue.record("Unexpected stop") }))
        defer { watcher.stop() }
        let cases: [(NSPasteboard.PasteboardType, ClipboardSkip)] = [
            (.fileURL, .nonText), (.init("org.nspasteboard.ConcealedType"), .protected),
            (.init("com.nearwing.desktop.remote-text"), .remote),
            (.init("org.nspasteboard.TransientType"), .protected), (.init("com.apple.is-remote-clipboard"), .remote)
        ]
        for (type, reason) in cases {
            let revision = pasteboard.prepareForNewContents(with: .currentHostOnly)
            watcher.flush()
            let item = NSPasteboardItem()
            #expect(item.setString("受保护的样本", forType: .string))
            #expect(item.setData(Data(), forType: type))
            #expect(pasteboard.writeObjects([item]))
            #expect(board.revision == revision)
            watcher.flush()
            #expect(watcher.activity == .skipped(reason))
        }
    }

    @Test func selectedAppKitTextAndRestoredBoardHaveSeparateEvidence() throws {
        _ = NSApplication.shared
        let source = NSPasteboard.withUniqueName()
        let target = NSPasteboard.withUniqueName()
        defer { source.releaseGlobally(); target.releaseGlobally() }
        let doc = NSTextView()
        let sample = "NW-57 合成 🖥️"
        doc.string = sample
        doc.setSelectedRange(NSRange(doc.string.startIndex..., in: doc.string))
        let sender = MacTextBoard(pasteboard: source)
        let receiver = MacTextBoard(pasteboard: target)
        let watcher = try #require(ClipboardSync(board: receiver, permission: { .ready },
            send: { _ in Issue.record("Unexpected echo") }, revoke: { Issue.record("Unexpected stop") }))
        defer { watcher.stop() }
        #expect(watcher.receiptSummary == nil)
        var changes = 0
        watcher.onActivity = { changes += 1 }
        for n in 1...2 {
            source.clearContents()
            #expect(doc.writeSelection(to: source, types: doc.writablePasteboardTypes))
            let text = try #require(try sender.readForSync().value)
            #expect(text.utf8.elementsEqual(sample.utf8))
            watcher.receive(text)
            watcher.flush()
            #expect(try receiver.read()?.utf8.elementsEqual(sample.utf8) == true)
            #expect(watcher.activity == .received(sample.utf8.count))
            #expect(watcher.receiptSummary?.contains("核对 \(n) 次") == true)
            #expect(changes == n)
        }
        // Simulate an external restore of a previously tagged item, after
        // our byte-for-byte verification, without using the system clipboard.
        try receiver.write("旧值")
        watcher.flush()
        #expect(watcher.activity == .skipped(.remote))
        let summary = try #require(watcher.receiptSummary)
        #expect(summary.contains("核对 2 次") && summary.contains("随后本机剪贴板有变化"))
        #expect(!summary.contains(sample) && !summary.contains("旧值"))
        #expect(try receiver.read() == "旧值")
    }

    @Test func anotherWritersRevisionIsNotMistakenForOurVerifiedReceipt() throws {
        let board = SyntheticSyncBoard()
        let watcher = try #require(board.connect())
        defer { watcher.stop() }
        board.afterVerification = { [weak board] in board?.copy("new copy") }
        watcher.receive("received")
        watcher.flush()
        watcher.flush()
        #expect(board.sent == ["new copy"])
        #expect(watcher.receiptSummary?.contains("随后本机剪贴板有变化") == true)
    }

    @Test func aPendingRevisionCannotSurviveAPauseRemoteWriteReplacementOrStop() throws {
        let board = SyntheticSyncBoard()
        let watcher = try #require(board.connect())
        func startPending() {
            board.copy("未就绪")
            board.readIssue = .notReady
            watcher.flush()
            #expect(watcher.activity == .reading)
            board.readIssue = nil
        }
        startPending()
        board.permission = .paused
        watcher.flush()
        #expect(watcher.activity == .paused)
        board.copy("最后一次暂停轮询之后")
        board.permission = .ready
        watcher.flush()
        #expect(watcher.activity == .waiting && board.sent.isEmpty)
        startPending()
        watcher.receive("不会回传")
        watcher.flush()
        #expect(board.writes == ["不会回传"] && board.sent.isEmpty)
        startPending()
        board.copy("下一条")
        watcher.flush()
        #expect(board.sent == ["下一条"])
        startPending()
        watcher.stop()
        watcher.flush()
        #expect(board.sent == ["下一条"] && board.stops == 0)
    }

    @Test func declinedReadIsNotRetriedUntilAnotherCopy() throws {
        let board = SyntheticSyncBoard()
        board.permission = .paused
        let watcher = try #require(board.connect())
        #expect(watcher.activity == .paused)
        board.copy("等待对话框关闭")
        board.permission = .ready
        watcher.flush()
        #expect(board.reads == 0)
        board.copy("此条不可读")
        board.readIssue = .unreadable
        watcher.flush()
        board.readIssue = nil
        watcher.flush()
        #expect(watcher.activity == .unreadable && board.reads == 1 && board.sent.isEmpty)
        board.copy("新复制")
        watcher.flush()
        #expect(board.sent == ["新复制"])
    }

    @Test func emptyRevisionExpiresAndTheNextCopyWorksButDenialEndsSync() async throws {
        let board = SyntheticSyncBoard()
        let watcher = try #require(board.connect())
        board.copy("不可读")
        board.readIssue = .notReady
        watcher.flush()
        try await Task.sleep(for: .milliseconds(2150))
        board.readIssue = nil
        watcher.flush()
        #expect(watcher.activity == .unreadable && board.sent.isEmpty)
        let attempts = board.reads
        watcher.flush()
        #expect(board.reads == attempts)
        board.copy("恢复")
        watcher.flush()
        #expect(board.sent == ["恢复"])
        board.copy("拒绝访问")
        board.readIssue = .denied
        watcher.flush()
        board.readIssue = nil
        watcher.flush()
        #expect(board.stops == 1 && board.sent == ["恢复"])
    }

    @Test func freshCopiesTravelInBothDirectionsWithoutEchoOrReplay() throws {
        let a = SyntheticSyncBoard(), b = SyntheticSyncBoard()
        let bSync = try #require(b.connect())
        let aSync = try #require(ClipboardSync(board: a, permission: { .ready },
            send: { bSync.receive($0) }, revoke: { Issue.record("Unexpected revocation") }))
        aSync.flush()
        bSync.flush()
        #expect(a.reads == 0 && b.reads == 0)
        a.copy("中文 + English 🖥️\n第二行")
        aSync.flush()
        aSync.flush()
        #expect(b.writes == [a.text] && a.reads == 1)
        bSync.flush()
        #expect(b.sent.isEmpty && b.reads == 0)
        b.copy("反向")
        bSync.flush()
        #expect(b.sent == ["反向"])
        aSync.receive("反向")
        aSync.flush()
        #expect(a.text == b.text && a.reads == 1)
        aSync.stop()
        a.copy("断开后")
        aSync.flush()
        aSync.receive("过期")
        let reconnected = try #require(a.connect())
        reconnected.flush()
        #expect(a.text == "断开后" && a.reads == 1 && a.sent.isEmpty)
    }

    @Test func sensitiveFormatsAndMultipleRepresentationsAreCheckedBeforeReading() {
        #expect(MacTextBoard.shareable([.string, .rtf]))
        #expect(!MacTextBoard.shareable([.png]))
        for kind: NSPasteboard.PasteboardType in [
            .fileURL, .init("NSFilenamesPboardType"), .init("com.agilebits.onepassword"),
            .init("org.nspasteboard.ConcealedType"), .init("org.nspasteboard.TransientType"),
            .init("org.nspasteboard.AutoGeneratedType"), .init("com.nearwing.desktop.remote-text")
        ] {
            #expect(!MacTextBoard.shareable([.string, kind]))
        }
    }

    @Test func oversizedMalformedAndConnectionCodesAreSkipped() throws {
        let board = SyntheticSyncBoard()
        let watcher = try #require(board.connect())
        let maximum = String(repeating: "界", count: 21_845) + "x"
        for invalid in ["", "a\0b", maximum + "x"] {
            board.copy(invalid)
            watcher.flush()
            #expect(watcher.activity == .skipped(invalid.utf8.count > 65536 ? .oversized : .invalid))
            watcher.receive(invalid)
        }
        for code in [" NWPAIR1.code", "NWLAN1|address", "lingju-v1.example", "NW1.code"] {
            board.copy(code)
            watcher.flush()
            #expect(watcher.activity == .skipped(.connection))
        }
        #expect(board.sent.isEmpty && board.writes.isEmpty)
        board.copy(maximum)
        watcher.flush()
        #expect(board.sent == [maximum])
    }

    @Test func delayedReadsCannotCrossPermissionOrPasteboardChanges() throws {
        let board = SyntheticSyncBoard()
        let watcher = try #require(board.connect())
        board.permission = .paused
        board.copy("暂停时")
        watcher.flush()
        watcher.receive("不应写入")
        board.permission = .ready
        watcher.flush()
        #expect(board.reads == 0 && board.writes.isEmpty)
        board.copy("旧承诺")
        board.duringRead = { [weak board] in board?.copy("新内容") }
        watcher.flush()
        board.duringRead = { [weak board] in board?.permission = .revoked }
        watcher.flush()
        watcher.flush()
        watcher.receive("已撤权")
        #expect(board.sent.isEmpty && board.writes.isEmpty && board.stops == 1)
        #expect(board.connect() == nil)
    }

    @Test func failedWriteStopsWithoutPollingAgain() throws {
        let board = SyntheticSyncBoard()
        let watcher = try #require(board.connect())
        board.failWrite = true
        watcher.receive("失败")
        board.copy("停用后")
        watcher.flush()
        #expect(board.stops == 1 && board.reads == 0)
    }

    @Test func approvalExplainsSyncAndBothStopActionsFitTheFloatingPanel() throws {
        _ = NSApplication.shared
        let panel = HostSessionPanel()
        defer { panel.close() }
        let root = try #require(panel.window?.contentView)
        let request = HostOffer(token: 42, peer: "示例", input: true, automatic: false, direct: true,
            codec: .h264, fps: 30, quality: .balanced, clipboard: true, audio: true, autoClipboard: true)
        panel.configure(request, pending: true, control: true)
        let note = try #require(root.subviews.compactMap { $0 as? NSTextField }.first {
            $0.stringValue.contains("自动双向同步")
        })
        #expect(!note.isHidden && note.stringValue.contains("剩余 30 秒"))
        panel.configure(request, pending: false, control: true, count: 2, audio: true)
        panel.updateExchange(enabled: false, available: false, syncing: true)
        let buttons = root.subviews.compactMap { $0 as? NSButton }
        let stop = try #require(buttons.first { $0.title == "停止剪贴板同步" })
        #expect(!stop.isHidden && stop.isEnabled && root.bounds.contains(stop.frame))
        let hint = try #require(root.subviews.compactMap { $0 as? NSTextField }.first {
            $0.identifier?.rawValue == "host-text-status"
        })
        for activity: ClipboardSync.Activity in [
            .waiting, .reading, .paused, .submitted(1210), .received(1205), .skipped(.remote),
            .skipped(.protected), .skipped(.oversized), .skipped(.multiple), .skipped(.nonText),
            .skipped(.connection), .skipped(.invalid), .unreadable
        ] {
            panel.showSyncActivity(activity)
            #expect(!hint.isHidden && hint.stringValue.contains(activity.label))
            #expect(root.bounds.contains(hint.frame) && hint.intrinsicContentSize.width <= hint.frame.width)
        }
        for item in root.subviews where !item.isHidden && item !== stop {
            #expect(!item.frame.intersects(stop.frame))
        }
        var stopped = false
        panel.stopSync = { stopped = true }
        stop.performClick(nil)
        #expect(stopped && panel.canDecline)
    }
}

@MainActor private final class ManualTestBoard: LocalTextBoard, SyncTextBoard {
    var writes: [String] = []
    var failWrite = false
    var revision = 0
    var value = ""
    var denied = false
    func read() throws -> String? {
        if denied { throw TextExchangeIssue.denied }
        return value
    }
    func readForSync() throws -> SyncRead { try read().map(SyncRead.text) ?? .skipped(.nonText) }
    func writeFromSync(_ text: String) throws -> Int { try write(text); return revision }
    func write(_ text: String) throws {
        if failWrite { throw TextExchangeIssue.failed }
        writes.append(text)
    }
}
