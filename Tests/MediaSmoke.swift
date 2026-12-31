import AppKit
import AVFoundation
import Darwin

/// Offline Release check. Produces no files and never calls the system picker.
@main
enum MediaSmoke {
    static func footprint() -> Double {
        var task = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: task) / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &task) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        precondition(status == KERN_SUCCESS)
        return Double(task.phys_footprint) / 1_048_576
    }

    @MainActor
    static func main() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let frames = Int(CommandLine.arguments.dropFirst().first ?? "") ?? 120
        precondition((30...18000).contains(frames))
        let surface = VideoSurface(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        // A detached display layer accepts buffers without ever presenting them.
        // Use only our own small non-activating test window, behind other apps.
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.contentView = surface
        window.orderBack(nil)
        window.display()
        defer { window.close() }
        print(String(format: "Before video: %.2f MiB", footprint()))
        for (width, codec) in [(1280, MovieCodec.h264), (1280, .hevc), (1920, .h264), (1920, .hevc)] {
            let board = CalibrationBoard(dimensions: CGSize(width: width, height: width * 9 / 16))
            let engine = LocalMedia(codec: codec, fps: 30, kbps: 0)
            var elapsed = [Double]()
            var submitted = 0
            var peak = 0.0
            var rendered = false
            let start = ContinuousClock.now
            for i in 0..<(frames + 15) {
                let frame = try await engine.render(board: board, source: nil, pts: Int64(i * 1000 / 30))
                if try surface.present(frame.frame) { submitted += 1 }
                CATransaction.flush()
                if i >= 15 { elapsed.append(frame.elapsed) }
                if i % 15 == 0 {
                    peak = max(peak, footprint())
                    if #available(macOS 14.4, *),
                       let layer = surface.layer?.sublayers?.compactMap({ $0 as? AVSampleBufferDisplayLayer }).first,
                       let visible = layer.sampleBufferRenderer.displayedPixelBuffer() {
                        rendered = rendered || CVPixelBufferGetWidth(visible) == width
                    }
                }
                try await Task.sleep(until: start.advanced(by: .milliseconds((i + 1) * 1000 / 30)),
                                     clock: .continuous)
            }
            elapsed.sort()
            print(String(format: "%@ %d×%d frames=%d submitted=%d p50=%.2fms p95=%.2fms sampledPeak=%.2fMiB displayed=%@",
                         codec.title, width, width * 9 / 16, frames, submitted, elapsed[(frames-1)/2],
                         elapsed[Int(ceil(Double(frames) * 0.95)) - 1], peak, rendered ? "yes" : "unverified"))
            precondition(submitted > frames * 9 / 10)
            if #available(macOS 14.4, *) { precondition(rendered, "renderer did not present the decoded buffers") }
            surface.clear()
        }
        try await Task.sleep(for: .seconds(1))
        print(String(format: "After video: %.2f MiB", footprint()))
    }
}
