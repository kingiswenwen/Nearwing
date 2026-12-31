import AppKit
import CLingju
import MachO
import Darwin

/// Runs against the shipping archive (no fixtures). Never opens a user-facing window.
@main
struct ReleaseSmoke {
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
    static func checkNativeWindows(pairs: Int) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = SettingsStore(file: folder.appendingPathComponent("settings.json"))
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = URL(fileURLWithPath: "Sources/LingjuNative/Resources/Defaults.json")
        let config = try ClientSettings.parse(Data(contentsOf: defaults))
        precondition(config.server == nil && !config.access.input && !config.access.clipboard && !config.access.files)
        try store.save(config)
        let home = try HomeWindowController(store: store)
        defer { home.close() }
        home.window?.contentView?.layoutSubtreeIfNeeded()
        precondition(home.window?.isVisible == false)
        print(String(format: "Offline hidden home: %.2f MiB", footprint()))
        let controllers = NSHashTable<NSWindowController>.weakObjects()
        let windows = NSHashTable<NSWindow>.weakObjects()
        let roots = NSHashTable<NSView>.weakObjects()
        let engine = try FrameEncoder(width: 640, height: 360, fps: 30, kbps: 1000, codec: .h264)
        let image = FinishedImage(pixel: try engine.buffer())
        try CalibrationBoard(dimensions: image.size).paint(image.pixel, time: 0)
        for round in 1...pairs {
            try autoreleasepool {
                let desktop = SessionWindowController(session: try NativeSession())
                let files = TransferWindowController(alias: "本机测试")
                for controller: NSWindowController in [desktop, files] {
                    guard let window = controller.window, let root = window.contentView else {
                        throw NativeSession.Failure.unavailable
                    }
                    root.layoutSubtreeIfNeeded()
                    controllers.add(controller)
                    windows.add(window)
                    roots.add(root)
                }
                try desktop.update(.picture(image, .h264))
                desktop.window?.contentView?.layoutSubtreeIfNeeded()
                desktop.close()
                files.close()
                precondition(desktop.session.stage == .closed && files.entryCount == 0)
            }
            if round.isMultiple(of: 10) || round == pairs {
                autoreleasepool {
                    CATransaction.flush()
                    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.025))
                }
            }
            if round.isMultiple(of: min(pairs, 100)) || round == pairs {
                print(String(format: "Hidden desktop/file window pairs closed: %d, footprint: %.2f MiB", round, footprint()))
            }
        }
        for _ in 0..<5 where !windows.allObjects.isEmpty || !controllers.allObjects.isEmpty || !roots.allObjects.isEmpty {
            autoreleasepool {
                CATransaction.flush()
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            }
        }
        let remaining = (controllers.allObjects.count, windows.allObjects.count, roots.allObjects.count)
        print("Remaining window controllers, windows and root views: \(remaining)")
        precondition(remaining == (0, 0, 0))
    }

    /// Exercise both native buffer ownership and the general fallback under
    /// the leak checker. Keep this outside the timing and window measurements.
    static func checkVideoLifetime() throws {
        var count = 0
        for codec in [MovieCodec.h264, .hevc] {
            for width in [640, 1920] {
                try autoreleasepool {
                    let height = width * 9 / 16
                    let chart = CalibrationBoard(dimensions: CGSize(width: width, height: height))
                    let encoder = try FrameEncoder(
                        width: width, height: height, fps: 60, kbps: 9000, codec: codec)
                    let decoder = FrameDecoder(nativeOutput: true)
                    for index in 0..<32 {
                        try autoreleasepool {
                            let pixels = try encoder.buffer()
                            try chart.paint(pixels, time: Double(index) / 60)
                            if index == 16 { decoder.reset() }
                            let packet = try encoder.compress(
                                pixels, pts: Int64(index * 1000 / 60), forceKeyframe: index == 16)
                            let decoded = try decoder.loopback(packet)
                            precondition(CVPixelBufferGetWidth(decoded.pixel) == width)
                            precondition(CVPixelBufferGetHeight(decoded.pixel) == height)
                            count += 1
                        }
                    }
                    // A noncanonical three-byte prefix keeps the backing
                    // Core Media allocation alive through an ordinary slice.
                    let original = DeskPacket.video(
                        codec: codec, display: 0, pts: 33, key: false,
                        data: Data([0, 0, 1, 2]) + Data(repeating: 0x42, count: 245_000))
                    let wire = try original.videoMessage()
                    let result = try IncomingVideo.read(wire.count) { wire.copyBytes(to: $0) }
                    guard case .general(let unpacked) = result, unpacked == [original] else {
                        throw MediaFailure.invalidPacket
                    }
                }
            }
        }
        print("Video lifetime OK: \(count) loopbacks, 4 general reads")
    }

    // NSApp owns one modal loop per process. Exercise it in the standalone
    // smoke run, away from concurrent tests and the memory sampling runs.
    @MainActor
    static func checkBookmarkEditor() throws {
        let desk = try Device(id: "123456789", alias: "书房")
        for action in ["click", "Esc", "nameReturn", "idReturn"] {
            let valid = action.hasSuffix("Return")
            let panel = BookmarkEditorPanel(device: valid ? desk : nil, canRemove: false)
            panel.alphaValue = 0
            panel.animationBehavior = .none
            defer { panel.close() }
            let tab = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
            // Drive the private modal loop only. A broken button must fail without hanging the test.
            if action == "click" {
                panel.cancelButton.perform(#selector(NSButton.performClick(_:)), with: nil,
                                           afterDelay: 0.03, inModes: [.modalPanel])
            } else {
                if action == "idReturn" {
                    panel.perform(#selector(NSWindow.sendEvent(_:)), with: tab, afterDelay: 0.01, inModes: [.modalPanel])
                }
                let submit = Timer(timeInterval: 0.05, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        if valid {
                            let field = action == "idReturn" ? panel.deviceID : panel.alias
                            precondition(field.currentEditor() != nil, "Unexpected field focus")
                        }
                        let key = NSEvent.keyEvent(
                            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                            context: nil, characters: valid ? "\r" : "\u{1b}", charactersIgnoringModifiers: valid ? "\r" : "\u{1b}",
                            isARepeat: false, keyCode: valid ? 36 : 53)!
                        panel.sendEvent(key)
                    }
                }
                RunLoop.main.add(submit, forMode: .modalPanel)
            }
            let timeout = Timer(timeInterval: 2, repeats: false) { _ in
                MainActor.assumeIsolated { NSApp.abortModal() }
            }
            RunLoop.main.add(timeout, forMode: .modalPanel)
            let response = panel.runModal()
            timeout.invalidate()
            precondition(response == (valid ? .alertFirstButtonReturn : .cancel), "action \(action)")
            precondition(!panel.isVisible && NSApp.modalWindow !== panel)
        }
    }

    @MainActor
    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        for _ in 0..<1_000 {
            let session = try NativeSession()
            let previous = session.handle
            precondition(session.stage == .connecting)
            try session.retry()
            precondition(lj_session_stage(previous) == 0)
            precondition(!session.readFrame { _, _, _, _ in preconditionFailure("unexpected pixels") })
            let token = session.handle
            session.close()
            session.close()
            precondition(lj_session_stage(token) == 0)
        }
        let controller = SessionWindowController(session: try NativeSession())
        controller.close()
        precondition(controller.session.stage == .closed)
        let pairs = Int(CommandLine.arguments.dropFirst().first ?? "") ?? 100
        precondition((1...10000).contains(pairs))
        try checkNativeWindows(pairs: pairs)
        if CommandLine.arguments.count == 1 {
            try checkBookmarkEditor()
            print("Hidden editor OK: cancel, Escape and Return from both fields")
        }
        if CommandLine.arguments.contains("--video") { try checkVideoLifetime() }
        let libraries = (0..<_dyld_image_count()).compactMap { index in
            _dyld_get_image_name(index).map { String(cString: $0).lowercased() }
        }
        for runtime in ["flutter", "sciter", "dartvm", "electron"] {
            precondition(!libraries.contains(where: { $0.contains(runtime) }), "loaded \(runtime)")
        }
        print("Release smoke OK: 1000 lifecycles, hidden AppKit close, no legacy UI runtime")
    }
}
