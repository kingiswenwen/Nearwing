import AVFoundation
import Foundation

/// One local preview and one remote desktop can be open concurrently. Reuse
/// only detached and completely flushed layers. The renderer may complete on
/// its own queue, so only the idle list is locked. Layers stay main-actor-only.
final class VideoRendererPool: @unchecked Sendable {
    static let shared = VideoRendererPool()

    @MainActor final class Ticket {
        let layer = AVSampleBufferDisplayLayer()
    }

    private let lock = NSLock()
    private var idle: [Ticket] = []
    private var generation: UInt64 = 0
    private let retention: Duration
    @MainActor private var deadline: ContinuousClock.Instant?
    @MainActor private var eviction: Task<Void, Never>?
    init(retention: Duration = .seconds(2)) { self.retention = retention }

    /// Never let a flush completing after a purge refill the idle cache.
    @MainActor func purge() {
        deadline = nil
        eviction?.cancel()
        eviction = nil
        lock.withLock {
            generation &+= 1
            idle.removeAll(keepingCapacity: false)
        }
    }

    @MainActor private func expireAfterInactivity() {
        deadline = ContinuousClock.now.advanced(by: retention)
        guard eviction == nil else { return }
        eviction = Task { @MainActor [weak self] in
            while let due = self?.deadline {
                do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
                guard !Task.isCancelled else { return }
                if self?.deadline == due {
                    self?.purge()
                    return
                }
            }
        }
    }
    var idleCount: Int { lock.withLock { idle.count } }

    @MainActor func take() -> Ticket {
        if #available(macOS 14.4, *) {
            while let ticket = lock.withLock({ idle.popLast() }) {
                let layer = ticket.layer
                guard layer.superlayer == nil, layer.sampleBufferRenderer.status != .failed,
                    layer.sampleBufferRenderer.displayedPixelBuffer() == nil
                else { continue }
                return ticket
            }
        }
        return Ticket()
    }

    @MainActor func recycle(_ ticket: Ticket) {
        let layer = ticket.layer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeFromSuperlayer()
        layer.removeAllAnimations()
        CATransaction.commit()
        let renderer = layer.sampleBufferRenderer
        guard #available(macOS 14.4, *), renderer.status != .failed else {
            renderer.flush(removingDisplayedImage: true, completionHandler: nil)
            return
        }
        let token = lock.withLock { generation }
        expireAfterInactivity()
        renderer.flush(removingDisplayedImage: true) { [weak self] in
            self?.didFlush(ticket, token: token)
        }
    }

    private func didFlush(_ ticket: Ticket, token: UInt64) {
        lock.withLock {
            if token == generation && idle.count < 2 { idle.append(ticket) }
        }
    }
}
