import AppKit

@MainActor
final class HomeWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource,
    NSTableViewDelegate, NSSearchFieldDelegate
{
    private let store: SettingsStore
    private var configuration: ClientSettings
    private var book: DeviceBook
    private var quick = QuickAccess()
    typealias PairLookup = @Sendable (ClientSettings, String) throws -> Bool
    private let pairLookup: PairLookup?
    private var pairing: [String: PairStatus] = [:]
    private var presence: [String: DevicePresence] = [:]
    private var verified: Set<String> = []
    private var pairTasks: [String: Task<Void, Never>] = [:]
    var openFileRequest: (() -> Void)?
    private var fileRecipient: Device?
    private var devices: [Device]
    private(set) var visibleDevices: [Device] = []
    private(set) var page: WorkspacePage = .desktop
    private(set) var access = LocalAccess()
    private var mounted: WorkspaceView?
    private var lastFrame: NSRect?
    var workspace: WorkspaceView { mounted ?? makeWindow() }
    private var deviceID: NSTextField { workspace.deviceID }
    private var search: NSSearchField { workspace.search }
    private var table: DeviceTable { workspace.table }
    var intent: WorkspaceIntent { WorkspaceIntent(page: page, settings: configuration) }
    var canDialByID: Bool { configuration.server != nil && configuration.connection.proxy == .direct }
    var openHost: (() -> Void)?
    var openGuide: (() -> Void)?
    var openPeer: (() -> Void)?
    var stopHost: (() -> Void)?
    var disconnectHost: (() -> Void)?
    var observeHost: (() -> MemoryReading)?
    private var inspector: LocalCheckWindowController?
    var onSettingsSaved: (() -> Void)?
    private var settingsWindow: SettingsWindowController?
    private var preview: PreviewWindowController?
    private var viewer: SessionWindowController?
    private var transfer: TransferWindowController?
    var hasPreview: Bool { preview != nil }

    // Update checks must not prompt, end a connection, or rebuild a closed
    // main window. hasLiveSession includes a pending reconnect countdown.
    var blocksUpdateRestart: Bool {
        if viewer?.hasLiveSession == true || transfer?.targetID != nil
            || settingsWindow?.hasChanges == true || inspector?.testing == true
            || preview?.blocksUpdateRestart == true { return true }
        return [mounted?.window, viewer?.window, transfer?.window, settingsWindow?.window]
            .contains { $0?.attachedSheet != nil }
    }

    init(store: SettingsStore, pairLookup: PairLookup? = nil) throws {
        self.pairLookup = pairLookup
        self.store = store
        configuration = try store.load()
        book = DeviceBook(store: store, server: configuration.server)
        devices = try book.list()
        super.init(window: nil)
        _ = makeWindow()
    }

    override func showWindow(_ sender: Any?) {
        if mounted == nil { _ = makeWindow() }
        super.showWindow(sender)
    }

    // Keep the controller, settings and active connections independent of
    // the window's backing layers. Rebuild just the closed window on demand.
    private func makeWindow() -> WorkspaceView {
        let size = WorkspaceView.initialSize
        let content = WorkspaceView(frame: NSRect(x: 0, y: 0, width: size.width - WorkspaceStyle.rail, height: size.height))
        mounted = content
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: true)
        window.title = page.title
        window.setAccessibilityTitle(Identity.name + " · " + page.title)
        window.backgroundColor = WorkspaceStyle.canvas
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 804, height: 516)
        let split = WorkspaceSplit()
        split.install(content, in: window, home: self)
        self.window = window
        window.delegate = self
        setUp()
        reloadList()
        if let lastFrame {
            let frame = window.constrainFrameRect(lastFrame, to: nil)
            window.setFrame(frame, display: false)
        } else {
            window.center()
        }
        window.contentView?.layoutSubtreeIfNeeded()
        return content
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func setUp() {
        let ui = workspace
        for button in ui.navigation {
            button.target = self
            button.action = #selector(navigate(_:))
        }
        let controls: [(NSControl, Selector)] = [
            (ui.guide, #selector(showGuide)), (ui.direct, #selector(showDirect)),
            (ui.sidebar.host, #selector(showHost)), (ui.access.edit, #selector(showHost)),
            (ui.access.stop, #selector(endAccess)), (ui.access.copy, #selector(copyLocalID)),
            (ui.sidebar.help, #selector(showHelp)), (ui.sidebar.preferences, #selector(openSettings)),
            (ui.incoming, #selector(showIncoming)), (ui.sidebar.preview, #selector(testPattern)),
            (ui.fastPreview, #selector(previewFullHD)),
            (ui.sidebar.benchmark, #selector(performance)), (ui.primary, #selector(primaryAction)),
            (ui.secondary, #selector(secondaryAction)), (ui.deviceID, #selector(primaryAction)),
            (ui.add, #selector(newDevice)), (ui.clearSearch, #selector(resetSearch)),
            (ui.localImport, #selector(importLocal)),
        ]
        for (control, action) in controls {
            control.target = self
            control.action = action
        }
        search.delegate = self
        deviceID.delegate = self
        table.target = self
        table.delegate = self
        table.dataSource = self
        table.doubleAction = #selector(doubleClickDevice)
        table.openRow = { [weak self] in self?.activateDevice() }
        table.deleteRow = { [weak self] in self?.removeDevice() }
        table.context = { [weak self] index in self?.deviceMenu(index) }
        ui.onConfigDrop = { [weak self] url in self?.receiveProfile(url) }
    }

    @objc private func showGuide() { openGuide?() }
    @objc func showDirect() { openPeer?() }
    @objc func showPermissions() { settings(.permissions) }
    @objc private func showIncoming() { openFileRequest?() }

    func navigateFromGuide(_ destination: WelcomeGuide.Destination) {
        switch destination {
        case .server: serverSettings()
        case .host: showHost()
        case .connect: showDesktop(); focusID()
        case .direct: showDirect()
        case .permissions: showPermissions()
        case .devices: showDevices()
        case .files: showFiles()
        }
    }

    @objc private func navigate(_ sender: NSButton) {
        if let next = WorkspacePage(rawValue: sender.tag) { select(next) }
    }

    func select(_ value: WorkspacePage) {
        guard page != value else { return }
        window?.makeFirstResponder(nil)
        if window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.15
            workspace.hero.layer?.add(fade, forKey: "changePage")
        }
        page = value
        fileRecipient = nil
        deviceID.stringValue = ""
        search.stringValue = ""
        reloadList()
        if value == .devices && !search.isHidden {
            window?.makeFirstResponder(search)
        } else if workspace.ready {
            window?.makeFirstResponder(deviceID)
        }
    }

    // Closing the home window is independent of the viewer, transfers and unsaved settings.
    // Re-read externally modified settings on reactivation without wiping an active search.
    func windowDidBecomeKey(_ notification: Notification) {
        // A menu opened in the background captured the old removal eligibility.
        if NSApp.isActive { mounted?.deviceMenu?.dismiss() }
        do { try refreshIfNeeded() } catch {
            workspace.warning.isHidden = false
            workspace.needsLayout = true
        }
    }

    func refreshIfNeeded() throws {
        let current = try store.load()
        if current != configuration {
            try reloadSettings()
            settingsWindow?.reloadIfClean()
            onSettingsSaved?()
        } else if try book.list() != devices {
            try reloadSettings()
        } else if mounted?.warning.isHidden == false {
            refreshWorkspace()
        }
    }

    @objc func showDesktop() {
        showWindow(nil)
        select(.desktop)
    }
    @objc func showDevices() {
        showWindow(nil)
        select(.devices)
    }
    @objc func showFiles() {
        showWindow(nil)
        select(.transfer)
    }
    @objc func focusSearch() {
        showWindow(nil)
        workspace.deviceMenu?.dismiss()
        if devices.isEmpty { select(.devices) }
        guard !search.isHidden else { return }
        window?.makeFirstResponder(search)
        search.selectText(nil)
    }

    private func refreshWorkspace() {
        let ui = workspace
        let mode = intent
        let hasServer = configuration.server != nil
        let files = page == .transfer
        for button in ui.navigation { button.chosen = button.tag == page.rawValue }
        window?.title = switch page {
        case .desktop: "连接另一台 Mac"
        case .transfer: "收发文件"
        case .devices: "管理收藏"
        }
        window?.setAccessibilityTitle(Identity.name + " · " + page.title)
        ui.warning.isHidden = true
        ui.incoming.isHidden = !files
        ui.showIncoming(access)
        ui.showBook = page == .devices
        ui.hero.isHidden = ui.showBook
        ui.hero.files = files
        ui.offlineHint.isHidden = !ui.showBook
        if !hasServer {
            ui.offlineHint.stringValue = "离线收藏保存在本机，配置服务器后可手动导入。"
        } else {
            ui.offlineHint.stringValue = devices.isEmpty
                ? "当前服务器的收藏仅保存在这台 Mac 上。"
                : "收藏保存在本机。点「管理」编辑名称、配对或移除收藏。"
        }
        ui.localImport.isHidden =
            !ui.showBook || !hasServer || (try? book.localCandidates(from: store).isEmpty) != false
        ui.access.show(access, device: configuration.deviceName, hasServer: hasServer)
        ui.ready = mode == .desktop || mode == .files
        ui.deviceID.isHidden = !ui.ready
        ui.secondary.isHidden = ui.ready || ui.showBook
        ui.fastPreview.isHidden = mode != .setup || files
        ui.direct.isHidden = mode != .desktop
        let preset: String = switch configuration.access.preset {
        case .viewOnly: "仅查看"
        case .office: "日常办公"
        case .full: "完整控制"
        case nil: "自定义"
        }
        if let window, let split = window.contentViewController as? WorkspaceSplit {
            split.updateToolbar(in: window, mode: mode, preset: preset)
        }
        ui.setConnectionSymbol(ui.ready ? (files ? "arrow.up.arrow.down" : "display") : "network")
        ui.hint.isHidden = ui.showBook || !ui.fastPreview.isHidden
        ui.detail.isHidden = ui.ready
        ui.hint.toolTip = nil
        ui.primary.symbol = ""
        ui.secondary.symbol = "square.and.arrow.down"
        ui.title.textColor = .labelColor
        ui.title.stringValue = files ? "准备传输" : "选择连接方式"
        switch mode {
        case .setup:
            ui.primary.symbol = files ? "server.rack" : "link"
            ui.detail.stringValue = files ? "两台 Mac 需要同一份服务器配置。" : "在同一网络下可按地址直连。使用设备 ID 时，需先设置服务器。"
            ui.primary.rename(files ? "设置服务器" : "按地址连接")
            ui.secondary.rename(files ? "导入配置" : "设置服务器")
            if !files { ui.secondary.symbol = "server.rack" }
            ui.hint.stringValue = "可拖入配置文件"
        case .network:
            ui.primary.symbol = "network"
            ui.detail.stringValue = "当前代理设置无法用于远程连接。"
            ui.primary.rename("调整网络")
            ui.secondary.rename("服务器设置")
            ui.secondary.symbol = "server.rack"
            ui.hint.stringValue = "选择「不使用代理」后再连接"
        case .permissions:
            ui.primary.symbol = "hand.raised"
            ui.detail.stringValue = "请先允许这台 Mac 请求文件传输。"
            ui.primary.rename("访问权限")
            ui.secondary.rename("返回桌面")
            ui.secondary.symbol = "display"
            ui.hint.stringValue = "仅传输手动选择的文件"
        case .desktop, .files:
            ui.deviceID.placeholderString = files ? "输入收发设备的 ID" : "输入对方的设备 ID"
            ui.primary.rename(files ? "请求传输" : "连接")
            ui.primary.symbol = files ? "arrow.up.arrow.down" : "arrow.right"
            let path: String
            switch configuration.connection.strategy {
            case .preferDirect: path = "优先直连"
            case .forceRelay: path = "仅中转"
            case .directOnly: path = "仅直连"
            }
            ui.hint.stringValue = files ? "每次收发一个文件，需对方确认" : path
            ui.hint.toolTip = files ? "选中下方设备可填入 ID。对方确认方向后，发送方选择文件，接收方选择保存位置。" : "当前连接方式。可在「设置 → 连接与网络」中更改。"
            ui.deviceID.toolTip = path + "。按回车选择验证方式，不会自动收藏。"
            ui.deviceID.setAccessibilityHelp(ui.deviceID.toolTip)
        case .devices: break
        }
        let instructions: (String, String)
        switch mode {
        case .setup where !files:
            instructions = ("用 IP 或域名直连，适合同一局域网内的两台 Mac。打开表单后再核对连接信息。", "用设备 ID 连接时，两端需保存同一份可信的服务器配置。直连可跳过。")
        case .setup:
            instructions = ("文件传输需要两端使用相同的 ID 服务器。先核对地址和公钥，再保存。", "选择配置文件或粘贴配置码。先看预览，确认后再保存。")
        case .network:
            instructions = ("当前不支持代理，建议选择不使用代理。修改并保存后再连接。", "查看用于查找设备的服务器地址和公钥。")
        case .permissions:
            instructions = ("只在需要时打开文件传输。关闭后不能发起文件请求，开启也要对方同意。", "切换到远程桌面页，不会启动文件传输。")
        case .desktop:
            instructions = ("核对设备 ID，再选访问方式。第一次建议仅查看，获得授权后再请求控制。", "")
        case .files:
            instructions = ("核对 ID 后向对方请求收发一个文件，不会开启桌面共享。", "")
        case .devices: instructions = ("", "")
        }
        WorkspaceStyle.help(ui.primary, instructions.0)
        WorkspaceStyle.help(ui.secondary, instructions.1)
        ui.updatePrimary()
        ui.needsLayout = true
        ui.needsDisplay = true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { visibleDevices.count }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let id = NSUserInterfaceItemIdentifier("LingjuDeviceRow")
        if let reused = tableView.makeView(withIdentifier: id, owner: nil) as? WorkspaceSelectionRow { return reused }
        let view = WorkspaceSelectionRow()
        view.identifier = id
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard visibleDevices.indices.contains(row) else { return nil }
        let item = visibleDevices[row]
        let id = NSUserInterfaceItemIdentifier("LingjuDeviceCell")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? DeviceCell ?? DeviceCell(frame: .zero)
        cell.identifier = id
        let title: String
        if !canDialByID {
            title = "设置"
        } else if page == .transfer {
            title = configuration.access.files ? "收发" : "授权"
        } else {
            title = "连接"
        }
        cell.singleDevice = visibleDevices.count == 1
        populate(cell, item, action: title)
        loadPairRecord(for: item)
        cell.open.target = self
        cell.open.action = #selector(openCell(_:))
        cell.more.target = self
        cell.more.action = #selector(moreCell(_:))
        return cell
    }

    private func populate(_ cell: DeviceCell, _ item: Device, action: String) {
        let pair: PairStatus = verified.contains(item.id) ? .verified : pairing[item.id] ?? .unknown
        cell.populate(item, presence: presence[item.id] ?? .unknown, pair: pair,
                      last: quick.lastConnections[item.id], action: action)
    }

    private func refreshRow(_ id: String) {
        updateDeviceNotes()
        guard let mounted, let index = visibleDevices.firstIndex(where: { $0.id == id }),
              let cell = mounted.table.view(atColumn: 0, row: index, makeIfNecessary: false) as? DeviceCell,
              cell.device == visibleDevices[index] else { return }
        populate(cell, visibleDevices[index], action: cell.open.title)
    }

    // Only look up metadata for visible bookmarks. The app supplies the
    // non-interactive lookup. Test windows never need a real keychain.
    private func loadPairRecord(for device: Device) {
        let id = device.id
        guard let pairLookup, configuration.server != nil, pairing[id] == nil, pairTasks[id] == nil else { return }
        let snapshot = configuration
        pairTasks[id] = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                try? pairLookup(snapshot, id)
            }.value
            guard !Task.isCancelled, let self, snapshot.server == self.configuration.server else { return }
            self.pairTasks[id] = nil
            guard self.devices.contains(where: { $0.id == id }) else { return }
            self.pairing[id] = result.map { $0 ? PairStatus.local : PairStatus.none } ?? .unknown
            self.refreshRow(id)
        }
    }

    func updatePresence(_ status: DevicePresence, device: Device, server: ServerProfile, trusted: Bool) {
        guard configuration.server == server, devices.contains(where: { $0.id == device.id }) else { return }
        presence[device.id] = status
        if trusted && status == .online { verified.insert(device.id) }
        else { verified.remove(device.id) }
        refreshRow(device.id)
    }

    private var selected: Device? {
        visibleDevices.indices.contains(table.selectedRow) ? visibleDevices[table.selectedRow] : nil
    }

    private func updateDeviceNotes() {
        guard let ui = mounted else { return }
        guard visibleDevices.count == 1, let device = visibleDevices.first else { return }
        let pair = verified.contains(device.id) ? PairStatus.verified : pairing[device.id] ?? .unknown
        ui.notes.show(device, presence: presence[device.id] ?? .unknown,
                      pairing: pair, hasServer: configuration.server != nil)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let mounted else { return }
        if obj.object as? NSSearchField === mounted.search { applySearch() }
        else if obj.object as? NSTextField === mounted.deviceID {
            if page == .transfer {
                fileRecipient = nil
                table.deselectAll(nil)
            }
            mounted.updatePrimary()
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateDeviceNotes()
        guard page == .transfer, mounted?.ready == true, let selected else { return }
        fileRecipient = selected
        deviceID.stringValue = Device.prettyID(selected.id)
        mounted?.updatePrimary()
    }

    @objc func resetSearch() {
        search.stringValue = ""
        applySearch()
        window?.makeFirstResponder(search)
    }

    func applySearch() {
        let ui = workspace
        ui.deviceMenu?.dismiss()
        let prior = selected
        visibleDevices = devices.filter { $0.matches(search.stringValue) }
        if let fileRecipient, !visibleDevices.contains(fileRecipient) || !ui.ready {
            self.fileRecipient = nil
            deviceID.stringValue = ""
        }
        table.deselectAll(nil)
        let rowHeight: CGFloat = visibleDevices.count == 1 ? 72 : 48
        if table.rowHeight != rowHeight { table.rowHeight = rowHeight }
        table.reloadData()
        if let prior, let index = visibleDevices.firstIndex(of: prior) {
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        let empty = visibleDevices.isEmpty
        ui.scroll.isHidden = empty
        ui.header.isHidden = visibleDevices.count < 2
        ui.emptyIcon.isHidden = !empty
        ui.emptyTitle.isHidden = !empty
        ui.emptyHint.isHidden = !empty || !devices.isEmpty
        ui.clearSearch.isHidden = !empty || devices.isEmpty
        ui.emptyTitle.stringValue = devices.isEmpty ? "还没有收藏设备" : "没有找到匹配的设备"
        if page == .transfer {
            ui.emptyHint.stringValue = ui.ready ? "输入对方 ID 即可请求收发文件，也可以先添加设备。" : "点「添加设备」保存对方 ID。"
        } else {
            ui.emptyHint.stringValue = configuration.server == nil
                ? "可先添加名称和 ID。配置服务器后，在「我的设备」导入离线收藏。"
                : "添加名称和设备 ID，下次可以在这里连接或配对。"
        }
        ui.emptyIcon.image = WorkspaceStyle.icon(
            devices.isEmpty ? "star" : "magnifyingglass", .secondaryLabelColor, size: 28)
        ui.meter.stringValue = devices.isEmpty ? "" : "\(visibleDevices.count) 台"
        if search.stringValue.trimmingCharacters(in: .whitespaces).isEmpty {
            ui.section.stringValue = ui.showBook ? "全部设备" : page == .transfer ? "收发设备" : "收藏设备"
        } else {
            ui.section.stringValue = "搜索结果"
        }
        ui.search.isHidden = devices.isEmpty
        ui.add.rename("添加设备")
        WorkspaceStyle.apply(ui.showBook || devices.isEmpty ? .primary : .plain, to: ui.add)
        updateDeviceNotes()
        ui.updatePrimary()
        ui.needsLayout = true
    }

    private func reloadList() {
        quick.update(server: configuration.server, bookmarks: devices)
        let saved = Set(devices.map(\.id))
        pairing = pairing.filter { saved.contains($0.key) }
        presence = presence.filter { saved.contains($0.key) }
        verified.formIntersection(saved)
        guard mounted != nil else {
            visibleDevices = devices
            return
        }
        refreshWorkspace()
        applySearch()
    }

    private func selectedCell(_ sender: NSButton) -> Int? {
        let index = table.row(for: sender)
        guard visibleDevices.indices.contains(index), let cell = sender.superview as? DeviceCell,
            cell.device == visibleDevices[index]
        else { return nil }
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        return index
    }

    @objc private func openCell(_ sender: NSButton) {
        if selectedCell(sender) != nil { activateDevice() }
    }

    @objc private func moreCell(_ sender: DeviceMenuButton) {
        guard let ui = mounted, sender.window === window, window?.attachedSheet == nil,
            let index = selectedCell(sender), let menu = deviceMenu(index) else { return }
        ui.deviceMenu?.dismiss()
        if sender.visibleRect.isEmpty {
            table.scrollRowToVisible(index)
            ui.layoutSubtreeIfNeeded()
        }
        let overlay = DeviceMenuOverlay(menu: menu, anchor: sender, in: ui)
        ui.deviceMenu = overlay
        ui.addSubview(overlay, positioned: .above, relativeTo: nil)
        window?.makeFirstResponder(overlay)
        NSAccessibility.post(element: overlay.panel, notification: .created)
    }

    func windowDidResignKey(_ notification: Notification) { mounted?.deviceMenu?.dismiss() }
    func windowDidResize(_ notification: Notification) { mounted?.deviceMenu?.dismiss() }

    private func deviceMenu(_ row: Int) -> NSMenu? {
        guard visibleDevices.indices.contains(row) else { return nil }
        let menu = NSMenu(title: "管理收藏")
        menu.autoenablesItems = false
        func add(_ text: String, _ action: DeviceCommand, _ allowed: Bool = true) {
            let item = menu.addItem(withTitle: text, action: #selector(performDeviceAction(_:)), keyEquivalent: "")
            item.target = self
            item.isEnabled = allowed
            let entry: (String, String) = switch action {
            case .desktop: ("display", "选择这次的验证方式和共享范围。推荐先仅查看。")
            case .pair: ("key", "在两台 Mac 上核对公钥指纹。只为经常访问、彼此信任的设备配对。")
            case .files: ("folder", allowed ? "向这台 Mac 请求收发一个文件。" : "请在访问权限中打开文件传输")
            case .copy: ("doc.on.doc", "复制设备 ID，不复制密码或配对信息。")
            case .edit: ("pencil", "修改本机收藏的设备名称和 ID，不改动远程设备。")
            case .remove: ("star.slash", "确认后只移除本机收藏。不会撤销配对信任。")
            }
            item.image = NSImage(systemSymbolName: entry.0, accessibilityDescription: nil)
            item.toolTip = entry.1
            if action == .remove, let reason = removalBlockReason {
                item.toolTip = reason
                if #available(macOS 14.4, *) { item.subtitle = reason }
            }
            item.representedObject = DeviceSelection(
                device: visibleDevices[row], server: configuration.server, action: action)
        }
        if canDialByID {
            add("连接桌面…", .desktop)
            add("配对这台 Mac…", .pair)
            add("文件传输…", .files, configuration.access.files)
            menu.addItem(.separator())
        }
        add("复制设备 ID", .copy)
        add("编辑设备…", .edit)
        menu.addItem(.separator())
        add("移除收藏…", .remove, canRemoveBookmark)
        return menu
    }

    private enum DeviceCommand { case desktop, files, copy, edit, remove, pair }
    private struct DeviceSelection {
        let device: Device
        let server: ServerProfile?
        let action: DeviceCommand
    }

    // A menu can outlive a table reload or a change of server. Never act on
    // whichever other device happens to occupy the previously selected row.
    func checkedMenuDevice(_ item: NSMenuItem) throws -> Device {
        guard let target = item.representedObject as? DeviceSelection,
            target.server == configuration.server, try store.load() == configuration,
            try book.list().contains(target.device)
        else { throw DeviceIssue.stale }
        return target.device
    }
    @objc private func performDeviceAction(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? DeviceSelection else { return }
        do {
            let device = try checkedMenuDevice(sender)
            switch target.action {
            case .pair: try pairing(device)
            case .copy: copyID(device)
            case .edit: edit(device)
            case .remove: remove(device)
            case .desktop:
                if let server = target.server { confirmView(device: device, server: server) }
            case .files:
                if let server = target.server, configuration.access.files {
                    confirmFiles(device: device, server: server, saved: true)
                }
            }
        } catch { showWorkspaceError(error) }
    }

    @objc private func doubleClickDevice() {
        guard visibleDevices.indices.contains(table.clickedRow), table.clickedRow == table.selectedRow else {
            return
        }
        activateDevice()
    }

    @objc private func primaryAction() {
        switch intent {
        case .setup:
            if page == .desktop { openPeer?() } else { serverSettings() }
        case .network: settings(.network)
        case .permissions: settings(.permissions)
        case .desktop, .files:
            // Return from NSTextField bypasses a disabled button.
            workspace.updatePrimary()
            guard workspace.primary.isEnabled else { return }
            startByID(files: page == .transfer)
        case .devices: break
        }
    }

    @objc private func secondaryAction() {
        switch intent {
        case .setup:
            if page == .desktop { serverSettings(); return }
            let menu = NSMenu()
            menu.addItem(withTitle: "从文件导入…", action: #selector(importProfile), keyEquivalent: "").target = self
            menu.addItem(withTitle: "粘贴配置码…", action: #selector(pasteProfile), keyEquivalent: "").target = self
            menu.items.first?.toolTip = "选择可信的配置文件，预览后再决定是否保存。"
            menu.items.last?.toolTip = "从剪贴板读取配置码，预览后再决定是否保存。"
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -3), in: workspace.secondary)
        case .network: serverSettings()
        case .permissions: select(.desktop)
        default: break
        }
    }

    @objc private func importLocal() {
        do {
            guard try store.load() == configuration else { throw SettingsIssue.changedOnDisk }
            let list = try book.localCandidates(from: store)
            guard let destination = configuration.server, !list.isEmpty else {
                try reloadSettings()
                return
            }
            let prompt = WorkspaceStyle.alert("star")
            prompt.messageText = "将 \(list.count) 台离线收藏复制到当前服务器？"
            prompt.informativeText =
                "请在设置中确认这些 ID 所属的服务器（配置核对码 \(destination.comparisonCode)）。同名 ID 不会被覆盖，原收藏会保留。\n\n"
                + list.prefix(5).map { $0.alias + "   " + $0.id }.joined(separator: "\n")
            WorkspaceStyle.help(prompt.addButton(withTitle: "复制收藏"), "将选中的离线收藏复制到当前服务器的列表，保留原收藏。")
            WorkspaceStyle.help(prompt.addButton(withTitle: "取消"), "返回上一步，放弃本次操作。")
            guard prompt.runModal() == .alertFirstButtonReturn else { return }
            try book.importLocal(list, from: store)
            try reloadSettings()
        } catch { showWorkspaceError(error) }
    }

    private func reloadSettings() throws {
        let value = try store.load()
        if value.server != configuration.server {
            fileRecipient = nil
            mounted?.table.deselectAll(nil)
            mounted?.deviceID.stringValue = ""
            mounted?.search.stringValue = ""
            access = LocalAccess()
            pairTasks.values.forEach { $0.cancel() }
            pairTasks.removeAll()
            presence.removeAll()
            pairing.removeAll()
            verified.removeAll()
        }
        if value.server != configuration.server || value.connection != configuration.connection
            || value.access != configuration.access
        {
            viewer?.close()
            transfer?.close()
        }
        let current = DeviceBook(store: store, server: value.server)
        let items = try current.list()
        configuration = value
        inspector?.h264LowLatency = value.display.prefersH264LowLatency
        book = current
        devices = items
        reloadList()
    }

    func populateQuickAccess(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        func hint(_ name: String) {
            menu.addItem(withTitle: name, action: nil, keyEquivalent: "").isEnabled = false
        }
        guard let server = configuration.server else {
            hint("ID 收藏需配置服务器，按地址连接请按 ⌘J")
            return
        }
        guard (try? store.load()) == configuration, let latest = try? book.list() else {
            hint("设置或收藏已变更，请重新打开主窗口")
            return
        }
        quick.update(server: configuration.server, bookmarks: latest)
        guard !quick.shortcuts.isEmpty else {
            hint("尚未收藏设备")
            return
        }
        if let device = quick.lastDesktop, viewer?.hasLiveSession != true {
            let item = menu.addItem(withTitle: "重新连接“" + device.alias + "”…",
                                    action: #selector(reviewLastDesktop(_:)), keyEquivalent: "")
            item.target = self
            item.toolTip = "重新核对这台 Mac 的访问方式和权限后再连接。"
            item.representedObject = ShortcutTarget(device: device, server: server)
            menu.addItem(.separator())
        }
        for (index, device) in quick.shortcuts.enumerated() {
            if index == 0 && !quick.recent.isEmpty { hint("本次最近连接") }
            if index == quick.recent.count {
                if index > 0 { menu.addItem(.separator()) }
                hint("收藏设备")
            }
            let item = menu.addItem(
                withTitle: device.alias + "   ·   " + device.id,
                action: #selector(chooseShortcut(_:)), keyEquivalent: "")
            item.target = self
            item.toolTip = "连接收藏的设备，已配对时按已保存的偏好请求访问。"
            item.representedObject = ShortcutTarget(device: device, server: server)
        }
    }

    @objc private func chooseShortcut(_ item: NSMenuItem) {
        guard let target = item.representedObject as? ShortcutTarget, target.server == configuration.server else {
            return
        }
        confirmView(device: target.device, server: target.server, quickPair: true)
    }

    @objc private func reviewLastDesktop(_ item: NSMenuItem) {
        guard let target = item.representedObject as? ShortcutTarget, target.server == configuration.server,
            target.device == quick.lastDesktop, viewer?.hasLiveSession != true else { return }
        confirmView(device: target.device, server: target.server)
    }

    private struct ShortcutTarget {
        let device: Device
        let server: ServerProfile
    }

    @objc private func activateDevice() {
        guard selected != nil else { return }
        guard configuration.server != nil else {
            serverSettings()
            return
        }
        guard canDialByID else {
            settings(.network)
            return
        }
        if page == .transfer {
            guard configuration.access.files else {
                settings(.permissions)
                return
            }
            requestFiles()
        } else {
            requestView()
        }
    }

    func recordApproved(_ device: Device, server: ServerProfile, desktop: Bool) {
        guard server == configuration.server, (try? store.load()) == configuration,
            let latest = try? book.list()
        else { return }
        quick.update(server: server, bookmarks: latest)
        quick.connected(device, server: server, desktop: desktop)
        refreshRow(device.id)
    }

    @objc func newDevice() { edit(nil) }

    private func edit(_ prior: Device?, prefilledID: String? = nil) {
        let original = configuration
        let removalOwner = prior != nil && canRemoveBookmark && selected == prior ? window : nil
        let dialog = BookmarkEditorPanel(
            device: prior, canRemove: removalOwner != nil,
            initialID: prefilledID ?? mounted?.deviceID.stringValue ?? "", locksID: prefilledID != nil)
        dialog.appearance = window?.appearance
        while true {
            let choice = dialog.runModal()
            guard choice == .alertFirstButtonReturn || choice == .alertThirdButtonReturn else { return }
            do {
                guard configuration == original, try store.load() == original else { throw SettingsIssue.changedOnDisk }
                if choice == .alertThirdButtonReturn {
                    // Confirm the saved entry, never the draft name or ID. Cancelling preserves the draft.
                    guard let prior, let removalOwner, removalOwner === window, removalOwner.isVisible,
                        NSApp.isActive, selected == prior else { return }
                    let decision = BookmarkRemovalPanel(device: prior).runModal()
                    guard removalOwner === window, removalOwner.isVisible, NSApp.isActive else { return }
                    guard decision == .alertSecondButtonReturn else { continue }
                    try finishRemoval(decision, device: prior, snapshot: original)
                    return
                }
                let next = try dialog.draft
                guard next.id != access.id else { throw DeviceIssue.thisMac }
                try book.replace(prior, with: next)
                mounted?.search.stringValue = ""
                try reloadSettings()
                return
            } catch {
                if let issue = error as? DeviceIssue, issue != .stale {
                    dialog.showError(issue)
                } else {
                    showWorkspaceError(error)
                    return
                }
            }
        }
    }

    private var removalBlockReason: String? {
        if window?.attachedSheet != nil { return "请先关闭主窗口的对话框" }
        guard NSApp.isActive, window?.isKeyWindow == true else { return "切回主窗口后重新打开菜单" }
        return nil
    }

    private var canRemoveBookmark: Bool { removalBlockReason == nil }

    private func removeDevice() { if let selected { remove(selected) } }
    private func remove(_ device: Device) {
        guard canRemoveBookmark, let owner = window, selected == device else { return }
        let snapshot = configuration
        owner.beginSheet(BookmarkRemovalPanel(device: device)) { [weak self, weak owner] choice in
            guard let self, let owner, owner === self.window, owner.isVisible, NSApp.isActive else { return }
            do { try self.finishRemoval(choice, device: device, snapshot: snapshot) }
            catch { self.showWorkspaceError(error) }
        }
    }

    func finishRemoval(_ choice: NSApplication.ModalResponse, device: Device, snapshot: ClientSettings) throws {
        guard choice == .alertSecondButtonReturn else { return }
        guard configuration == snapshot, try store.load() == snapshot else { throw SettingsIssue.changedOnDisk }
        guard selected == device else { throw DeviceIssue.stale }
        try book.replace(device, with: nil)
        try reloadSettings()
    }

    private func copyID(_ selected: Device) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(selected.id, forType: .string)
    }

    // A failed request may still be visible after a different row was
    // selected. Do not let reloading the list replace the ID under review.
    func prepareIDReview(_ device: Device) {
        table.deselectAll(nil)
        fileRecipient = nil
        deviceID.stringValue = Device.prettyID(device.id)
        mounted?.updatePrimary()
    }

    func focusID() {
        do { try reloadSettings() } catch {
            showWorkspaceError(error)
            return
        }
        showWindow(nil)
        if page == .devices { select(.desktop) }
        guard canDialByID else {
            settings(configuration.server == nil ? .server : .network)
            return
        }
        if intent == .permissions {
            settings(.permissions)
            return
        }
        window?.makeFirstResponder(deviceID)
        deviceID.selectText(nil)
    }

    func resolveTarget(_ raw: String) throws -> (device: Device, saved: Bool) {
        guard configuration.server != nil else { throw SettingsIssue.noServer }
        guard try store.load() == configuration else { throw SettingsIssue.changedOnDisk }
        let target = try Device(id: raw.trimmingCharacters(in: .whitespacesAndNewlines), alias: "临时设备")
        if target.id == access.id { throw DeviceIssue.thisMac }
        if let known = try book.list().first(where: { $0.id == target.id }) { return (known, true) }
        return (target, false)
    }
    func verifyTarget(device: Device, server: ServerProfile, saved: Bool) throws {
        guard configuration.server == server, try store.load() == configuration else {
            throw SettingsIssue.changedOnDisk
        }
        if device.id == access.id { throw DeviceIssue.thisMac }
        guard configuration.connection.proxy == .direct else { throw ViewerError.proxy }
        if saved, !(try book.list()).contains(device) { throw DeviceIssue.stale }
    }
    private func startByID(files: Bool) {
        guard let server = configuration.server else { return }
        do {
            let target = try resolveTarget(deviceID.stringValue)
            if files, let fileRecipient, fileRecipient.id == target.device.id {
                guard target.saved, target.device == fileRecipient else { throw DeviceIssue.stale }
            }
            if files {
                confirmFiles(device: target.device, server: server, saved: target.saved)
            } else {
                confirmView(device: target.device, server: server, saved: target.saved)
            }
        } catch { showWorkspaceError(error) }
    }

    @objc private func requestFiles() {
        guard let device = selected, let server = configuration.server else { return }
        confirmFiles(device: device, server: server, saved: true)
    }
    private func confirmFiles(device: Device, server: ServerProfile, saved: Bool) {
        do {
            guard try store.load() == configuration else {
                try reloadSettings()
                throw SettingsIssue.changedOnDisk
            }
            try verifyTarget(device: device, server: server, saved: saved)
            guard configuration.access.files else { settings(.permissions); return }
            if let current = transfer, let target = current.targetID {
                if target != device.id {
                    let notice = WorkspaceStyle.alert("folder")
                    notice.messageText = "已有其他设备的文件传输窗口"
                    notice.informativeText = "请先完成或取消当前传输并关闭原窗口，再连接这台设备。"
                    WorkspaceStyle.help(notice.addButton(withTitle: "返回原窗口"), "回到已有的文件窗口，不建立第二个连接。")
                    WorkspaceStyle.help(notice.addButton(withTitle: "取消"), "返回上一步，放弃本次操作。")
                    guard notice.runModal() == .alertFirstButtonReturn else { return }
                }
                current.window?.deminiaturize(nil)
                current.showWindow(nil)
                return
            }
            guard checkDesktopBeforeFiles(device) else { return }
            let snapshot = configuration
            showWindow(nil)
            guard let owner = window else { throw ViewerError.unavailable }
            if let sheet = owner.attachedSheet { sheet.makeKeyAndOrderFront(nil); return }
            NSApp.activate()
            owner.deminiaturize(nil)
            owner.makeKeyAndOrderFront(nil)
            let confirm = WorkspaceStyle.alert("folder")
            let choice = try FileAccessChoice(to: confirm, device: device, saved: saved, settings: snapshot)
            let send = confirm.addButton(withTitle: "请求传输")
            WorkspaceStyle.help(send, "请求收发一个文件，对方同意后再选择文件和保存位置。")
            send.setAccessibilityIdentifier("file-request-send")
            send.keyEquivalent = "\r"
            let actionButton = confirm.addButton(withTitle: "取消")
            actionButton.keyEquivalent = "\u{1b}"
            WorkspaceStyle.help(actionButton, "返回上一步，放弃本次操作。")
            confirm.window.animationBehavior = .none
            confirm.layout()
            HostWindowController.showStartConfirmation(confirm, on: owner) { [weak self, weak owner] answer in
                guard answer == .alertFirstButtonReturn, let self, let owner, owner.isVisible,
                      owner === self.window else { return }
                self.startFileRequest(choice, device: device, server: server, saved: saved, snapshot: snapshot)
            }
        } catch { showWorkspaceError(error) }
    }

    // The same ID cannot serve a second channel. A file request must never
    // close the desktop, including when a delayed confirmation is submitted.
    private func checkDesktopBeforeFiles(_ device: Device) -> Bool {
        guard let viewer, viewer.targetID == device.id, viewer.hasLiveSession else { return true }
        viewer.pauseInput()
        viewer.window?.deminiaturize(nil)
        viewer.showWindow(nil)
        guard let owner = viewer.window else { return false }
        if let sheet = owner.attachedSheet { sheet.makeKeyAndOrderFront(nil); return false }
        let alert = WorkspaceStyle.alert("desktopcomputer")
        alert.messageText = "请先断开这台 Mac 的桌面连接"
        alert.informativeText = "同一台 Mac 暂不支持同时连接桌面和传输文件。当前桌面已保留，未发起文件请求。\n\n如需传文件，请先在桌面窗口点「断开」，再从收藏或文件页请求传输。"
        WorkspaceStyle.help(alert.addButton(withTitle: "返回桌面"), "回到当前的桌面会话，不请求传输文件。")
        HostWindowController.showStartConfirmation(alert, on: owner) { _ in }
        return false
    }

    private func startFileRequest(
        _ choice: FileAccessChoice, device: Device, server: ServerProfile, saved: Bool, snapshot: ClientSettings
    ) {
        do {
            guard configuration == snapshot else { throw SettingsIssue.changedOnDisk }
            try verifyTarget(device: device, server: server, saved: saved)
            guard checkDesktopBeforeFiles(device) else { return }
            guard transfer?.targetID == nil else { throw DeviceIssue.stale }
            let request = try choice.request()
            transfer?.close()
            let panel = TransferWindowController(alias: device.alias)
            panel.onConnectionAction = recovery(for: device, server: server, saved: saved, files: true)
            if saved {
                panel.onAvailable = { [weak self] in self?.recordApproved(device, server: server, desktop: false) }
                panel.onPresence = { [weak self, trusted = request.trusted] status in
                    self?.updatePresence(status, device: device, server: server, trusted: trusted)
                }
            }
            try panel.start(request, store: saved ? store : nil, settings: snapshot)
            panel.onClose = { [weak self, weak panel] in
                if self?.transfer === panel { self?.transfer = nil }
            }
            transfer = panel
            panel.showWindow(nil)
        } catch { showWorkspaceError(error) }
    }

    private func pairing(_ device: Device) throws {
        let snapshot = configuration
        let pair = try ViewerPair(configuration, id: device.id)
        let dialog = WorkspaceStyle.alert("link")
        dialog.messageText = "与“" + device.alias + "”配对"
        dialog.informativeText = "私钥只保存在本机钥匙串。把公钥交给对方，双方核对指纹后再信任。"
        dialog.accessoryView = DialogSections([
            ("display", "桌面访问", "配对快连会按已保存的权限请求键鼠、文本和声音。只想查看或调整本次权限，请选「连接桌面…」。"),
            ("folder", "文件收发", "可以用配对验证身份，每次传文件仍需对方单独同意。")
        ])
        WorkspaceStyle.help(dialog.addButton(withTitle: "显示配对公钥"), "生成或读取本机配对公钥，交给被控端核对，私钥保留在钥匙串。")
        WorkspaceStyle.help(dialog.addButton(withTitle: "取消"), "返回上一步，放弃本次操作。")
        WorkspaceStyle.help(dialog.addButton(withTitle: "忘记本机配对…"), "确认后删除本机的配对密钥。对方仍需单独撤销信任。")
        let answer = dialog.runModal()
        guard let server = snapshot.server, snapshot == configuration, try store.load() == snapshot else { throw DeviceIssue.stale }
        try verifyTarget(device: device, server: server, saved: true)
        if answer == .alertThirdButtonReturn {
            let forget = WorkspaceStyle.alert("key", warning: true)
            forget.messageText = "删除本机配对密钥？"
            forget.informativeText = "下次需要重新配对。若要撤销已经授予的信任，请在对方 Mac 停止被控并选择「撤销设备信任」。"
            WorkspaceStyle.help(forget.addButton(withTitle: "取消"), "返回上一步，放弃本次操作。")
            let actionButton = forget.addButton(withTitle: "删除密钥")
            actionButton.hasDestructiveAction = true
            WorkspaceStyle.help(actionButton, "删除本机的配对密钥，下次需要重新配对。")
            if forget.runModal() == .alertSecondButtonReturn {
                try verifyTarget(device: device, server: server, saved: true)
                try pair.forget()
                pairTasks.removeValue(forKey: device.id)?.cancel()
                pairing[device.id] = PairStatus.none
                verified.remove(device.id)
                refreshRow(device.id)
            }
            return
        }
        guard answer == .alertFirstButtonReturn else { return }
        let code = try pair.issue()
        pairTasks.removeValue(forKey: device.id)?.cancel()
        pairing[device.id] = .local
        refreshRow(device.id)
        let key = try ViewerPair.parse(code, for: device.id)
        let info = WorkspaceStyle.alert("checkmark.shield")
        info.messageText = "核对公钥指纹"
        info.informativeText = "在对方 Mac 的「被控设置 → 无人值守」中添加或重新配对设备。粘贴公钥后逐字核对，显示公钥本身不会授予访问权限。"
        let fingerprint = WorkspaceStyle.text(ViewerPair.fingerprint(key), 16, .medium)
        fingerprint.font = .monospacedSystemFont(ofSize: 16, weight: .medium)
        fingerprint.alignment = .center
        fingerprint.isSelectable = true
        fingerprint.frame = NSRect(x: 0, y: 0, width: 396, height: 26)
        info.accessoryView = fingerprint
        WorkspaceStyle.help(info.addButton(withTitle: "复制配对公钥"), "复制公钥给被控端，双方核对指纹后由被控端确认。")
        WorkspaceStyle.help(info.addButton(withTitle: "关闭"), "关掉此说明，不更改配对状态。")
        if info.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
        }
    }

    @objc private func requestView() {
        guard let device = selected, let server = configuration.server else { return }
        confirmView(device: device, server: server, quickPair: true)
    }

    static func addDesktopActions(to alert: WorkspaceAlert, allowControl: Bool) {
        let view = alert.addButton(withTitle: "仅查看")
        WorkspaceStyle.help(view, "第一次推荐仅查看。你能看到画面，不能操作对方的键盘和鼠标。")
        view.setAccessibilityIdentifier("desktop-request-view")
        view.keyEquivalent = "\r"
        view.keyEquivalentModifierMask = []
        if allowControl {
            let control = alert.addButton(withTitle: "请求控制")
            control.setAccessibilityIdentifier("desktop-request-control")
            control.keyEquivalent = "\r"
            control.keyEquivalentModifierMask = .command
            WorkspaceStyle.help(control, "请求控制（⌘回车），仍需对方允许。看到画面后点「启用键鼠」再操作。")
            control.refusesFirstResponder = false
        }
        let actionButton = alert.addButton(withTitle: "取消")
        actionButton.keyEquivalent = "\u{1b}"
        WorkspaceStyle.help(actionButton, "返回上一步，放弃本次操作。")
    }

    private func confirmView(device: Device, server: ServerProfile, saved: Bool = true, quickPair: Bool = false) {
        do {
            guard try store.load() == configuration else {
                try reloadSettings()
                throw SettingsIssue.changedOnDisk
            }
            try verifyTarget(device: device, server: server, saved: saved)
            guard checkTransfer(device) else { return }
            if let current = viewer, current.hasLiveSession, current.targetID == device.id {
                current.window?.deminiaturize(nil)
                current.showWindow(nil)
                return
            }
            guard window?.attachedSheet == nil else { window?.attachedSheet?.makeKeyAndOrderFront(nil); return }
            let snapshot = configuration
            var pairedDevice: Device?
            var pairingLocked = false
            if saved {
                do {
                    if let request = try ViewerPair.shortcut(device, settings: snapshot) {
                        if quickPair {
                            openDesktop(request, device: device, server: server, saved: true, snapshot: snapshot)
                            return
                        }
                        pairedDevice = device
                    }
                } catch ViewerError.pairingUnavailable {
                    // A shortcut must never fall back to another method. The
                    // explicit desktop menu can still offer manual choices.
                    if quickPair { throw ViewerError.pairingUnavailable }
                    pairingLocked = true
                }
            }
            showWindow(nil)
            guard let owner = window else { throw ViewerError.unavailable }
            NSApp.activate()
            owner.deminiaturize(nil)
            owner.makeKeyAndOrderFront(nil)
            let confirm = WorkspaceStyle.alert("desktopcomputer")
            let auth = AuthenticationPrompt.reviewDesktop(
                to: confirm, device: device, server: server, saved: saved, access: snapshot.access,
                pairedDevice: pairedDevice, pairingLocked: pairingLocked)
            Self.addDesktopActions(to: confirm, allowControl: snapshot.access.input)
            // Bind the confirmation to the original window and settings. A delayed
            // sheet response cannot act on another server, target or reopened UI.
            confirm.beginSheetModal(for: owner) { [weak self, weak owner] choice in
                guard let self, let owner, owner === self.window, owner.isVisible else { return }
                let control = snapshot.access.input && choice == .alertSecondButtonReturn
                guard control || choice == .alertFirstButtonReturn else { return }
                do {
                    let request = try auth.request(device, settings: snapshot, control: control)
                    self.openDesktop(request, device: device, server: server, saved: saved, snapshot: snapshot)
                } catch { self.showWorkspaceError(error) }
            }
        } catch { showWorkspaceError(error) }
    }

    private func openDesktop(_ request: ViewerRequest, device: Device, server: ServerProfile,
                             saved: Bool, snapshot: ClientSettings) {
        do {
            guard snapshot == configuration, try store.load() == snapshot else { throw SettingsIssue.changedOnDisk }
            try verifyTarget(device: device, server: server, saved: saved)
            guard checkTransfer(device) else { return }
            if viewer?.hasLiveSession == true {
                let warning = WorkspaceStyle.alert("arrow.left.arrow.right", warning: true)
                warning.messageText = "断开当前桌面并连接另一台设备？"
                warning.informativeText = "当前键鼠控制和画面共享将停止。"
                WorkspaceStyle.help(warning.addButton(withTitle: "切换设备"), "结束当前桌面，改为连接刚选的设备。")
                WorkspaceStyle.help(warning.addButton(withTitle: "取消"), "返回上一步，放弃本次操作。")
                guard warning.runModal() == .alertFirstButtonReturn else { return }
                guard snapshot == configuration else { throw SettingsIssue.changedOnDisk }
                try verifyTarget(device: device, server: server, saved: saved)
            }
            viewer?.close()
            let panel = SessionWindowController(
                session: try NativeSession(settings: configuration), store: saved ? store : nil)
            panel.onClose = { [weak self, weak panel] in
                if self?.viewer === panel { self?.viewer = nil }
            }
            if saved {
                panel.onAvailable = { [weak self] in self?.recordApproved(device, server: server, desktop: true) }
                panel.onPresence = { [weak self, trusted = request.trusted] status in
                    self?.updatePresence(status, device: device, server: server, trusted: trusted)
                }
            }
            panel.onDesktopAction = { [weak self, weak panel] action in
                guard let self, let panel, self.viewer === panel, panel.targetID == device.id else { return }
                do {
                    try self.verifyTarget(device: device, server: server, saved: saved)
                    switch action {
                    case .favorite:
                        if let known = try self.book.list().first(where: { $0.id == device.id }) {
                            self.edit(known)
                        } else {
                            self.edit(nil, prefilledID: device.id)
                        }
                    case .files:
                        self.confirmFiles(device: device, server: server, saved: saved)
                    case .reverse:
                        let prompt = WorkspaceStyle.alert("arrow.triangle.2.circlepath", warning: true)
                        prompt.messageText = "改由另一台 Mac 控制本机？"
                        prompt.informativeText = "当前桌面会断开。请在本机确认共享屏幕和键鼠范围，再让另一台 Mac 用本机 ID 连接。原会话的授权不会转移。"
                        WorkspaceStyle.help(prompt.addButton(withTitle: "断开并打开被控设置"), "断开远程桌面，再由你选择是否让对方访问这台 Mac。")
                        WorkspaceStyle.help(prompt.addButton(withTitle: "取消"), "返回上一步，放弃本次操作。")
                        guard prompt.runModal() == .alertFirstButtonReturn, self.viewer === panel else { return }
                        try self.verifyTarget(device: device, server: server, saved: saved)
                        self.showDesktop()
                        panel.close()
                        self.showHost()
                    }
                } catch { self.showWorkspaceError(error) }
            }
            panel.onConnectionAction = recovery(for: device, server: server, saved: saved, files: false)
            try panel.start(request, alias: device.alias)
            viewer = panel
            panel.showWindow(nil)
        } catch { showWorkspaceError(error) }
    }

    // An ID host serves one channel at a time. Do not strand a second
    // connection behind a still-running transfer or cancel a file silently.
    private func checkTransfer(_ device: Device) -> Bool {
        guard let transfer, transfer.targetID == device.id else { return true }
        transfer.window?.deminiaturize(nil)
        transfer.showWindow(nil)
        let notice = WorkspaceStyle.alert("folder")
        notice.messageText = "这台设备正在传输文件"
        notice.informativeText = "请先完成或取消传输，再连接远程桌面。"
        WorkspaceStyle.help(notice.addButton(withTitle: "返回文件传输"), "继续原有文件会话，不启动桌面。")
        notice.runModal()
        return false
    }

    // Deliberately retain only the initial selection. Recheck current trust,
    // then offer a new local confirmation without reusing a previous grant.
    private func recovery(for device: Device, server: ServerProfile, saved: Bool, files: Bool)
        -> (ConnectionAction) -> Void
    {
        { [weak self] action in
            guard let self else { return }
            do {
                try self.refreshIfNeeded()
                switch action {
                case .server: self.serverSettings()
                case .network: self.settings(.network)
                case .display: self.settings(.display)
                case .permissions: self.settings(.permissions)
                case .home, .editID:
                    self.showWindow(nil)
                    self.window?.deminiaturize(nil)
                    self.select(files ? .transfer : .desktop)
                    if action == .editID {
                        try self.verifyTarget(device: device, server: server, saved: saved)
                        self.prepareIDReview(device)
                        self.focusID()
                    }
                case .review:
                    try self.verifyTarget(device: device, server: server, saved: saved)
                    if files {
                        self.confirmFiles(device: device, server: server, saved: saved)
                    } else {
                        self.confirmView(device: device, server: server, saved: saved)
                    }
                }
            } catch { self.showWorkspaceError(error) }
        }
    }

    func startPeer(request: ViewerRequest, settings: ClientSettings) throws {
        guard request.peer?.role == .connect, let peer = request.peer else { throw ViewerError.protocolViolation }
        guard try store.load() == settings else { throw SettingsIssue.changedOnDisk }
        if let viewer, viewer.hasLiveSession {
            viewer.showWindow(nil)
            throw ViewerError.busy
        }
        if request.files {
            guard settings.access.files else { throw ViewerError.filesDisabled }
            if let transfer, transfer.targetID != nil { transfer.showWindow(nil); throw ViewerError.busy }
            transfer?.close()
            let panel = TransferWindowController(alias: "直连 Mac · " + peer.family.label)
            panel.onClose = { [weak self, weak panel] in
                if self?.transfer === panel { self?.transfer = nil }
            }
            try panel.start(request)
            transfer = panel
            panel.showWindow(nil)
            return
        }
        viewer?.close()
        let panel = SessionWindowController(session:try NativeSession(settings: settings, direct: request))
        panel.onClose = { [weak self, weak panel] in
            if self?.viewer === panel { self?.viewer = nil }
        }
        panel.onConnectionAction = { [weak self] action in
            switch action {
            case .permissions: self?.settings(.permissions)
            case .display: self?.settings(.display)
            case .home: self?.showDesktop()
            default: self?.openPeer?()
            }
        }
        try panel.start(request, alias: "直连 Mac · " + peer.family.label)
        viewer = panel
        panel.showWindow(nil)
    }

    @objc private func showHost() { openHost?() }

    func updateHost(_ value: LocalAccess) {
        guard value != access else { return }
        access = value
        mounted?.showIncoming(value)
        mounted?.needsLayout = true
        mounted?.access.show(value, device: configuration.deviceName, hasServer: configuration.server != nil)
    }

    @objc private func endAccess() {
        if access.connected { disconnectHost?() } else if access.enabled { stopHost?() }
    }

    @objc private func copyLocalID() {
        guard let id = access.shareableID, configuration.server != nil,
            (try? store.load()) == configuration
        else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(id, forType: .string)
    }

    static func connectionHelp() -> WorkspaceAlert {
        let alert = WorkspaceStyle.alert("questionmark.circle")
        alert.messageText = "连接两台 Mac"
        alert.informativeText = "先选一种连接方式。共享端能随时断开，控制端可按 ⌃⌥Esc 暂停键鼠。"
        alert.accessoryView = DialogSections([
            ("link", "按地址连接  ⌘J",
             "同一局域网或虚拟网络下，对方选「允许连接本机」，用独立密码开启直连。粘贴对方的连接信息，核对校验码后再输入密码。"),
            ("desktopcomputer", "使用设备 ID  ⌘K",
             "两端使用相同的服务器和公钥。对方在「被控设置」选屏并开启被控，你输入对方的 ID。首次建议选「仅查看」。"),
            ("checkmark.shield", "配对常用设备",
             "对方先设好无人值守密码。按 ⌘N 收藏设备，在「管理」中显示配对公钥。两端核对指纹后，由对方添加信任。")
        ])
        WorkspaceStyle.help(alert.addButton(withTitle: "完成"), "关闭帮助，回到原来的窗口。")
        WorkspaceStyle.help(alert.addButton(withTitle: "按地址连接"), "直接填写对方的地址、端口和校验码，不需要 ID 服务器。")
        WorkspaceStyle.help(alert.addButton(withTitle: "被控设置"), "决定谁可以访问这台 Mac。首次建议选每次询问。")
        return alert
    }

    @objc func showHelp() {
        switch Self.connectionHelp().runModal() {
        case .alertSecondButtonReturn: openPeer?()
        case .alertThirdButtonReturn: showHost()
        default: break
        }
    }

    @objc func openSettings() { settings(nil) }
    @objc func serverSettings() { settings(.server) }
    @objc func importProfile() { settings(.server)?.importServer() }
    @objc func pasteProfile() { settings(.server)?.pasteServer() }
    func receiveProfile(_ url: URL) {
        do {
            let profile = try ServerExchange.read(url)
            settings(.server)?.confirmServer(profile)
        } catch { showWorkspaceError(error) }
    }

    @discardableResult
    private func settings(_ page: SettingsPane?) -> SettingsWindowController? {
        do {
            let panel: SettingsWindowController
            if let current = settingsWindow {
                panel = current
            } else {
                panel = try SettingsWindowController(store: store)
                panel.beforeSave = { [weak self] old, new in
                    guard let self else { return false }
                    let disconnect =
                        old.server != new.server || old.access != new.access || old.connection != new.connection
                    if disconnect, self.transfer?.mayDisconnect() == false { return false }
                    let closeViewer =
                        disconnect && (self.viewer?.hasLiveSession == true || self.transfer?.targetID != nil)
                    guard self.access.enabled || closeViewer else { return true }
                    let prompt = WorkspaceStyle.alert("exclamationmark.triangle", warning: true)
                    prompt.messageText = "保存设置并结束受影响的连接？"
                    var detail: [String] = []
                    if closeViewer { detail.append("当前远程桌面或文件连接会关闭。") }
                    if self.access.enabled { detail.append("这台 Mac 会停止被控，需重新确认后才会开启。") }
                    prompt.informativeText = detail.joined(separator: "\n")
                    WorkspaceStyle.help(prompt.addButton(withTitle: "取消"), "返回上一步，放弃本次操作。")
                    let actionButton = prompt.addButton(withTitle: "保存并停止")
                    actionButton.hasDestructiveAction = true
                    WorkspaceStyle.help(actionButton, "保存新设置，同时停止提示中列出的连接或共享。")
                    return prompt.runModal() == .alertSecondButtonReturn
                }
                panel.onSave = { [weak self] in
                    guard let self else { return }
                    self.onSettingsSaved?()
                    do { try self.reloadSettings() } catch { self.showWorkspaceError(error) }
                }
                panel.onClose = { [weak self, weak panel] in
                    if self?.settingsWindow === panel { self?.settingsWindow = nil }
                }
                settingsWindow = panel
            }
            panel.reloadIfClean()
            if let page { panel.select(page) }
            panel.window?.deminiaturize(nil)
            panel.showWindow(nil)
            return panel
        } catch {
            showWorkspaceError(error)
            return nil
        }
    }

    @objc func performance() {
        if let inspector {
            inspector.present()
            return
        }
        let inspector = LocalCheckWindowController { [weak self] in
            AppMemory(
                main: .current, viewer: self?.viewer?.footprint ?? .inactive,
                host: self?.observeHost?() ?? .inactive, transfer: self?.transfer?.footprint ?? .inactive)
        }
        self.inspector = inspector
        inspector.h264LowLatency = configuration.display.prefersH264LowLatency
        inspector.onClose = { [weak self] in self?.inspector = nil }
        inspector.present()
    }

    @objc func testPattern() { openPreview { $0.startBoard() } }
    @objc func previewFullHD() { openPreview { $0.startFullHD() } }
    @objc func testWindow() { openPreview { $0.selectWindow() } }

    private func openPreview(_ launch: (PreviewWindowController) -> Void) {
        do { try reloadSettings() } catch {
            showWorkspaceError(error)
            return
        }
        preview?.close()
        let controller = PreviewWindowController(settings: configuration)
        controller.onClose = { [weak self, weak controller] in
            if self?.preview === controller { self?.preview = nil }
        }
        preview = controller
        controller.showWindow(nil)
        launch(controller)
    }

    func stopPreview() { preview?.stop() }
    func mayQuit() -> Bool {
        guard settingsWindow?.canClose() != false else { return false }
        return transfer?.mayDisconnect() ?? true
    }

    func prepareToQuit() {
        stopPreview()
        transfer?.stop()
        viewer?.close()
    }
    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow, closed === window else { return }
        fileRecipient = nil
        deviceID.stringValue = ""
        search.stringValue = ""
        table.deselectAll(nil)
        applySearch()
        if viewer == nil && preview == nil { VideoRendererPool.shared.purge() }
        if !closed.styleMask.contains(.fullScreen) { lastFrame = closed.frame }
        // AppKit still uses the window during windowWillClose. Recheck the
        // instance and visibility after returning to the event loop so an
        // immediate reopen cannot lose its current UI.
        Task { @MainActor [weak self] in
            guard let self, self.mounted != nil, self.window === closed,
                !closed.isVisible, !closed.isMiniaturized else { return }
            closed.delegate = nil
            self.pairTasks.values.forEach { $0.cancel() }
            self.pairTasks.removeAll()
            self.pairing.removeAll()
            self.mounted?.table.dataSource = nil
            self.mounted?.table.delegate = nil
            self.mounted?.search.delegate = nil
            self.mounted?.deviceID.delegate = nil
            // NSWindowController would otherwise transplant the old split
            // controller into our next window and retain its table and toolbar.
            self.contentViewController = nil
            closed.toolbar = nil
            self.mounted = nil
            self.window = nil
        }
    }
}
