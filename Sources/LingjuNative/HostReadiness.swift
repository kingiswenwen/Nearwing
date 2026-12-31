import AppKit

/// A local, read-only projection. No address, credentials, device names, IDs
/// or clipboard contents cross the boundary to the inspector or its summary.
struct HostReadiness: Equatable {
    enum Server { case offline, configured, unsupportedProxy, changed }
    enum Password { case missing, draft, stored, locked }
    enum Transport { case disabled, registering, registered, cooldown, busy, paused, waitingForDisplay }
    enum Resume { case off, requested, confirmed, invalidated }
    enum Mark { case good, needed, optional, waiting }
    struct Step {
        let mark: Mark
        let name, message: String
        init(_ mark: Mark, _ name: String, _ message: String) {
            self.mark = mark
            self.name = name
            self.message = message
        }
    }
    var server: Server = .offline
    var mode: HostMode = .ask
    var password: Password = .missing
    var trustedViewer = false
    var displayCount = 0
    var recording = false
    var temporarySelection = false
    var wantsInput = false
    var accessibility = false
    var transport: Transport = .disabled
    var login: LoginItemState = .disabled
    var resume: Resume = .off
    var keepsAwake = false

    private var ready: Bool {
        server == .configured && mode == .unattended && (1...32).contains(displayCount)
            && (recording || (temporarySelection && displayCount == 1 && resume == .off))
            && (!wantsInput || accessibility)
    }
    var canStart: Bool { ready && (password == .stored || password == .draft) && transport == .disabled }
    var canAccept: Bool { ready && password == .stored && transport == .registered && resume != .invalidated }
    var canRestoreOnLogin: Bool {
        ready && !temporarySelection && password == .stored && login == .enabled && resume == .confirmed && transport != .disabled
    }
    var headline: String {
        if mode == .files { return "当前仅收发文件" }
        if resume == .invalidated { return "请重新核对待机授权" }
        if canAccept { return wantsInput ? "已登记，等待远程控制" : "已登记，等待远程查看" }
        if transport == .waitingForDisplay { return "等待原显示器接入" }
        if transport == .paused { return "待机已暂停" }
        if transport == .cooldown { return "暂缓接听" }
        if transport == .busy { return "正在处理连接" }
        if canStart { return "可在本机确认开启" }
        if ready && password == .stored && transport == .registering { return "等待服务器确认" }
        return "无人值守尚未就绪"
    }
    var launchNote: String {
        if temporarySelection { return "仅本次待机尝试复用系统选屏。停止、休眠、退出或系统拒绝时结束，无法登录后恢复。" }
        if canRestoreOnLogin { return "登录项和恢复授权已就绪，登录后仍需通过本机检查。" }
        if mode == .files { return "文件收发需要在本机单独确认，不能自动接管桌面。" }
        if mode == .ask { return "每次询问需要有人在场。如需自动接听，请选择无人值守。" }
        if resume == .invalidated { return "恢复授权已更改。请停止被控并重新确认当前设置。" }
        if login == .enabled && resume == .confirmed { return "已选择登录后自动待机。请先解决上方尚未就绪的项目。" }
        if login == .enabled { return "登录时会打开应用。确认保存恢复授权后才能自动待机。" }
        if resume == .confirmed { return "已保存恢复授权。登录时自动打开应用还需允许登录项。" }
        return "仅在用户登录后运行。自动待机还需开启登录项并保存恢复授权。"
    }
    var powerNote: String {
        keepsAwake ? "待机期间防止空闲睡眠。合盖、系统休眠和关机仍会中断连接。" : "允许系统空闲睡眠。睡眠时无法接听，唤醒后只恢复待机。"
    }
    var steps: [Step] {
        var values = [Step]()
        let access: String =
            switch mode {
            case .ask: "每次询问，需在这台 Mac 上点接受。"
            case .unattended: trustedViewer ? "已配对。验证可信设备或独立密码后免批准接听。" : "验证独立密码后免批准接听。尚未配对可信设备。"
            case .files: "仅收发文件，屏幕和键鼠不会共享。"
            }
        values.append(Step(mode == .unattended ? .good : .needed, "访问方式", access))
        let secret: Step =
            switch password {
            case .stored: Step(.good, "访问密码", "已在本机设置独立访问密码。")
            case .draft: Step(.waiting, "访问密码", "已填写，尚未保存。确认开启并通过本机验证后生效。")
            case .locked: Step(.waiting, "访问密码", "暂时无法核对身份。请解锁后在本机重新读取。")
            case .missing: Step(.needed, "访问密码", "选择无人值守后设置独立密码，请勿使用开机密码。")
            }
        values.append(secret)
        if mode == .files {
            values.append(Step(.optional, "共享屏幕", "仅文件模式不共享屏幕。"))
            values.append(Step(.optional, "屏幕录制", "仅文件模式不需要此权限。"))
            values.append(Step(.optional, "键鼠控制", "仅文件模式不提供键鼠。"))
        } else {
            let valid = (1...32).contains(displayCount)
            let displayHint = transport == .disabled ? "请选择要共享的显示器。" : "请接回原显示器，或停止待机后重新选择。"
            values.append(
                Step(valid ? .good : .needed, "共享屏幕", valid ? "已选 \(displayCount) 块显示器，均已接入。" : displayHint))
            let screen = temporarySelection
                ? Step(.optional, "屏幕录制", "临时系统选屏。每次连接仍需系统允许启动采集。")
                : Step(recording ? .good : .needed, "屏幕录制", recording ? "已通过预检。每次连接核对原屏，无需重选。" : "需申请录屏权限，或用系统选屏临时待机。")
            values.append(screen)
            let input: Step =
                !wantsInput
                ? Step(.optional, "键鼠控制", "仅查看。需要远程操作时再开启键鼠。")
                : Step(
                    accessibility ? .good : .needed, "键鼠控制", accessibility ? "已启用，系统已授权。" : "已选择允许控制，还需系统授权。")
            values.append(input)
        }
        let route: Step =
            switch server {
            case .offline: Step(.needed, "连接配置", "未配置服务器，保持离线。可继续使用离线自检。")
            case .configured: Step(.good, "连接配置", "ID 服务与公钥格式有效。此处不发起试连。")
            case .unsupportedProxy: Step(.needed, "连接配置", "暂不支持代理。请在连接与网络中选不使用代理。")
            case .changed: Step(.needed, "连接配置", "设置已更改或不可读。请重新打开本机被控。")
            }
        values.append(route)
        let state: Step =
            switch transport {
            case .disabled: Step(.optional, "当前接听", "已关闭。需在本机确认开启后才会接收请求。")
            case .registering: Step(.waiting, "当前接听", "尚未收到 ID 服务的注册确认。")
            case .registered: Step(.good, "当前接听", "ID 服务已确认注册，实际可达性待连接验证。")
            case .cooldown: Step(.waiting, "当前接听", "多次验证未通过，暂缓接听。")
            case .busy: Step(.waiting, "当前接听", "已有会话或待处理请求，暂不接听新请求。")
            case .paused: Step(.waiting, "当前接听", "等待系统会话或钥匙串恢复，暂不接听。")
            case .waitingForDisplay: Step(.waiting, "当前接听", "等待原显示器，不会改用其他屏幕。")
            }
        values.append(state)
        let automatic: Step =
            switch login {
            case .enabled: Step(.good, "登录时打开", "已登记 macOS 登录项，用户登录后打开应用。")
            case .approval: Step(.waiting, "登录时打开", "等待你在系统设置的登录项中允许。")
            case .disabled: Step(.optional, "登录时打开", "未开启。每次登录后需手动打开应用。")
            case .unavailable: Step(.waiting, "登录时打开", "无法确认，请检查系统设置中的登录项。")
            }
        values.append(automatic)
        let restart: Step =
            switch resume {
            case .off: Step(.optional, "恢复待机", "未开启。退出后需手动重新开启。")
            case .requested: Step(.waiting, "恢复待机", "已勾选，需确认开启并保存授权后才会生效。")
            case .invalidated: Step(.needed, "恢复待机", "恢复授权已更改，当前授权不可继续使用。")
            case .confirmed: Step(.good, "恢复待机", "本机已保存恢复授权。权限或设置变更后需重新确认。")
            }
        values.append(restart)
        return values
    }

    var summary: String {
        (["\(Identity.chinese) · 无人值守检查", headline, launchNote] + steps.map { $0.name + "　" + $0.message } + [
            powerNote, "仅检查本机。未测试网络可达性、锁屏或重启前登录。"
        ]).joined(separator: "\n")
    }
}

/// Only shows local checks and the in-memory journal.
@MainActor
final class HostReadinessPanel: NSWindowController, NSWindowDelegate {
    private let titleLabel = WorkspaceStyle.text("", 19, .semibold)
    private let note = WorkspaceStyle.text("", 13, .regular, .secondaryLabelColor)
    private let power = WorkspaceStyle.text("", 12, .regular, .secondaryLabelColor)
    private let copy = WorkspaceButton("复制检查摘要", symbol: "doc.on.doc", kind: .secondary)
    private let journal = WorkspaceButton("本次记录", symbol: "clock.arrow.circlepath", kind: .secondary)
    private let erase = WorkspaceButton("清空记录", symbol: "trash", kind: .danger)
    private let reportForm: HostForm
    private let reportHeader: HostForm
    private let historyHeader = HostForm()
    private let historyForm = HostForm()
    private let historyLevel = WorkspaceStyle.text("", 13, .regular, .secondaryLabelColor)
    private let viewport: NSScrollView
    private(set) var displayedHistory: String?
    var readHistory: (() -> HostHistory)?
    var onClear: (() -> Void)?
    private var indicators = [NSImageView]()
    private var names = [NSTextField]()
    private var values = [NSTextField]()
    private(set) var summary = ""
    var onRefresh: (() -> Void)?
    var onClose: (() -> Void)?

    init() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 660, height: 652),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        panel.title = "\(Identity.chinese) · 无人值守检查"
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = WorkspaceStyle.canvas
        panel.hidesOnDeactivate = false
        let (top, body, bottom, scroll) = HostForm.install(in: panel, header: 92, minimum: 486)
        reportForm = body
        reportHeader = top
        viewport = scroll
        super.init(window: panel)
        panel.delegate = self

        top.put(DialogIcon(symbol: "checklist"), 24, 22, 40, 40)
        top.put(titleLabel, 76, 16, 560, 26)
        top.put(note, 76, 45, 560, 23)
        body.section("接听条件", "checklist", 24, 0, 160)
        body.note("只查本机，不会试连、申请权限或更改登录项。", 345, 4, 291)
        body.section("重新登录后", "arrow.clockwise", 24, 344, 300)
        for (y, n) in [(32, 7), (376, 2)] {
            body.put(WorkspaceStyle.card(), 24, CGFloat(y), 612, CGFloat(n * 42))
            for slot in 0..<n {
                let row = CGFloat(y + slot * 42)
                if slot > 0 { body.rule(70, row, 550) }
                let badge = NSImageView()
                badge.imageScaling = .scaleProportionallyUpOrDown
                body.put(badge, 40, row + 11, 20, 20)
                let name = WorkspaceStyle.text("", 13, .medium)
                body.put(name, 70, row + 11, 88, 21)
                let detail = WorkspaceStyle.text("", 13, .regular, .secondaryLabelColor)
                body.put(detail, 165, row + 11, 455, 21)
                indicators.append(badge)
                names.append(name)
                values.append(detail)
            }
        }
        body.put(power, 24, 469, 612, 19)

        historyHeader.frame = top.frame
        historyHeader.autoresizingMask = .maxYMargin
        historyHeader.isHidden = true
        panel.contentView?.addSubview(historyHeader)
        historyHeader.put(DialogIcon(symbol: "clock.arrow.circlepath"), 24, 22, 40, 40)
        historyHeader.put(WorkspaceStyle.text("本次被控记录", 19, .semibold), 76, 16, 560, 26)
        historyHeader.put(historyLevel, 76, 45, 560, 23)
        historyForm.frame = body.frame
        historyForm.autoresizingMask = .width

        journal.target = self
        journal.action = #selector(switchHistory)
        WorkspaceStyle.help(journal, "查看这次运行中最近的被控记录，帮助排查连接原因。不会启动新的连接。")
        bottom.putAction(journal, x: 24, width: 116)
        erase.target = self
        erase.action = #selector(clearHistory)
        erase.isHidden = true
        WorkspaceStyle.help(erase, "立即清空这次运行的被控记录，不能恢复。不会更改身份或授权。")
        bottom.putAction(erase, x: 148, width: 136)
        copy.target = self
        copy.action = #selector(copySummary)
        WorkspaceStyle.help(copy, "将检查结果复制到本机剪贴板，不包含设备名称、ID、服务器、屏幕名称或凭据。")
        bottom.putAction(copy, x: 148, width: 136)
        let refresh = WorkspaceButton("重新检查", symbol: "arrow.clockwise", kind: .secondary, target: self, action: #selector(check))
        WorkspaceStyle.help(refresh, "设置变更后重新读取本机状态。不会申请权限或试连。")
        bottom.putAction(refresh, x: 408, width: 122)
        let finish = WorkspaceButton("完成", kind: .primary, target: self, action: #selector(dismiss))
        finish.keyEquivalent = "\r"
        WorkspaceStyle.help(finish, "关闭检查窗口，保持当前被控状态和设置。")
        bottom.putAction(finish, x: 540, width: 96)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func render(_ report: HostReadiness) {
        if displayedHistory != nil { displayHistory() }
        if summary != report.summary { copy.rename("复制检查摘要") }
        summary = report.summary
        titleLabel.stringValue = report.headline
        note.stringValue = report.launchNote
        power.stringValue = report.powerNote
        for (i, item) in report.steps.enumerated() {
            let style: (String, NSColor, String) =
                switch item.mark {
                case .good: ("checkmark.circle.fill", WorkspaceStyle.positive, "已满足")
                case .needed: ("exclamationmark.circle.fill", WorkspaceStyle.caution, "需处理")
                case .optional: ("minus.circle", .secondaryLabelColor, "可选")
                case .waiting: ("clock.fill", WorkspaceStyle.caution, "待确认")
                }
            indicators[i].image = NSImage(systemSymbolName: style.0, accessibilityDescription: style.2)
            indicators[i].contentTintColor = style.1
            names[i].stringValue = item.name
            values[i].stringValue = item.message
            values[i].toolTip = item.message
        }
    }

    @objc func switchHistory() {
        let opening = displayedHistory == nil
        if opening {
            displayHistory()
        } else {
            displayedHistory = nil
            historyForm.subviews.forEach { $0.removeFromSuperview() }
        }
        viewport.documentView = opening ? historyForm : reportForm
        viewport.contentView.scroll(to: .zero)
        reportHeader.isHidden = opening
        historyHeader.isHidden = !opening
        copy.isHidden = opening
        erase.isHidden = !opening
        journal.rename(opening ? "返回检查" : "本次记录")
        journal.symbol = opening ? "chevron.left" : "clock.arrow.circlepath"
        WorkspaceStyle.help(journal, opening ? "返回待机检查，保留本次记录。" : "查看这次运行中最近的被控记录，不会启动新的连接。")
    }

    @objc func clearHistory() {
        guard displayedHistory != nil else { return }
        onClear?()
        displayHistory()
    }

    private func displayHistory() {
        let log = readHistory?() ?? HostHistory()
        erase.isEnabled = !log.entries.isEmpty
        let level: String =
            switch log.level {
            case .error: "仅错误"
            case .warning: "警告"
            case .info: "信息"
            case .debug: "调试"
            }
        historyLevel.stringValue = "记录级别 · " + level + "　按本机时间倒序显示，连续重复的事件会合并。"
        let text = log.summary
        guard text != displayedHistory else { return }
        displayedHistory = text
        let lines = text.components(separatedBy: "\n")
        historyForm.subviews.forEach { $0.removeFromSuperview() }
        let height = log.entries.isEmpty ? 246 : CGFloat(lines.count * 40)
        historyForm.frame.size.height = height + 48
        historyForm.put(WorkspaceStyle.card(), 24, 0, 612, height)
        if log.entries.isEmpty {
            let icon = NSImageView()
            icon.image = WorkspaceStyle.icon("clock.arrow.circlepath", .secondaryLabelColor, size: 30)
            icon.setAccessibilityElement(false)
            historyForm.put(icon, 306, 67, 48, 48)
            let empty = WorkspaceStyle.text(text, 14, .medium)
            empty.alignment = .center
            historyForm.put(empty, 40, 131, 580, 23)
        } else {
            for (i, line) in lines.enumerated() {
                let row = CGFloat(i * 40)
                if i > 0 { historyForm.rule(40, row, 580) }
                let label = WorkspaceStyle.text(line, 13)
                label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
                historyForm.put(label, 40, row + 10, 580, 21)
            }
        }
        historyForm.note("最多保留最近 48 条。切换服务器或退出应用后，记录会清空。", 24, height + 10, 612)
        viewport.contentView.scroll(to: .zero)
    }

    @objc private func check() { onRefresh?() }
    @objc private func dismiss() { close() }
    @objc private func copySummary() {
        NSPasteboard.general.clearContents()
        copy.rename(NSPasteboard.general.setString(summary, forType: .string) ? "已复制摘要" : "复制失败")
    }
    func windowDidBecomeKey(_ notification: Notification) { onRefresh?() }
    func windowWillClose(_ notification: Notification) { onClose?() }
}
