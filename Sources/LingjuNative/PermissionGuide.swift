import AppKit

/// Each value is a fresh observation of this process. A similarly named
/// row in System Settings never overrides a denied preflight.
struct PermissionReport: Equatable {
    let recording: Bool
    let trusted: Bool
    let post: Bool
    var conflicts: Int32 = 0

    var summary: String {
        let screen = conflicts & 1 != 0 ? "待核" : (recording ? "已允许" : "预检未过")
        let ax = conflicts & 2 != 0 ? "待核" : (trusted ? "已信任" : "未信任")
        let keys = conflicts & 4 != 0 ? "待核" : (post ? "已允许" : "未允许")
        return "录屏 \(screen)  ·  全局辅助功能 \(ax)  ·  发送键鼠 \(keys)"
    }

    var nextStep: String {
        if conflicts != 0 { return "同一副本两次读数不一致，待核权限不用于开启共享。" }
        return switch (recording, post) {
        case (false, false): "请验证录屏。控制还需允许发送键鼠。"
        case (false, true): "请在「权限与副本」中验证录屏。"
        case (true, false): "可查看。要控制还缺发送键鼠权限。"
        case (true, true): "系统检查通过。控制仍需本机授权。"
        }
    }

    var explanation: String {
        if conflicts != 0 { return "待核项目的查询结果不一致，不能据此判定系统设置中的开关状态。" }
        if !post && trusted {
            return "辅助功能已信任，但系统仍未允许此副本发送键鼠事件。"
        }
        if post && !trusted {
            return "未获全局辅助功能信任。此副本已获发送事件许可，仍须在目标 App 实测。"
        }
        return "录屏用于共享桌面。控制键鼠需要系统允许此副本发送事件。"
    }
}

extension HostEnvironment {
    func canCapture() -> Bool {
        recheck?.screen.chosen == nil && recheck?.screen.result != .choosing && preflightPassed()
    }
    private func preflightPassed() -> Bool {
        screenAccess() && recheck?.permitsScreen != false
            && recheck?.screen.result != .denied && recheck?.screen.result != .checking
    }
    func canTryScreenKit(_ options: HostOptions, screens: [HostDisplay]) -> Bool {
        guard let recheck, recheck.permitsScreen else { return false }
        return recheck.screen.permitsAttempt(options, screens: screens)
    }
    func canPost() -> Bool { inputAccess() && recheck?.permitsPost != false }
    func permissionReport() -> PermissionReport {
        PermissionReport(recording: preflightPassed(), trusted: accessibilityTrust(), post: canPost(),
                         conflicts: recheck?.conflicts ?? 0)
    }
}

/// Launch Services knows about other app locations, not their privacy
/// grants. Do not scan disks or attempt to read the system privacy database.
struct RunningCopy {
    let url: URL
    let otherCount: Int
    var installedElsewhere = 0
    var expectedName = "Nearwing.app"

    static func otherLocations(current: URL, registered: [URL]) -> Int {
        let me = current.standardizedFileURL.path
        return Set(registered.filter { $0.isFileURL && $0.pathExtension.lowercased() == "app" }
            .map { $0.standardizedFileURL.path }.filter { $0 != me }).count
    }

    static func displayPath(_ url: URL, home: URL) -> String {
        let path = url.standardizedFileURL.path
        let prefix = home.standardizedFileURL.path + "/"
        guard path.hasPrefix(prefix) else { return path }
        return "~/" + path.dropFirst(prefix.count)
    }

    @MainActor static func current() -> Self {
        let current = Bundle.main
        let pid = ProcessInfo.processInfo.processIdentifier
        let peers = current.bundleIdentifier.map {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0)
                .filter { $0.processIdentifier != pid && !$0.isTerminated }
        } ?? []
        let registered = current.bundleIdentifier.map {
            NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0)
        } ?? []
        return Self(url: current.bundleURL, otherCount: peers.count,
                    installedElsewhere: otherLocations(current: current.bundleURL, registered: registered),
                    expectedName: Identity.expectedBundleName)
    }

    var guidance: String {
        if url.pathComponents.contains("AppTranslocation") {
            return "当前处于系统临时路径。退出后从固定安装位置打开并复查。"
        }
        if url.lastPathComponent != expectedName {
            return "当前名称与 \(expectedName) 不符。先核对路径，勿删除正在使用的副本。"
        }
        if otherCount > 0 {
            return "另有 \(otherCount) 个同标识实例正在运行。系统还登记了 \(installedElsewhere) 个其他位置。请先核对路径，避免选错。"

        }
        if installedElsewhere > 0 {
            return "系统还登记了 \(installedElsewhere) 个其他位置，可能包含旧副本。无法从名称判断授权归属。"
        }
        return "请从同一固定位置启动，避免每次解压后换副本。"
    }
}

@MainActor
final class PermissionGuide: NSWindowController, NSWindowDelegate {
    private let displays: @MainActor () -> [HostDisplay]
    private let query: @MainActor () async -> ScreenVerification.Result
    private let list = NSScrollView()
    private var choices: [(screen: HostDisplay, button: NSButton)] = []
    private let read: () -> PermissionReport
    private let locate: () -> RunningCopy
    private let reveal: (URL) -> Void
    private let copyPath: (String) -> Bool
    private let openRecording: () -> Bool
    private let openInput: () -> Bool
    private let canRequest: () -> Bool
    private let requestPost: () -> Bool
    private let requestAX: () -> Void
    private let generalTrust: () -> Bool
    private let signature = PermissionReport.signingLabel()
    private let scope = NSTextField(labelWithString: "")
    private let sendButton = NSButton(title: "请求发送键鼠…", target: nil, action: nil)
    private let axButton = NSButton(title: "请求全局辅助功能…", target: nil, action: nil)
    private let pickerPanel = NSButton(title: "选屏面板…", target: nil, action: nil)
    private let pickScreen = NSButton(title: "系统选屏…", target: nil, action: nil)
    private let openHostButton = NSButton(title: "被控设置…", target: nil, action: nil)
    var openHost: (() -> Void)?
    private let verifyScreen = NSButton(title: "验证录屏…", target: nil, action: nil)
    private let screenResult = NSTextField(wrappingLabelWithString: "")
    private let repair = NSTextField(wrappingLabelWithString: "")
    private var requestedAX = false
    private var requestedPost = false
    private let copyButton = NSButton(title: "复制当前路径", target: nil, action: nil)
    private let screenButton = NSButton(title: "打开录屏设置…", target: nil, action: nil)
    private let path = NSTextField(labelWithString: "")
    private let instances = NSTextField(wrappingLabelWithString: "")
    private let result = NSTextField(labelWithString: "")
    private let advice = NSTextField(wrappingLabelWithString: "")
    private let checked = NSTextField(labelWithString: "")
    weak var audit: PermissionRecheck?
    var onClose: (() -> Void)?

    init(read: @escaping () -> PermissionReport, locate: @escaping () -> RunningCopy = { .current() },
         reveal: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
         copyPath: @escaping (String) -> Bool = { path in
            NSPasteboard.general.clearContents()
            return NSPasteboard.general.setString(path, forType: .string)
         },
         openRecording: @escaping () -> Bool = {
            guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
            else { return false }
            return NSWorkspace.shared.open(url)
         },
         openInput: @escaping () -> Bool = {
            guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            else { return false }
            return NSWorkspace.shared.open(url)
         },
         canRequest: @escaping () -> Bool = { false },
         requestPost: @escaping () -> Bool = { false },
         requestAX: @escaping () -> Void = { PermissionReport.promptForAllApps() },
         generalTrust: @escaping () -> Bool = { AXIsProcessTrusted() },
         displays: @escaping @MainActor () -> [HostDisplay] = HostDisplay.available,
         query: @escaping @MainActor () async -> ScreenVerification.Result = ScreenVerification.query) {
        self.displays = displays
        self.query = query
        self.openInput = openInput
        self.canRequest = canRequest
        self.requestPost = requestPost
        self.requestAX = requestAX
        self.generalTrust = generalTrust
        self.copyPath = copyPath
        self.openRecording = openRecording
        self.read = read
        self.locate = locate
        self.reveal = reveal
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 760),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: true)
        panel.title = "权限与副本 · " + Identity.buildLabel
        panel.collectionBehavior.insert(.moveToActiveSpace)
        panel.setAccessibilityIdentifier("permission-copy-guide")
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = WorkspaceStyle.canvas
        super.init(window: panel)
        panel.delegate = self
        let (top, form, bottom, _) = HostForm.install(in: panel, header: 120, minimum: 568)
        top.put(DialogIcon(symbol: "lock.shield"), 24, 22, 40, 40)
        top.put(WorkspaceStyle.text("系统权限", 19, .semibold), 76, 16, 128, 26)
        checked.font = .systemFont(ofSize: 12, weight: .medium)
        checked.textColor = .secondaryLabelColor
        checked.alignment = .right
        checked.setAccessibilityIdentifier("permission-check-time")
        top.put(checked, 210, 20, 446, 21)
        result.font = .systemFont(ofSize: 13, weight: .medium)
        result.setAccessibilityIdentifier("permission-guide-status")
        top.put(result, 76, 45, 580, 22)
        advice.setAccessibilityIdentifier("permission-next-step")
        advice.font = .systemFont(ofSize: 13)
        advice.textColor = .secondaryLabelColor
        top.put(advice, 76, 71, 580, 39)

        form.section("共享屏幕", "display", 24, 4, 172)
        screenButton.target = self
        screenButton.action = #selector(openScreenSettings)
        screenButton.setAccessibilityIdentifier("open-screen-settings")
        WorkspaceStyle.help(screenButton, "持续共享桌面才需要允许录屏。打开系统的录屏与系统录音页面，由你选择是否授权。")
        form.putButton(screenButton, x: 497, centerY: 16, width: 159)
        form.put(WorkspaceStyle.card(), 24, 36, 632, 170)
        list.drawsBackground = false
        list.autohidesScrollers = true
        list.hasVerticalScroller = true
        list.setAccessibilityIdentifier("local-display-list")
        list.setAccessibilityLabel("本机可选显示器")
        form.put(list, 36, 44, 608, 64)
        screenResult.font = .systemFont(ofSize: 13)
        screenResult.setAccessibilityIdentifier("screen-kit-result")
        screenResult.isSelectable = true
        form.put(screenResult, 40, 115, 600, 41)
        openHostButton.target = self
        openHostButton.action = #selector(goToHost)
        openHostButton.setAccessibilityIdentifier("open-host-after-picking")
        WorkspaceStyle.help(openHostButton, "回到被控设置核对共享内容。仍需你确认开启后才能接听。")
        form.putButton(openHostButton, x: 484, centerY: 178, width: 160)
        pickScreen.target = self
        pickScreen.action = #selector(chooseForSession)
        pickScreen.setAccessibilityIdentifier("choose-session-display")
        pickScreen.keyEquivalent = "d"
        pickScreen.keyEquivalentModifierMask = [.command, .option]
        form.putButton(pickScreen, x: 36, centerY: 178, width: 148)
        pickerPanel.target = self
        pickerPanel.action = #selector(chooseForSession)
        pickerPanel.setAccessibilityIdentifier("choose-session-panel")
        WorkspaceStyle.help(pickerPanel, "如果系统选屏没反应，可从 macOS 共享面板选一块屏幕。先收起不想给对方看的内容。")
        form.putButton(pickerPanel, x: 192, centerY: 178, width: 148)
        verifyScreen.target = self
        verifyScreen.action = #selector(checkScreenKit)
        verifyScreen.setAccessibilityIdentifier("verify-screen-kit")
        verifyScreen.keyEquivalent = "s"
        verifyScreen.keyEquivalentModifierMask = [.command, .option]
        WorkspaceStyle.help(verifyScreen, "向系统查询可共享的显示器，可能提示你授权。不会启动录屏或发送画面（⌥⌘S）。")
        form.putButton(verifyScreen, x: 484, centerY: 178, width: 160)

        form.section("键盘与鼠标", "keyboard", 24, 220, 250)
        form.put(WorkspaceStyle.card(), 24, 252, 632, 124)
        repair.setAccessibilityIdentifier("permission-repair-step")
        repair.font = .systemFont(ofSize: 13)
        form.put(repair, 40, 263, 600, 41)
        form.note("仅查看时无需键鼠权限。全局辅助功能可控制整台 Mac 和所有应用，建议保持关闭。", 40, 308, 600)
        sendButton.target = self
        sendButton.action = #selector(askPost)
        sendButton.setAccessibilityIdentifier("guide-request-post")
        sendButton.keyEquivalent = "k"
        sendButton.keyEquivalentModifierMask = [.command, .option]
        WorkspaceStyle.help(sendButton, "需要远程操作时，优先请求发送鼠标和键盘事件。关闭时对方无法远程操作，无需输入监控（⌥⌘K）。")
        form.putButton(sendButton, x: 36, centerY: 349, width: 159)
        axButton.target = self
        axButton.action = #selector(askAX)
        axButton.setAccessibilityIdentifier("guide-request-all-ax")
        WorkspaceStyle.help(axButton, "建议保持关闭。只有确需控制整台 Mac 和所有应用时再申请，授权后仍需核对发送键鼠是否可用。")
        form.putButton(axButton, x: 203, centerY: 349, width: 186)
        let settings = NSButton(title: "打开辅助功能设置…", target: self, action: #selector(openInputSettings))
        settings.setAccessibilityIdentifier("open-input-settings")
        settings.keyEquivalent = "a"
        settings.keyEquivalentModifierMask = [.command, .option]
        WorkspaceStyle.help(settings, "前往系统设置核对当前应用的控制范围。建议只允许需要的应用，不自动更改开关（⌥⌘A）。")
        form.putButton(settings, x: 440, centerY: 349, width: 204)

        form.section("当前运行的副本", "app.dashed", 24, 390, 246)
        let finder = NSButton(title: "在访达中显示", target: self, action: #selector(showCopy))
        finder.setAccessibilityIdentifier("reveal-running-copy")
        WorkspaceStyle.help(finder, "在访达中选中这次打开的应用，帮你核对系统授权时该选哪个副本。")
        form.putButton(finder, x: 356, centerY: 402, width: 148)
        copyButton.target = self
        copyButton.action = #selector(copyRunningPath)
        copyButton.setAccessibilityIdentifier("copy-running-path")
        WorkspaceStyle.help(copyButton, "将当前应用的完整路径复制到本机剪贴板。路径可能包含你的用户名，建议不要转发。")
        form.putButton(copyButton, x: 512, centerY: 402, width: 144)
        form.put(WorkspaceStyle.card(), 24, 422, 632, 138)
        path.isSelectable = true
        path.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        path.lineBreakMode = .byTruncatingMiddle
        path.setAccessibilityIdentifier("running-bundle-path")
        form.put(path, 40, 433, 600, 21)
        instances.setAccessibilityIdentifier("running-copy-hint")
        instances.font = .systemFont(ofSize: 13)
        form.put(instances, 40, 457, 600, 38)
        scope.font = .systemFont(ofSize: 12)
        scope.textColor = .secondaryLabelColor
        scope.setAccessibilityIdentifier("permission-ax-scope")
        form.put(scope, 40, 497, 600, 20)
        form.note("系统设置点 ＋ 后可用 ⇧⌘G 粘贴路径。无需输入监控。只将已退出的多余副本移到废纸篓，不要重置身份。", 40, 519, 600, height: 36)

        let retry = WorkspaceButton("重新检查", symbol: "arrow.clockwise", kind: .primary, target: self, action: #selector(recheck))
        retry.keyEquivalent = "r"
        retry.keyEquivalentModifierMask = .command
        retry.setAccessibilityIdentifier("permission-guide-refresh")
        WorkspaceStyle.help(retry, "重新读取这个副本的权限，不会申请新授权。改过系统设置后按 ⌘R 复查。")
        bottom.putAction(retry, x: 524, width: 132)
        let done = WorkspaceButton("关闭", kind: .secondary, target: self, action: #selector(dismissPanel))
        done.keyEquivalent = "\u{1b}"
        WorkspaceStyle.help(done, "关闭此窗口。尚在进行的验证或选屏会取消，已获得的系统权限不变。")
        bottom.putAction(done, x: 418, width: 96)
        recheck()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    @objc func recheck() {
        audit?.refresh()
        render()
    }

    // Use real buttons, not a pop-up menu or a system overlay. Keep the
    // exact display snapshot a button represented at the time of the click.
    private func displayButtons(enabled: Bool) {
        let screens = displays()
        if list.documentView == nil || screens != choices.map(\.screen) {
            let doc = HostForm(frame: NSRect(x: 0, y: 0, width: list.contentSize.width,
                                             height: max(64, CGFloat(screens.count * 32))))
            doc.autoresizingMask = .width
            choices = screens.enumerated().map { index, screen in
                let pixels = "\(Int(screen.pixels.width)) × \(Int(screen.pixels.height))"
                let title = "选择 \(index + 1) · \(screen.name)    \(pixels)"
                let button = NSButton(title: title, target: self, action: #selector(chooseLocalDisplay))
                doc.putButton(button, x: 0, centerY: screens.count == 1 ? 32 : CGFloat(index * 32 + 16),
                              width: doc.bounds.width)
                button.autoresizingMask = .width
                button.lineBreakMode = .byTruncatingMiddle
                button.setAccessibilityIdentifier("choose-local-display-\(screen.id)")
                button.setAccessibilityLabel(title)
                WorkspaceStyle.help(button, "只选需要分享的屏幕。检查 \(screen.name) · \(pixels) 的录屏许可，不会自动开启被控。")
                return (screen, button)
            }
            if screens.isEmpty {
                let empty = NSTextField(labelWithString: "未检测到显示器。请接入或唤醒显示器后按 ⌘R。")
                empty.frame = NSRect(x: 6, y: 21, width: 574, height: 22)
                doc.addSubview(empty)
            }
            list.documentView = doc
        }
        for choice in choices { choice.button.isEnabled = enabled }
    }

    @objc private func chooseLocalDisplay(_ sender: NSButton) {
        guard canRequest(), let audit, audit.permitsScreen, sender.isEnabled,
              let choice = choices.first(where: { $0.button === sender }) else { return }
        audit.screen.chooseInApp(choice.screen, available: displays, query: query)
        render()
    }

    func render() {
        let copy = locate()
        checked.stringValue = audit?.label ?? "按 ⌘R 重新读取当前副本的权限。"
        let report = read()
        path.stringValue = RunningCopy.displayPath(copy.url, home: FileManager.default.homeDirectoryForCurrentUser)
        path.toolTip = path.stringValue
        copyButton.title = "复制当前路径"
        copyButton.isEnabled = !copy.url.pathComponents.contains("AppTranslocation")
        instances.stringValue = copy.guidance
        instances.textColor = (copy.otherCount > 0 || copy.installedElsewhere > 0) ? WorkspaceStyle.caution : .secondaryLabelColor
        result.stringValue = report.summary
        advice.stringValue = report.nextStep + "\n" + report.explanation
        let general = generalTrust() ? "已信任（可能限部分 App）" : "未信任"
        scope.stringValue = signature + "  ·  常规辅助功能 " + general
        let idle = canRequest()
        let check = audit?.screen.result ?? .idle
        let picking = check == .choosing || audit?.screen.chosen != nil || audit?.screen.checkingChoice == true
        verifyScreen.isEnabled = idle && audit != nil && check != .checking && !picking
        displayButtons(enabled: verifyScreen.isEnabled && report.conflicts & 1 == 0)
        verifyScreen.isHidden = audit?.screen.chosen != nil
        openHostButton.isHidden = !verifyScreen.isHidden
        openHostButton.isEnabled = openHost != nil && idle && report.conflicts & 1 == 0
        pickScreen.title = picking ? "取消选屏" : "系统选屏…"
        WorkspaceStyle.help(pickScreen, picking ? "放弃这次选屏，已有系统权限保持不变。" :
            "临时共享推荐只选一块屏幕。整屏内容都可能可见，请先收起私人信息（⌥⌘D）。")
        screenResult.stringValue = audit?.screen.message ?? check.message
        if picking {
            pickScreen.isEnabled = idle
        } else if #available(macOS 15.2, *) {
            pickScreen.isEnabled = idle && audit != nil && check != .checking
        } else { pickScreen.isEnabled = false }
        pickerPanel.isEnabled = pickScreen.isEnabled && !picking
        if picking && report.conflicts & 1 == 0 {
            advice.stringValue = (audit?.screen.systemSelection == nil
                ? "应用内选择仅供一次手动共享。开始前请收起敏感窗口。"
                : "系统选屏可供本次待机尝试复用。开始前请收起敏感窗口。")
                + (report.post ? "" : "\n要控制鼠标和键盘，还需系统允许发送键鼠。")
        }
        if case .displays(let ids) = check, !ids.isEmpty, !report.recording, report.conflicts & 1 == 0 {
            advice.stringValue = "录屏预检未通过，但系统已列出显示器。仅限本次手动确认。"
                + (report.post ? "" : "\n控制还需允许发送键鼠。")
        }
        sendButton.isEnabled = idle && !report.post && report.conflicts & 4 == 0
        axButton.isEnabled = sendButton.isEnabled && !report.trusted && report.conflicts & 2 == 0
        if report.post { requestedPost = false }
        if report.trusted { requestedAX = false }
        if report.conflicts & 6 != 0 {
            repair.stringValue = "两次键鼠读数有差异。请按 ⌘R 复核，必要时退出后从下方路径重开。"
        } else if report.post {
            repair.stringValue = "系统已允许发送事件，无需扩大辅助功能范围。实际控制仍需本机同意，并在目标 App 中验证。"
        } else if !idle {
            repair.stringValue = "请先结束会话、停止被控并等待本机验证结束，再请求键鼠权限。"
        } else if report.trusted {
            repair.stringValue = "全局辅助功能已信任。请单独点「请求发送键鼠」，处理系统提示后按 ⌘R。仍未允许时不要反复添加。"
        } else if requestedAX {
            repair.stringValue = "请本人处理系统提示。未弹窗时打开辅助功能设置，核对本版本及控制范围。返回后按 ⌘R，若仍缺发送权限，单独请求发送键鼠。"
        } else if requestedPost {
            repair.stringValue = "处理系统提示后按 ⌘R。若仍未允许且需要控制所有 App，可点「请求全局辅助功能」，由本人确认整台 Mac 的控制范围。"
        } else {
            repair.stringValue = "先点「请求发送键鼠」。若系统的 ＋ 无法操作且确需控制整台 Mac 和所有 App，可由当前副本直接请求全局辅助功能，需本人批准。"
        }
    }

    @objc private func copyRunningPath() {
        let current = locate().url
        guard current.isFileURL, !current.pathComponents.contains("AppTranslocation") else { return }
        copyButton.title = copyPath(current.path) ? "路径已复制" : "复制失败"
    }
    @objc private func openScreenSettings() {
        if !openRecording() { checked.stringValue = "请打开系统设置 → 隐私与安全性 → 录屏与系统录音。" }
    }

    @objc private func goToHost() {
        guard canRequest(), audit?.screen.chosen != nil, let openHost else { return }
        close()
        openHost()
    }

    @objc private func chooseForSession(_ sender: NSButton) {
        guard canRequest(), let audit else { return }
        if audit.screen.chosen != nil || audit.screen.result == .choosing || audit.screen.checkingChoice {
            audit.screen.cancelPicker()
        } else {
            guard #available(macOS 15.2, *), let window else { return }
            audit.screen.choose(using: AttendedDisplayPicker(window: window, usePanel: sender === pickerPanel))
        }
        render()
    }

    @objc private func checkScreenKit() {
        guard canRequest(), let audit else { return }
        audit.screen.start(query: query)
        render()
    }

    @objc private func askPost() {
        let report = read()
        guard canRequest(), !report.post, report.conflicts & 4 == 0 else { render(); return }
        requestedPost = true
        _ = requestPost()
        recheck()
    }
    @objc private func askAX() {
        let report = read()
        guard canRequest(), !report.post, !report.trusted, report.conflicts & 6 == 0 else { render(); return }
        requestedAX = true
        requestAX()
        recheck()
    }
    @objc private func openInputSettings() {
        if !openInput() { repair.stringValue = "请打开系统设置 → 隐私与安全性 → 辅助功能，核对当前版本的控制范围。" }
    }

    @objc private func showCopy() { reveal(locate().url) }
    @objc private func dismissPanel() { close() }
    func windowDidBecomeKey(_ notification: Notification) { recheck() }
    func windowWillClose(_ notification: Notification) {
        if audit?.screen.result == .checking || audit?.screen.result == .choosing { audit?.screen.reset() }
        onClose?()
    }
}
