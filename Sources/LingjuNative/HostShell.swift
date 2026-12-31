import AppKit

/// Own the user-visible presence independently from the main list window.
/// The host ends on quit, user switching, sleep or loss of the required grant.
@MainActor
final class HostShell: NSObject {
    let host: HostCoordinator
    private weak var home: HomeWindowController?
    private var settingsWindow: HostWindowController?
    private var permissionGuide: PermissionGuide?
    private var peerWindow: PeerWindowController?
    private var indicator: NSStatusItem?
    private var sessionPanel: HostSessionPanel?
    private var filePanel: HostFilePanel?
    private var sleeping = false
    private var inactive = false
    private var wakeTask: Task<Void, Never>?
    private var wasEnabled = false
    private var wasDirect = false
    private var wasWaitingForDisplay = false

    // Host ownership outlives all visible windows. enabled includes address
    // listeners, suspended standby and a pending restoration after login.
    var blocksUpdateRestart: Bool {
        if sleeping || inactive || host.enabled || host.busy || host.session != nil || host.file != nil
            || settingsWindow?.blocksUpdateRestart == true || peerWindow?.blocksUpdateRestart == true {
            return true
        }
        guard let audit = host.environment.recheck else { return false }
        return audit.running || audit.screen.result == .checking || audit.screen.result == .choosing
            || audit.screen.chosen != nil
    }

    init(home: HomeWindowController, host: HostCoordinator) {
        self.home = home
        self.host = host
        super.init()
        home.observeHost = { [weak self] in self?.host.footprint ?? .inactive }
        home.openHost = { [weak self] in self?.open() }
        home.openFileRequest = { [weak self] in self?.showFileRequest() }
        home.openPeer = { [weak self] in self?.openDirect() }
        home.openPeerForSharing = { [weak self] in self?.presentDirectWindow(forSharing: true) }
        home.stopHost = { [weak self] in self?.stop() }
        home.disconnectHost = { [weak self] in self?.disconnect() }
        home.onSettingsSaved = { [weak self] in self?.settingsChanged() }
        host.onChange = { [weak self] in self?.refresh() }
        host.onInputStatus = { [weak self] in self?.sessionPanel?.updateInputStatus($0) }
        host.approvalTick = { [weak self] token, seconds in
            self?.sessionPanel?.updateCountdown(token: token, seconds: seconds)
            self?.filePanel?.updateCountdown(token: token, seconds: seconds)
        }
        host.environment.recheck?.changed = { [weak self] in
            guard let self else { return }
            settingsWindow?.refresh()
            permissionGuide?.render()
            if host.enabled { host.checkNow() }
        }
        host.showSession = { [weak self] request in self?.present(request) == true }
        host.showFiles = { [weak self] state in
            guard let self, !self.sleeping, !self.inactive, self.indicator?.button != nil, self.sessionPanel == nil
            else { return false }
            let panel = HostFilePanel(host: self.host)
            self.filePanel = panel
            return panel.present(state)
        }
        host.filesVisible = { [weak self] in self?.filePanel?.window?.isVisible == true }
        host.onFileProgress = { [weak self] state in self?.filePanel?.update(state) }
        host.onClipboardActivity = { [weak self] activity in self?.sessionPanel?.showSyncActivity(activity) }
        host.sessionVisible = { [weak self] in self?.sessionPanel?.window?.isVisible == true }
    }

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(sleep), name: NSWorkspace.willSleepNotification, object: nil)
        center.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(
            self, selector: #selector(deactivate), name: NSWorkspace.sessionDidResignActiveNotification, object: nil
        )
        center.addObserver(
            self, selector: #selector(activate), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(displayChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        do { try host.restore() } catch { host.stop(error) }
        refresh()
        resumeIfPossible()
    }

    @objc private func sleep() {
        sleeping = true
        wakeTask?.cancel()
        host.suspend()
    }
    @objc private func deactivate() {
        inactive = true
        wakeTask?.cancel()
        host.suspend()
    }
    @objc private func wake() {
        sleeping = false
        resumeIfPossible()
    }
    @objc private func activate() {
        inactive = false
        resumeIfPossible()
    }
    private func resumeIfPossible() {
        guard !sleeping && !inactive && host.canRetryStandby else { return }
        wakeTask?.cancel()
        wakeTask = Task { @MainActor [weak self] in
            // Retry only local display readiness and noninteractive Keychain
            // reads. There is no password retry or resumption of a session.
            for delay in [2, 5, 15, 30, 60] {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard let self, !self.sleeping, !self.inactive, self.host.enabled, !self.host.running else {
                    return
                }
                do { try self.host.wake() } catch {
                    self.refresh()
                    return
                }
                if self.host.running { return }
            }
        }
    }
    @objc private func retryStandby() {
        guard !sleeping, !inactive, host.canRetryStandby else { return }
        wakeTask?.cancel()
        do { try host.wake() } catch { refresh() }
        resumeIfPossible()
    }

    @objc private func displayChanged() {
        host.environment.recheck?.screen.displaysChanged()
        host.checkNow()
        permissionGuide?.render()
        if host.waitingForDisplay { resumeIfPossible() }
        settingsWindow?.settingsChanged()
    }

    private func settingsChanged() {
        host.checkNow()
        if let settings = try? host.storage.store.load() {
            host.updateHistoryScope(settings)
        } else {
            host.clearHistory()
        }
        if !host.enabled {
            do { try host.discardInactiveRestore() } catch { host.stop(error) }
        }
        settingsWindow?.settingsChanged()
        refresh()
    }

    @objc func openDirect() { presentDirectWindow(forSharing: false) }

    private func presentDirectWindow(forSharing: Bool) {
        do {
            if let peerWindow {
                peerWindow.refresh()
                peerWindow.showWindow(nil)
                NSApp.activate()
                return
            }
            let panel = try PeerWindowController(host: host)
            // Changing direction clears passwords. Only choose a side in a new form.
            if forSharing && !panel.hosting && !host.busy { panel.selectHost(true) }
            panel.connect = { [weak self] request, settings in
                guard let home = self?.home else { throw ViewerError.unavailable }
                try home.startPeer(request: request, settings: settings)
            }
            panel.onClose = { [weak self] in self?.peerWindow = nil }
            peerWindow = panel
            panel.showWindow(nil)
            NSApp.activate()
        } catch { home?.showWorkspaceError(error) }
    }

    func showPermissionGuide() {
        let panel = permissionGuide ?? PermissionGuide(
            read: host.environment.permissionReport,
            canRequest: { [weak self] in
                guard let self else { return false }
                return !host.enabled && !host.busy && host.session == nil
            },
            requestPost: host.environment.requestPostAccess,
            displays: host.environment.displays)
        permissionGuide = panel
        panel.openHost = { [weak self] in self?.open() }
        panel.onClose = { [weak self] in self?.permissionGuide = nil }
        panel.audit = host.environment.recheck
        panel.render()
        NSApp.activate()
        panel.showWindow(nil)
        panel.window?.makeKeyAndOrderFront(nil)
    }

    @objc func open() {
        if host.listener != nil { openDirect(); return }
        do {
            if let settingsWindow {
                settingsWindow.settingsChanged()
                NSApp.activate()
                settingsWindow.window?.deminiaturize(nil)
                settingsWindow.showWindow(nil)
                settingsWindow.window?.makeKeyAndOrderFront(nil)
                return
            }
            let panel = try HostWindowController(host: host)
            panel.openPermissionGuide = { [weak self] in self?.showPermissionGuide() }
            panel.openHealth = { [weak self] in self?.home?.performance() }
            panel.showSettings = { [weak self] in self?.home?.serverSettings() }
            panel.onClose = { [weak self] in self?.settingsWindow = nil }
            settingsWindow = panel
            NSApp.activate()
            panel.showWindow(nil)
            panel.window?.makeKeyAndOrderFront(nil)
        } catch { home?.showWorkspaceError(error) }
    }

    @objc func showHome() {
        home?.showWindow(nil)
        home?.window?.deminiaturize(nil)
        NSApp.activate()
    }
    @objc private func copyDeviceID() {
        guard host.enabled, let id = host.deviceID, let home, home.access.shareableID == id else { return }
        do { try home.refreshIfNeeded() } catch { return }
        guard home.access.shareableID == id else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(id, forType:.string)
    }
    @objc private func performance() {
        home?.performance()
        NSApp.activate()
    }
    @objc private func stop() {
        host.stop()
        if settingsWindow?.window?.isVisible != true { showHome() }
    }
    @objc private func disconnect() { host.disconnect() }
    @objc private func showSharingPanel() {
        guard let request = host.session else { return }
        _ = sessionPanel?.present(request, host: host)
    }
    @objc private func stopSync(_ item: NSMenuItem) {
        guard let token = item.representedObject as? UInt64, host.active?.token == token else { return }
        host.stopClipboardSync()
    }
    @objc private func stopAudio(_ item: NSMenuItem) {
        guard let token = item.representedObject as? UInt64, host.active?.token == token else { return }
        host.mute()
    }
    @objc func showFileRequest() {
        if let filePanel { filePanel.focusRequest() }
        else { open() }
    }
    @objc private func quit() { NSApp.terminate(nil) }

    private func present(_ request: HostOffer) -> Bool {
        guard !sleeping, !inactive, indicator?.button != nil else { return false }
        let panel = sessionPanel ?? HostSessionPanel()
        sessionPanel = panel
        panel.testingPeer = host.testingPeer
        panel.peerRoute = host.listener?.routeLabel
        panel.mute = { [weak self] in
            guard self?.host.active?.token == request.token else { return }
            self?.host.mute()
        }
        panel.decide = { [weak self] allow, audio in
            guard let self, self.host.pending?.token == request.token else { return }
            do { try self.host.allow(input: allow, audio: audio) } catch { self.host.stop(error) }
        }
        panel.exchange = { [weak self] sending in
            guard let self, self.host.active?.token == request.token else { return }
            self.exchange(sending: sending, token: request.token)
        }
        panel.stopSync = { [weak self] in
            guard self?.host.active?.token == request.token else { return }
            self?.host.stopClipboardSync()
        }
        panel.disconnect = { [weak self] in
            guard self?.host.session?.token == request.token else { return }
            self?.host.disconnect()
        }
        return panel.present(request, host: host)
    }

    private func exchange(sending: Bool, token: UInt64) {
        guard let panel = sessionPanel, let grant = host.active, grant.token == token,
            host.mayExchange, sending || host.textAvailable else { return }
        let revision = host.textRevision
        panel.beginExchange()
        Task { @MainActor [weak self, weak panel] in
            guard let self, let panel, self.sessionPanel === panel,
                let current = self.host.active, current.token == token, current.frameToken == grant.frameToken,
                self.host.mayExchange else { return }
            // A second offer can arrive between the click and this task.
            guard sending || (self.host.textRevision == revision && self.host.textAvailable) else {
                panel.refresh(current.offer, host: self.host)
                return
            }
            let result: String
            do {
                let completed = try await self.host.exchangeText(sending: sending, board: MacTextBoard()) { count in
                    try ManualTextPrompt.confirm(sending: sending, count: count, peer: current.offer.peer)
                }
                result = ManualTextPrompt.result(sending: sending, completed: completed)
            } catch {
                result = error.localizedDescription
            }
            guard self.sessionPanel === panel, self.host.active?.frameToken == current.frameToken,
                self.host.active?.token == token, self.host.mayExchange,
                self.host.textRevision == revision || (!self.host.textAvailable && !self.host.textExpired)
            else { return }
            panel.showTextResult(result)
        }
    }

    private func refresh() {
        peerWindow?.refresh()
        if let filePanel {
            if let state = host.file {
                filePanel.update(state)
            } else {
                filePanel.dismiss()
                self.filePanel = nil
            }
        }
        if let panel = sessionPanel {
            if let request = host.session {
                panel.refresh(request, host: host)
            } else {
                panel.window?.orderOut(nil)
                panel.close()
                sessionPanel = nil
            }
        }
        if !wasWaitingForDisplay && host.waitingForDisplay { resumeIfPossible() }
        wasWaitingForDisplay = host.waitingForDisplay
        if wasEnabled && !wasDirect && !host.enabled {
            try? settingsWindow?.loadRecord()
        }
        wasEnabled = host.enabled
        wasDirect = host.listener != nil
        settingsWindow?.refresh()
        permissionGuide?.render()
        home?.updateHost(LocalAccess(
            id: host.deviceID, enabled: host.enabled, listening: host.registered,
            connected: host.session != nil || host.file != nil, awaiting: host.awaitingApproval,
            status: host.status, detail: host.detail, warning: host.warning, direct: host.listener != nil,
            hasIncomingFile: host.file != nil))
        guard host.enabled else {
            if let indicator { NSStatusBar.system.removeStatusItem(indicator) }
            indicator = nil
            return
        }
        let item = indicator ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        indicator = item
        let live = host.session != nil || host.file != nil
        let symbol = NSImage(
            systemSymbolName: live ? "display" : "desktopcomputer", accessibilityDescription: Identity.name)
        item.button?.image = live ? symbol : (Identity.menuIcon ?? symbol)
        item.button?.setAccessibilityLabel(Identity.name + "，" + host.status)
        item.button?.imagePosition = .imageLeading
        item.button?.title = live || host.listener != nil ? " " + host.status : (host.registered ? " 待机" : " " + host.status)
        if let button = item.button {
            WorkspaceStyle.help(button, Identity.name + " · " + host.detail + "。点按查看共享状态、断开连接或停止被控。")
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: Identity.chinese + " · " + host.status, action: nil, keyEquivalent: "").isEnabled = false
        if let id = home?.access.shareableID {
            let copy = menu.addItem(withTitle: "复制本机 ID　" + Device.prettyID(id), action: #selector(copyDeviceID), keyEquivalent: "")
            copy.target = self
            copy.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            copy.toolTip = "将本机设备 ID 复制到剪贴板，不会自动发给别人。只分享给你信任的人。"
        }
        menu.addItem(.separator())
        func add(_ text: String, _ symbol: String, _ selector: Selector, _ help: String, token: UInt64? = nil) {
            let entry = menu.addItem(withTitle: text, action: selector, keyEquivalent: "")
            entry.target = self
            entry.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            entry.toolTip = help
            entry.representedObject = token
        }
        if host.canRetryStandby && !sleeping && !inactive {
            add("重新检查待机条件", "arrow.clockwise", #selector(retryStandby), "重新检查屏幕和已保存的授权。条件满足后恢复待机。")
        }
        if host.file != nil {
            add("显示文件请求", "doc", #selector(showFileRequest), "找回文件传输窗口，在那里选择文件、接收或拒绝。")
        }
        if let grant = host.active {
            add("显示共享浮窗", "macwindow", #selector(showSharingPanel), "找回共享窗口，查看谁在访问这台 Mac 和本次允许的操作。")
            if host.canStopClipboardSync {
                add("停止自动同步", "clipboard", #selector(stopSync(_:)),
                    "不再自动收发复制的文字，屏幕仍共享。需要重新连接才能再次开启。", token: grant.token)
            }
            if grant.audio {
                add("停止系统声音", "speaker.slash", #selector(stopAudio(_:)),
                    "停止把声音传给对方，保留屏幕共享。下次连接可重新选择。", token: grant.token)
            }
        }
        if live {
            add(host.awaitingApproval ? "拒绝本次请求" : "立即断开", "xmark.circle", #selector(disconnect),
                host.awaitingApproval ? "拒绝这次访问。认不出来的请求建议拒绝。" : "立即结束这次访问。要阻止之后的访问，请选「停止被控」。")
            menu.addItem(.separator())
        }
        add("打开主窗口", "rectangle.split.2x1", #selector(showHome), "返回设备列表，查看本机状态或连接另一台 Mac。")
        add("按地址连接…", "network", #selector(openDirect), "通过地址连接，或临时允许对方通过地址访问。打开窗口不会自动开始共享。")
        if host.listener == nil {
            add("本机被控…", "lock.shield", #selector(open), "查看本机允许别人访问哪些内容。初次使用建议选「每次询问」。")
        }
        add("本机性能…", "waveform.path.ecg", #selector(performance), "查看内存和编解码性能。可以用生成的测试图离线测评。")
        menu.addItem(.separator())
        add("停止被控", "stop.circle", #selector(stop), "断开本机正在接收的访问并取消恢复待机。下次需要手动开启。")
        add("退出\(Identity.chinese)", "power", #selector(quit), "结束所有连接并退出应用。")
        item.menu = menu
    }

    func shutdown() {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        wakeTask?.cancel()
        host.environment.recheck?.changed = nil
        host.approvalTick = nil
        host.onChange = nil
        host.showSession = nil
        host.showFiles = nil
        host.onFileProgress = nil
        host.onClipboardActivity = nil
        host.filesVisible = nil
        filePanel?.dismiss()
        filePanel = nil
        peerWindow?.close()
        peerWindow = nil
        host.shutdown()
        sessionPanel?.close()
        sessionPanel = nil
        permissionGuide?.close()
        permissionGuide = nil
        settingsWindow?.close()
        settingsWindow = nil
        if let indicator { NSStatusBar.system.removeStatusItem(indicator) }
        indicator = nil
    }
}
