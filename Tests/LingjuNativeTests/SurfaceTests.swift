import AVFoundation
import AppKit
@preconcurrency import ScreenCaptureKit
import Testing

@testable import LingjuNative

// Exercise the real responder without activating a window or posting system input.
@MainActor private final class InputTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

@MainActor private func inputEvent(
    _ text: String, code: UInt16, down: Bool = true, flags: NSEvent.ModifierFlags = [], repeated: Bool = false
) throws -> NSEvent {
    try #require(NSEvent.keyEvent(
        with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: flags,
        timestamp: 0, windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
        isARepeat: repeated, keyCode: code))
}

struct SurfaceTests {
    @MainActor @Test func twoPointSelectionUsesOnePacedPressAndStopsOnFocusLoss() async throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 640, height: 360)
        let window = InputTestWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: true)
        let surface = VideoSurface(frame: rect)
        window.contentView = surface
        defer { surface.control(epoch: nil); surface.clear() }
        let media = LocalMedia(codec: .h264, fps: 30, kbps: 1800)
        let board = CalibrationBoard(dimensions: CGSize(width: 2560, height: 1440))
        let picture = try await media.render(board: board, source: nil, pts: 0)
        try #require(try surface.present(picture.frame))
        try #require(surface.sourceSize == board.dimensions)
        var sent = [ViewerCommand]()
        var feedback = [String]()
        surface.transmit = { sent.append($0) }
        surface.onGesture = { feedback.append($0) }
        surface.pause = { surface.control(epoch: nil) }
        defer { surface.pause = nil }
        func click(_ x: CGFloat) throws {
            func sample(_ type: NSEvent.EventType) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(
                    with: type, location: CGPoint(x: x, y: 270), modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
            }
            surface.mouseDown(with: try sample(.leftMouseDown))
            surface.mouseUp(with: try sample(.leftMouseUp))
        }
        surface.toggleTwoPointDrag()
        #expect(!surface.twoPointActive)
        surface.control(epoch: 31)
        try #require(window.firstResponder === surface && !window.isVisible)
        for (from, to) in [(100, 130), (130, 100)] {
            sent.removeAll()
            surface.toggleTwoPointDrag()
            surface.sendShortcut(try #require(RemoteShortcut.groups.first?.first))
            try click(CGFloat(from))
            #expect(sent.isEmpty && surface.twoPointActive)
            try click(CGFloat(to))
            #expect(sent.compactMap(\.mask) == [9])
            for _ in 0..<200 where surface.twoPointActive { try await Task.sleep(for: .milliseconds(10)) }
            try #require(!surface.twoPointActive && sent.count > 4)
            #expect(sent.first?.mask == 9 && sent.first?.x == from * 4)
            #expect(sent.last?.mask == 10 && sent.last?.x == to * 4)
            #expect(sent.dropFirst().dropLast().allSatisfy { $0.mask == 0 })
            #expect(sent.allSatisfy { $0.epoch == 31 && $0.y == 360 && $0.modifiers == 0 })
            let path = sent.dropLast().compactMap(\.x)
            #expect(path == path.sorted(by: from < to ? (<) : (>)) && path.last == to * 4)
            #expect(feedback.last?.contains("已松开") == true && feedback.last?.contains("120 像素") == true)
        }
        sent.removeAll()
        surface.toggleTwoPointDrag()
        try click(100)
        surface.keyDown(with: try inputEvent("\u{1b}", code: 53))
        #expect(sent.isEmpty && !surface.twoPointActive)
        surface.toggleTwoPointDrag()
        try click(100)
        try click(100)
        #expect(sent.isEmpty && !surface.twoPointActive)
        surface.toggleTwoPointDrag()
        try click(100)
        try click(130)
        _ = window.makeFirstResponder(nil)
        surface.control(epoch: 32)
        try await Task.sleep(for: .milliseconds(180))
        #expect(!surface.twoPointActive && sent.map(\.kind) == [.pointer, .release])
        #expect(sent.allSatisfy { $0.epoch == 31 })
    }

    @MainActor @Test func leftDragMapsHeldMotionClampsReleaseAndStopsOnFocusLoss() async throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 320, height: 180)
        let window = InputTestWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: true)
        let surface = VideoSurface(frame: rect)
        window.contentView = surface
        defer { surface.clear() }
        let media = LocalMedia(codec: .h264, fps: 30, kbps: 1800)
        let picture = try await media.render(board: CalibrationBoard(), source: nil, pts: 0)
        try #require(try surface.present(picture.frame))
        var sent = [ViewerCommand]()
        surface.transmit = { sent.append($0) }
        surface.control(epoch: 9)
        try #require(window.firstResponder === surface && !window.isVisible)

        func event(_ type: NSEvent.EventType, x: CGFloat, time: TimeInterval) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: .init(x: x, y: 135), modifierFlags: [], timestamp: time,
                windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1))
        }
        surface.mouseDown(with: try event(.leftMouseDown, x: 40, time: 1))
        surface.mouseDragged(with: try event(.leftMouseDragged, x: 160, time: 1.3))
        surface.mouseDragged(with: try event(.leftMouseDragged, x: 330, time: 1.5))
        surface.mouseUp(with: try event(.leftMouseUp, x: 340, time: 1.6))
        #expect(sent.allSatisfy { $0.kind == .pointer && $0.epoch == 9 && $0.width == 1280 && $0.height == 720 })
        #expect(sent.compactMap(\.mask) == [9, 0, 0, 10])
        #expect(sent.compactMap(\.x) == [160, 640, 1279, 1279])
        #expect(sent.compactMap(\.y) == [180, 180, 180, 180])

        // AppKit may deliver the last changed position only with mouseUp.
        sent.removeAll()
        surface.mouseDown(with: try event(.leftMouseDown, x: 60, time: 2))
        surface.mouseUp(with: try event(.leftMouseUp, x: 110, time: 2.4))
        #expect(sent.compactMap(\.mask) == [9, 0, 10])
        #expect(sent.compactMap(\.x) == [240, 440, 440])
        sent.removeAll()
        surface.mouseDown(with: try event(.leftMouseDown, x: 60, time: 2.5))
        surface.mouseDragged(with: try event(.leftMouseDragged, x: 60, time: 2.6))
        surface.mouseUp(with: try event(.leftMouseUp, x: 60, time: 2.7))
        #expect(sent.compactMap(\.mask) == [9, 10])

        sent.removeAll()
        surface.mouseDown(with: try event(.leftMouseDown, x: 200, time: 3))
        surface.mouseDragged(with: try event(.leftMouseDragged, x: 150, time: 3.3))
        surface.pause = { surface.control(epoch: nil) }
        _ = window.makeFirstResponder(nil)
        surface.pause = nil
        surface.mouseDragged(with: try event(.leftMouseDragged, x: 100, time: 3.4))
        surface.mouseUp(with: try event(.leftMouseUp, x: 80, time: 3.5))
        #expect(sent.map(\.kind) == [.pointer, .pointer, .release])
        #expect(sent.compactMap(\.mask) == [9, 0])
        #expect(sent.allSatisfy { $0.epoch == 9 })
        surface.control(epoch: 10)
        surface.mouseDragged(with: try event(.leftMouseDragged, x: 95, time: 4))
        surface.mouseUp(with: try event(.leftMouseUp, x: 95, time: 4.1))
        #expect(sent.allSatisfy { $0.epoch == 9 })
    }

    @MainActor @Test func unicodeTypingPreservesWholeEventsWithoutPhantomPhysicalKeys() throws {
        _ = NSApplication.shared
        let window = InputTestWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 180),
                                     styleMask: .borderless, backing: .buffered, defer: true)
        let surface = VideoSurface(frame: .zero)
        window.contentView = surface
        var sent = [ViewerCommand]()
        surface.transmit = { sent.append($0) }
        surface.control(epoch: 7)
        try #require(window.firstResponder === surface && !window.isVisible)
        let phrase = "Nearwing B45 test 123"
        // One Unicode key event can carry a phrase, or the same phrase can
        // arrive in chunks with placeholder codes (including a one-letter tail).
        for (text, code): (String, UInt16) in [
            (phrase, 0), ("Nearwing ", 0), ("B45 test 12", 39), ("3", 0),
            ("邻翼🙂", .max), ("e\u{301}", 14), ("🙂", 0)
        ] {
            surface.keyDown(with: try inputEvent(text, code: code))
            surface.keyUp(with: try inputEvent(text, code: code, down: false))
        }
        #expect(sent.allSatisfy { $0.kind == .text && $0.epoch == 7 })
        #expect(sent.compactMap(\.text).joined().utf8.elementsEqual((phrase + phrase + "邻翼🙂e\u{301}🙂").utf8))
        sent.removeAll()
        let long = String(repeating: "测", count: 1365) + "🙂abc"
        surface.keyDown(with: try inputEvent(long, code: 0))
        #expect(sent.compactMap { $0.text?.utf8.count } == [4095, 7])
        #expect(sent.compactMap(\.text).joined() == long)
        surface.control(epoch: nil)
        #expect(sent.last?.kind == .release)
    }

    @MainActor @Test func typingKeepsShortcutsPhysicalAndReleasesBeforeText() throws {
        _ = NSApplication.shared
        let window = InputTestWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 180),
                                     styleMask: .borderless, backing: .buffered, defer: true)
        let surface = VideoSurface(frame: .zero)
        window.contentView = surface
        var sent = [ViewerCommand]()
        surface.transmit = { sent.append($0) }
        surface.control(epoch: 8)
        let selectAll = try inputEvent("a", code: 0, flags: .command)
        #expect(surface.performKeyEquivalent(with: selectAll))
        surface.keyUp(with: try inputEvent("a", code: 0, down: false))
        surface.keyDown(with: try inputEvent("bookkeeper", code: 0))
        surface.keyUp(with: try inputEvent("bookkeeper", code: 0, down: false))
        #expect(sent.compactMap(\.code) == [55, 0, 0, 55])
        #expect(sent.compactMap(\.down) == [true, true, false, false])
        #expect(sent.last?.text == "bookkeeper")
        sent.removeAll()
        for (text, code): (String, UInt16) in [(" ", 49), ("\r", 36), ("\u{F702}", 123), ("", 14)] {
            surface.keyDown(with: try inputEvent(text, code: code))
            surface.keyDown(with: try inputEvent(text, code: code, repeated: true))
            surface.keyUp(with: try inputEvent(text, code: code, down: false))
        }
        #expect(sent.compactMap(\.code) == [49, 49, 49, 36, 36, 36, 123, 123, 123, 14, 14, 14])
        #expect(sent.compactMap(\.down) == Array(repeating: [true, true, false], count: 4).flatMap { $0 })
        surface.pause = { surface.control(epoch: nil) }
        _ = window.makeFirstResponder(nil)
        surface.pause = nil
        #expect(sent.last?.kind == .release)
    }

    @MainActor @Test func editMenuTargetsOnlyTheControlledSurfaceAndNeverBorrowsOtherKeys() throws {
        _ = NSApplication.shared
        let window = InputTestWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 180),
                                     styleMask: .borderless, backing: .buffered, defer: true)
        let surface = VideoSurface(frame: .zero)
        window.contentView = surface
        var sent = [ViewerCommand]()
        surface.transmit = { sent.append($0) }
        surface.pause = { [weak surface] in surface?.control(epoch: nil) }
        let actions = [#selector(NSText.selectAll(_:)), #selector(NSText.copy(_:)), #selector(NSText.paste(_:))]
        try #require(actions.allSatisfy { surface.responds(to: $0) })
        let items = actions.map { NSMenuItem(title: "编辑", action: $0, keyEquivalent: "") }
        func dispatch(_ index: Int) {
            // Use AppKit's selector path just as the main Edit menu does.
            #expect(NSApp.sendAction(actions[index], to: surface, from: items[index]))
        }
        surface.control(epoch: 14)
        try #require(window.firstResponder === surface && !window.isVisible)
        #expect(items.allSatisfy { surface.validateMenuItem($0) })
        for i in actions.indices { dispatch(i) }
        #expect(sent.compactMap(\.code) == [55, 0, 0, 55, 55, 8, 8, 55, 55, 9, 9, 55])
        #expect(sent.compactMap(\.down) == Array(repeating: [true, true, false, false], count: 3).flatMap { $0 })
        #expect(sent.allSatisfy { $0.kind == .key && $0.epoch == 14 })
        sent.removeAll()
        // A physical Command press may have arrived before the menu action.
        surface.flagsChanged(with: try inputEvent("", code: 55, flags: .command))
        dispatch(1)
        // Command release may be visible first in an ordinary keyUp.
        surface.keyUp(with: try inputEvent("c", code: 8, down: false))
        dispatch(2)
        #expect(sent.compactMap(\.code) == [55, 8, 8, 55, 55, 9, 9, 55])
        sent.removeAll()
        surface.keyDown(with: try inputEvent(" ", code: 49))
        #expect(items.allSatisfy { !surface.validateMenuItem($0) })
        dispatch(0)
        surface.keyUp(with: try inputEvent(" ", code: 49, down: false))
        _ = window.makeFirstResponder(nil)
        #expect(items.allSatisfy { !surface.validateMenuItem($0) })
        for i in actions.indices { dispatch(i) }
        #expect(sent.map(\.kind) == [.key, .key, .release])
        #expect(sent.compactMap(\.code) == [49, 49])
    }

    @MainActor @Test func waitingForClipboardSuppressesOnlyThePasteTapAndBalancesCommand() throws {
        _ = NSApplication.shared
        let window = InputTestWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 180),
                                     styleMask: .borderless, backing: .buffered, defer: true)
        let surface = VideoSurface(frame: .zero)
        window.contentView = surface
        var sent = [ViewerCommand]()
        surface.transmit = { sent.append($0) }
        surface.control(epoch: 14)
        defer { surface.control(epoch: nil) }
        var pending = true
        var checks = 0
        surface.preparePaste = { checks += 1; return !pending }
        surface.paste(nil)
        surface.sendShortcut(.paste)
        #expect(surface.performKeyEquivalent(with: try inputEvent("v", code: 9, flags: .command)))
        surface.keyUp(with: try inputEvent("v", code: 9, down: false))
        #expect(sent.compactMap(\.code) == [55, 55, 55, 55, 55, 55])
        #expect(sent.compactMap(\.down) == [true, false, true, false, true, false])
        sent.removeAll()
        surface.keyDown(with: try inputEvent("v", code: 9))
        surface.keyUp(with: try inputEvent("v", code: 9, down: false))
        #expect(checks == 3 && sent.compactMap(\.code) == [9, 9])
        pending = false
        sent.removeAll()
        surface.paste(nil)
        #expect(checks == 4 && sent.compactMap(\.code) == [55, 9, 9, 55])
    }

    @MainActor @Test func menuShortcutsReachQuartzWithBalancedKeysAndNativeFlags() throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 640, height: 360)
        let window = InputTestWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: true)
        let surface = VideoSurface(frame: rect)
        window.contentView = surface
        let shortcuts = RemoteShortcut.groups.flatMap { $0 }
        let selectAll = try #require(shortcuts.first { $0.code == 0 && $0.flags == .command })
        #expect(shortcuts.contains { $0.code == 48 && $0.flags == .command })
        #expect(shortcuts.contains { $0.code == 49 && $0.flags == .control })
        #expect(shortcuts.contains { $0.code == 6 && $0.flags == [.shift, .command] })
        var sent = [ViewerCommand]()
        surface.transmit = { sent.append($0) }
        surface.sendShortcut(selectAll)
        #expect(sent.isEmpty)
        surface.control(epoch: 11)
        defer { surface.control(epoch: nil) }
        try #require(window.firstResponder === surface && !window.isVisible)
        let offer = HostOffer(token: 1, peer: "测试", input: true, automatic: false, direct: true,
                              codec: .h264, fps: 30, quality: .balanced)
        let grant = HostGrant(offer: offer, width: 640, height: 360, input: true)
        let screen = HostDisplay(id: 1, uuid: UUID().uuidString, name: "测试", bounds: rect, pixels: rect.size)
        let sink = MacInputSink()
        var state = HostInputState()
        for shortcut in shortcuts {
            sent.removeAll()
            surface.sendShortcut(shortcut)
            #expect(sent.allSatisfy { $0.kind == .key && $0.epoch == 11 })
            var events = [NSEvent]()
            for command in sent {
                let action = HostOperation.key(
                    code: try #require(command.code), down: try #require(command.down as Bool?), press: false)
                let translated = state.translate(action, screen: screen, grant: grant)
                for case .key(let key, let down, let bits, let repeated) in translated {
                    let cg = try sink.keyEvent(code: key, down: down, modifiers: bits, repeated: repeated)
                    events.append(try #require(NSEvent(cgEvent: cg)))
                }
            }
            let tap = events.filter { $0.type != .flagsChanged }
            #expect(tap.map(\.type) == [.keyDown, .keyUp])
            #expect(tap.map(\.keyCode) == [shortcut.code, shortcut.code])
            let mask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
            #expect(tap.allSatisfy { $0.modifierFlags.intersection(mask) == shortcut.flags && !$0.isARepeat })
            #expect(events.last?.modifierFlags.intersection(mask) == [])
            let leftover = state.release()
            #expect(leftover.isEmpty)
        }
        // A real held key or a loss of focus cancels the menu action.
        sent.removeAll()
        surface.keyDown(with: try inputEvent(" ", code: 49))
        surface.sendShortcut(selectAll)
        surface.keyUp(with: try inputEvent(" ", code: 49, down: false))
        #expect(sent.compactMap(\.code) == [49, 49])
        surface.pause = { surface.control(epoch: nil) }
        _ = window.makeFirstResponder(nil)
        surface.pause = nil
        surface.sendShortcut(selectAll)
        #expect(sent.map(\.kind) == [.key, .key, .release])
    }

    @MainActor @Test func commandFallbackMissingKeyUpAndLocalPauseNeverLeaveAStuckKey() throws {
        _ = NSApplication.shared
        let window = InputTestWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 180),
                                     styleMask: .borderless, backing: .buffered, defer: true)
        let surface = VideoSurface(frame: .zero)
        window.contentView = surface
        var sent = [ViewerCommand]()
        surface.transmit = { sent.append($0) }
        surface.control(epoch: 12)
        for code: UInt16 in [12, 13, 46, 4, 43, 48] {
            let event = try inputEvent("", code: code, flags: .command)
            #expect(!surface.performKeyEquivalent(with: event))
        }
        #expect(sent.isEmpty)
        let selectAll = try inputEvent("a", code: 0, flags: .command)
        #expect(window.performKeyEquivalent(with: selectAll))
        surface.keyDown(with: try inputEvent("c", code: 8, flags: .command))
        surface.keyDown(with: try inputEvent("v", code: 9, flags: .command))
        surface.keyUp(with: try inputEvent("v", code: 9, down: false))
        surface.keyDown(with: try inputEvent("test after shortcuts", code: 0))
        #expect(sent.compactMap(\.code) == [55, 0, 0, 8, 8, 9, 9, 55])
        #expect(sent.compactMap(\.down) == [true, true, false, true, false, true, false, false])
        #expect(sent.last?.text == "test after shortcuts")
        surface.pause = { surface.control(epoch: nil) }
        let pause = try inputEvent("\u{1b}", code: 53, flags: [.control, .option])
        #expect(surface.performKeyEquivalent(with: pause))
        surface.pause = nil
        #expect(sent.last?.kind == .release)
        #expect(!sent.compactMap(\.code).contains(53))
        sent.removeAll()
        surface.control(epoch: 13)
        // Synchronous cancellation must also stop a partly emitted chord.
        surface.transmit = { [weak surface] command in
            sent.append(command)
            if command.kind == .key { surface?.control(epoch: nil) }
        }
        let redo = try #require(RemoteShortcut.groups.flatMap { $0 }.first { $0.flags == [.shift, .command] })
        surface.sendShortcut(redo)
        #expect(sent.map(\.kind) == [.key, .release])
    }

    @Test func continuousChartCountsIntervalsAndDoesNotCountStartupAsAStall() {
        var stats = BoardCadence(codec: .h264, fps: 60)
        let size = CGSize(width: 1920, height: 1080)
        #expect(stats.summary(size: size) == nil)
        stats.observe(10_000_000_000)
        #expect(stats.average == nil && stats.longIntervals == 0)
        stats.observe(10_049_999_999)
        #expect(stats.longIntervals == 0)
        stats.observe(10_099_999_999)
        stats.observe(9_000_000_000)
        stats.observe(10_200_000_000)
        #expect(stats.frames == 4 && stats.longIntervals == 2)
        #expect(stats.average == 15 && stats.longest == 100_000_001)
        #expect(stats.summary(size: size)?.contains("H.264") == true)
        #expect(stats.summary(size: size)?.contains("50 ms") == true)
        #expect(stats.summary(size: .zero) == nil)
        var slow = BoardCadence(codec: .hevc, fps: 15)
        for n in 0...150 { slow.observe(UInt64(n) * 1_000_000_000 / 15) }
        #expect(slow.average == 15 && slow.longIntervals == 0)
    }

    @Test func letterboxScaleAndClamp() {
        let fit = PictureGeometry(
            source: CGSize(width: 1280, height: 720),
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        #expect(fit.point(CGPoint(x: 30, y: 5)) == nil)
        #expect(fit.point(CGPoint(x: 500, y: 500)) == CGPoint(x: 640, y: 360))
        #expect(fit.point(CGPoint(x: 1000, y: 1000), clamp: true) == CGPoint(x: 1279, y: 719))
        #expect(PictureGeometry(source: .zero, bounds: .zero).point(.zero) == nil)
    }

    @Test func inputStaysWithinTheLocalBoard() throws {
        var board = CalibrationBoard()
        let start = board.target
        try board.receive(.pointer(mask: 9, x: 320, y: 90), enabled: false)
        #expect(board.target == start)
        try board.receive(.pointer(mask: 9, x: 320, y: 90), enabled: true)
        #expect(board.target == CGPoint(x: 320, y: 90))
        #expect(board.dragging)
        try board.receive(.pointer(mask: 0, x: 710, y: 240), enabled: true)
        board.release()
        try board.receive(.pointer(mask: 0, x: 0, y: 0), enabled: true)
        #expect(board.target == CGPoint(x: 710, y: 240))
        try board.receive(.text("中文测试🙂"), enabled: true)
        try board.receive(.backspace, enabled: true)
        #expect(board.text == "中文测试")
        try board.receive(.enter, enabled: true)
        #expect(board.text.isEmpty)
        try board.receive(.text("禁止"), enabled: false)
        #expect(board.text.isEmpty)
    }

    @Test func localMediaProducesActualFramesWithBothCodecs() async throws {
        for codec in [MovieCodec.h264, .hevc] {
            let pipe = LocalMedia(codec: codec, fps: 30, kbps: 1800)
            var board = CalibrationBoard()
            for i in 0..<4 {
                try board.receive(.pointer(mask: 9, x: Int32(200 + i * 120), y: 230), enabled: true)
                let output = try await pipe.render(board: board, source: nil, pts: Int64(i * 33))
                #expect(output.bytes > 0)
                #expect(output.elapsed > 0)
                #expect(output.frame.size == board.dimensions)
            }
        }
    }
}

extension SurfaceTests {
    @Test func sourceMailboxDoesNotQueueOrRetainAfterStop() throws {
        let encoder = try FrameEncoder(width: 64, height: 64, fps: 30, kbps: 0, codec: .h264)
        let queue = LatestImage()
        let first = try encoder.buffer()
        let last = try encoder.buffer()
        queue.put(first)
        queue.put(last)
        let received = try #require(queue.take())
        #expect(received.pixel === last)
        #expect(queue.take() == nil)
        queue.put(first)
        queue.stop()
        queue.put(last)
        #expect(queue.take() == nil)
    }

    @MainActor @Test func displayReceivesDecodedImageAndReleasesOnStop() async throws {
        _ = NSApplication.shared
        let surface = VideoSurface(frame: CGRect(x: 0, y: 0, width: 480, height: 270))
        let pipeline = LocalMedia(codec: .h264, fps: 30, kbps: 1800)
        let result = try await pipeline.render(board: CalibrationBoard(), source: nil, pts: 0)
        #expect(try surface.present(result.frame))
        #expect(surface.sourceSize == CGSize(width: 1280, height: 720))
        surface.clear()
        #expect(surface.sourceSize == .zero)
    }
}

extension SurfaceTests {
    @MainActor @Test func closingPreviewCancelsQueuedWork() async throws {
        _ = NSApplication.shared
        let controller = PreviewWindowController(settings: try ClientSettings.defaults())
        controller.startBoard()
        #expect(controller.running)
        controller.close()
        #expect(!controller.running)
        try await Task.sleep(for: .milliseconds(100))
        #expect(controller.pictureSize == .zero)
    }

    @MainActor @Test func liveWindowRunsChangesSizeAndStops() async throws {
        _ = NSApplication.shared
        let controller = PreviewWindowController(settings: try ClientSettings.defaults())
        defer { controller.close() }
        controller.startBoard()
        for _ in 0..<100 where controller.pictureSize == .zero {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(controller.pictureSize.width == 1280)
        controller.setSize(index: 1)
        for _ in 0..<100 where controller.pictureSize.width != 1920 {
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(controller.pictureSize.width == 1920)
        controller.stop()
        #expect(!controller.running)
        #expect(controller.pictureSize == .zero)
    }
}

extension SurfaceTests {
    @MainActor @Test func videoLayerIsAbsentUntilTheFirstFrameAndDetachedOnClear() async throws {
        _ = NSApplication.shared
        let view = VideoSurface(frame: CGRect(x: 0, y: 0, width: 640, height: 360))
        func count() -> Int { view.layer?.sublayers?.filter { $0 is AVSampleBufferDisplayLayer }.count ?? 0 }
        #expect(count() == 0)
        view.clear()
        #expect(count() == 0)
        let pipeline = LocalMedia(codec: .h264, fps: 30, kbps: 1000)
        let result = try await pipeline.render(board: CalibrationBoard(), source: nil, pts: 0)
        for _ in 0..<3 {
            #expect(try view.present(result.frame))
            #expect(count() == 1)
            view.clear()
            #expect(count() == 0)
            #expect(view.sourceSize == .zero)
        }
    }
}

extension SurfaceTests {
    @MainActor @Test func onlyFlushedBlankRenderersReturnToTheBoundedPool() async throws {
        guard #available(macOS 14.4, *) else { return }
        _ = NSApplication.shared
        let pool = VideoRendererPool()
        let rect = CGRect(x: 0, y: 0, width: 320, height: 180)
        let views = (0..<4).map { _ in VideoSurface(frame: rect, renderers: pool) }
        let pipeline = LocalMedia(codec: .h264, fps: 30, kbps: 1200)
        let frame = try await pipeline.render(board: CalibrationBoard(), source: nil, pts: 0).frame
        for view in views { #expect(try view.present(frame)) }
        #expect(pool.idleCount == 0)
        for view in views { view.clear() }
        for _ in 0..<100 where pool.idleCount < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(pool.idleCount == 2)
        let first = pool.take()
        let second = pool.take()
        #expect(first !== second && pool.idleCount == 0)
        for ticket in [first, second] {
            #expect(ticket.layer.superlayer == nil)
            #expect(ticket.layer.sampleBufferRenderer.displayedPixelBuffer() == nil)
        }
    }
}

extension SurfaceTests {
    @Test func fullscreenChromeOnlyHidesWhenViewingAFocusedPicture() {
        var policy = ViewerChrome()
        #expect(!policy.shouldHide)
        policy.fullscreen = true
        policy.focused = true
        policy.picture = true
        #expect(policy.shouldHide)
        policy.pointerOnEdge = true
        #expect(!policy.shouldHide)
        policy.pointerOnEdge = false
        policy.controlling = true
        #expect(!policy.shouldHide)
        policy.controlling = false
        policy.enabled = false
        #expect(!policy.shouldHide)
        policy.enabled = true
        policy.focused = false
        #expect(!policy.shouldHide)
        policy.focused = true
        policy.accessibility = true
        #expect(!policy.shouldHide)
        #expect(ViewerChrome.revealsControls(y: 10, height: 720))
        #expect(ViewerChrome.revealsControls(y: 711, height: 720))
        #expect(!ViewerChrome.revealsControls(y: 350, height: 720))
    }
    @Test func oldSettingsWithoutAFullscreenPreferenceRemainReadable() throws {
        let settings = try ClientSettings.defaults()
        #expect(settings.display.autoHideBars == true)
        var data = try #require(
            JSONSerialization.jsonObject(with: try SettingsJSON.encode(settings)) as? [String: Any])
        var display = try #require(data["display"] as? [String: Any])
        display.removeValue(forKey: "autoHideBars")
        data["display"] = display
        let older = try ClientSettings.parse(JSONSerialization.data(withJSONObject: data))
        #expect(older.display.autoHideBars == nil && older.display.prefersHiddenBars)
    }
}

private final class ArrivalCount: @unchecked Sendable {
    private var value = 0
    private let guardLock = NSLock()
    func arrive() { guardLock.withLock { value += 1 } }
    var count: Int { guardLock.withLock { value } }
}
extension SurfaceTests {
    @Test func arrivalNotificationOnlyFiresOnceUntilTheNewestFrameIsConsumed() throws {
        let encoder = try FrameEncoder(width: 64, height: 64, fps: 30, kbps: 0, codec: .h264)
        let mailbox = LatestImage()
        let a = try encoder.buffer()
        let b = try encoder.buffer()
        let notifies = ArrivalCount()
        mailbox.put(a)
        mailbox.watch { notifies.arrive() }
        #expect(notifies.count == 1)
        for _ in 0..<500 { mailbox.put(b) }
        #expect(notifies.count == 1)
        #expect(mailbox.take()?.pixel === b)
        mailbox.put(a)
        #expect(notifies.count == 2)
        mailbox.stop()
        mailbox.watch { notifies.arrive() }
        mailbox.put(b)
        #expect(mailbox.take() == nil && notifies.count == 2)
    }
}

extension SurfaceTests {
    @MainActor @Test func cachedVideoLayersExpireWithoutAnExtraViewerOrRevivingAfterPurge() async throws {
        guard #available(macOS 14.4, *) else { return }
        _ = NSApplication.shared
        let pool = VideoRendererPool(retention: .milliseconds(150))
        let live = pool.take()
        weak var released: VideoRendererPool.Ticket?
        do {
            let old = pool.take()
            released = old
            pool.recycle(old)
        }
        for _ in 0..<120 where released != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(pool.idleCount == 0 && released == nil)
        let reclaimed = pool.take()
        pool.recycle(reclaimed)
        pool.purge()
        try await Task.sleep(for: .milliseconds(50))
        #expect(pool.idleCount == 0)
        #expect(live !== pool.take())
        pool.recycle(live)
        pool.purge()
    }
}

extension SurfaceTests {
    @MainActor @Test func presentationRetriesOnlyBusyBuffersAndHasNoPermanentQueue() async throws {
        var offered = 0
        let instant = try await FramePresentation.submit {
            offered += 1
            return true
        }
        #expect(instant && offered == 1)
        offered = 0
        let transient = try await FramePresentation.submit {
            offered += 1
            return offered == 2
        }
        #expect(transient && offered == 2)
        offered = 0
        let blocked = try await FramePresentation.submit {
            offered += 1
            return false
        }
        #expect(!blocked && offered == 3)
        offered = 0
        await #expect(throws: MediaFailure.self) {
            _ = try await FramePresentation.submit {
                offered += 1
                throw MediaFailure.invalidPacket
            }
        }
        #expect(offered == 1)
    }
    @MainActor @Test func closingPresentationCannotResubmitAfterCancellation() async throws {
        var calls = 0
        let work = Task { @MainActor in
            try await FramePresentation.submit {
                calls += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return false
            }
        }
        await #expect(throws: CancellationError.self) { _ = try await work.value }
        #expect(calls == 1)
    }
}

extension SurfaceTests {
    @MainActor @Test func aReadyRequestIsStoppedExactlyOnceAfterSignalTimeoutAndCancellation() async throws {
        for action in 0...2 {
            let request = PresentationSlot()
            var stopped = 0
            var wake: (@MainActor @Sendable () -> Void)?
            let work = Task { @MainActor in
                try await request.wait(
                    limit: .milliseconds(45), install: { callback in wake = callback }, remove: { stopped += 1 })
            }
            while wake == nil { await Task.yield() }
            if action == 0 {
                wake?()
                wake?()
            }
            if action == 1 { work.cancel() }
            if action == 1 {
                await #expect(throws: CancellationError.self) { try await work.value }
            } else {
                try await work.value
            }
            wake?()
            request.finish()
            #expect(stopped == 1)
        }
    }

    @MainActor @Test func presentationRegistersOnlyAfterTheFirstBusyResponse() async throws {
        var checks = 0
        var signals = 0
        let accepted = try await FramePresentation.submit(waitForCapacity: { signals += 1 }) {
            checks += 1
            return signals == 1
        }
        #expect(accepted && checks == 2 && signals == 1)
    }
}

// Window preview tests use generated pixels only. Never instantiate the picker.
@MainActor private final class GeneratedWindow: PreviewSource {
    let frames = LatestImage()
    var started: ((LatestImage) -> Void)?
    var ended: ((String?) -> Void)?
    var selections = 0
    var stops = 0

    func choose() { selections += 1 }
    func stop() { stops += 1; frames.stop() }
}

extension SurfaceTests {
    @MainActor @Test func cancelledOrReplacedPickerCannotStartOrStopAnotherPreview() async throws {
        _ = NSApplication.shared
        let controller = PreviewWindowController(settings: try ClientSettings.defaults())
        defer { controller.close() }
        let original = GeneratedWindow(), current = GeneratedWindow()
        controller.select(original)
        let oldStart = try #require(original.started)
        let oldEnd = try #require(original.ended)
        controller.select(current)
        #expect(original.selections == 1 && original.stops == 1)
        oldStart(original.frames)
        #expect(!controller.running)
        current.started?(current.frames)
        oldEnd(nil)
        #expect(controller.running && current.stops == 0)
        let end = try #require(current.ended)
        end(nil)
        #expect(!controller.running && current.stops == 1 && controller.pictureSize == .zero)
        controller.startBoard()
        end("late")
        #expect(controller.running)
        controller.stop()
        try await Task.sleep(for: .milliseconds(80))
        #expect(!controller.running && controller.pictureSize == .zero)
    }

    @MainActor @Test func previewShowsOnlyNewWindowFramesAndClearsAnIdleSubscription() async throws {
        _ = NSApplication.shared
        var settings = try ClientSettings.defaults()
        settings.display.maxFPS = 60
        let controller = PreviewWindowController(settings: settings)
        defer { controller.close() }
        let source = GeneratedWindow()
        let initial = try ChartFactory(width: 640, height: 360, fps: 60,
                                      format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let smaller = try ChartFactory(width: 320, height: 180, fps: 60, format: kCVPixelFormatType_32BGRA)
        controller.select(source)
        source.frames.put(try smaller.paint(0))
        source.frames.put(try initial.paint(1))
        source.started?(source.frames)
        for _ in 0..<200 where controller.pictureSize == .zero {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.pictureSize == CGSize(width: 640, height: 360))
        #expect(source.frames.take() == nil && controller.running)
        try await Task.sleep(for: .milliseconds(1700))
        let labels = controller.window?.contentView?.subviews.flatMap { $0.subviews }.compactMap { $0 as? NSTextField }
        #expect(labels?.contains { $0.stringValue.contains("画面静止") } == true)
        source.frames.put(try smaller.paint(2))
        for _ in 0..<200 where controller.pictureSize.width != 320 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.pictureSize == CGSize(width: 320, height: 180))
        #expect(labels?.contains { $0.stringValue.contains("画面静止") } == false)
        controller.stop()
        source.frames.put(try initial.paint(3))
        try await Task.sleep(for: .milliseconds(50))
        #expect(source.stops == 1 && source.frames.take() == nil)
        let text = controller.window?.contentView?.subviews.compactMap { $0 as? NSTextField } ?? []
        #expect(!text.contains(where: { $0.stringValue.contains("最长间隔") }))
        #expect(controller.pictureSize == .zero && !controller.running)
    }

    @MainActor @Test func windowVideoIsReadOnlyAndUsesTheRequestedFrameLimit() {
        for packed in [false, true] {
            let config = WindowSource.configuration(width: 1920, height: 1080, fps: 60, packed: packed)
            #expect(config.width == 1920 && config.height == 1080)
            #expect(config.queueDepth == 3 && config.minimumFrameInterval == CMTime(value: 1, timescale: 60))
            #expect(!config.capturesAudio)
            if #available(macOS 15, *) { #expect(!config.captureMicrophone) }
            if packed {
                #expect(config.pixelFormat == kCVPixelFormatType_32BGRA)
            } else {
                #expect(config.pixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
                #expect(config.colorMatrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2)
            }
        }
    }

    @Test(arguments: [MovieCodec.h264, .hevc])
    func windowDecoderHandlesPixelFormatChangesAtConstantSize(_ codec: MovieCodec) async throws {
        let pipe = LocalMedia(codec: codec, fps: 60, kbps: 1500)
        let size = CGSize(width: 640, height: 360)
        let nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        for (index, format) in [nv12, kCVPixelFormatType_32BGRA, nv12].enumerated() {
            let pixel = try ChartFactory(width: 640, height: 360, fps: 60, format: format).paint(index)
            let output = try await pipe.render(board: CalibrationBoard(dimensions: size),
                                               source: FinishedImage(pixel: pixel), pts: Int64(17 * index))
            #expect(output.bytes > 0 && output.frame.size == size)
            #expect(CVPixelBufferGetPixelFormatType(output.frame.pixel) == nv12)
        }
    }
}

