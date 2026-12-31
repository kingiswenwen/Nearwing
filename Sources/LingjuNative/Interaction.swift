import Foundation

struct ViewerCapabilities: Decodable, Sendable {
    struct Screen: Decodable, Sendable, Equatable {
        let index, width, height: Int
    }
    let epoch: UInt64
    let keyboard, clipboard: Bool
    let current: Int
    let screens: [Screen]
    var autoClipboard: Bool?

    static func parse(_ data: Data, after old: Self?) throws -> Self {
        guard let value = try? JSONDecoder().decode(Self.self, from: data),
            value.epoch > (old?.epoch ?? 0), value.screens.count <= 32,
            !value.clipboard || value.keyboard,
            value.autoClipboard != true || value.clipboard,
            Set(value.screens.map(\.index)).count == value.screens.count,
            value.screens.allSatisfy({
                (0..<32).contains($0.index)
                    && (1...32768).contains($0.width) && (1...32768).contains($0.height)
            }),
            value.screens.contains(where: { $0.index == value.current })
                || (value.screens.isEmpty && !value.keyboard && value.current == 0)
        else { throw ViewerError.protocolViolation }
        return value
    }
}

struct ViewerCommand: Encodable, Sendable {
    enum Kind: String, Encodable {
        case pointer, scroll, key, text, clipboard, `switch`, release, refresh, files, quality, mute, stopClipboard
    }
    let kind: Kind
    let epoch: UInt64
    var mask, x, y, width, height, modifiers, code: Int?
    var down: Bool?
    var text: String?
    var index: Int?
    var action: FileOperation?
    var path: String?
    var quality: ClientSettings.Quality?

    var motionOnly: Bool { kind == .pointer && mask == 0 }
}

/// Backpressure is explicit. Coalesce motion, never discard a button or key-up
/// silently. If the writer can't keep up, the caller must end the session.
struct CommandBuffer {
    private var items = [(replaceableMotionEpoch: UInt64?, data: Data)]()
    private var pendingPress: (epoch: UInt64, mask: Int, x: Int, y: Int)?
    private var size = 0
    var count: Int { items.count }

    mutating func push(_ command: ViewerCommand) throws {
        let data = try JSONEncoder().encode(command)
        guard (1...409_600).contains(data.count) else { throw ViewerError.protocolViolation }
        let replace = command.motionOnly && items.last?.replaceableMotionEpoch == command.epoch
        let replacedBytes = replace ? (items.last?.data.count ?? 0) : 0
        guard (replace || items.count < 128), size - replacedBytes + data.count <= 1024 * 1024
        else { throw ViewerError.busy }

        // Protect the first actual displacement, even if the writer has already
        // popped the press. A burst returning to its origin would look like a click.
        var motionEpoch = command.motionOnly ? command.epoch : nil
        if pendingPress?.epoch != command.epoch || command.kind == .release || command.kind == .switch {
            pendingPress = nil
        }
        if command.kind == .pointer, let mask = command.mask, let x = command.x, let y = command.y {
            if mask == 9 || mask == 17 {
                pendingPress = (command.epoch, mask, x, y)
            } else if let start = pendingPress {
                if mask == start.mask + 1 {
                    pendingPress = nil
                } else if mask == 0, x != start.x || y != start.y {
                    motionEpoch = nil
                    pendingPress = nil
                }
            }
        }
        if replace { size -= items.removeLast().data.count }
        size += data.count
        items.append((motionEpoch, data))
    }

    mutating func pop() -> Data? {
        guard !items.isEmpty else { return nil }
        let data = items.removeFirst().data
        size -= data.count
        var n = UInt32(data.count).bigEndian
        var frame = withUnsafeBytes(of: &n) { Data($0) }
        frame.append(data)
        return frame
    }
}

/// File writes must never block the AppKit run loop. The pipe is owned by
/// one writer. A normal finish drains the queue. Cancellation discards pending
/// work and asks the peer worker to release any already forwarded input at EOF.
final class CommandWriter: @unchecked Sendable {
    private let file: FileHandle
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pending = CommandBuffer()
    private var writing = false
    private var stopped = false

    init(
        _ file: FileHandle,
        queue: DispatchQueue = DispatchQueue(label: "Lingju.controlWriter", qos: .userInitiated)
    ) {
        self.file = file
        self.queue = queue
    }

    func send(_ command: ViewerCommand) throws {
        try lock.withLock {
            guard !stopped else { throw ViewerError.ended }
            try pending.push(command)
            if !writing {
                writing = true
                queue.async { self.drain() }
            }
        }
    }

    private func drain() {
        while let bytes = lock.withLock({ () -> Data? in
            let data = pending.pop()
            if data == nil { writing = false }
            return data
        }) {
            do { try file.write(contentsOf: bytes) } catch {
                lock.withLock {
                    stopped = true
                    pending = CommandBuffer()
                }
                try? file.close()
                return
            }
        }
    }

    func cancel() { close(discard: true) }
    func finish() { close(discard: false) }

    private func close(discard: Bool) {
        lock.withLock {
            guard !stopped else { return }
            stopped = true
            if discard { pending = CommandBuffer() }
            queue.async { try? self.file.close() }
        }
    }
}

/// One short-lived text offer. The local pasteboard is only updated on click.
struct TextOffer {
    private var latest: (text: String, epoch: UInt64, deadline: TimeInterval)?
    mutating func receive(_ text: String, epoch: UInt64, now: TimeInterval) {
        latest = (text, epoch, now + 60)
    }
    func value(epoch: UInt64, now: TimeInterval) -> String? {
        guard let latest, latest.epoch == epoch, now < latest.deadline else { return nil }
        return latest.text
    }
    mutating func take(epoch: UInt64, now: TimeInterval) -> String? {
        defer { latest = nil }
        return value(epoch: epoch, now: now)
    }
}

/// Physical key numbers only make sense for a Mac-to-Mac session. The worker
/// checks the peer platform before it enables the capability.
struct MacInput {
    private(set) var epoch: UInt64?
    private var downKeys = Set<Int>()
    var hasHeldKeys: Bool { !downKeys.isEmpty }
    var holdsOnlyCommand: Bool { downKeys.count == 1 && downKeys.contains(55) }

    mutating func enable(epoch: UInt64) {
        self.epoch = epoch
        downKeys.removeAll()
    }

    mutating func disable() -> ViewerCommand? {
        guard let epoch else { return nil }
        self.epoch = nil
        downKeys.removeAll()
        return .init(kind: .release, epoch: epoch)
    }

    // flagsChanged reports both sides combined. Use one logical modifier
    // per flag and resync on keystrokes in case focus changed mid-chord.
    mutating func syncModifiers(_ flags: Int) -> [ViewerCommand] {
        guard epoch != nil else { return [] }
        var result = [ViewerCommand]()
        for (bit, code) in [56, 59, 58, 55].enumerated() {
            let held = flags & (1 << bit) != 0
            if held != downKeys.contains(code) {
                result += key(code: code, down: held)
            }
        }
        return result
    }

    mutating func key(code: Int, down: Bool) -> [ViewerCommand] {
        guard let epoch, (0..<128).contains(code) else { return [] }
        if down { downKeys.insert(code) } else if downKeys.remove(code) == nil { return [] }
        return [.init(kind: .key, epoch: epoch, code: code, down: down)]
    }
}

/// Video payload rate excludes encryption and transport overhead. RTT is the
/// round trip of an echoed protocol message, not an input-to-screen estimate.
struct LinkSample: Decodable, Sendable {
    enum Cause: String, Decodable, Sendable {
        case direct, forced, assigned, dial, noGreeting, coordinationTimeout
        var title: String {
            switch self {
            case .direct: "打洞成功"
            case .forced: "强制中转"
            case .assigned: "对端指定中转"
            case .dial: "直连拨号失败"
            case .noGreeting: "直连握手无响应"
            case .coordinationTimeout: "打洞协调超时"
            }
        }
    }
    var routeCause: Cause? = nil
    var directMs: Int? = nil
    let videoKbps: Int
    let rttMs: Int?
    var videoBytes: UInt64? = nil
    var reply: UInt64? = nil
    var transport: TransportKind? = nil
    var idleMs: Int? = nil

    static func parse(_ data: Data) throws -> Self {
        guard let value = try? JSONDecoder().decode(Self.self, from: data),
            (0...60_000).contains(value.directMs ?? 0),
            (0...268_435_456).contains(value.videoKbps),
            (0...5000).contains(value.rttMs ?? 0), (0...30_000).contains(value.idleMs ?? 0)
        else { throw ViewerError.protocolViolation }
        return value
    }

    var label: String {
        let rate = videoKbps >= 1000 ? String(format: "%.1f Mbps", Double(videoKbps) / 1000) : "\(videoKbps) kbps"
        let delay = rttMs.map { "\($0) ms" } ?? "—"
        return "RTT \(delay)   ·   \(rate)"
    }
}

/// An unpaired window can retry once. Paired desktops have bounded backoff.
/// All input, clipboard and credentials are dropped between connections.
struct SessionRecovery {
    private var used = false
    private var attempts = 0
    mutating func pairedPicture() { attempts = 0 }
    mutating func pairedDelay(after error: Error, approved: Bool) -> Int? {
        guard let reason = error as? ViewerError else { return nil }
        let delays = [2, 4, 8, 12]
        guard attempts < delays.count else { return nil }
        if approved {
            guard reason == .interrupted else { return nil }
        } else {
            guard attempts > 0, [.directoryUnavailable, .relayUnavailable, .offlineDevice, .directUnavailable]
                .contains(reason) else { return nil }
        }
        defer { attempts += 1 }
        return delays[attempts]
    }

    mutating func reserve(after error: Error, enabled: Bool, approved: Bool) -> Bool {
        guard enabled, approved, !used, error as? ViewerError == .interrupted else { return false }
        used = true
        return true
    }

    static func revalidate(
        _ original: ViewerRequest, alias: String,
        snapshot: ClientSettings, store: SettingsStore, secrets: any HostSecrets = HostKeychain()
    ) throws -> ViewerRequest {
        guard !original.files, snapshot.connection.reconnect, try store.load() == snapshot else {
            throw SettingsIssue.changedOnDisk
        }
        let device = try Device(id: original.id, alias: alias)
        guard try DeviceBook(store: store, server: snapshot.server).list().contains(device)
        else { throw DeviceIssue.stale }
        // Forgetting the local pairing during backoff cancels the retry
        // before spawning a transport. Proof still reloads the key on demand.
        if original.trusted {
            guard try ViewerPair(snapshot, id: device.id, secrets: secrets).exists()
            else { throw ViewerError.pairingUnavailable }
        }
        let fresh = try ViewerRequest(
            device, snapshot, control: original.trusted && original.control,
            usePassword: original.usePassword, trusted: original.trusted)
        guard fresh.idServer == original.idServer, fresh.publicKey == original.publicKey,
            fresh.relayServer == original.relayServer, fresh.strategy == original.strategy,
            fresh.ipv6 == original.ipv6
        else { throw SettingsIssue.changedOnDisk }
        return fresh
    }
}

/// One short burst per interruption. Additional broken packets never queue
/// an unbounded stream of refresh requests or restore control.
struct KeyframeRequests {
    private var sent = 0
    private var last: TimeInterval?
    mutating func shouldRefresh(now: TimeInterval) -> Bool {
        guard sent < 3, last.map({ now - $0 >= 2 }) ?? true else { return false }
        last = now
        sent += 1
        return true
    }
    mutating func recovered() { self = Self() }
}

struct LiveInputPolicy {
    private(set) var ready = false
    private(set) var stalled = false
    mutating func picture() {
        ready = true
        stalled = false
    }
    mutating func heartbeat(idleMS: Int) {
        stalled = idleMS >= 8000
        if stalled { ready = false }
    }
    mutating func waitForFrame() { ready = false }
}
