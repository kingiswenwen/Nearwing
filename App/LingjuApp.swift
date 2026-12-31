import AppKit

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var home: HomeWindowController?
    private var guide: WelcomeGuide?
    private var networkCheck: NetworkCheckPanel?
    private var sharing: HostShell?
    private var pendingImport: [URL]?
    #if NEARWING_SPARKLE
    private var updates: NearwingUpdater?

    private func configureUpdates(menu: NSMenu, store: SettingsStore, controller: HomeWindowController) {
        let updater = NearwingUpdater(policy: {
            let settings = try? store.load()
            return UpdatePolicy(configured: settings?.server != nil, enabled: settings?.automaticUpdates == true)
        }, blocksRestart: { [weak self] in
            guard let self, let home, let sharing else { return true }
            return home.blocksUpdateRestart || sharing.blocksUpdateRestart || networkCheck?.running == true
                || NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil }
        })
        updates = updater
        let item = menu.insertItem(withTitle: "检查更新…", action: #selector(NearwingUpdater.checkForUpdates),
                                   keyEquivalent: "", at: 1)
        item.target = updater
        let help = "从邻翼的发布页检查新版本。自动更新可在「设置 → 通用」调整。"
        item.toolTip = help
        updater.onStagedChange = { [weak item] staged in
            item?.title = staged ? "更新已就绪…" : "检查更新…"
            item?.toolTip = staged ? "新版本会在正常退出时安装。点此查看更新。" : help
        }
        updater.showNotice = { title, detail in
            let alert = WorkspaceStyle.alert("arrow.down.circle")
            alert.messageText = title
            alert.informativeText = detail
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
        // Keep the host's existing callback. Both observers need the saved
        // configuration after edits, import, reset or a disk refresh.
        let hostSettings = controller.onSettingsSaved
        controller.onSettingsSaved = { [weak updater] in
            hostSettings?()
            updater?.synchronize()
        }
        updater.synchronize()
    }
    #endif

    // Launch Services can deliver a document before the main window is ready.
    // A local import can only show a preview, never dial or enable hosting.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard home != nil else {
            // Multiple documents must not replace one another before launch.
            pendingImport = pendingImport == nil ? urls : []
            return
        }
        receive(urls)
    }

    private func receive(_ urls: [URL]) {
        guard let home else { return }
        guard NSApp.modalWindow == nil else {
            NSSound.beep()
            return
        }
        guard urls.count == 1, let url = urls.first,
            url.pathExtension.lowercased() == ServerExchange.fileExtension
        else {
            home.showWorkspaceError(SettingsIssue.format)
            return
        }
        sharing?.showHome()
        home.receiveProfile(url)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let app = NSApplication.shared
        let menu = NSMenu()
        let application = NSMenu(title: Identity.name)
        application.addItem(withTitle: "关于" + Identity.name, action: #selector(showAbout), keyEquivalent: "")
            .target = self
        application.addItem(.separator())
        application.addItem(withTitle: "设置…", action: #selector(openSettings), keyEquivalent: ",").target = self
        application.addItem(.separator())
        application.addItem(withTitle: "隐藏\(Identity.chinese)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        application.addItem(
            withTitle: "退出\(Identity.chinese)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(withTitle: application.title, action: nil, keyEquivalent: "").submenu = application
        let devices = NSMenu(title: "设备")
        devices.addItem(withTitle: "远程桌面", action: #selector(desktop), keyEquivalent: "1").target = self
        devices.addItem(withTitle: "文件传输", action: #selector(files), keyEquivalent: "2").target = self
        let request = devices.addItem(withTitle: "显示来访文件请求", action: #selector(showFileRequest), keyEquivalent: "2")
        request.keyEquivalentModifierMask = [.command, .shift]
        request.target = self
        devices.addItem(withTitle: "我的设备", action: #selector(devicesPage), keyEquivalent: "3").target = self
        devices.addItem(withTitle: "搜索设备", action: #selector(searchDevices), keyEquivalent: "f").target = self
        devices.addItem(.separator())
        devices.addItem(withTitle: "输入设备 ID…", action: #selector(focusID), keyEquivalent: "k").target = self
        devices.addItem(withTitle: "按地址连接…", action: #selector(openDirect), keyEquivalent: "j").target = self
        let quick = NSMenu(title: "快速连接")
        quick.delegate = self
        devices.addItem(withTitle: quick.title, action: nil, keyEquivalent: "").submenu = quick
        devices.addItem(withTitle: "被控设置…", action: #selector(openHost), keyEquivalent: "b").target = self
        devices.addItem(withTitle: "添加设备…", action: #selector(addDevice), keyEquivalent: "n").target = self
        devices.addItem(.separator())
        devices.addItem(withTitle: "本机性能…", action: #selector(performance), keyEquivalent: "d").target = self
        devices.addItem(withTitle: "画面预览", action: #selector(testPattern), keyEquivalent: "t").target = self
        devices.addItem(withTitle: "离线预览 1080p · 60 帧", action: #selector(previewFullHD), keyEquivalent: "")
            .target = self
        devices.addItem(withTitle: "选择窗口…", action: #selector(testWindow), keyEquivalent: "o").target = self
        menu.addItem(withTitle: devices.title, action: nil, keyEquivalent: "").submenu = devices
        let service = NSMenu(title: "服务器")
        service.addItem(withTitle: "设置服务器…", action: #selector(serverSettings), keyEquivalent: "").target = self
        service.addItem(withTitle: "导入服务器文件…", action: #selector(importProfile), keyEquivalent: "i").target = self
        service.addItem(withTitle: "粘贴配置码…", action: #selector(pasteProfile), keyEquivalent: "").target = self
        menu.addItem(withTitle: service.title, action: nil, keyEquivalent: "").submenu = service
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        menu.addItem(withTitle: edit.title, action: nil, keyEquivalent: "").submenu = edit
        let window = NSMenu(title: "窗口")
        window.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        menu.addItem(withTitle: window.title, action: nil, keyEquivalent: "").submenu = window
        let help = NSMenu(title: "帮助")
        func topic(_ title: String, _ symbol: String, _ action: Selector, key: String = "") {
            let item = help.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.target = self
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
        topic("如何连接两台 Mac…", "desktopcomputer", #selector(showHelp), key: "?")
        topic("新手引导…", "list.bullet.clipboard", #selector(showGuide))
        help.addItem(.separator())
        topic("检查直连条件…", "network", #selector(checkNetwork))
        topic("检查录屏与键鼠权限…", "lock.shield", #selector(permissionGuide))
        menu.addItem(withTitle: help.title, action: nil, keyEquivalent: "").submenu = help
        let descriptions: [String: String] = [
            "关于" + Identity.name: "查看当前版本、源代码和许可。",
            "设置…": "管理服务器、画质和你向对方请求的权限，保存后生效。",
            "隐藏" + Identity.chinese: "收起窗口。若已开启被控，仍可能收到请求。",
            "退出" + Identity.chinese: "结束所有连接并停止被控，退出应用。",
            "远程桌面": "连接另一台 Mac。首次建议只看画面。",
            "文件传输": "经双方同意后收发一个文件，不共享桌面。",
            "显示来访文件请求": "找回对方的请求窗口，再决定是否传文件。",
            "我的设备": "查看在这台 Mac 上保存的收藏。",
            "搜索设备": "在当前收藏里查找名称或设备 ID。",
            "输入设备 ID…": "临时连接一次，不会自动收藏设备。",
            "按地址连接…": "两台 Mac 已能互访时，通过 IP 或主机名直连。",
            "快速连接": "从收藏发起连接。已配对时会按保存的权限请求访问。",
            "被控设置…": "决定谁能访问这台 Mac。只访问对方时建议保持关闭。",
            "添加设备…": "保存设备名称和 ID。收藏不会授予访问权限。",
            "本机性能…": "用生成的画面测量本机处理速度和内存占用。",
            "画面预览": "在本机看测试画面，不连接服务器。",
            "离线预览 1080p · 60 帧": "用生成的画面试试每秒 60 帧，不改动保存的画质。",
            "选择窗口…": "从系统选择器选一个窗口在本机预览，会用到录屏权限。",
            "设置服务器…": "使用设备 ID 时才需要。按地址直连可跳过。",
            "导入服务器文件…": "预览服务器配置，核对后再保存。",
            "粘贴配置码…": "从剪贴板读取配置码。先确认来源可信。",
            "新手引导…": "分步学习如何连接、配对和共享，不会更改设置。",
            "如何连接两台 Mac…": "对照两台 Mac 的操作步骤，按设备 ID 或地址连接，也可以配对常用设备。",
            "检查直连条件…": "查看这台 Mac 和路由器的网络条件，无法判断对方是否在线。",
            "检查录屏与键鼠权限…": "如果共享时看不到画面或无法操作，检查系统是否已授权给当前打开的应用。",
            "关闭": "关闭当前窗口。关闭主窗口不会停止已开启的被控。",
            "最小化": "将这个窗口收进程序坞。",
            "撤销": "撤回上一步编辑。", "重做": "重新执行刚才撤销的编辑。",
            "剪切": "把选中的内容移到剪贴板。", "复制": "把选中的内容放入剪贴板。",
            "粘贴": "在当前位置插入剪贴板内容。", "全选": "选中当前区域的全部内容。",
        ]
        for area in [application, devices, service, edit, window, help] {
            for item in area.items where !item.isSeparatorItem {
                item.toolTip = descriptions[item.title]
            }
        }
        app.mainMenu = menu
        app.windowsMenu = window
        app.helpMenu = help
        do {
            let store = try SettingsStore.local()
            if let repair = try StartupRepair.inspect(store), !(try repair.askToRepair()) {
                app.terminate(nil)
                return
            }
            let controller = try HomeWindowController(store: store, pairLookup: ViewerPair.hasLocalRecord)
            home = controller
            controller.openGuide = { [weak self] in self?.showGuide() }
            let coordinator = HostCoordinator(
                storage: HostStore(store: store, secrets: HostKeychain()),
                environment: HostEnvironment(recheck: PermissionRecheck()))
            let shell = HostShell(home: controller, host: coordinator)
            sharing = shell
            shell.start()
            #if NEARWING_SPARKLE
            configureUpdates(menu: application, store: store, controller: controller)
            #endif
            controller.showWindow(nil)
            app.activate()
            if let pendingImport {
                self.pendingImport = nil
                receive(pendingImport)
            } else if !coordinator.enabled && WelcomeGuide.shouldPresent(in: .standard) {
                showGuide()
            }
        } catch {
            let alert = WorkspaceStyle.alert("exclamationmark.triangle", warning: true)
            alert.messageText = "无法载入配置"
            alert.informativeText = error.localizedDescription + "\n未修改原有文件。"
            WorkspaceStyle.help(alert.addButton(withTitle: "退出"), "不更改原文件，关闭应用。")
            WorkspaceStyle.help(alert.addButton(withTitle: "在访达中查看"), "定位无法载入的配置文件。")
            if alert.runModal() == .alertSecondButtonReturn, let file = try? SettingsStore.local().file {
                NSWorkspace.shared.activateFileViewerSelecting([file])
            }
            app.terminate(nil)
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) { home?.populateQuickAccess(menu) }

    @objc private func showGuide() {
        if let guide {
            guide.showWindow(nil)
            return
        }
        let tour = WelcomeGuide(progressStore: .standard)
        tour.onNavigate = { [weak self] destination in self?.home?.navigateFromGuide(destination) }
        tour.onClose = { [weak self] in
            WelcomeGuide.markSeen(in: .standard)
            self?.guide = nil
        }
        guide = tour
        tour.showWindow(nil)
    }

    @objc private func checkNetwork() {
        let panel = networkCheck ?? NetworkCheckPanel()
        networkCheck = panel
        panel.onClose = { [weak self] in self?.networkCheck = nil }
        panel.onRecheck = { [weak self] in self?.checkNetwork() }
        NSApp.activate()
        panel.window?.deminiaturize(nil)
        panel.showWindow(nil)
        panel.window?.makeKeyAndOrderFront(nil)
        panel.start(configured: (try? SettingsStore.local().load().server) != nil) {
            NetworkCheck.summary()
        }
    }

    @objc private func permissionGuide() { sharing?.showPermissionGuide() }

    @objc private func showAbout() { Identity.showAbout() }
    @objc private func showHelp() { home?.showHelp() }
    @objc private func desktop() { home?.showDesktop() }
    @objc private func files() { home?.showFiles() }
    @objc private func showFileRequest() { sharing?.showFileRequest() }
    @objc private func devicesPage() { home?.showDevices() }
    @objc private func searchDevices() { home?.focusSearch() }
    @objc private func importProfile() { home?.importProfile() }
    @objc private func pasteProfile() { home?.pasteProfile() }
    @objc private func performance() { home?.performance() }
    @objc private func focusID() { home?.focusID() }
    @objc private func openHost() { sharing?.open() }
    @objc private func openDirect() { sharing?.openDirect() }
    @objc private func openSettings() { home?.openSettings() }
    @objc private func serverSettings() { home?.serverSettings() }
    @objc private func addDevice() { home?.newDevice() }
    @objc private func testPattern() { home?.testPattern() }
    @objc private func previewFullHD() { home?.previewFullHD() }
    @objc private func testWindow() { home?.testWindow() }

    func applicationDidHide(_ notification: Notification) { home?.stopPreview() }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        sharing?.host.enabled != true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        sharing?.showHome()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) { sharing?.shutdown() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        #if NEARWING_SPARKLE
        guard updates?.mayTerminate() != false else { return .terminateCancel }
        #endif
        guard home?.mayQuit() != false else { return .terminateCancel }
        home?.prepareToQuit()
        return .terminateNow
    }
}

@main
enum NearwingApp {
    @MainActor static func main() {
        // Exit before creating AppKit windows, loading settings or restoring a host.
        if CommandLine.arguments.dropFirst().elementsEqual([PermissionReport.probeArgument]) {
            exit(PermissionReport.currentProcess().probeCode)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
