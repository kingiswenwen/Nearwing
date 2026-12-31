import CLingju

/// Own one logical window's session. All reads and teardown are serialized with
/// AppKit. The native side retains neither this object nor its frame visitor.
@MainActor
final class NativeSession {
    enum Stage: UInt8 {
        case closed, connecting, connected, disconnected
    }
    enum Failure: Error {
        case closed, unavailable
    }

    private(set) var handle: UInt64
    // A live attempt keeps one validated configuration. Never supply a
    // vendor rendezvous address when the user has not selected a server.
    let settings: ClientSettings?

    private init(snapshot: ClientSettings?) throws {
        settings = snapshot
        handle = lj_session_create()
        guard handle != 0 else { throw Failure.unavailable }
    }

    convenience init(settings: ClientSettings) throws {
        try settings.validate()
        guard settings.server != nil else { throw SettingsIssue.noServer }
        try self.init(snapshot: settings)
    }

    convenience init(settings: ClientSettings, direct request: ViewerRequest) throws {
        guard let peer = request.peer, peer.role == .connect, request.usePassword, request.strategy == .directOnly,
            request.idServer.isEmpty, request.relayServer.isEmpty, !request.files,
            !request.clipboard || (request.control && settings.access.clipboard),
            !request.audio || settings.access.audio else { throw ViewerError.protocolViolation }
        try peer.check(settings)
        try self.init(snapshot: settings)
    }

    #if DEBUG || LINGJU_SMOKE
    convenience init() throws { try self.init(snapshot: nil) }
    #endif

    var stage: Stage {
        Stage(rawValue: lj_session_stage(handle)) ?? .closed
    }

    func retry() throws {
        guard handle != 0 else { throw Failure.closed }
        let replacement = lj_session_retry(handle)
        guard replacement != 0 else { throw Failure.unavailable }
        handle = replacement
    }

    func close() {
        guard handle != 0 else { return }
        lj_session_close(handle)
        handle = 0
    }

    deinit {
        if handle != 0 { lj_session_close(handle) }
    }

    /// The BGRA bytes are valid only inside the synchronous visitor.
    typealias Visitor = (_ width: Int, _ height: Int, _ stride: Int, _ bgra: UnsafeBufferPointer<UInt8>) -> Void

    func readFrame(_ visitor: Visitor) -> Bool {
        guard handle != 0 else { return false }
        return withoutActuallyEscaping(visitor) { visit in
            var callback = visit
            return withUnsafeMutablePointer(to: &callback) { pointer in
                lj_session_read(handle, pointer) { context, view in
                    guard let context, let pixels = view.pixels else { return }
                    let receive = context.assumingMemoryBound(to: Visitor.self).pointee
                    receive(view.width, view.height, view.stride,
                            UnsafeBufferPointer(start: pixels, count: view.count))
                }
            }
        }
    }
}
