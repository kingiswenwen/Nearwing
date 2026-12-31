import AppKit

/// Opening the inspector never starts a sharing process. Measurements stay
/// in this window and the polling task stops when the window is closed.
@MainActor
final class LocalCheckWindowController: NSWindowController, NSWindowDelegate {
    private let readMemory: @MainActor () -> AppMemory
    private let quick = NSTextField(labelWithString: "准备自检")
    private let speed = NSSwitch()
    private let resolution = NSPopUpButton()
    private let rate = NSPopUpButton()
    private let start = NSButton(title: "开始测评", target: nil, action: nil)
    private let share = NSButton(title: "复制摘要", target: nil, action: nil)
    private let note = NSTextField(wrappingLabelWithString: "")
    private let result = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private var figures = [NSTextField]()
    private let totalMemory = NSTextField(labelWithString: "")
    private var observed = MemorySamples()
    private var columns = [[NSTextField]]()
    private var samples = [BenchSample]()
    private var run: Task<Void, Never>?
    private var monitor: Task<Void, Never>?
    private var generation: UInt64 = 0
    private(set) var quickPassed = false
    private(set) var testing = false
    var polling: Bool { monitor != nil }
    var results: [BenchSample] { samples }
    var onClose: (() -> Void)?
    var h264LowLatency = true {
        didSet {
            guard oldValue != h264LowLatency else { return }
            if testing { cancel() }
            invalidateSamples()
        }
    }

    init(memory: @escaping @MainActor () -> AppMemory) {
        readMemory = memory
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 744, height: 628),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.backgroundColor = WorkspaceStyle.canvas
        window.title = "本机性能 · \(Identity.chinese)"
        super.init(window: window)
        window.delegate = self
        guard let base = window.contentView else { return }
        func place(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            view.frame = NSRect(x: x, y: y, width: w, height: h)
            base.addSubview(view)
        }
        @discardableResult
        func label(_ caption: String, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat,
                   size: CGFloat = 12, weight: NSFont.Weight = .regular,
                   color: NSColor = .secondaryLabelColor) -> NSTextField {
            let text = WorkspaceStyle.text(caption, size, weight, color)
            place(text, x, y, width, size + 8)
            return text
        }
        func section(_ title: String, _ symbol: String, at y: CGFloat) {
            let image = NSImageView()
            image.image = WorkspaceStyle.icon(symbol, .controlAccentColor, size: 15)
            image.setAccessibilityElement(false)
            place(image, 24, y + 2, 22, 22)
            label(title, 52, y, 162, size: 15, weight: .semibold, color: .labelColor)
        }
        func line(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            let rule = NSBox()
            rule.boxType = .separator
            place(rule, x, y, w, h)
        }
        label("本机性能", 24, 572, 200, size: WorkspaceStyle.heading.pointSize, weight: .semibold, color: .labelColor)
        quick.alignment = .right
        quick.font = .systemFont(ofSize: 13, weight: .medium)
        place(quick, 284, 575, 436, 22)
        label("用生成的测试图检查这台 Mac。不会录屏、操作键鼠或连接网络。", 24, 545, 696, size: 13)
        section("实时内存", "memorychip", at: 501)
        totalMemory.alignment = .right
        totalMemory.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        totalMemory.textColor = .secondaryLabelColor
        WorkspaceStyle.help(totalMemory, "合计包含主程序和正在运行的连接进程。任一读取失败时显示未知，关闭窗口会清除采样峰值。")
        place(totalMemory, 220, 501, 500, 21)
        place(WorkspaceStyle.card(), 24, 412, 696, 80)
        for (index, caption) in ["主程序", "被控连接", "控制端连接", "文件连接"].enumerated() {
            let x = 24 + CGFloat(index) * 174
            if index > 0 { line(x, 430, 1, 44) }
            label(caption, x + 16, 458, 142)
            let value = NSTextField(labelWithString: "—")
            value.font = .monospacedDigitSystemFont(ofSize: 18, weight: .semibold)
            value.setAccessibilityLabel(caption + "占用内存")
            place(value, x + 16, 424, 144, 29)
            figures.append(value)
        }
        section("画面处理速度", "speedometer", at: 364)
        start.target = self
        start.action = #selector(benchmark)
        start.bezelColor = .controlAccentColor
        start.controlSize = .large
        place(start, 596, 357, 128, 38)
        place(WorkspaceStyle.card(), 24, 250, 696, 96)
        label("分辨率", 40, 313, 118, weight: .medium)
        label("目标帧率", 174, 313, 118, weight: .medium)
        resolution.addItems(withTitles: ["720p", "1080p", "1440p"])
        resolution.selectItem(at: 1)
        resolution.setAccessibilityLabel("测试分辨率")
        rate.addItems(withTitles: ["30 FPS", "60 FPS"])
        rate.selectItem(at: 1)
        rate.setAccessibilityLabel("目标帧率")
        for field in [resolution, rate] {
            field.target = self
            field.action = #selector(invalidateSamples)
            field.controlSize = .large
        }
        WorkspaceStyle.help(resolution, "决定测试图的清晰度。建议先试 1080p，卡顿时可换 720p 对比。更改会清空上次结果。")
        WorkspaceStyle.help(rate, "每秒处理的目标画面数。建议先试 60 帧看能否跟上，普通办公可换 30 帧对比。更改会清空上次结果。")
        for (item, help) in zip(resolution.itemArray, ["处理量较小，适合对比卡顿。", "推荐先试这个常用尺寸。", "画面更精细，对本机性能要求更高。"]) {
            item.toolTip = help
        }
        rate.item(at: 0)?.toolTip = "适合日常办公，单帧允许约 33 毫秒。"
        rate.item(at: 1)?.toolTip = "推荐用于检查流畅度，单帧允许约 17 毫秒。"
        place(resolution, 37, 267, 118, 36)
        place(rate, 171, 267, 120, 36)
        line(309, 266, 1, 64)
        label("H.265 速度优先", 328, 304, 296, size: 13, weight: .medium, color: .labelColor)
        label("建议先关。打开会优先加快编码，细节可能减少。", 328, 272, 306)
        speed.target = self
        speed.action = #selector(invalidateSamples)
        speed.setAccessibilityLabel("H.265 速度优先")
        WorkspaceStyle.help(speed, "建议先关闭，用标准模式。想比较流畅度时再开，可能牺牲画质。更改只清空本次测评结果，不会改变远控设置。")
        place(speed, 658, 284, 44, 28)
        place(WorkspaceStyle.card(), 24, 108, 696, 126)
        let left: [CGFloat] = [40, 114, 220, 314, 406, 496, 606]
        let width: [CGFloat] = [68, 100, 88, 86, 84, 104, 98]
        let headings = ["格式", "编码 / 解码", "中位数", "P95", "最慢", "测试码率", "超时帧数"]
        let tips = ["压缩测试图的两种方式。", "硬件表示使用专用芯片，软件表示主要由处理器完成。",
                    "一半的画面处理时间不超过这个数。", "每 100 帧里约有 95 帧能在这段时间内处理完。",
                    "耗时最长的一帧，越短越好。", "按目标帧率估算每秒需要传输的数据量。",
                    "超过单帧时间的画面数。越接近零，越容易跟上目标帧率。"]
        for (i, caption) in headings.enumerated() {
            WorkspaceStyle.help(label(caption, left[i], 205, width[i], weight: .medium), tips[i])
        }
        for (row, codec) in [MovieCodec.h264, .hevc].enumerated() {
            let y = CGFloat(164 - row * 42)
            line(40, y + 31, 664, 1)
            label(codec.title, left[0], y, width[0], size: 13, weight: .semibold, color: .labelColor)
            var fields = [NSTextField]()
            for i in 1..<left.count {
                let value = NSTextField(labelWithString: "—")
                value.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
                value.setAccessibilityLabel(codec.title + " " + headings[i])
                place(value, left[i], y, width[i], 21)
                fields.append(value)
            }
            columns.append(fields)
        }
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        note.stringValue = "两种编码各预热 5 帧，再测 180 帧。时间包含编码、封包、解包和解码，不含录屏、网络和显示延迟。"
        place(note, 24, 72, 696, 24)
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = Double(scenario.frames * 2)
        progress.isHidden = true
        progress.setAccessibilityLabel("画面测评进度")
        place(progress, 24, 63, 696, 6)
        result.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        place(result, 24, 22, 536, 22)
        share.target = self
        share.action = #selector(copyResults)
        MediaToolbar.symbol("doc.on.doc", on: share)
        WorkspaceStyle.help(share, "把内存和测评数字复制到本机剪贴板，会替换原内容。摘要不含画面或输入文字。")
        place(share, 574, 15, 150, 36)
        syncMemory()
        invalidateSamples()
        window.center()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    private var scenario: BenchScenario {
        let h = [720, 1080, 1440][max(0, resolution.indexOfSelectedItem)]
        return BenchScenario(
            width: h * 16 / 9, height: h, fps: rate.indexOfSelectedItem == 0 ? 30 : 60, frames: 180,
            preferSpeed: speed.state == .on, h264LowLatency: h264LowLatency)
    }

    private func syncMemory() {
        let memory = readMemory()
        observed.record(memory)
        totalMemory.stringValue = "合计 " + memory.total.label + "    ·    采样峰值 " + observed.peak.label + "    ·    每 2 秒更新"
        for (i, value) in memory.labels.enumerated() {
            figures[i].stringValue = value
            figures[i].textColor =
                value == "未运行" ? .secondaryLabelColor : (i == 0 ? .controlAccentColor : .labelColor)
            figures[i].toolTip = value
        }
    }

    func present() {
        showWindow(nil)
        window?.deminiaturize(nil)
        if monitor == nil {
            monitor = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard self != nil else { return }
                    if self?.window?.isMiniaturized == false { self?.syncMemory() }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
        }
        if !testing && !quickPassed { beginQuickCheck() }
    }

    private func busy(_ value: Bool) {
        testing = value
        speed.isEnabled = !value
        rate.isEnabled = !value
        resolution.isEnabled = !value
        start.title = value ? "取消" : "开始测评"
        WorkspaceStyle.help(start, value
            ? "停止正在进行的自检或测评，不影响远程连接。"
            : "用所选条件比较两种编码。建议先用 1080p、60 帧，测评期间处理器负载会上升。")
        share.isEnabled = !value && !samples.isEmpty
        if !value {
            run = nil
            progress.isHidden = true
            syncMemory()
        }
    }

    func beginQuickCheck() {
        guard !testing else { return }
        generation &+= 1
        let stamp = generation
        busy(true)
        quick.stringValue = "正在自检…"
        quick.textColor = .secondaryLabelColor
        run = Task { @MainActor [weak self] in
            do {
                let checked = try await HostSelfCheck.run()
                guard !Task.isCancelled, let self, self.generation == stamp else { return }
                self.quickPassed = checked.released && checked.codecs.count == 2
                self.quick.stringValue = self.quickPassed ? "✓  编解码和模拟输入检查通过" : "自检未通过"
                self.quick.textColor = self.quickPassed ? WorkspaceStyle.positive : WorkspaceStyle.caution
                self.busy(false)
            } catch {
                guard let self, !Task.isCancelled, self.generation == stamp else { return }
                self.quick.stringValue = "自检未通过，可单独测评两种编码"
                self.quick.textColor = WorkspaceStyle.caution
                self.busy(false)
            }
        }
    }

    @objc private func invalidateSamples() {
        samples = []
        for row in columns {
            for field in row {
                field.stringValue = "—"
                field.textColor = .labelColor
                field.toolTip = nil
            }
        }
        result.stringValue = String(format: "目标 %d FPS · 每帧可用 %.2f ms · 超时帧数越少越好", scenario.fps, scenario.budgetMS)
        WorkspaceStyle.help(start, "比较两种编码的处理速度。建议先用 1080p、60 帧，测评期间处理器负载会上升。")
        share.isEnabled = false
    }

    private func display(_ sample: BenchSample, row: Int) {
        samples.append(sample)
        let values = [
            sample.acceleration, String(format: "%.2f ms", sample.p50), String(format: "%.2f ms", sample.p95),
            String(format: "%.2f ms", sample.maximum), sample.rate, "\(sample.overBudget) / \(sample.frames)"
        ]
        for (field, text) in zip(columns[row], values) {
            field.stringValue = text
            field.toolTip = text
        }
        columns[row].last?.textColor = sample.overBudget == 0 ? WorkspaceStyle.positive : WorkspaceStyle.caution
        columns[row].first?.toolTip = sample.acceleration + " · " + sample.encoderMode
        columns[row].last?.toolTip = sample.summary
    }

    func beginBenchmark() {
        guard !testing else { return }
        invalidateSamples()
        generation &+= 1
        let stamp = generation
        let test = scenario
        busy(true)
        progress.isHidden = false
        progress.doubleValue = 0
        run = Task { @MainActor [weak self] in
            for (row, codec) in [MovieCodec.h264, .hevc].enumerated() {
                guard !Task.isCancelled, self?.generation == stamp else { return }
                self?.result.stringValue = "正在测评 " + codec.title + "…"
                do {
                    let sample = try await BenchEngine.measure(codec: codec, scenario: test) { [weak self] n in
                        Task { @MainActor in
                            guard let self, self.testing, self.generation == stamp else { return }
                            self.progress.doubleValue = Double(test.frames * row + n)
                            self.syncMemory()
                        }
                    }
                    guard !Task.isCancelled, self?.generation == stamp else { return }
                    self?.display(sample, row: row)
                } catch {
                    guard !Task.isCancelled, self?.generation == stamp else { return }
                    self?.columns[row].first?.stringValue = "无法完成"
                    self?.columns[row].first?.toolTip = error.localizedDescription
                }
            }
            guard let self, !Task.isCancelled, self.generation == stamp else { return }
            let peak = self.samples.compactMap(\.peak).max().map { MemoryReading.observed($0).label } ?? "未知"
            self.result.stringValue =
                String(format: "目标 %d FPS · 每帧 %.2f ms · 主程序采样峰值 ", test.fps, test.budgetMS) + peak
            if let h264 = self.samples.first(where: { $0.codec == .h264 }) {
                self.result.stringValue += h264.h264LowLatencySelected ? " · H.264 低延迟" : " · H.264 标准"
            }
            if test.preferSpeed, let h265 = self.samples.first(where: { $0.codec == .hevc }), !h265.speedSelected {
                self.result.stringValue = "此设备未启用 H.265 速度优先，以上为标准模式结果。"
            }
            self.busy(false)
        }
    }
    @objc private func benchmark() { if testing { cancel() } else { beginBenchmark() } }
    private func cancel() {
        generation &+= 1
        run?.cancel()
        if testing {
            if !quickPassed { quick.stringValue = "自检已取消" }
            result.stringValue = "测试已取消"
        }
        busy(false)
    }

    @objc private func copyResults() {
        guard !samples.isEmpty else { return }
        let memory = readMemory()
        observed.record(memory)
        let prefix = [Identity.name + " · 本机离线测评", memory.summary, "进程合计采样峰值　" + observed.peak.label]
        let text = (prefix + samples.map(\.summary) + ["不含录屏、网络和显示延迟。"]).joined(
            separator: "\n")
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(text, forType: .string) { result.stringValue = "已复制本机测评摘要" }
    }

    func windowWillClose(_ notification: Notification) {
        monitor?.cancel()
        monitor = nil
        cancel()
        observed = MemorySamples()
        onClose?()
    }
}
