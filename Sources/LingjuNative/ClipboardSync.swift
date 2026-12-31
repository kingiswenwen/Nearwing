import Foundation

enum ClipboardSkip: String {
    case remote = "带有远端标记，不回传"
    case protected = "受保护或临时内容"
    case nonText = "文件或非纯文本"
    case multiple = "多项内容"
    case invalid = "文本为空或含空字符"
    case oversized = "文本超过 64 KiB"
    case connection = "连接或配对信息"
}

/// One watcher per authorized desktop. No text is retained. A fresh grant
/// starts at the current revision, so old contents never cross sessions.
@MainActor
final class ClipboardSync {
    enum Permission { case ready, paused, revoked }
    enum Activity: Equatable {
        case waiting, paused, reading, skipped(ClipboardSkip), unreadable, submitted(Int), received(Int)

        var label: String {
            switch self {
            case .waiting: "等待新复制的纯文本"
            case .paused: "同步暂停，恢复后请重新复制"
            case .reading: "正在等候剪贴板文本"
            case .skipped(let reason): "已跳过，" + reason.rawValue
            case .unreadable: "未读到文本，请检查粘贴权限或重新复制"
            case .submitted(let bytes): "本机已提交 \(bytes) 字节"
            case .received(let bytes): "本机已写入并核对 \(bytes) 字节"
            }
        }
    }
    private static weak var systemOwner: ClipboardSync?
    private let board: any SyncTextBoard
    private let permission: () -> Permission
    private let send: (String) throws -> Void
    private let revoke: () -> Void
    var onActivity: (() -> Void)?
    private(set) var activity = Activity.waiting {
        didSet {
            if case .received = activity { onActivity?() }
            else if oldValue != activity { onActivity?() }
        }
    }
    // A tool may restore the previous pasteboard immediately after receipt.
    // Preserve evidence of the verified write, without keeping text or hashes.
    private var receipts = 0
    private var lastReceipt: (revision: Int, bytes: Int)?
    var receiptSummary: String? {
        guard let lastReceipt else { return nil }
        let summary = "本次已写入并核对 \(receipts) 次，最近 \(lastReceipt.bytes) 字节"
        return revision == lastReceipt.revision ? summary : summary + "，随后本机剪贴板有变化"
    }
    private var revision: Int
    private var retryUntil: ContinuousClock.Instant?
    private var reading = false
    private var polling: Task<Void, Never>?

    init?(
        board: any SyncTextBoard, permission: @escaping () -> Permission,
        send: @escaping (String) throws -> Void, revoke: @escaping () -> Void
    ) {
        // A Mac may host one session and view another at the same time.
        // Never forward one user's clipboard to two different peers.
        guard !(board is MacTextBoard) || Self.systemOwner == nil else { return nil }
        let initial = permission()
        guard initial != .revoked else { return nil }
        self.board = board
        self.permission = permission
        self.send = send
        self.revoke = revoke
        revision = board.revision
        if initial == .paused { activity = .paused }
        if board is MacTextBoard { Self.systemOwner = self }
        polling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.flush()
            }
        }
    }

    deinit { polling?.cancel() }

    func stop() {
        polling?.cancel()
        polling = nil
        retryUntil = nil
        if Self.systemOwner === self { Self.systemOwner = nil }
    }

    private func failed() {
        guard polling != nil else { return }
        stop()
        revoke()
    }

    private var allowed: Bool {
        guard polling != nil else { return false }
        switch permission() {
        case .ready:
            if activity == .paused {
                // A copy can land between the last paused poll and resume.
                revision = board.revision
                activity = .waiting
            }
            return true
        case .paused:
            revision = board.revision
            retryUntil = nil
            activity = .paused
        case .revoked: failed()
        }
        return false
    }

    private static func valid(_ text: String) -> Bool {
        (1...65_536).contains(text.utf8.count) && !text.contains("\0")
    }

    static func shareable(_ text: String) -> Bool {
        exclusion(text) == nil
    }

    private static func exclusion(_ text: String) -> ClipboardSkip? {
        if text.utf8.count > 65_536 { return .oversized }
        guard valid(text) else { return .invalid }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return ["NWPAIR1.", "NWLAN1|", "NW1.", "lingju-v1."].contains(where: value.hasPrefix) ? .connection : nil
    }

    /// Also run immediately before sending a paste shortcut. Queue clipboard
    /// text ahead of the V key on the same ordered connection.
    func flush() {
        guard !reading, allowed else { return }
        let current = board.revision
        if current != revision {
            revision = current
            retryUntil = nil
        } else {
            guard let deadline = retryUntil else { return }
            guard ContinuousClock.now <= deadline else {
                retryUntil = nil
                activity = .unreadable
                return
            }
        }
        reading = true
        defer { reading = false }
        do {
            // Fetching promised data can re-enter AppKit. Recheck the grant
            // and the pasteboard revision before delivering anything.
            let value = try board.readForSync()
            guard allowed, current == board.revision else { return }
            retryUntil = nil
            switch value {
            case .skipped(let reason): activity = .skipped(reason)
            case .text(let text):
                if let reason = Self.exclusion(text) {
                    activity = .skipped(reason)
                    return
                }
                try send(text)
                activity = .submitted(text.utf8.count)
            }
        } catch TextExchangeIssue.notReady {
            // Some writers clear, then populate the same revision. The poll
            // task retries only this revision and never keeps the contents.
            guard allowed, current == board.revision else { return }
            if retryUntil == nil { retryUntil = .now.advanced(by: .seconds(2)) }
            activity = .reading
        } catch TextExchangeIssue.unreadable {
            guard allowed, current == board.revision else { return }
            retryUntil = nil
            activity = .unreadable
        } catch { failed() }
    }

    func receive(_ text: String) {
        guard allowed, Self.valid(text) else { return }
        do {
            revision = try board.writeFromSync(text)
            retryUntil = nil
            receipts += 1
            lastReceipt = (revision, text.utf8.count)
            activity = .received(text.utf8.count)
        } catch { failed() }
    }
}
