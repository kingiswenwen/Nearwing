import Foundation

/// Only work with a frame budget of 16.7 ms or less uses the interactive
/// queues. This changes no system settings, energy assertions or thread count.
enum VideoWork {
    static func priority(fps: Int) -> DispatchQoS {
        fps >= 60 ? .userInteractive : .userInitiated
    }
}

/// A live video exchange is user-initiated work, even if the main window
/// has been closed. Never extend this assertion over idle standby. The
/// owner's optional keep-awake choice is managed independently by the host.
@MainActor final class LiveVideoActivity {
    static let options: ProcessInfo.ActivityOptions = .userInitiatedAllowingIdleSystemSleep
    private final class Token {
        private let value: NSObjectProtocol
        init(_ options: ProcessInfo.ActivityOptions) {
            value = ProcessInfo.processInfo.beginActivity(options: options, reason: "\(Identity.chinese)正在处理已授权的实时桌面画面")
        }
        deinit { ProcessInfo.processInfo.endActivity(value) }
    }
    private var token: Token?
    private let timeout: Duration
    private var due: ContinuousClock.Instant?
    private var expiry: Task<Void, Never>?
    init(timeout: Duration = .seconds(2)) { self.timeout = timeout }
    var active: Bool { token != nil }
    func touch() {
        due = ContinuousClock.now.advanced(by: timeout)
        guard token == nil else { return }
        token = Token(Self.options)
        expiry = Task { @MainActor [weak self] in
            while let limit = self?.due {
                do { try await Task.sleep(until: limit, clock: .continuous) } catch { return }
                guard !Task.isCancelled else { return }
                if limit == self?.due {
                    self?.end()
                    return
                }
            }
        }
    }
    func end() {
        expiry?.cancel()
        expiry = nil
        token = nil
        due = nil
    }
}
