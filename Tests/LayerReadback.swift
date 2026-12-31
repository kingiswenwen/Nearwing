import AVFoundation
import AppKit
import IOSurface

/// Optional readback of the viewer's own AVFoundation output. No screen
/// capture. The sampler may miss intermediate buffers; report observed frames
/// separately from the number actually decoded and submitted. Never sleep on
/// the video pipeline or block an IPC reader to collect a sample.
@MainActor
final class LayerReadback {
    enum Failure: Error { case setup, outOfOrder, missingOutput }
    private let view: VideoSurface
    private let timer: DispatchSourceTimer
    private var observed: [(ordinal: Int, time: Double)] = []
    private var arrivals: [Double] = []
    private var index: [UInt32: Int] = [:]
    private var previous: UInt32?
    private var outOfOrder = false
    private var unknown = 0

    static func start(_ desktop: SessionWindowController) throws -> LayerReadback? {
        guard ProcessInfo.processInfo.environment["LINGJU_OUTPUT_PROBE"] == "1" else { return nil }
        guard #available(macOS 14.4, *), let panel = desktop.window, let root = panel.contentView,
            let video = root.subviews.first(where: { $0 is VideoSurface }) as? VideoSurface
        else { throw Failure.setup }

        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        panel.setFrameOrigin(.zero)
        panel.orderBack(nil)
        panel.display()
        CATransaction.flush()
        return LayerReadback(view: video)
    }

    // Perform every fallible check before allocating the dispatch source.
    // A newly created source must always be activated before disposal.
    private init(view: VideoSurface) {
        self.view = view
        timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.sample() }
        }
        timer.schedule(deadline: .now(), repeating: .milliseconds(1), leeway: .microseconds(80))
        timer.activate()
    }

    func stop() { timer.cancel() }

    private func surfaceID(_ pixel: CVPixelBuffer) -> UInt32? {
        guard let surface = CVPixelBufferGetIOSurface(pixel)?.takeUnretainedValue() else { return nil }
        return IOSurfaceGetID(surface)
    }

    func track(_ event: ViewerEvent) throws {
        guard case .picture(let image, _) = event else { return }
        guard let buffer = surfaceID(image.pixel) else { throw Failure.setup }
        arrivals.append(CACurrentMediaTime())
        index[buffer] = arrivals.count
    }

    func commit() {
        view.window?.contentView?.layoutSubtreeIfNeeded()
        CATransaction.flush()
    }

    private func sample() {
        guard #available(macOS 14.4, *),
            let layer = view.layer?.sublayers?.compactMap({ $0 as? AVSampleBufferDisplayLayer }).first,
            let pixel = layer.sampleBufferRenderer.displayedPixelBuffer(),
            let key = surfaceID(pixel), key != previous
        else { return }
        let now = CACurrentMediaTime()
        previous = key
        guard let number = index[key] else {
            unknown += 1
            return
        }
        if let last = observed.last, number <= last.ordinal { outOfOrder = true }
        observed.append((number, now))
    }

    private static func stats(_ measurements: [Double]) -> String {
        let values = measurements.sorted()
        guard !values.isEmpty else { return "empty" }
        func q(_ p: Double) -> Double { values[max(0, Int(ceil(Double(values.count) * p)) - 1)] }
        return String(
            format: "p50=%.3f p95=%.3f p99=%.3f max=%.3f over33=%d over50=%d",
            q(0.5), q(0.95), q(0.99), q(1),
            values.filter { $0 >= 1000 / 30 }.count, values.filter { $0 >= 50 }.count)
    }

    func finish(submitted: Int, smooth: Bool) async throws {
        for _ in 0..<120 where observed.last?.ordinal != arrivals.count {
            try await Task.sleep(for: .milliseconds(2))
        }
        stop()
        sample()
        let intervals = zip(observed, observed.dropFirst()).map { ($0.1.time - $0.0.time) * 1000 }
        let elapsed = observed.map { ($0.time - arrivals[$0.ordinal - 1]) * 1000 }
        let input = zip(arrivals, arrivals.dropFirst()).map { ($0.1 - $0.0) * 1000 }
        let report = """
            output layer submitted=\(submitted) observed=\(observed.count) final=\(observed.last?.ordinal ?? 0) unmapped=\(unknown) reversed=\(outOfOrder)
            output timing decoded=\(arrivals.count) scheduled=\(view.schedule.scheduled) backoffs=\(view.schedule.backoffs)
            output arrivals \(Self.stats(input))
            output cadence \(Self.stats(intervals))
            output latency \(Self.stats(elapsed))
            """
        FileHandle.standardError.write(Data((report + "\n").utf8))
        guard submitted == arrivals.count, (view.schedule.scheduled > 0) == smooth else {
            throw Failure.missingOutput
        }
        guard !outOfOrder && unknown == 0 else { throw Failure.outOfOrder }
        guard !observed.isEmpty, observed.last?.ordinal == arrivals.count else { throw Failure.missingOutput }
    }
}
