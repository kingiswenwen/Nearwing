import AppKit

enum TextExchangeIssue: Error, LocalizedError, Equatable {
    case invalid, notReady, unreadable, failed, denied, authorizationDenied, expired, changed, unavailable, rejected
    case interrupted, replaced
    var errorDescription: String? {
        switch self {
        case .invalid: "请先复制 64 KiB 以内的纯文本。"
        case .notReady, .unreadable: "剪贴板暂不可读，请检查粘贴权限或重新复制。"
        case .failed: "未能确认剪贴板写入完整，请在有效期内重试取回。"
        case .denied: "系统已拒绝读取剪贴板，未发送文本。"
        case .authorizationDenied: "本机验证未通过，已拒绝本次文本收发。"
        case .expired: "文本已过期，请对方重新发送。"
        case .changed: "剪贴板内容已变化，未发送。请重新复制后再试。"
        case .unavailable: "当前会话已无法收发文本，本次操作已停止。"
        case .rejected: "已拒绝这条文本，未改动本机剪贴板。"
        case .interrupted: "确认已中断，本次未操作，请重试。"
        case .replaced: "对方已发来新文本，请重新取回。"
        }
    }
}

enum ManualTextPrompt {
    static func result(sending: Bool, completed: Bool) -> String {
        if sending {
            return completed ? "文本已提交发送，请对方收到后在 60 秒内取回。" : "已取消发送，可重新发送。"
        }
        return completed ? "新文本已完整复制到本机剪贴板。" : "已取消取回，文本仍保留，可在有效期内重试。"
    }

    static func decision(_ response: NSApplication.ModalResponse, sending: Bool) throws -> Bool {
        switch response {
        case .alertFirstButtonReturn: return true
        case .alertSecondButtonReturn: return false
        case .alertThirdButtonReturn where !sending: throw TextExchangeIssue.rejected
        default: throw TextExchangeIssue.interrupted
        }
    }

    @MainActor static func confirm(sending: Bool, count: Int, peer: String) throws -> Bool {
        let alert = confirmation(sending: sending, count: count, peer: peer)
        return try decision(alert.runModal(), sending: sending)
    }

    @MainActor static func confirmation(sending: Bool, count: Int, peer: String) -> WorkspaceAlert {
        let alert = WorkspaceStyle.alert(sending ? "doc.on.clipboard" : "clipboard")
        alert.messageText = sending ? "发送剪贴板文本？" : "取回剪贴板文本？"
        alert.informativeText = sending
            ? "将向“\(peer)”发送 \(count) 个字符。\n请确认没有密码等敏感信息。对方收到后需在 60 秒内取回。"
            : "来自“\(peer)”的 \(count) 个字符将替换本机剪贴板。\n取消后可在有效期内重试。拒绝会丢弃这条文本。"
        let accept = alert.addButton(withTitle: sending ? "发送" : "复制到本机")
        WorkspaceStyle.help(accept, sending
            ? "发送本机刚复制的纯文本，请先确认没有密码等敏感信息。"
            : "用对方的文字替换本机剪贴板。之后可按 ⌘V 粘贴。")
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\u{1b}"
        WorkspaceStyle.help(cancel, sending ? "保留本机剪贴板，不发送文字。" : "暂不取回。过期前可以再试。")
        if !sending {
            let reject = alert.addButton(withTitle: "拒绝")
            reject.hasDestructiveAction = true
            WorkspaceStyle.help(reject, "丢弃对方发来的这条文字，保留本机剪贴板。")
        }
        return alert
    }
}

@MainActor protocol LocalTextBoard {
    func read() throws -> String?
    func write(_ text: String) throws
}

enum ViewerClipboardStatus: CaseIterable {
    case waiting, unrequested, unavailable, manual, incoming, manualFallback, incomingFallback
    case syncWaiting, syncing, stopped

    static func manualExchange(incoming: Bool, syncDeclined: Bool) -> Self {
        if syncDeclined { return incoming ? .incomingFallback : .manualFallback }
        return incoming ? .incoming : .manual
    }

    var title: String {
        switch self {
        case .waiting: "剪贴板"
        case .unrequested: "剪贴板未请求…"
        case .unavailable: "剪贴板未获准…"
        case .manual: "剪贴板 · 手动"
        case .incoming: "剪贴板 · 新文本"
        case .manualFallback: "剪贴板手动 · 同步未获准"
        case .incomingFallback: "剪贴板新文本 · 同步未获准"
        case .syncWaiting: "剪贴板同步等待中 · 停止"
        case .syncing: "剪贴板自动同步 · 停止"
        case .stopped: "剪贴板已停止…"
        }
    }

    var help: String {
        switch self {
        case .waiting: "等待连接获准并显示画面。"
        case .unrequested:
            "在「设置 → 访问权限」开启「键盘与鼠标」和「共享剪贴板」。重新连接时选「手动收发文本」或「双向自动同步文本」，再点「请求控制」。"
        case .unavailable:
            "本次连接没有获得文本权限。请对方在被控设置中开启键鼠和「允许文本收发」，重新连接时允许控制。双方都开启自动同步后才能同步新复制的纯文本。"
        case .manual, .incoming:
            "手动收发 64 KiB 以内的纯文本。收到后须在 60 秒内取回，双方都开启自动同步后可在下次连接时同步。"
        case .manualFallback, .incomingFallback:
            "本次只获准手动收发文本。请对方在被控设置中开启「双向自动同步」，再重新连接。点击此处可手动发送或取回新文本。"
        case .syncWaiting:
            "等待画面恢复或关闭对话框。恢复后请重新复制。点击此处可停止。"
        case .syncing:
            "自动双向同步新复制的纯文本，最多 64 KiB。切换 App 后继续同步，最小化或点击此处停止。"
        case .stopped:
            "本次连接的剪贴板已停止。请检查系统是否允许粘贴，确认没有其他同步会话后重新连接。"
        }
    }
}

/// The confirmation dialog can outlive its session or be superseded by a
/// second offer in the same session. The viewer checks object identity too.
@MainActor final class ViewerTextOffer {
    private var pending = TextOffer()

    static func send(from board: any LocalTextBoard & SyncTextBoard, authorized: () -> Bool,
                     confirm: (Int) throws -> Bool, deliver: (String) throws -> Void) throws -> Bool {
        guard authorized() else { throw TextExchangeIssue.unavailable }
        let revision = board.revision
        guard let text = try board.read(), (1...65_536).contains(text.utf8.count), !text.contains("\0")
        else { throw TextExchangeIssue.invalid }
        guard revision == board.revision else { throw TextExchangeIssue.changed }
        guard authorized() else { throw TextExchangeIssue.unavailable }
        guard try confirm(text.count) else { return false }
        guard authorized() else { throw TextExchangeIssue.unavailable }
        guard revision == board.revision else { throw TextExchangeIssue.changed }
        try deliver(text)
        return true
    }

    init(_ text: String, epoch: UInt64, now: TimeInterval) {
        pending.receive(text, epoch: epoch, now: now)
    }

    func available(epoch: UInt64, now: TimeInterval) -> Bool {
        pending.value(epoch: epoch, now: now) != nil
    }

    func copy(
        to board: any LocalTextBoard, epoch: UInt64,
        now: () -> TimeInterval, authorized: () -> Bool, confirm: (Int) throws -> Bool
    ) throws -> Bool {
        guard authorized(), let text = pending.value(epoch: epoch, now: now()) else { return false }
        do {
            guard try confirm(text.count) else { return false }
        } catch TextExchangeIssue.rejected {
            pending = TextOffer()
            throw TextExchangeIssue.rejected
        }
        guard authorized(), available(epoch: epoch, now: now()) else { return false }
        try board.write(text)
        pending = TextOffer()
        return true
    }
}

@MainActor struct MacTextBoard: LocalTextBoard {
    private let pasteboard: NSPasteboard?
    init(pasteboard: NSPasteboard? = nil) { self.pasteboard = pasteboard }
    private var board: NSPasteboard { pasteboard ?? .general }

    func read() throws -> String? {
        let board = self.board
        if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny { throw TextExchangeIssue.denied }
        guard board.availableType(from: [.fileURL]) == nil else { return nil }
        return board.string(forType: .string)
    }
    func write(_ text: String) throws {
        _ = try writeFromSync(text)
    }

    func writeFromSync(_ text: String) throws -> Int {
        // Manual and automatic receipts must both stay local to this Mac.
        // A separate authorized session may be watching for new copies.
        let item = try Self.remoteItem(text)
        let board = self.board
        let revision = board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([item]) else { throw TextExchangeIssue.failed }
        // Only read back our own write. Another app can take ownership while
        // AppKit services a promised type. Never retry over a newer copy.
        guard board.changeCount == revision,
            board.string(forType: .string)?.utf8.elementsEqual(text.utf8) == true,
            board.changeCount == revision else { throw TextExchangeIssue.failed }
        return revision
    }
}

enum SyncRead: Equatable {
    case text(String), skipped(ClipboardSkip)

    var value: String? {
        guard case .text(let text) = self else { return nil }
        return text
    }
}

/// Only automatic exchange polls. A paired manual send reuses the same
/// protected-type filters for one explicit read.
@MainActor protocol SyncTextBoard {
    var revision: Int { get }
    func readForSync() throws -> SyncRead
    /// Return the revision actually verified, never a later owner's change count.
    func writeFromSync(_ text: String) throws -> Int
}

extension MacTextBoard: SyncTextBoard {
    private static let remote = NSPasteboard.PasteboardType("com.nearwing.desktop.remote-text")
    private static let files: Set<NSPasteboard.PasteboardType> = [
        .fileURL, .init("NSFilenamesPboardType"), .init("com.apple.pasteboard.promised-file-url")
    ]
    private static let protected: Set<NSPasteboard.PasteboardType> = [
        .init("org.nspasteboard.ConcealedType"), .init("org.nspasteboard.TransientType"),
        .init("org.nspasteboard.AutoGeneratedType"), .init("com.agilebits.onepassword")
    ]

    private static func exclusion(_ types: [NSPasteboard.PasteboardType]) -> ClipboardSkip? {
        if types.contains(remote) || types.contains(.init("com.apple.is-remote-clipboard")) { return .remote }
        if !protected.isDisjoint(with: types) { return .protected }
        if !files.isDisjoint(with: types) || !types.contains(.string) { return .nonText }
        return nil
    }

    static func shareable(_ types: [NSPasteboard.PasteboardType]) -> Bool {
        exclusion(types) == nil
    }

    var revision: Int { board.changeCount }

    func readForSync() throws -> SyncRead {
        let board = self.board
        if #available(macOS 15.4, *), board.accessBehavior == .alwaysDeny { throw TextExchangeIssue.denied }
        func missingData() -> TextExchangeIssue {
            // A denied one-time prompt need not change accessBehavior to
            // alwaysDeny. Never ask repeatedly for the same revision.
            if #available(macOS 15.4, *), board.accessBehavior != .alwaysAllow { return .unreadable }
            return .notReady
        }
        // pbcopy can publish the change count before it declares any types.
        // Check both sets of exclusions on every attempt, before reading data.
        guard let types = board.types else { throw missingData() }
        guard !types.isEmpty else { throw TextExchangeIssue.notReady }
        if let reason = Self.exclusion(types) { return .skipped(reason) }
        guard let items = board.pasteboardItems else { throw missingData() }
        guard let item = items.first else { throw TextExchangeIssue.notReady }
        guard items.count == 1 else { return .skipped(.multiple) }
        let itemTypes = item.types
        guard !itemTypes.isEmpty else { throw TextExchangeIssue.notReady }
        if let reason = Self.exclusion(itemTypes) { return .skipped(reason) }
        guard let text = item.string(forType: .string) else { throw missingData() }
        // A promised representation may add a protection marker while read.
        guard let finalTypes = board.types else { throw TextExchangeIssue.unreadable }
        if let reason = Self.exclusion(finalTypes) { return .skipped(reason) }
        guard let finalItems = board.pasteboardItems else { throw TextExchangeIssue.unreadable }
        guard finalItems.count == 1 else { return .skipped(.multiple) }
        if let reason = Self.exclusion(finalItems[0].types) { return .skipped(reason) }
        return .text(text)
    }

    static func remoteItem(_ text: String) throws -> NSPasteboardItem {
        let item = NSPasteboardItem()
        // AppKit and pbpaste consume an initial UTF-8 signature. Preserve a
        // literal U+FEFF in the text by supplying a separate signature.
        let value = text.unicodeScalars.first == "\u{FEFF}" ? "\u{FEFF}" + text : text
        guard item.setString(value, forType: .string), item.setData(Data(), forType: Self.remote)
        else { throw TextExchangeIssue.failed }
        return item
    }

}

/// AppKit tracks a pop-up in a nested event loop. Finish tracking before
/// starting a confirmation, and retain just one pair of actions per window.
@MainActor final class ManualClipboardMenu: NSObject {
    enum Choice { case send, receive }
    private let menu = NSMenu(title: "手动收发剪贴板文本")
    private let hint = NSMenuItem(title: "对方需开启「双向自动同步」后重连", action: nil, keyEquivalent: "")
    private let separator = NSMenuItem.separator()
    private let send = NSMenuItem(title: "发送剪贴板文本…", action: #selector(selectItem(_:)), keyEquivalent: "")
    private let receive = NSMenuItem(title: "暂无新文本", action: #selector(selectItem(_:)), keyEquivalent: "")
    private var choice: Choice?
    private var tracking = false
    private var cancelled = false

    override init() {
        super.init()
        menu.autoenablesItems = false
        hint.isEnabled = false
        hint.toolTip = "这次只能手动收发文字。日常建议保持手动，避免自动发出敏感内容。"
        send.image = NSImage(systemSymbolName: "arrow.up.doc", accessibilityDescription: nil)
        send.toolTip = "确认后发送本机剪贴板里的纯文本，最多 64 KiB。请先检查是否含有密码。"
        receive.image = NSImage(systemSymbolName: "arrow.down.doc", accessibilityDescription: nil)
        send.target = self
        receive.target = self
        for item in [hint, separator, send, receive] { menu.addItem(item) }
    }

    func choose(_ status: ViewerClipboardStatus, present: (NSMenu) -> Void) -> Choice? {
        guard !tracking else { return nil }
        switch status {
        case .manual, .manualFallback, .incoming, .incomingFallback: break
        default: return nil
        }
        tracking = true
        cancelled = false
        choice = nil
        defer { tracking = false; choice = nil }
        hint.isHidden = status == .manual || status == .incoming
        separator.isHidden = hint.isHidden
        receive.isEnabled = status == .incoming || status == .incomingFallback
        receive.title = receive.isEnabled ? "取回新文本…" : "暂无新文本"
        receive.toolTip = receive.isEnabled
            ? "确认后替换本机剪贴板。新文字只保留 60 秒，取消后仍可在有效期内取回。"
            : "收到对方发送的文字后才可取回。新文字过期后需要对方重新发送。"
        present(menu)
        return cancelled ? nil : choice
    }

    func cancel() {
        guard tracking, !cancelled else { return }
        cancelled = true
        menu.cancelTracking()
    }

    @objc private func selectItem(_ item: NSMenuItem) {
        guard tracking, !cancelled, choice == nil, item.isEnabled else { return }
        if item === send { choice = .send }
        if item === receive { choice = .receive }
    }
}
