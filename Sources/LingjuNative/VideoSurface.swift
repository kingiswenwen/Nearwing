import AVFoundation
import AppKit

/// A decoded IOSurface goes directly to the system renderer. No per-frame NSImage.
@MainActor
final class VideoSurface: NSView, NSMenuItemValidation {
    private let renderers: VideoRendererPool
    private var ticket: VideoRendererPool.Ticket?
    private var capacity: PresentationSlot?
    private var display: AVSampleBufferDisplayLayer? { ticket?.layer }
    private let marker = CALayer()
    private var remotePointer: CGPoint?
    private var pan = CGPoint.zero
    private(set) var scale: ClientSettings.Scale = .fit
    private var format: CMVideoFormatDescription?
    private(set) var schedule = DisplaySchedule()
    private(set) var sourceSize = CGSize.zero
    var pointer: ((DeskPacket) -> Void)?
    var transmit: ((ViewerCommand) -> Void)?
    var preparePaste: (() -> Bool)?
    var pause: (() -> Void)?
    var onGesture: ((String) -> Void)?
    private var left = LeftGesture(unit: "像素")
    private var rightHeld = false
    private(set) var twoPointActive = false
    private var anchor: CGPoint?
    private var dragTask: Task<Void, Never>?
    var edgeChanged: ((Bool) -> Void)? { didSet { updateTrackingAreas() } }
    private var input = MacInput()
    private var area: NSTrackingArea?
    override var acceptsFirstResponder: Bool { input.epoch != nil }

    func control(epoch: UInt64?) {
        dragTask?.cancel()
        dragTask = nil
        anchor = nil
        twoPointActive = false
        rightHeld = false
        if left.last != nil { onGesture?("拖动已中止") }
        left = LeftGesture(unit: "像素")
        if let release = input.disable() { transmit?(release) }
        if let epoch {
            input.enable(epoch: epoch)
            window?.makeFirstResponder(self)
        }
        updateTrackingAreas()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area {
            removeTrackingArea(area)
            self.area = nil
        }
        if input.epoch != nil || edgeChanged != nil {
            let tracking = NSTrackingArea(
                rect: .zero, options: [.inVisibleRect, .mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow],
                owner: self, userInfo: nil)
            addTrackingArea(tracking)
            area = tracking
        }
    }

    override func resignFirstResponder() -> Bool {
        if input.epoch != nil { pause?() }
        return super.resignFirstResponder()
    }

    private var focused: Bool {
        input.epoch != nil && window?.isKeyWindow == true && window?.firstResponder === self
    }

    override var isFlipped: Bool { true }

    override convenience init(frame: NSRect) {
        self.init(frame: frame, renderers: .shared)
    }

    init(frame: NSRect, renderers: VideoRendererPool) {
        self.renderers = renderers
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        marker.contents = NSCursor.arrow.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        marker.contentsGravity = .resizeAspect
        marker.isHidden = true
        layer?.addSublayer(marker)
    }

    private var geometry: PictureGeometry {
        PictureGeometry(
            source: sourceSize, bounds: bounds, scale: scale,
            backing: window?.backingScaleFactor ?? 1, pan: pan)
    }

    func setScale(_ value: ClientSettings.Scale) {
        scale = value
        pan = .zero
        needsLayout = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    func cursor(_ position: CGPoint?) {
        remotePointer = position
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        updatePointer(in: geometry.area)
        CATransaction.commit()
    }

    private func updatePointer(in rect: CGRect) {
        guard let point = remotePointer, !rect.isEmpty else {
            marker.isHidden = true
            return
        }
        let icon = NSCursor.arrow
        let origin = CGPoint(
            x: rect.minX + rect.width * point.x - icon.hotSpot.x,
            y: rect.minY + rect.height * point.y - icon.hotSpot.y)
        marker.frame = CGRect(origin: origin, size: icon.image.size)
        marker.isHidden = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let area = geometry.area
        display?.frame = area.isEmpty ? bounds : area
        updatePointer(in: area)
        if scale == .actual, !area.isEmpty {
            pan = CGPoint(x: area.midX - bounds.midX, y: area.midY - bounds.midY)
        }
        CATransaction.commit()
    }

    // The controller can overlap layer creation with decoding the first
    // approved desktop frame. Keep idle and pre-consent windows cheap.
    func prepareApprovedDisplay() {
        guard display == nil, window?.isVisible == true else { return }
        _ = activeLayer().sampleBufferRenderer.isReadyForMoreMediaData
    }

    func resetTiming() { schedule.resetTiming() }

    private func activeLayer() -> AVSampleBufferDisplayLayer {
        if let display { return display }
        let ticket = renderers.take()
        self.ticket = ticket
        let created = ticket.layer
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        created.videoGravity = .resizeAspect
        created.frame = bounds
        layer?.insertSublayer(created, below: marker)
        CATransaction.commit()
        return created
    }

    func present(_ frame: FinishedImage, smooth: Bool = false) throws -> Bool {
        if display?.sampleBufferRenderer.status == .failed { clear() }
        let renderer = activeLayer().sampleBufferRenderer
        if format.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: frame.pixel) }) ?? true {
            let status = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: nil, imageBuffer: frame.pixel, formatDescriptionOut: &format)
            guard status == noErr else { throw MediaFailure.codec("创建画面描述", status) }
            resetTiming()
        }
        guard let format else { throw MediaFailure.malformedVideo }
        // A layer with no custom timebase interprets times on the host clock.
        // Scheduling in AVFoundation never suspends the next message read.
        let visible = smooth && window?.isVisible == true && window?.isMiniaturized == false
            && !isHiddenOrHasHiddenAncestor
        let action = schedule.next(
            pts: frame.sourcePTS, now: CACurrentMediaTime(), enabled: smooth, visible: visible,
            ready: renderer.isReadyForMoreMediaData)
        let time: CMTime
        switch action {
        case .wait: return false
        case .discardPending:
            // The layer receives decoded image buffers, never interdependent
            // compressed samples. Preserve its last image and let the bounded
            // retry submit the current picture immediately when ready.
            renderer.flush(removingDisplayedImage: false, completionHandler: nil)
            return false
        case .immediate: time = .zero
        case .timed(let target): time = CMTime(seconds: target, preferredTimescale: 1_000_000_000)
        }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let result = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: frame.pixel, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample, result == noErr else { throw MediaFailure.codec("显示解码帧", result) }
        if action == .immediate {
            guard
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)
                    as? [NSMutableDictionary], let first = attachments.first
            else { throw MediaFailure.malformedVideo }
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        renderer.enqueue(sample)
        if sourceSize != frame.size {
            if twoPointActive || left.last != nil || rightHeld { pause?() }
            sourceSize = frame.size
            pan = .zero
            needsLayout = true
        }
        return true
    }

    func waitForCapacity() async throws {
        guard let layer = display else { return }
        let renderer = layer.sampleBufferRenderer
        guard !renderer.isReadyForMoreMediaData else { return }
        let slot = PresentationSlot()
        capacity = slot
        defer { if capacity === slot { capacity = nil } }
        try await slot.wait(
            limit: .milliseconds(8),
            install: { callback in
                renderer.requestMediaDataWhenReady(on: .main) {
                    MainActor.assumeIsolated { callback() }
                }
            }, remove: { renderer.stopRequestingMediaData() })
        guard capacity === slot, display === layer else { throw CancellationError() }
        guard !renderer.isReadyForMoreMediaData, renderer.status != .failed else { return }
        // stopRequestingMediaData() has already run. Keep the current image
        // and evict only the blocked renderer's backlog. This queue contains
        // independent, decoded surfaces, so no codec reference gets lost.
        // The regular bounded retry must still verify capacity before enqueue.
        schedule.recoverCapacity(now: CACurrentMediaTime())
        renderer.flush(removingDisplayedImage: false, completionHandler: nil)
    }

    func clear() {
        if twoPointActive || left.last != nil || rightHeld { pause?() }
        capacity?.finish()
        capacity = nil
        if let ticket {
            self.ticket = nil
            renderers.recycle(ticket)
        }
        format = nil
        schedule.detach()
        sourceSize = .zero
        pan = .zero
        cursor(nil)
        needsLayout = true
    }

    private func handle(_ event: NSEvent, mask: Int32) {
        let clamp = mask == 10 || mask == 18 || event.type == .leftMouseDragged || event.type == .rightMouseDragged
            || (mask == 0 && left.last != nil)
        guard let point = geometry.point(convert(event.locationInWindow, from: nil), clamp: clamp) else { return }
        if let pointer {
            pointer(.pointer(mask: mask, x: Int32(point.x), y: Int32(point.y)))
            return
        }
        guard focused else { return }
        if twoPointActive {
            if mask == 9 && dragTask == nil { pickPoint(point) }
            return
        }
        if event.type == .leftMouseDragged && left.last == nil { return }
        if mask == 17 { rightHeld = true }
        if mask == 18 { rightHeld = false }
        forwardPointer(Int(mask), at: point, flags: modifierBits(event.modifierFlags))
    }

    private func forwardPointer(_ mask: Int, at point: CGPoint, flags: Int) {
        guard focused, let epoch = input.epoch else { return }
        if mask == 9 && left.last != nil { return }
        if mask == 0 && left.last == point { return }
        if mask == 10 {
            guard let last = left.last else { return }
            // The final location can arrive on mouseUp alone. Send it while
            // the button is still held, even when AppKit skipped drag samples.
            if last != point { forwardPointer(0, at: point, flags: flags) }
            guard focused, input.epoch == epoch else { return }
        }
        if let summary = left.observe(mask: mask, point: point) { onGesture?(summary) }
        transmit?(
            .init(
                kind: .pointer, epoch: epoch, mask: mask,
                x: Int(point.x), y: Int(point.y), width: Int(sourceSize.width),
                height: Int(sourceSize.height), modifiers: flags))
    }

    // A one-shot alternative for devices that can click but cannot hold and
    // move. Neither endpoint click goes to the peer. Use the ordinary live
    // input path only after the user has chosen two distinct picture points.
    func toggleTwoPointDrag() {
        if dragTask != nil { pause?(); return }
        guard focused, pointer == nil, sourceSize != .zero else { return }
        guard left.last == nil, !rightHeld, !input.hasHeldKeys else {
            onGesture?("请先松开按键和鼠标")
            return
        }
        anchor = nil
        twoPointActive.toggle()
        onGesture?(twoPointActive ? "请点拖选起点 · Esc 取消" : "已取消拖选")
    }

    private func pickPoint(_ end: CGPoint) {
        guard let epoch = input.epoch else { return }
        guard let start = anchor else {
            anchor = end
            onGesture?("请点拖选终点 · Esc 取消")
            return
        }
        anchor = nil
        guard start != end else {
            twoPointActive = false
            onGesture?("起终点相同，未发送拖动")
            return
        }
        let size = sourceSize
        dragTask = Task { @MainActor [weak self] in
            // Leave time for the remote app to enter and finish mouse tracking.
            for step in 1...13 {
                let delay = step == 1 ? 110 : (step == 13 ? 45 : 16)
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                guard self.focused, self.input.epoch == epoch, self.sourceSize == size else {
                    self.pause?()
                    return
                }
                if step == 13 {
                    self.dragTask = nil
                    self.twoPointActive = false
                    self.forwardPointer(10, at: end, flags: 0)
                    return
                }
                let fraction = CGFloat(step) / 12
                let next = CGPoint(x: (start.x + (end.x - start.x) * fraction).rounded(),
                                   y: (start.y + (end.y - start.y) * fraction).rounded())
                self.forwardPointer(0, at: next, flags: 0)
            }
        }
        forwardPointer(9, at: start, flags: 0)
    }

    private func updateEdge(_ event: NSEvent) {
        guard let edgeChanged, input.epoch == nil else { return }
        let location = convert(event.locationInWindow, from: nil)
        edgeChanged(ViewerChrome.revealsControls(y: location.y, height: bounds.height))
    }
    override func mouseEntered(with event: NSEvent) { updateEdge(event) }
    override func mouseExited(with event: NSEvent) { if input.epoch == nil { edgeChanged?(true) } }
    override func mouseMoved(with event: NSEvent) {
        updateEdge(event)
        handle(event, mask: 0)
    }
    override func mouseDown(with event: NSEvent) { handle(event, mask: 9) }
    override func mouseDragged(with event: NSEvent) { handle(event, mask: 0) }
    override func mouseUp(with event: NSEvent) { handle(event, mask: 10) }
    override func rightMouseDown(with event: NSEvent) { if pointer == nil { handle(event, mask: 17) } }
    override func rightMouseDragged(with event: NSEvent) { if pointer == nil { handle(event, mask: 0) } }
    override func rightMouseUp(with event: NSEvent) { if pointer == nil { handle(event, mask: 18) } }

    override func scrollWheel(with event: NSEvent) {
        guard !twoPointActive else { return }
        if scale == .actual, !focused {
            let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 16
            pan.x += event.scrollingDeltaX * multiplier
            pan.y += event.scrollingDeltaY * multiplier
            needsLayout = true
            return
        }
        guard focused, let epoch = input.epoch else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard geometry.point(point) != nil else { return }
        func units(_ v: CGFloat) -> Int {
            guard v.isFinite, v != 0 else { return 0 }
            let scaled = event.hasPreciseScrollingDeltas ? v / 8 : v
            return Int(max(-512, min(512, scaled.rounded(.awayFromZero))))
        }
        let x = units(event.scrollingDeltaX)
        let y = units(event.scrollingDeltaY)
        if x != 0 || y != 0 { transmit?(.init(kind: .scroll, epoch: epoch, x: x, y: y)) }
    }

    private func forwardKey(_ code: UInt16, down: Bool) {
        guard focused else { return }
        for command in input.key(code: Int(code), down: down) { transmit?(command) }
    }

    private var shortcutFocused: Bool {
        focused && !twoPointActive && pointer == nil && window?.attachedSheet == nil
    }

    // AppKit may dispatch Edit actions directly through the responder chain.
    // Use the same remote keys and clipboard policy as physical shortcuts.
    override func selectAll(_ sender: Any?) { sendEditShortcut(.selectAll) }
    @objc func copy(_ sender: Any?) { sendEditShortcut(.copy) }
    @objc func paste(_ sender: Any?) { sendEditShortcut(.paste) }

    private var canSendEditShortcut: Bool {
        shortcutFocused && left.last == nil && !rightHeld && (!input.hasHeldKeys || input.holdsOnlyCommand)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(NSText.selectAll(_:)), #selector(NSText.copy(_:)), #selector(NSText.paste(_:)):
            return canSendEditShortcut
        default: return true
        }
    }

    private func sendEditShortcut(_ shortcut: RemoteShortcut) {
        guard canSendEditShortcut else { return }
        // A physical Command press has its own release. The menu must not
        // synthesize a second press or release it before the next shortcut.
        if input.holdsOnlyCommand { tapKey(shortcut.code) }
        else { sendShortcut(shortcut) }
    }

    // Shortcut menus must not steal the surface's focus or borrow an
    // existing press. Recheck the grant between sends in case the writer
    // fails synchronously and ends this session.
    func sendShortcut(_ shortcut: RemoteShortcut) {
        guard shortcutFocused, let epoch = input.epoch else { return }
        guard !input.hasHeldKeys, left.last == nil, !rightHeld else {
            onGesture?("请先松开按键和鼠标")
            return
        }
        syncModifiers(shortcut.flags)
        guard input.epoch == epoch else { return }
        tapKey(shortcut.code)
        guard input.epoch == epoch else { return }
        syncModifiers([])
    }

    // AppKit can consume keyUp while Command is held. Send a balanced tap
    // on both the key-equivalent and raw keyDown paths. MacInput drops any
    // later unmatched keyUp.
    private func tapKey(_ code: UInt16) {
        guard let epoch = input.epoch else { return }
        if code == RemoteShortcut.paste.code {
            guard preparePaste?() != false, input.epoch == epoch else { return }
        }
        forwardKey(code, down: true)
        if input.epoch == epoch { forwardKey(code, down: false) }
    }

    private func localShortcut(_ event: NSEvent) -> Bool {
        event.modifierFlags.contains(.command) && [12, 13, 46, 4, 43, 48].contains(event.keyCode)
    }

    override func keyDown(with event: NSEvent) {
        guard focused else {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == 53 && event.modifierFlags.contains([.control, .option]) {
            pause?()
            return
        }
        if twoPointActive {
            if event.keyCode == 53 { toggleTwoPointDrag() }
            return
        }
        if localShortcut(event) {
            super.keyDown(with: event)
            return
        }
        flagsChanged(with: event)
        if event.modifierFlags.contains(.command) {
            tapKey(event.keyCode)
            return
        }
        // A Unicode event can carry an entire string on a placeholder key
        // (often 0, the physical A key). Preserve that payload exactly once.
        // Ordinary keys, repeats and shortcuts still use physical down/up.
        if let text = Self.unicodePayload(event) {
            forwardText(text)
        } else {
            forwardKey(event.keyCode, down: true)
        }
    }

    private static func unicodePayload(_ event: NSEvent) -> String? {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option, .function]),
            let text = event.characters, !text.isEmpty,
            text.unicodeScalars.allSatisfy({
                $0.properties.generalCategory != .control && !(0xF700...0xF8FF).contains($0.value)
            })
        else { return nil }
        if event.keyCode < 128, text.utf16.count == 1,
            event.characters(byApplyingModifiers: event.modifierFlags) == text
        { return nil }
        return text
    }

    private func forwardText(_ text: String) {
        guard focused, let epoch = input.epoch else { return }
        // The worker accepts up to 4096 UTF-8 bytes per text command.
        var remaining = text[...]
        while remaining.utf8.count > 4096 {
            var end = remaining.utf8.index(remaining.startIndex, offsetBy: 4096)
            while end.samePosition(in: text.unicodeScalars) == nil {
                end = remaining.utf8.index(before: end)
            }
            transmit?(.init(kind: .text, epoch: epoch, text: String(remaining[..<end])))
            guard focused, input.epoch == epoch else { return }
            remaining = remaining[end...]
        }
        transmit?(.init(kind: .text, epoch: epoch, text: String(remaining)))
    }

    override func keyUp(with event: NSEvent) {
        guard focused, let epoch = input.epoch else { return }
        forwardKey(event.keyCode, down: false)
        // Menu tracking can swallow flagsChanged. Repair a missed Command
        // release without inferring any new presses from an unmatched keyUp.
        if input.epoch == epoch && !event.modifierFlags.contains(.command) {
            forwardKey(55, down: false)
        }
    }

    private func modifierBits(_ modifiers: NSEvent.ModifierFlags) -> Int {
        var flags = 0
        for (i, flag) in [NSEvent.ModifierFlags.shift, .control, .option, .command].enumerated()
        where modifiers.contains(flag) { flags |= 1 << i }
        return flags
    }

    private func syncModifiers(_ flags: NSEvent.ModifierFlags) {
        guard focused, !twoPointActive else { return }
        for command in input.syncModifiers(modifierBits(flags)) {
            guard focused, input.epoch == command.epoch else { return }
            transmit?(command)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        syncModifiers(event.modifierFlags)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard focused, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        if event.keyCode == 53 && event.modifierFlags.contains([.control, .option]) {
            pause?()
            return true
        }
        // Leave window management and application switching to macOS.
        guard event.modifierFlags.contains(.command), !localShortcut(event)
        else { return super.performKeyEquivalent(with: event) }
        if twoPointActive { return true }
        flagsChanged(with: event)
        tapKey(event.keyCode)
        return true
    }
}

/// Do not resize an actively controlled desktop under the user's cursor.
struct ViewerChrome {
    var fullscreen = false
    var focused = false
    var enabled = true
    var picture = false
    var pointerOnEdge = false
    var controlling = false
    var accessibility = false
    var shouldHide: Bool {
        fullscreen && focused && enabled && picture && !pointerOnEdge && !controlling && !accessibility
    }
    static func revealsControls(y: CGFloat, height: CGFloat) -> Bool { y <= 16 || y >= height - 16 }
}

@MainActor
enum FramePresentation {
    /// A busy layer can become ready again just after a display refresh.
    /// Yield to AppKit, retry twice and let the live stream move forward.
    /// Never spin, enqueue duplicate images or hold a frame on cancellation.
    static func submit(waitForCapacity: (() async throws -> Void)? = nil, _ attempt: () throws -> Bool) async throws
        -> Bool
    {
        for trial in 0..<3 {
            if trial == 1, let waitForCapacity {
                try await waitForCapacity()
            } else if trial > 0 {
                try await Task.sleep(for: .microseconds(650), tolerance: .microseconds(100))
            }
            try Task.checkCancellation()
            if try attempt() { return true }
        }
        return false
    }
}

/// One-shot bridge to AVFoundation. A late callback can only finish its
/// own request. Timeout, cancellation and detaching the layer use the same
/// cleanup path so the renderer is always stopped before it can be reused.
@MainActor
final class PresentationSlot {
    private var waiting: CheckedContinuation<Void, Never>?
    private var unregister: (() -> Void)?
    private var timer: Task<Void, Never>?
    func wait(
        limit: Duration, install: (_ ready: @escaping @MainActor @Sendable () -> Void) -> Void,
        remove: @escaping () -> Void
    ) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                waiting = continuation
                unregister = remove
                timer = Task { @MainActor [weak self] in
                    do { try await Task.sleep(for: limit, tolerance: .microseconds(100)) } catch { return }
                    self?.finish()
                }
                install { [weak self] in self?.finish() }
            }
            try Task.checkCancellation()
        } onCancel: { [weak self] in
            Task { @MainActor in self?.finish() }
        }
    }
    func finish() {
        guard let pending = waiting else { return }
        waiting = nil
        timer?.cancel()
        timer = nil
        unregister?()
        unregister = nil
        pending.resume()
    }
}
