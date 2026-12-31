import AVFoundation
import AppKit
import Darwin

/// An invisible panel hosts only our own generated video layer. Read back
/// markers from that layer, never from the screen or a system window.
@main struct RendererSmoke {
    enum Failure: Error { case pixels, renderer, order }
    static func mark(_ n: Int, on image: CVPixelBuffer) throws {
        guard CVPixelBufferGetWidth(image) == 1920, CVPixelBufferGetHeight(image) == 1080,
            CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            CVPixelBufferLockBaseAddress(image, []) == 0
        else { throw Failure.pixels }
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { throw Failure.pixels }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        for y in 0..<32 {
            for bit in 0..<10 {
                memset(base.advanced(by: y * stride + bit * 32), (n & (1 << bit)) == 0 ? 20 : 228, 32)
            }
        }
    }
    static func read(_ image: CVPixelBuffer) throws -> Int {
        guard CVPixelBufferGetWidth(image) == 1920 && CVPixelBufferGetHeight(image) == 1080,
            CVPixelBufferGetPlaneCount(image) == 2, CVPixelBufferLockBaseAddress(image, .readOnly) == 0
        else { throw Failure.pixels }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let origin = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { throw Failure.pixels }
        let plane = origin.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        var value = 0
        for bit in 0..<10 where plane[16 * stride + bit * 32 + 16] > 120 { value |= 1 << bit }
        return value
    }

    /// Preload the actual layer with a bounded set of future images so it
    /// has no capacity. The public input is still a single decoded picture.
    /// Check that an immediate replacement, including a final still frame,
    /// can be read back without waiting for those stale deadlines.
    @available(macOS 14.4, *)
    @MainActor private static func checkBlockedOutput(
        source: ScrollingFrames, encoder: FrameEncoder, decoder: FrameDecoder, offset: Int
    ) async throws {
        // The surface starts detached from the display clock. A previously
        // ordered-out window can still be serviced by the window server.
        let window = makePanel()
        let view = VideoSurface(frame: NSRect(x: 0, y: 0, width: 320, height: 180), renderers: VideoRendererPool())
        window.contentView = view
        defer { view.clear(); window.close() }
        let seed = try source.paint(181)
        try mark(181 + offset, on: seed)
        guard try view.present(FinishedImage(pixel: seed)) else { throw Failure.renderer }
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(120))
        guard let display = view.layer?.sublayers?.compactMap({ $0 as? AVSampleBufferDisplayLayer }).first else {
            throw Failure.renderer
        }
        let sink = display.sampleBufferRenderer
        let stale = try source.paint(181)
        try mark(400 + offset, on: stale)
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: stale, formatDescriptionOut: &format) == noErr, let format
        else { throw Failure.renderer }

        for i in 0..<8 {
            let expected = 182 + i + offset
            let pixel = try source.paint(182 + i)
            try mark(expected, on: pixel)
            let pts = Int64((181 + i) * 1000 / 60)
            let new = try decoder.loopback(encoder.compress(pixel, pts: pts, forceKeyframe: i == 0))
            let start = CACurrentMediaTime() + 30
            var queued = 0
            while queued < 48 && sink.isReadyForMoreMediaData {
                var timing = CMSampleTimingInfo(
                    duration: CMTime(value: 1, timescale: 60),
                    presentationTimeStamp: CMTime(seconds: start + Double(queued) / 60, preferredTimescale: 60000),
                    decodeTimeStamp: .invalid)
                var pending: CMSampleBuffer?
                guard CMSampleBufferCreateReadyWithImageBuffer(
                    allocator: nil, imageBuffer: stale, formatDescription: format,
                    sampleTiming: &timing, sampleBufferOut: &pending) == noErr, let pending
                else { throw Failure.renderer }
                sink.enqueue(pending)
                queued += 1
            }
            guard queued < 48, sink.status != .failed else { throw Failure.renderer }
            let image = FinishedImage(pixel: new.pixel, sourcePTS: pts)
            let accepted = try await FramePresentation.submit(waitForCapacity: { try await view.waitForCapacity() }) {
                try view.present(image)
            }
            guard accepted else { throw Failure.renderer }
            if i < 3 {
                CATransaction.flush()
                try await Task.sleep(for: .milliseconds(3))
                continue
            }
            if i == 3 {
                window.orderBack(nil)
                window.display()
            }
            CATransaction.flush()
            var restored = false
            for _ in 0..<100 {
                if let buffer = sink.displayedPixelBuffer() {
                    let number = try read(buffer)
                    guard number != 400 + offset else { throw Failure.order }
                    if number == expected { restored = true; break }
                }
                try await Task.sleep(for: .milliseconds(2))
            }
            guard restored else { throw Failure.order }
        }
    }

    @MainActor static func check(_ view: VideoSurface, codec: MovieCodec) async throws {
        guard #available(macOS 14.4, *) else { throw Failure.renderer }
        let source = try ScrollingFrames(
            width: 1920, height: 1080, fps: 60, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let encoder = try FrameEncoder(
            width: 1920, height: 1080, fps: 60,
            kbps: HostEncoder.bitrate(width: 1920, height: 1080, fps: 60, quality: .balanced, limit: 0),
            codec: codec,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let decoder = FrameDecoder(nativeOutput: true)
        // Disjoint marker ranges will also catch a stale frame after a layer is reused.
        let offset = codec == .hevc ? 512 : 0
        var latest = 0
        var observations = 0
        var submitted = 0
        var pace = HostFramePacer(fps: 60)
        func inspect(_ n: Int) throws {
            guard let display = view.layer?.sublayers?.compactMap({ $0 as? AVSampleBufferDisplayLayer }).first,
                let item = display.sampleBufferRenderer.displayedPixelBuffer()
            else { return }
            let number = try read(item) - offset
            guard number > 0, number >= latest, number <= n else { throw Failure.order }
            if number != latest {
                observations += 1
                latest = number
            }
        }
        for n in 1...180 {
            if let due = pace.next { try await Task.sleep(until: due, clock: .continuous) }
            pace.accepted(at: .now)
            let image = try autoreleasepool {
                let pixel = try source.paint(n)
                try mark(n + offset, on: pixel)
                let wire = try encoder.compress(pixel, pts: Int64((n - 1) * 1000 / 60)).videoMessage()
                guard let packet = try DeskPacket.unpack(wire).first else { throw Failure.pixels }
                return FinishedImage(pixel: try decoder.decode(packet))
            }
            let ready = try await FramePresentation.submit(waitForCapacity: { try await view.waitForCapacity() }) {
                try view.present(image)
            }
            if ready { submitted += 1 }
            CATransaction.flush()
            // Sample intermittently so readback does not pace the renderer.
            // This checks ordering and final output, not monitor refresh rate.
            if n.isMultiple(of: 10) { try inspect(n) }
        }
        for _ in 0..<50 where latest < 180 {
            try await Task.sleep(for: .milliseconds(10))
            try inspect(180)
        }
        print(codec.title, "1920x1080 submitted", submitted, "ordered readbacks", observations, "last", latest)
        guard submitted == 180, observations >= 17, latest == 180 else { throw Failure.renderer }
        view.clear()
        try await checkBlockedOutput(source: source, encoder: encoder, decoder: decoder, offset: offset)
        print(codec.title, "blocked output accepted 8/8 including four initially hidden frames, final image verified")
    }
    @MainActor private static func makePanel() -> NSPanel {
        let rect = NSRect(x: 0, y: 0, width: 320, height: 180)
        let panel = NSPanel(
            contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        return panel
    }
    @MainActor static func main() async {
        guard #available(macOS 14.4, *) else {
            print("Requires macOS 14.4 to verify renderer output")
            exit(2)
        }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let panel = makePanel()
        let view = VideoSurface(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        panel.contentView = view
        panel.orderBack(nil)
        panel.display()
        do {
            for type in [MovieCodec.h264, .hevc] { try await check(view, codec: type) }
            panel.close()
        } catch {
            print("Readback verification failed:", error)
            panel.close()
            exit(1)
        }
    }
}
