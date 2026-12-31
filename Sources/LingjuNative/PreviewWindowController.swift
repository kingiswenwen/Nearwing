import AppKit

/// Counts only successful presentations of the continuously drawn test
/// chart. A user-selected window can legitimately be still for minutes.
struct BoardCadence {
    let codec: MovieCodec
    let fps: Int
    private let threshold: UInt64
    private var first: UInt64?
    private var previous: UInt64?
    private(set) var frames = 0
    private(set) var longest: UInt64 = 0
    private(set) var longIntervals = 0

    init(codec: MovieCodec, fps: Int) {
        self.codec = codec
        self.fps = max(1, min(120, fps))
        // Three frame periods, rounded up to a whole nanosecond.
        threshold = (3_000_000_000 + UInt64(self.fps) - 1) / UInt64(self.fps)
    }

    mutating func observe(_ tick: UInt64) {
        if let previous {
            guard tick >= previous else { return }
            let gap = tick - previous
            longest = max(longest, gap)
            if gap >= threshold { longIntervals += 1 }
        } else {
            first = tick
        }
        previous = tick
        frames += 1
    }

    var average: Double? {
        guard let first, let previous, previous > first else { return nil }
        return Double(frames - 1) * 1e9 / Double(previous - first)
    }

    func summary(size: CGSize) -> String? {
        guard let average, size.width > 0, size.height > 0 else { return nil }
        let heading = "\(codec.title) · \(Int(size.width)) × \(Int(size.height)) · 目标 \(fps) FPS"
        let stats = String(
            format: "已提交 %d 帧 · 平均 %.2f FPS · 最长间隔 %.2f ms",
            frames, average, Double(longest) / 1e6)
        let limit = fps == 60 ? "50 ms" : "三个帧周期"
        return heading + "\n" + stats + "\n提交间隔达到 \(limit) 的次数　\(longIntervals)"
    }
}

/// A local, explicit preview. No account, host registration or network transport.
@MainActor
final class PreviewWindowController: NSWindowController, NSWindowDelegate {
    private let settings: ClientSettings
    private let surface = VideoSurface(frame: .zero)
    private let sizeChoice = NSPopUpButton()
    private let codecChoice = NSPopUpButton()
    private let frameChoice = NSPopUpButton()
    private let start = NSButton(title: "测试图", target: nil, action: nil)
    private let choose = NSButton(title: "选择窗口…", target: nil, action: nil)
    private let halt = NSButton(title: "停止", target: nil, action: nil)
    private let info = NSTextField(labelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    private let idleBackground = NSBox()
    private let idleSymbol = NSImageView()
    private let idleTitle = NSTextField(labelWithString: "")
    private let editor = NSTextField()
    private let write = NSButton(title: "显示文字", target: nil, action: nil)
    private var board = CalibrationBoard()
    private var stream: (any PreviewSource)?
    private var media: LocalMedia?
    private var playback: Task<Void, Never>?
    private var cadence: BoardCadence?
    private var idleCaption: Task<Void, Never>?
    private var displayedAt: ContinuousClock.Instant?
    private let videoActivity = LiveVideoActivity()
    private var epoch: TimeInterval = 0
    private var measuredSince: TimeInterval?
    private var counts = (frames: 0, bytes: 0, elapsed: 0.0)
    private var lastPTS: Int64 = -1
    private let resolutions = [
        CGSize(width: 1280, height: 720), CGSize(width: 1920, height: 1080),
        CGSize(width: 2560, height: 1440)
    ]
    private var fps: Int { frameChoice.selectedTag() }
    private var selectedSize: CGSize { resolutions[sizeChoice.indexOfSelectedItem] }
    private var codec: MovieCodec { codecChoice.indexOfSelectedItem == 1 ? .hevc : .h264 }
    var pictureSize: CGSize { surface.sourceSize }
    var requestedFPS: Int { fps }
    var smoothPlayback: Bool { fps == 60 && settings.display.prefersSmoothPlayback }
    var running: Bool { media != nil }
    var onClose: (() -> Void)?
    #if LINGJU_PREVIEW_CHECK
        var observeSubmission: ((MediaResult) -> Void)?
    #endif

    init(settings: ClientSettings) {
        self.settings = settings
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1024, height: 686),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: true)
        window.title = "本机画面预览 · \(Identity.chinese)"
        window.minSize = NSSize(width: 838, height: 540)
        window.isReleasedWhenClosed = false
        window.backgroundColor = WorkspaceStyle.canvas
        super.init(window: window)
        window.delegate = self
        setup(window)
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func setup(_ window: NSWindow) {
        guard let content = window.contentView else { return }
        for size in resolutions {
            sizeChoice.addItem(withTitle: "\(Int(size.height))p")
            sizeChoice.lastItem?.toolTip = "测试 \(Int(size.width)) × \(Int(size.height))。清晰度越高，处理画面越费力。"
        }
        sizeChoice.selectItem(at: settings.display.quality == .sharp ? 1 : 0)
        codecChoice.addItems(withTitles: [MovieCodec.h264.title, MovieCodec.hevc.title])
        codecChoice.item(at: 0)?.toolTip = "兼容性较好，第一次测试建议先选 H.264。"
        codecChoice.item(at: 1)?.toolTip = "同等画质通常更省流量，可和 H.264 比较本机处理速度。"
        codecChoice.selectItem(at: settings.display.codec == .h265 ? 1 : 0)
        let choices = Set([15, 30, 60, 120, settings.display.maxFPS]).sorted()
        for value in choices {
            frameChoice.addItem(withTitle: "\(value) FPS")
            frameChoice.lastItem?.tag = value
            frameChoice.lastItem?.toolTip = "每秒最多尝试处理 \(value) 帧。高帧率更流畅，也更耗电。"
        }
        frameChoice.selectItem(withTag: settings.display.maxFPS)
        for button in [sizeChoice, codecChoice, frameChoice] {
            button.target = self
            button.action = #selector(changeFormat)
        }
        codecChoice.setAccessibilityLabel("预览编码")
        sizeChoice.setAccessibilityLabel("预览分辨率")
        frameChoice.setAccessibilityLabel("预览帧率")
        WorkspaceStyle.help(codecChoice, "选择压缩画面的方式。建议先用 H.264，想比较速度再换 H.265。更改会重启测试图。")
        WorkspaceStyle.help(sizeChoice, "决定测试图的清晰度和窗口预览的最大尺寸。建议先试 720p，想看小字再换 1080p。更改会重启测试图。")
        WorkspaceStyle.help(frameChoice, "决定每秒尝试显示多少张图。一般用 30 帧，想看滚动效果可试 60 帧。更改会重启测试图。")
        start.target = self
        start.action = #selector(startBoard)
        choose.target = self
        choose.action = #selector(selectWindow)
        halt.target = self
        halt.action = #selector(stop)
        halt.hasDestructiveAction = true
        halt.contentTintColor = WorkspaceStyle.danger
        MediaToolbar.symbol("play.rectangle", on: start)
        MediaToolbar.symbol("macwindow", on: choose)
        MediaToolbar.symbol("stop.fill", on: halt)
        WorkspaceStyle.help(start, "推荐先用测试图。它只在本机生成，能试点按和输入，不会录屏。若正在预览窗口，会先停止该预览。")
        WorkspaceStyle.help(halt, "停止当前预览。测试图停止后可查看平均帧率和卡顿次数，窗口画面不会保存。")
        WorkspaceStyle.help(choose, "停止测试图，用系统选择器挑一个窗口。只在本机预览画面，不录声音、不保存、不上传。")
        let local = NSTextField(labelWithString: "仅在本机预览")
        local.textColor = .secondaryLabelColor
        local.font = .systemFont(ofSize: 12)
        let controls = NSStackView(views: [
            start, choose, local, NSView(), codecChoice, sizeChoice, frameChoice, halt
        ])
        controls.orientation = .horizontal
        controls.spacing = 8
        controls.setCustomSpacing(16, after: choose)
        controls.setCustomSpacing(16, after: frameChoice)
        editor.bezelStyle = .roundedBezel
        editor.placeholderString = "输入文字后回车，在测试图中查看"
        editor.target = self
        editor.action = #selector(writeText)
        editor.setAccessibilityLabel("在测试图中显示文字")
        WorkspaceStyle.help(editor, "可选。输入文字并按回车，在测试图里检查小字是否清晰。只显示前 34 个字符。")
        write.target = self
        write.action = #selector(writeText)
        WorkspaceStyle.help(write, "把输入框里的前 34 个字符显示在测试图上。留空可清除文字，不会输入到其他应用。")
        info.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        info.alignment = .right
        info.textColor = .secondaryLabelColor
        info.toolTip = "本地提交帧率、编码后消息码率以及编解码耗时，不包含网络和显示器延迟。"
        let footer = NSStackView(views: [editor, write, info])
        footer.orientation = .horizontal
        footer.distribution = .fill
        footer.spacing = 8
        write.setContentHuggingPriority(.required, for: .horizontal)
        write.setContentCompressionResistancePriority(.required, for: .horizontal)
        editor.widthAnchor.constraint(equalToConstant: 248).isActive = true
        info.setContentHuggingPriority(.defaultLow, for: .horizontal)
        info.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        idleBackground.boxType = .custom
        idleBackground.borderWidth = 0
        idleBackground.fillColor = WorkspaceStyle.surface
        idleBackground.setAccessibilityElement(false)
        idleSymbol.image = WorkspaceStyle.icon("play.rectangle", .controlAccentColor, size: 44, weight: .regular)
        idleSymbol.setAccessibilityElement(false)
        idleTitle.font = WorkspaceStyle.heading
        idleTitle.alignment = .center
        note.alignment = .center
        note.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        note.textColor = .secondaryLabelColor
        [controls, surface, footer, idleBackground, idleSymbol, idleTitle, note].forEach { view in
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        MediaToolbar.group(start, choose, in: content)
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            controls.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            controls.topAnchor.constraint(equalTo: content.topAnchor),
            controls.heightAnchor.constraint(equalToConstant: 54),
            surface.topAnchor.constraint(equalTo: controls.bottomAnchor),
            surface.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            surface.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            surface.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.heightAnchor.constraint(equalToConstant: 56),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            footer.leadingAnchor.constraint(equalTo: controls.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: controls.trailingAnchor),
            idleBackground.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            idleBackground.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            idleBackground.topAnchor.constraint(equalTo: surface.topAnchor),
            idleBackground.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            idleSymbol.centerXAnchor.constraint(equalTo: surface.centerXAnchor),
            idleSymbol.bottomAnchor.constraint(equalTo: idleTitle.topAnchor, constant: -12),
            idleTitle.centerXAnchor.constraint(equalTo: surface.centerXAnchor),
            idleTitle.centerYAnchor.constraint(equalTo: surface.centerYAnchor),
            note.widthAnchor.constraint(equalTo: surface.widthAnchor, multiplier: 0.75),
            note.centerXAnchor.constraint(equalTo: surface.centerXAnchor),
            note.topAnchor.constraint(equalTo: idleTitle.bottomAnchor, constant: 8)
        ])
        surface.pointer = { [weak self] packet in self?.receive(packet) }
        stop()
    }

    func setSize(index: Int) {
        guard resolutions.indices.contains(index), stream == nil else { return }
        sizeChoice.selectItem(at: index)
        changeFormat()
    }

    @objc private func changeFormat() {
        guard running, stream == nil else { return }
        startBoard()
    }

    func startFullHD() {
        guard stream == nil else { return }
        sizeChoice.selectItem(at: 1)
        frameChoice.selectItem(withTag: 60)
        startBoard()
    }

    @objc func startBoard() {
        stop()
        board = CalibrationBoard(dimensions: selectedSize)
        begin()
    }

    @objc func selectWindow() { select(WindowSource(fps: fps, maxSize: selectedSize)) }

    func select(_ capture: any PreviewSource) {
        stop()
        stream = capture
        updateControls()
        idleTitle.stringValue = "选择一个窗口"
        note.stringValue = "请在系统选择器中选择一个窗口"
        info.stringValue = "仅预览画面 · 不采集声音或控制窗口"
        capture.started = { [weak self, weak capture] frames in
            guard let self, let capture, self.stream === capture, self.media == nil else { return }
            self.begin(frames: frames)
        }
        capture.ended = { [weak self, weak capture] message in
            guard let self, let capture, self.stream === capture else { return }
            self.stop()
            self.note.stringValue = message ?? "已取消窗口选择"
        }
        capture.choose()
    }

    private func begin(frames: LatestImage? = nil) {
        let session = LocalMedia(
            codec: codec, fps: fps, kbps: settings.display.maxKbps,
            tuning: .choice(codec, quality: settings.display.quality),
            h264LowLatency: settings.display.prefersH264LowLatency)
        media = session
        cadence = frames == nil ? BoardCadence(codec: codec, fps: fps) : nil
        epoch = ProcessInfo.processInfo.systemUptime
        measuredSince = nil
        counts = (0, 0, 0)
        lastPTS = -1
        idleTitle.stringValue = "正在准备预览"
        note.stringValue = "等待首帧…"
        info.stringValue = "正在启动 \(codec.title)"
        info.toolTip = smoothPlayback ? "已启用 60 帧平滑显示。帧率统计以成功提交画面的时间为准。" : "本机提交帧率、码率和处理时间，不含网络和显示器延迟。"
        updateControls()
        let rate = fps
        let (updates, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        frames?.watch { signal.yield(()) }
        playback = Task(priority: rate >= 60 ? .high : nil) { @MainActor [weak self] in
            var pace = HostFramePacer(fps: rate)
            var incoming = updates.makeAsyncIterator()
            do {
                while !Task.isCancelled {
                    // Wait for a new window surface before arming a pacing
                    // timer. A generated chart uses absolute deadlines.
                    if frames != nil, await incoming.next() == nil { return }
                    if let due = pace.deadline(eventDriven: frames != nil), due > .now {
                        try await Task.sleep(until: due, tolerance: .microseconds(250), clock: .continuous)
                    }
                    guard !Task.isCancelled, let self, self.media === session else { return }
                    let image = frames?.take()
                    if frames != nil && image == nil { continue }
                    pace.accepted(at: .now, arrivedAt: image?.arrivedAt)
                    try await self.present(image, using: session)
                }
            } catch {
                guard !Task.isCancelled, let self, self.media === session else { return }
                self.stop()
                self.note.stringValue = error.localizedDescription
            }
        }
    }

    @objc func stop() {
        let summary = cadence?.summary(size: pictureSize)
        cadence = nil
        playback?.cancel()
        playback = nil
        idleCaption?.cancel()
        idleCaption = nil
        displayedAt = nil
        videoActivity.end()
        media = nil
        let previous = stream
        stream = nil
        previous?.started = nil
        previous?.ended = nil
        previous?.stop()
        board.release()
        editor.stringValue = ""
        surface.clear()
        idleTitle.stringValue = summary == nil ? "本机画面预览" : "测试结果"
        note.stringValue = summary ?? "点「测试图」查看清晰度和流畅度，无需录屏。\n也可以选择一个窗口，只在这台 Mac 上预览。"
        showPlaceholder(true)
        info.stringValue = summary == nil ? "未采集画面" : "测试图已停止 · 仅统计本机显示提交"
        updateControls()
    }

    private func showPlaceholder(_ visible: Bool) {
        for view in [idleBackground, idleSymbol, idleTitle, note] as [NSView] { view.isHidden = !visible }
    }

    private func updateControls() {
        let editing = stream == nil && running
        editor.isEnabled = editing
        write.isEnabled = editing
        editor.placeholderString = stream == nil ? "输入文字后回车，在测试图中查看" : "窗口预览只读"
        halt.isEnabled = running || stream != nil
        start.isEnabled = !editing
        choose.isEnabled = stream == nil
        for button in [sizeChoice, frameChoice, codecChoice] { button.isEnabled = stream == nil }
    }

    private func receive(_ packet: DeskPacket) {
        guard running, stream == nil else { return }
        do { try board.receive(packet, enabled: true) } catch { info.stringValue = error.localizedDescription }
    }

    @objc private func writeText() {
        guard stream == nil, running else { return }
        receive(.enter)
        if !editor.stringValue.isEmpty { receive(.text(String(editor.stringValue.prefix(34)))) }
    }

    private func present(_ image: FinishedImage?, using session: LocalMedia) async throws {
        videoActivity.touch()
        let now = ProcessInfo.processInfo.systemUptime
        let pts = max(lastPTS + 1, Int64((now - epoch) * 1000))
        lastPTS = pts
        let result = try await session.render(board: board, source: image, pts: pts)
        try Task.checkCancellation()
        guard media === session else { throw CancellationError() }
        let accepted = try await FramePresentation.submit(waitForCapacity: {
            try await self.surface.waitForCapacity()
        }) {
            guard self.media === session else { throw CancellationError() }
            return try self.surface.present(result.frame, smooth: self.smoothPlayback)
        }
        guard accepted, media === session, !Task.isCancelled else { return }
        if !note.isHidden { showPlaceholder(false) }
        if image != nil { watchForStillPicture() }
        measure(result)
    }

    // One pending wake-up, regardless of frame rate. A frozen desktop
    // should not run a 60 Hz timer or keep resetting the UI.
    private func watchForStillPicture() {
        let now = ContinuousClock.now
        if displayedAt == nil {
            measuredSince = nil
            counts = (0, 0, 0)
            info.stringValue = "正在预览"
        }
        displayedAt = now
        guard idleCaption == nil else { return }
        idleCaption = Task { @MainActor [weak self] in
            while let latest = self?.displayedAt {
                do {
                    try await Task.sleep(until: latest.advanced(by: .milliseconds(1500)), clock: .continuous)
                } catch { return }
                guard !Task.isCancelled else { return }
                if self?.displayedAt == latest {
                    self?.info.stringValue = "画面静止 · 等待新帧"
                    self?.displayedAt = nil
                    self?.idleCaption = nil
                    return
                }
            }
        }
    }

    private func measure(_ result: MediaResult) {
        cadence?.observe(DispatchTime.now().uptimeNanoseconds)
        #if LINGJU_PREVIEW_CHECK
            observeSubmission?(result)
        #endif
        let now = ProcessInfo.processInfo.systemUptime
        // Separate startup from cadence. N frame intervals require N + 1
        // accepted frames, including when resuming after a stationary image.
        guard let start = measuredSince else {
            measuredSince = now
            info.stringValue = "正在预览"
            return
        }
        counts.frames += 1
        counts.elapsed += result.elapsed
        counts.bytes += result.bytes
        let span = now - start
        guard span >= 1 else { return }
        let rate = Double(counts.bytes) * 8 / span / 1_000_000
        info.stringValue = String(
            format: "%d × %d    %.1f FPS    %.2f Mbps    编解码 %.1f ms",
            Int(pictureSize.width), Int(pictureSize.height), Double(counts.frames) / span,
            rate, counts.elapsed / Double(counts.frames))
        measuredSince = now
        counts = (0, 0, 0)
    }

    func windowDidResignKey(_ notification: Notification) { board.release() }
    func windowDidMiniaturize(_ notification: Notification) { stop() }
    func windowWillClose(_ notification: Notification) {
        stop()
        onClose?()
    }
}
