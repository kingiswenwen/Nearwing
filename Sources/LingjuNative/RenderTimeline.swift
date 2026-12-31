import Foundation

/// Only the local host clock can schedule a frame. A peer timestamp can
/// disqualify an interval but never set a deadline. Keep one numeric anchor,
/// never an image queue. If the source pauses, the next frame is immediate.
struct RenderTimeline {
    private struct Stamp {
        let pts: Int64
        let arrival: Double
        let phase: Double
        let count: Int
        let presentation: Double
    }
    private var stamp: Stamp?
    private static let period = 1.0 / 60.0
    // Leave a margin below a single frame so there is no intentional
    // extra frame of queueing, even when the current picture arrived early.
    private static let lead: Double = 0.012
    private static let maximumStep: Double = 0.002
    static let maximumLead: Double = 0.014

    mutating func reset() { stamp = nil }

    mutating func target(pts: Int64?, now: Double) -> Double? {
        guard let pts, pts >= 0, now.isFinite, now >= 0 else {
            reset()
            return nil
        }
        guard let last = stamp, pts > last.pts, (5...29).contains(pts - last.pts),
            (0.002...0.0334).contains(now - last.arrival)
        else {
            stamp = Stamp(pts: pts, arrival: now, phase: now, count: 1, presentation: now)
            return nil
        }

        let next = last.phase + Self.period
        let error = now - next
        guard abs(error) < 0.016 else {
            stamp = Stamp(pts: pts, arrival: now, phase: now, count: 1, presentation: now)
            return nil
        }
        // Establish phase from the first few arrivals, then follow clock drift
        // slowly without reproducing every small variation in decode time.
        let count = min(60, last.count + 1)
        let adjustment = error / Double(count)
        let phase = next + (count < 7 ? adjustment : min(0.00025, max(-0.00025, adjustment)))
        // Entering timed presentation in one jump would turn a regular
        // 16.7 ms interval into a 28.7 ms hitch on every restart. Ramp in
        // at most 2 ms per interval, including after an unusually early frame.
        // A late arrival still goes straight to the renderer.
        let due = min(now + Self.maximumLead, phase + Self.lead,
                      last.presentation + Self.period + Self.maximumStep)
        guard count >= 5, due > now + 0.0005, due > last.presentation else {
            stamp = Stamp(pts: pts, arrival: now, phase: phase, count: count, presentation: now)
            return nil
        }
        stamp = Stamp(pts: pts, arrival: now, phase: phase, count: count, presentation: due)
        return due
    }
}

/// A detached or minimized viewer has no running display clock. Immediate
/// samples still replace the last image so that restoring a static desktop
/// never has to wait for new input. If timed samples cause backpressure, flush
/// the pending queue once and rearm only after a quiet second.
struct DisplaySchedule {
    enum Action: Equatable {
        case immediate
        case timed(Double)
        case wait
        case discardPending
    }

    private var clock = RenderTimeline()
    private var pending = false
    private var resumeAfter = 0.0
    private(set) var scheduled = 0
    private(set) var backoffs = 0

    mutating func resetTiming() { clock.reset() }

    /// Timed and immediate samples share the same renderer. A blocked
    /// immediate queue can stay full even with no timed sample pending.
    mutating func recoverCapacity(now: Double) {
        resetTiming()
        pending = false
        resumeAfter = now + 1
        backoffs += 1
    }

    mutating func detach() {
        resetTiming()
        pending = false
        resumeAfter = 0
    }

    mutating func next(
        pts: Int64?, now: Double, enabled: Bool, visible: Bool, ready: Bool
    ) -> Action {
        guard ready else {
            resetTiming()
            if enabled || pending { resumeAfter = now + 1 }
            guard pending else { return .wait }
            recoverCapacity(now: now)
            return .discardPending
        }
        guard enabled && visible && now >= resumeAfter else {
            pending = false
            resetTiming()
            return .immediate
        }
        guard let target = clock.target(pts: pts, now: now) else {
            pending = false
            return .immediate
        }
        pending = true
        scheduled += 1
        return .timed(target)
    }
}
