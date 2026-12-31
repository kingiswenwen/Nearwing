import AppKit
import Testing

@testable import LingjuNative

struct HostMediaTests {
    private let screen = HostDisplay(
        id: 42, uuid: UUID().uuidString, name: "测试",
        bounds: CGRect(x: -1920, y: -96, width: 1920, height: 1080),
        pixels: CGSize(width: 3840, height: 2160))
    private func grant(_ codec: MovieCodec = .h264) -> HostGrant {
        let offer = HostOffer(
            token: 1, peer: "测试", input: true, automatic: false, direct: true,
            codec: codec, fps: 30, quality: .balanced)
        return .init(offer: offer, width: 640, height: 360, input: true)
    }

    @Test func displayLimitsPreserveAspectAndRetinaOrigin() throws {
        #expect(try screen.output(.p1080, quality: .balanced) == CGSize(width: 1920, height: 1080))
        #expect(try screen.output(.native, quality: .sharp) == screen.pixels)
        #expect(try screen.output(.p720, quality: .sharp) == CGSize(width: 1280, height: 720))
        let portrait = HostDisplay(
            id: 2, uuid: UUID().uuidString, name: "竖屏",
            bounds: .init(x: 0, y: 0, width: 1080, height: 1920), pixels: .init(width: 2160, height: 3840))
        #expect(try portrait.output(.p1080, quality: .balanced) == CGSize(width: 1080, height: 1920))
        let point = screen.map(x: 320, y: 180, grant: grant())
        #expect(point == CGPoint(x: -960, y: 444))
        #expect(screen.map(x: 640, y: 359, grant: grant()) == nil)
        #expect(screen.map(x: 0, y: 360, grant: grant()) == nil)
    }

    @Test func modifierAndDragAreRetiredExactlyOnceOnStop() throws {
        var state = HostInputState()
        let active = grant()
        let first = state.translate(.key(code: 55, down: true, press: false), screen: screen, grant: active)
        #expect(first == [.key(code: 55, down: true, flags: 8, repeatKey: false)])
        let start = state.translate(.pointer(mask: 9, x: 0, y: 0, flags: 8), screen: screen, grant: active)
        #expect(start == [.mouse(mask: 9, point: CGPoint(x: -1920, y: -96), flags: 8)])
        let drag = state.translate(.pointer(mask: 0, x: 320, y: 180, flags: 8), screen: screen, grant: active)
        #expect(drag == [.mouse(mask: 1, point: CGPoint(x: -960, y: 444), flags: 8)])
        let cleanup = state.release()
        #expect(
            cleanup == [
                .mouse(mask: 10, point: CGPoint(x: -960, y: 444), flags: 0),
                .key(code: 55, down: false, flags: 0, repeatKey: false)
            ])
        let second = state.release()
        #expect(second.isEmpty)
        let stale = state.translate(.key(code: 55, down: false, press: false), screen: screen, grant: active)
        #expect(stale.isEmpty)
    }

    @Test func releaseSuppliesMissingFinalDragOnlyAtANewPoint() {
        var state = HostInputState()
        func send(_ mask: Int, x: Int) -> [HostSystemEvent] {
            state.translate(.pointer(mask: mask, x: x, y: 180, flags: 1), screen: screen, grant: grant())
        }
        let end = CGPoint(x: -960, y: 444)
        for (down, drag, up) in [(9, 1, 10), (17, 2, 18)] {
            let move = HostSystemEvent.mouse(mask: drag, point: end, flags: 1)
            let lift = HostSystemEvent.mouse(mask: up, point: end, flags: 1)
            _ = send(down, x: 220)
            #expect(send(up, x: 320) == [move, lift])
            #expect(send(up, x: 220).isEmpty)
            _ = send(down, x: 220)
            #expect(send(0, x: 320) == [move])
            #expect(send(up, x: 320) == [lift])
            _ = send(down, x: 320)
            #expect(send(up, x: 320) == [lift])
            _ = send(down, x: 320)
            #expect(send(up, x: 640).isEmpty)
            #expect(state.release() == [.mouse(mask: up, point: end, flags: 0)])
        }
    }

    @Test func readOnlyDisallowsAllInputAndTextIsBounded() {
        var state = HostInputState()
        var readonly = grant()
        readonly.input = false
        let actions: [HostOperation] = [
            .text("测试"), .key(code: 14, down: true, press: false),
            .pointer(mask: 9, x: 0, y: 0, flags: 0), .pointer(mask: 3, x: 1, y: 1, flags: 0)
        ]
        for op in actions {
            let output = state.translate(op, screen: screen, grant: readonly)
            #expect(output.isEmpty)
        }
        let long = state.translate(.text(String(repeating: "a", count: 4097)), screen: screen, grant: grant())
        #expect(long.isEmpty)
        let text = state.translate(.text("测试"), screen: screen, grant: grant())
        #expect(text == [.text("测试")])
    }

    @Test func directVideoPackagingMatchesTheReferenceAcrossMetadataSizes() throws {
        for codec in [MovieCodec.h264, .hevc] {
            for length in [1, 127, 128, 16_383, 16_384, 230_000, 386_264] {
                let bytes = Data(repeating: 0x61, count: length + 13).dropFirst(13)
                for (display, pts, key) in [
                    (Int32(0), Int64(0), false), (2, 1000, true), (Int32.max, Int64.max, true),
                ] {
                    let picture = DeskPacket.video(codec: codec, display: display, pts: pts, key: key, data: bytes)
                    let canonical = try picture.encoded()
                    #expect(try picture.videoMessage() == canonical)
                    let token: UInt64 = 0x20406080_90a0b0c0
                    let command = try HostCommand.video(picture, token: token)
                    let declared = command.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
                    #expect(declared == canonical.count + 9 && command[4] == 0)
                    #expect(command[5..<13].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } == token)
                    #expect(command.dropFirst(13) == canonical)
                    #expect(try DeskPacket.unpack(command.dropFirst(13)) == [picture])
                }
            }
        }
    }

    @Test func commandRejectsMalformedOrOversizedVideoBeforeWriting() throws {
        let valid = DeskPacket.video(codec: .h264, display: 0, pts: 10, key: false, data: Data([1]))
        #expect(throws: ViewerError.protocolViolation) { try HostCommand.video(valid, token: 0) }
        for bad in [
            DeskPacket.text("test"),
            .video(codec: .h264, display: -1, pts: 0, key: false, data: Data([1])),
            .video(codec: .hevc, display: 0, pts: 1, key: false, data: Data()),
            .video(codec: .vp9, display: 0, pts: 0, key: true, data: Data([5])),
            .video(codec: .h264, display: 0, pts: 0, key: true, data: Data(count: 8_388_608)),
        ] {
            #expect(throws: ViewerError.protocolViolation) { try HostCommand.video(bad, token: 1) }
        }
    }

    @Test func aNewEncoderAndRefreshStartWithARealKeyframe() async throws {
        for codec in [MovieCodec.h264, .hevc] {
            let config = grant(codec)
            let engine = HostEncoder(grant: config, maxKbps: 1600)
            let pixels = try FrameEncoder(width: 640, height: 360, fps: 30, kbps: 1600, codec: codec).buffer()
            let board = CalibrationBoard(dimensions: CGSize(width: 640, height: 360))
            try board.paint(pixels, time: 0)
            let image = FinishedImage(pixel: pixels)
            for i in [0, 33, 66] {
                let picture = try await engine.encode(image, pts: Int64(i), refresh: i == 66, quality: .balanced)
                let data = try picture.encoded()
                guard case .video(let actual, let display, _, let key, _) = try DeskPacket.unpack(data).first
                else {
                    Issue.record("Not video")
                    return
                }
                #expect(actual == codec && display == 0)
                if i != 33 { #expect(key) }
                let envelope = try HostCommand.video(picture, token: config.token)
                #expect(envelope.dropFirst(13) == data)
                #expect(envelope.count == data.count + 13 && envelope[4] == 0 && envelope[12] == 1)
            }
        }
    }
}

extension HostMediaTests {
    @Test func boundedRelayAvoidsFrequentKeyframeBurstsOnReliableStreams() {
        for fps in [1, 10, 24, 30, 60, 120] {
            let policy = RelayEncoding(width: 1920, height: 1080, fps: fps, kbps: 900, codec: .h264)
            #expect(policy.keyInterval == min(1800, fps * 30))
            #expect(policy.minimumQP == 26)
        }
        #expect(RelayEncoding(width: 1920, height: 1080, fps: 30, kbps: 900, codec: .hevc).minimumQP == 25)
        #expect(RelayEncoding(width: 2304, height: 1440, fps: 30, kbps: 900, codec: .h264).minimumQP == 28)
        #expect(RelayEncoding(width: 1920, height: 1080, fps: 60, kbps: 8000, codec: .h264).minimumQP == nil)
        #expect(RelayEncoding(width: 8192, height: 4096, fps: 30, kbps: 1, codec: .h264).minimumQP == 30)
    }

    @Test func relayRefreshStillProducesAnIndependentPictureOnTheVeryNextSubmission() async throws {
        for codec in [MovieCodec.h264, .hevc] {
            let candidate = HostOffer(
                token: 1, peer: "Example", input: false, automatic: false, direct: false,
                codec: codec, fps: 30, quality: .balanced)
            let source = HostGrant(offer: candidate, width: 640, height: 360, input: false)
            let encoder = HostEncoder(grant: source, maxKbps: 900)
            let chart = try ChartFactory(
                width: source.width, height: source.height, fps: 30, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            for step in 0..<4 {
                let packet = try await encoder.encode(
                    FinishedImage(pixel: chart.paint(step)), pts: Int64(33 * step), refresh: step == 3, quality: .balanced)
                if step == 0 || step == 3 {
                    guard case .video(_, _, _, true, _) = packet else { Issue.record("Missing refresh frame"); return }
                    let decoded = try FrameDecoder(nativeOutput: true).decode(packet)
                    #expect(CVPixelBufferGetWidth(decoded) == source.width)
                }
            }
        }
    }
}


extension HostMediaTests {
    @Test func onlyAnOversizeBudgetedRelayPictureCanReserveABoundedRetry() {
        var relay = RelayBurstGuard(direct: false, kbps: 900)
        var direct = RelayBurstGuard(direct: true, kbps: 900)
        var automatic = RelayBurstGuard(direct: false, kbps: 0)
        let decisions = [
            direct.reserve(size: 900_000, at: 1),
            automatic.reserve(size: 900_000, at: 1),
            relay.reserve(size: 45_000, at: 12),
            relay.reserve(size: 45_001, at: 13),
            relay.reserve(size: 91_000, at: 13),
            relay.reserve(size: 91_000, at: -1),
            relay.reserve(size: 91_000, at: 5012),
            relay.reserve(size: 91_000, at: 5013),
        ]
        #expect(decisions == [false, false, false, true, false, false, false, true])
    }
}


extension HostMediaTests {
    @MainActor @Test func gestureFeedbackFollowsPostedLeftEventsOnly() throws {
        let sink = MacInputSink()
        let start = CGPoint(x: -1030, y: 267)
        let middle = CGPoint(x: -1015, y: 287)
        let end = CGPoint(x: -1000, y: 307)
        var posted = [CGEventType]()
        var summaries = [String]()
        var checkpoints = [Int]()
        sink.onLeftGesture = { summaries.append($0); checkpoints.append(posted.count) }
        func sample(_ mask: Int, _ point: CGPoint) throws {
            try sink.submitMouse(mask: mask, point: point, modifiers: 0) { posted.append($0.type) }
        }
        try sample(0, start)
        try sample(17, start)
        try sample(2, middle)
        try sample(18, middle)
        #expect(summaries.isEmpty)
        posted.removeAll()
        try sample(9, start)
        try sample(1, start)
        try sample(1, middle)
        try sample(1, end)
        try sample(1, end)
        try sample(10, end)
        #expect(posted == [.leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp])
        #expect(checkpoints == [1, 2, 4])
        #expect(summaries == ["左键按下", "左键按住 · 正在移动", "已松开 · 移动 2 次 · 位移 50 点"])
        try sample(9, start)
        try sample(1, start)
        try sample(10, start)
        #expect(summaries.suffix(2) == ["左键按下", "已松开 · 移动 0 次 · 位移 0 点"])
    }

    @Test func viewerGestureDistinguishesReturningToStartFromAClick() {
        var gesture = LeftGesture(unit: "像素")
        let origin = CGPoint(x: 900, y: 100)
        #expect(gesture.observe(mask: 0, point: .zero) == nil)
        #expect(gesture.observe(mask: 9, point: origin) == "左键按下")
        #expect(gesture.observe(mask: 0, point: origin) == nil)
        #expect(gesture.observe(mask: 0, point: .zero) == "左键按住 · 正在移动")
        #expect(gesture.observe(mask: 0, point: origin) == nil)
        #expect(gesture.observe(mask: 10, point: origin) == "已松开 · 移动 2 次 · 位移 0 像素")
        #expect(gesture.observe(mask: 10, point: origin) == nil)
    }

    @MainActor @Test func dragCarriesMotionAndMatchingButtonNumbersIntoAppKit() throws {
        let sink = MacInputSink()
        let origin = CGPoint(x: -120, y: 40)
        let middle = CGPoint(x: -74, y: 42)
        let end = CGPoint(x: -101, y: 35)
        func sample(_ mask: Int, _ point: CGPoint) throws -> NSEvent {
            let event = try #require(try sink.mouseEvent(mask: mask, point: point, modifiers: 1))
            return try #require(NSEvent(cgEvent: event))
        }
        let down = try sample(9, origin)
        let forward = try sample(1, middle)
        let reverse = try sample(1, end)
        // RustDesk repositions before up, even for a stationary click.
        #expect(try sink.mouseEvent(mask: 1, point: end, modifiers: 1) == nil)
        let up = try sample(10, end)
        #expect([down, forward, reverse, up].map(\.type) == [
            .leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp
        ])
        #expect(down.eventNumber > 0)
        #expect([forward, reverse, up].allSatisfy { $0.eventNumber == down.eventNumber })
        #expect(forward.deltaX == 46 && forward.deltaY == 2)
        #expect(reverse.deltaX == -27 && reverse.deltaY == -7)
        #expect(reverse.modifierFlags.contains(.shift))
        #expect(up.clickCount == 1)
        let click = try sample(9, origin)
        #expect(click.eventNumber != down.eventNumber)
        #expect(click.clickCount == 1)
        #expect(try sink.mouseEvent(mask: 1, point: origin, modifiers: 1) == nil)
        #expect(try sample(10, origin).eventNumber == click.eventNumber)
    }
}

// Supply only our synthetic samples to NSTextView's synchronous tracking loop.
// Never read or post to the system event queue, or show the test window.
@MainActor private final class DragSelectionWindow: NSWindow {
    var samples = [NSEvent]()

    override func nextEvent(
        matching mask: NSEvent.EventTypeMask, until: Date?, inMode mode: RunLoop.Mode, dequeue: Bool
    ) -> NSEvent? {
        guard let event = samples.first, mask.contains(.init(rawValue: 1 << event.type.rawValue)) else { return nil }
        return dequeue ? samples.removeFirst() : event
    }
}

extension HostMediaTests {
    @MainActor @Test func dragSelectsExactWordInHiddenTextViewInBothDirections() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 640, height: 360)
        let display = HostDisplay(id: 1, uuid: UUID().uuidString, name: "测试", bounds: frame, pixels: frame.size)
        let window = DragSelectionWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let view = NSTextView(frame: frame)
        window.contentView = view
        view.font = .monospacedSystemFont(ofSize: 32, weight: .regular)
        let phrase = "Nearwing B45 test 123"
        view.string = phrase
        window.makeFirstResponder(view)
        let layout = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        layout.ensureLayout(for: container)
        let sink = MacInputSink()
        var state = HostInputState()
        func enqueue(_ mask: Int, _ index: Int) throws {
            let rect = layout.boundingRect(forGlyphRange: NSRange(location: index, length: 1), in: container)
            let op = HostOperation.pointer(
                mask: mask, x: Int(rect.minX + view.textContainerOrigin.x) + 1,
                y: Int(rect.midY + view.textContainerOrigin.y), flags: 0)
            for case .mouse(let kind, let point, let bits) in state.translate(op, screen: display, grant: grant()) {
                guard let cg = try sink.mouseEvent(mask: kind, point: point, modifiers: bits) else { continue }
                let event = try #require(NSEvent(cgEvent: cg))
                // Rebind the unposted event from top-left display to bottom-left window coordinates.
                window.samples.append(try #require(NSEvent.mouseEvent(
                    with: event.type, location: CGPoint(x: cg.location.x, y: frame.height - cg.location.y),
                    modifierFlags: event.modifierFlags, timestamp: event.timestamp, windowNumber: window.windowNumber,
                    context: nil, eventNumber: event.eventNumber,
                    clickCount: Int(cg.getIntegerValueField(.mouseEventClickState)), pressure: event.pressure)))
            }
        }
        for (start, end, sparse) in [(13, 17, false), (17, 13, false), (13, 17, true), (17, 13, true)] {
            view.setSelectedRange(NSRange(location: 0, length: 0))
            try enqueue(9, start)
            if !sparse {
                try enqueue(0, 15)
                try enqueue(0, end)
                try enqueue(0, end) // duplicate positioning packet just before release
            }
            try enqueue(10, end)
            let expected: [NSEvent.EventType] = sparse ? [.leftMouseDown, .leftMouseDragged, .leftMouseUp] : [
                .leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp
            ]
            try #require(window.samples.map(\.type) == expected)
            view.mouseDown(with: window.samples.removeFirst())
            #expect(view.selectedRange() == (phrase as NSString).range(of: "test"))
            #expect(view.string == phrase)
            #expect(window.samples.isEmpty && !window.isVisible)
            #expect(state.release().isEmpty)
        }
    }
}
