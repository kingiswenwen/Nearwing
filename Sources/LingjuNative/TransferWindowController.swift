import AppKit

enum FileOperation: String, Encodable, Sendable {
    case reload, open, parent, upload, download, cancel
}

struct TransferNotice: Decodable, Sendable {
    enum State: String, Decodable, Sendable {
        case list, progress, done, cancelled, peerCancelled, expired, failed, rejected
    }
    struct Item: Decodable, Sendable {
        let name: String
        let size: UInt64
        let directory: Bool
    }
    let state: State
    let epoch, completed, total: UInt64?
    let directory: String?
    let entries: [Item]?
    let atRoot: Bool?
    let direction: ExchangeDirection?
    let sha256: String?
    let checksumFailed: Bool?

    static func parse(_ data: Data) throws -> Self {
        guard let notice = try? JSONDecoder().decode(Self.self, from: data),
            notice.sha256 == nil || (notice.state == .done && notice.sha256.map(SharedFilePolicy.validChecksum) == true),
            notice.checksumFailed == nil || notice.state == .failed
        else {
            throw ViewerError.protocolViolation
        }
        switch notice.state {
        case .list:
            guard let epoch = notice.epoch, epoch > 0, notice.atRoot != nil,
                let path = notice.directory, path.hasPrefix("/"), path.utf8.count <= 4096,
                path.rangeOfCharacter(from: .controlCharacters) == nil,
                let entries = notice.entries, entries.count <= 4096,
                entries.allSatisfy({ SharedFilePolicy.valid($0.name) })
            else { throw ViewerError.protocolViolation }
            if let direction = notice.direction {
                guard
                    notice.atRoot == true
                        && (direction == .upload
                            ? entries.isEmpty : entries.count == 1 && entries.first?.directory == false)
                else { throw ViewerError.protocolViolation }
            }
        case .progress:
            guard let current = notice.completed, let total = notice.total, current <= total else {
                throw ViewerError.protocolViolation
            }
        default: break
        }
        return notice
    }
}

/// The default emphasized table style forces white text and symbols, even
/// when the system accent is yellow. Match the foreground of the device list.
@MainActor private final class TransferCell: NSTableCellView {
    private let symbolColor: NSColor

    init(_ title: String, item: TransferNotice.Item? = nil) {
        symbolColor = item?.directory == true ? WorkspaceStyle.actionText : .secondaryLabelColor
        super.init(frame: .zero)
        let label = NSTextField(labelWithString: title)
        textField = label
        addSubview(label)
        if let item {
            label.lineBreakMode = .byTruncatingMiddle
            label.toolTip = title
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: item.directory ? "folder.fill" : "doc", accessibilityDescription: nil)
            imageView = icon
            addSubview(icon)
        }
        updateColors()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColors() }
    }

    private func updateColors() {
        let selected = backgroundStyle == .emphasized
        textField?.textColor = selected ? WorkspaceStyle.selectedText : (imageView == nil ? .secondaryLabelColor : .labelColor)
        imageView?.cell?.backgroundStyle = .normal
        imageView?.symbolConfiguration = .init(paletteColors: [selected ? WorkspaceStyle.selectedText : symbolColor])
    }

    override func layout() {
        super.layout()
        guard let textField else { return }
        imageView?.frame = NSRect(x: 6, y: bounds.midY - 9, width: 18, height: 18)
        let x: CGFloat = imageView == nil ? 0 : 32
        let height = textField.intrinsicContentSize.height
        textField.frame = textField.frame(forAlignmentRect: NSRect(
            x: x, y: floor(bounds.midY - height / 2), width: max(0, bounds.width - x), height: height))
    }
}

@MainActor
final class TransferWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource,
    NSTableViewDelegate
{
    private let alias: String
    private var process: ViewerProcess?
    private var fileProof: ((Data) throws -> Data)?
    var footprint: MemoryReading { process?.footprint ?? .inactive }
    private var loop: Task<Void, Never>?
    private var epoch: UInt64 = 0
    private var items: [TransferNotice.Item] = []
    private var atRoot = true
    private var direction: ExchangeDirection?
    private var terminal: String?
    private var receiptHash: String?
    private var downloadTarget: URL?
    private var receivedFile: URL?
    private let emptyHint = NSTextField(wrappingLabelWithString: "")
    private let emptyIcon = NSImageView()
    private let emptyTitle = NSTextField(labelWithString: "")
    private var pending: FileOperation?
    private let title = NSTextField(labelWithString: "文件传输")
    private let status = NSTextField(wrappingLabelWithString: "正在验证加密连接")
    private let progress = NSProgressIndicator()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var problem: ConnectionProblem?
    private var registration: String?
    var onConnectionAction: ((ConnectionAction) -> Void)?
    private let parent = WorkspaceButton("上一级", symbol: "chevron.up", kind: .secondary)
    private let reload = WorkspaceButton("刷新", symbol: "arrow.clockwise", kind: .secondary)
    private let upload = WorkspaceButton("上传文件…", symbol: "arrow.up", kind: .primary)
    private let download = WorkspaceButton("下载文件…", symbol: "arrow.down", kind: .secondary)
    private let cancel = WorkspaceButton("取消传输", kind: .secondary)
    private let reveal = WorkspaceButton("在访达中显示", symbol: "magnifyingglass", kind: .secondary)
    private let disconnect = WorkspaceButton("断开", kind: .danger)
    var onClose: (() -> Void)?
    var onAvailable: (() -> Void)?
    var onPresence: ((DevicePresence) -> Void)?
    var entryCount: Int { items.count }
    var statusText: String { status.stringValue }
    var targetID: String? { process?.deviceID }

    init(alias: String) {
        self.alias = alias
        let panel = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 746, height: 490),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: true)
        panel.title = "文件传输 · " + alias
        panel.contentMinSize = CGSize(width: 650, height: 370)
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = WorkspaceStyle.canvas
        super.init(window: panel)
        panel.delegate = self
        panel.center()
        guard let root = panel.contentView else { return }
        disconnect.controlSize = .large
        for (button, action, help) in [
            (parent, #selector(up), "回到上一级共享文件夹。到了最上层就不能再往上。"),
            (reload, #selector(refresh), "重新读取对方共享的文件列表，不会传输文件。"),
            (upload, #selector(chooseSource), "从这台 Mac 选一个文件发给对方。核对文件名和大小后再发送。"),
            (download, #selector(chooseDestination), "选一个文件，再选本机保存位置。不会覆盖同名文件。"),
            (cancel, #selector(cancelJob), "停止这次传输。单文件授权也会结束，重试需重新申请。"),
            (disconnect, #selector(disconnectSession), "断开文件连接。文件还没传完时会先请你确认。"),
            (reveal, #selector(revealDownload), "在访达里选中刚下载的文件，不会打开文件。")
        ] {
            button.target = self
            button.action = action
            button.heightAnchor.constraint(equalToConstant: WorkspaceStyle.actionHeight).isActive = true
            WorkspaceStyle.help(button, help)
        }
        for button in [parent, reload] { button.imagePosition = .imageOnly }
        title.font = WorkspaceStyle.heading
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let top = NSStackView(views: [parent, reload, title, NSView(), upload, download])
        top.orientation = .horizontal
        top.spacing = 8
        scroll.autohidesScrollers = true
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.backgroundColor = WorkspaceStyle.surface
        roundContent(scroll)
        let name = NSTableColumn(identifier: .init("name"))
        name.title = "远端文件"
        name.minWidth = 160
        name.width = 240
        name.resizingMask = [.autoresizingMask, .userResizingMask]
        let size = NSTableColumn(identifier: .init("size"))
        size.title = "大小"
        size.width = 128
        size.resizingMask = []
        table.addTableColumn(name)
        table.addTableColumn(size)
        table.style = .fullWidth
        table.autoresizingMask = [.width]
        table.backgroundColor = WorkspaceStyle.surface
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.rowHeight = 38
        table.setAccessibilityLabel("对方共享的文件")
        WorkspaceStyle.help(table, "单击选择一项。双击文件夹可以打开，双击文件可以选择本机保存位置。")
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClickedRow)
        scroll.documentView = table
        emptyIcon.imageScaling = .scaleProportionallyUpOrDown
        emptyIcon.setAccessibilityElement(false)
        emptyTitle.font = .systemFont(ofSize: 17, weight: .semibold)
        emptyTitle.alignment = .center
        emptyHint.textColor = .secondaryLabelColor
        emptyHint.alignment = .center
        emptyHint.isSelectable = true
        emptyHint.lineBreakMode = .byCharWrapping
        progress.isIndeterminate = false
        progress.minValue = 0
        progress.maxValue = 1
        progress.isHidden = true
        progress.setAccessibilityLabel("本次文件传输进度")
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byCharWrapping
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [status, NSView(), reveal, cancel, disconnect])
        footer.orientation = .horizontal
        footer.spacing = 8
        for view: NSView in [top, scroll, progress, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            view.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20).isActive = true
            view.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20).isActive = true
        }
        for view: NSView in [emptyIcon, emptyTitle, emptyHint] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
            view.centerXAnchor.constraint(equalTo: scroll.centerXAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            emptyIcon.widthAnchor.constraint(equalToConstant: 48),
            emptyIcon.heightAnchor.constraint(equalToConstant: 40),
            emptyIcon.bottomAnchor.constraint(equalTo: emptyTitle.topAnchor, constant: -12),
            emptyTitle.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: 2),
            emptyHint.topAnchor.constraint(equalTo: emptyTitle.bottomAnchor, constant: 8),
            emptyHint.widthAnchor.constraint(equalTo: scroll.widthAnchor, multiplier: 0.9),
            top.topAnchor.constraint(equalTo: root.topAnchor), top.heightAnchor.constraint(equalToConstant: 64),
            scroll.topAnchor.constraint(equalTo: top.bottomAnchor),
            scroll.bottomAnchor.constraint(equalTo: progress.topAnchor, constant: -8),
            progress.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: 64)
        ])
        showNotice("hourglass", "等待对方允许文件传输", "对方选择发送或接收后，你就可以传一个文件。")
        enableButtons()
    }

    private func roundContent(_ view: NSView) {
        view.wantsLayer = true
        view.layer?.cornerRadius = WorkspaceStyle.cardRadius
        view.layer?.cornerCurve = .continuous
        view.layer?.masksToBounds = true
    }

    private func hideNotice() {
        for view: NSView in [emptyIcon, emptyTitle, emptyHint] { view.isHidden = true }
        emptyHint.stringValue = ""
    }

    private func showNotice(_ symbol: String, _ heading: String, _ hint: String) {
        emptyIcon.image = WorkspaceStyle.icon(symbol, WorkspaceStyle.accent, size: 32)
        emptyTitle.stringValue = heading
        emptyHint.stringValue = hint
        for view: NSView in [emptyIcon, emptyTitle, emptyHint] { view.isHidden = false }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func start(_ request: ViewerRequest, store: SettingsStore? = nil, settings: ClientSettings? = nil) throws {
        guard request.files, !request.control, !request.clipboard, process == nil else {
            throw ViewerError.filesDisabled
        }
        if request.trusted {
            guard let store, let settings else { throw DeviceIssue.stale }
            fileProof = { [alias] binding in
                try ViewerPair.proof(binding, for: request, alias: alias, settings: settings, store: store)
            }
        } else {
            fileProof = nil
        }
        problem?.removeFromSuperview()
        problem = nil
        registration = request.registrationDiagnostic
        let child = try ViewerProcess(request: request)
        process = child
        loop = Task { [weak self, reader = child.reader] in
            do {
                while !Task.isCancelled {
                    let event = try await reader.next()
                    guard let self, self.process != nil, !Task.isCancelled else { return }
                    try self.update(event)
                }
            } catch {
                if !Task.isCancelled { self?.fail(error) }
            }
        }
        onPresence?(.connecting)
    }

    private var selected: TransferNotice.Item? {
        items.indices.contains(table.selectedRow) ? items[table.selectedRow] : nil
    }
    private func enableButtons() {
        let active = epoch > 0 && pending == nil && process != nil
        parent.isHidden = direction != nil || epoch == 0
        reload.isHidden = parent.isHidden
        upload.isHidden = direction == .download || epoch == 0
        download.isHidden = direction == .upload || epoch == 0
        cancel.isHidden = epoch == 0 || (direction == nil && pending == nil)
        reveal.isHidden = receivedFile == nil
        parent.isEnabled = active && !atRoot
        reload.isEnabled = active && direction == nil
        upload.isEnabled = active && direction != .download
        download.isEnabled = active && direction != .upload && selected != nil
        let preferDownload = direction == .download || selected != nil
        if (download.kind == .primary) != preferDownload {
            WorkspaceStyle.apply(preferDownload ? .primary : .secondary, to: download)
            WorkspaceStyle.apply(preferDownload ? .secondary : .primary, to: upload)
        }
        let folder = selected?.directory == true
        let action = folder ? "打开文件夹" : "下载文件…"
        if download.title != action {
            download.symbol = folder ? "folder" : "arrow.down"
            download.rename(action)
            WorkspaceStyle.help(download, folder ? "查看对方共享的这个文件夹。只能下载单个文件。"
                : "选择本机保存位置后，下载选中的文件。不会覆盖同名文件。")
        }
        cancel.isEnabled = pending == .upload || pending == .download || (active && direction != nil)
    }

    private func showSize(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        WorkspaceSelectionRow()
    }
    func tableViewSelectionDidChange(_ notification: Notification) { enableButtons() }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard items.indices.contains(row) else { return nil }
        let item = items[row]
        if column?.identifier.rawValue == "size" {
            return TransferCell(item.directory ? "—" : showSize(item.size))
        }
        return TransferCell(item.name, item: item)
    }

    private func perform(_ action: FileOperation, index: Int? = nil, path: String? = nil) {
        guard let process, epoch != 0, pending == nil || action == .cancel else { return }
        if action != .cancel {
            receivedFile = nil
            downloadTarget = action == .download ? path.map { URL(fileURLWithPath: $0) } : nil
        }
        pending = action
        progress.doubleValue = 0
        if action == .upload && items.isEmpty {
            showNotice("arrow.up.doc", "正在发送文件", "请保持连接，等待双方确认传输完成。")
        }
        enableButtons()
        status.stringValue = action == .cancel ? "正在取消…" : "正在等待对方响应…"
        do {
            try process.writer.send(.init(kind: .files, epoch: epoch, index: index, action: action, path: path))
        } catch { fail(error) }
    }

    @objc private func up() { perform(.parent) }
    @objc private func refresh() { perform(.reload) }
    @objc private func cancelJob() { perform(.cancel) }
    @objc private func disconnectSession() { window?.performClose(nil) }
    @objc private func revealDownload() {
        guard let receivedFile else { return }
        NSWorkspace.shared.activateFileViewerSelecting([receivedFile])
    }

    func mayDisconnect() -> Bool {
        guard pending == .upload || pending == .download else { return true }
        let alert = WorkspaceStyle.alert("stop.circle", warning: true)
        alert.messageText = "结束与“\(alias)”的文件传输？"
        alert.informativeText = "文件还没有传完。断开后需要重新选择文件。"
        WorkspaceStyle.help(alert.addButton(withTitle: "继续传输"), "回到文件窗口，继续传完这个文件。")
        let stop = alert.addButton(withTitle: "停止并断开")
        stop.hasDestructiveAction = true
        WorkspaceStyle.help(stop, "结束文件连接。下次要重新选择文件，不能从中断处继续。")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { mayDisconnect() }

    @objc private func chooseSource() {
        guard upload.isEnabled else { return }
        let active = epoch
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.prompt = "选择文件"
        if direction != nil { panel.message = "取消选择可重选文件。要结束本次传输，请返回后点「取消传输」。" }
        guard panel.runModal() == .OK, let url = panel.url, active == epoch else { return }
        do {
            let size = try SharedFilePolicy.source(url)
            let alert = WorkspaceStyle.alert("doc.badge.arrow.up")
            alert.messageText = "发送“\(url.lastPathComponent)”到“\(alias)”？"
            let destination = direction == .upload ? "对方还需确认保存位置。" : "目标文件夹为 \(title.stringValue)。"
            alert.informativeText = "\(showSize(size)) · \(destination)\n同名文件不会自动覆盖。"
            WorkspaceStyle.help(alert.addButton(withTitle: "发送"), "发送刚才选的文件，不共享整个文件夹。")
            WorkspaceStyle.help(alert.addButton(withTitle: "取消"), "放弃这次选择，不发送文件。")
            guard alert.runModal() == .alertFirstButtonReturn, active == epoch else { return }
            guard try SharedFilePolicy.source(url) == size else { throw ViewerError.invalidFile }
            perform(.upload, path: url.path)
        } catch { showWorkspaceError(error) }
    }

    @objc private func openClickedRow() {
        guard table.clickedRow >= 0, table.clickedRow == table.selectedRow else { return }
        chooseDestination()
    }
    @objc private func chooseDestination() {
        guard download.isEnabled, let item = selected else { return }
        let active = epoch
        let index = table.selectedRow
        if item.directory {
            perform(.open, index: index)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.message = "下载“\(item.name)”（\(showSize(item.size))），请选择本机保存目录。不会覆盖同名文件。"
        if direction != nil { panel.message += "取消选择可重选目录。要结束本次传输，请返回后点「取消传输」。" }
        panel.prompt = "下载到这里"
        guard panel.runModal() == .OK, let folder = panel.url, active == epoch else { return }
        do {
            let target = try SharedFilePolicy.destination(folder: folder, name: item.name, size: item.size)
            perform(.download, index: index, path: target.path)
        } catch { showWorkspaceError(error) }
    }

    func update(_ event: ViewerEvent) throws {
        switch event {
        case .waiting:
            status.stringValue = fileProof != nil ? "正在验证设备配对" :
                (process?.usePassword == true ? "等待密码验证" : "请在对方 Mac 上选择发送文件或允许接收。")
        case .deviceProof(let binding):
            guard let process, let fileProof else { throw ViewerError.protocolViolation }
            try process.answer(fileProof(binding).base64EncodedString(), second: false)
            status.stringValue = "已提交配对验证，等待对方确认单文件传输。"
        case .credential(let second):
            guard fileProof == nil, let window, let process else { throw ViewerError.protocolViolation }
            status.stringValue = "等待远程访问验证"
            try process.authentication.present(second: second, owner: window, alias: alias, process: process) {
                [weak self] error in self?.fail(error)
            }
        case .approved(let direct):
            guard process?.authentication.active != true else { throw ViewerError.protocolViolation }
            fileProof = nil
            onPresence?(.online)
            showNotice("folder", "正在读取共享文件", "已建立加密连接。")
            status.stringValue = "正在读取对方共享的文件…"
            window?.title = "文件传输 · \(alias) · 已加密 · " + (direct ? "P2P 直连" : "中转")
        case .files(let notice):
            switch notice.state {
            case .list:
                guard let next = notice.epoch, next > epoch, let entries = notice.entries else {
                    throw ViewerError.protocolViolation
                }
                epoch = next
                direction = notice.direction
                title.stringValue = direction == nil ? (notice.directory ?? "") : "单文件收发"
                if direction == .upload {
                    showNotice("arrow.up.doc", "对方同意接收一个文件", "点「上传文件」选择文件，核对名称和大小后再发送。")
                } else if entries.isEmpty {
                    showNotice("folder", "这个文件夹是空的", "可以上传一个文件，或刷新查看对方新共享的内容。")
                } else {
                    hideNotice()
                }
                progress.isHidden = true
                terminal = nil
                title.toolTip = title.stringValue
                items = entries
                if let onAvailable {
                    self.onAvailable = nil
                    onAvailable()
                }
                atRoot = notice.atRoot ?? true
                table.deselectAll(nil)
                table.reloadData()
                pending = nil
                if direction == .download {
                    table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                    status.stringValue = "对方仅共享了这一个文件，下载后连接自动结束。"
                } else if direction == .upload {
                    status.stringValue = "接收方还需要确认保存位置。"
                } else {
                    status.stringValue = "\(entries.count) 项 · 仅传输选中的单个文件"
                }
            case .progress:
                guard pending != .cancel, let count = notice.completed, let total = notice.total else { return }
                progress.isHidden = false
                progress.doubleValue = total > 0 ? Double(count) / Double(total) : 1
                if count == 0 && direction == .upload {
                    status.stringValue = "等待对方确认保存位置…"
                } else if count == total {
                    status.stringValue = "正在等待双方确认…"
                } else {
                    status.stringValue = "\(pending == .upload ? "上传" : "下载")   \(showSize(count)) / \(showSize(total))"
                }
            case .done:
                let shouldReload = pending == .upload
                pending = nil
                receivedFile = downloadTarget
                downloadTarget = nil
                progress.doubleValue = 1
                status.stringValue = SharedFilePolicy.receipt(verified: notice.sha256 != nil)
                if direction != nil {
                    terminal = status.stringValue + "本次授权已结束。"
                    receiptHash = notice.sha256
                    stop(finished: true)
                } else if shouldReload {
                    refresh()
                }
            case .cancelled, .peerCancelled, .expired, .failed, .rejected:
                pending = nil
                downloadTarget = nil
                progress.doubleValue = 0
                progress.isHidden = true
                if notice.checksumFailed == true {
                    status.stringValue = "SHA-256 校验未通过，请重新选择文件并传输。"
                } else if notice.state == .expired {
                    status.stringValue = FileInterruption.expired.message
                } else if notice.state == .cancelled || notice.state == .peerCancelled {
                    let byViewer = notice.state == .cancelled
                    status.stringValue = direction?.cancellation(byViewer: byViewer).message
                        ?? (byViewer ? "本机已取消传输。" : "对方已取消传输。")
                } else {
                    status.stringValue = "传输未完成，请检查同名文件、可用空间和访问权限。"
                }
                if direction != nil && notice.state != .rejected {
                    terminal = status.stringValue
                    stop()
                } else if items.isEmpty {
                    showNotice("exclamationmark.circle", "传输未完成", "请检查下方提示，再重新选择文件。")
                }
            }
            enableButtons()
        default: throw ViewerError.protocolViolation
        }
    }

    private func fail(_ error: Error) {
        if direction != nil && terminal == nil { terminal = "文件连接已中断，未收到完成确认。请在接收端核对后再重试。" }
        let duringSetup = epoch == 0 && terminal == nil
        stop(error: error)
        if duringSetup, let onConnectionAction {
            hideNotice()
            let notice = ConnectionProblem(error: error, registration: registration)
            notice.onChoose = onConnectionAction
            roundContent(notice)
            problem?.removeFromSuperview()
            problem = notice
            notice.cover(scroll)
            switch error as? ViewerError {
            case .approvalDeclined: status.stringValue = "对方已拒绝文件请求。"
            case .approvalExpired: status.stringValue = FileInterruption.expired.message
            default: status.stringValue = "已断开 · 未传输文件"
            }
        } else {
            status.stringValue = terminal ?? error.localizedDescription
        }
        status.toolTip = status.stringValue
    }

    func stop(finished: Bool = false, error: Error? = nil) {
        let finish = onPresence
        onPresence = nil
        onAvailable = nil
        loop?.cancel()
        loop = nil
        process?.stop()
        process = nil
        fileProof = nil
        items.removeAll()
        epoch = 0
        pending = nil
        downloadTarget = nil
        title.stringValue = "已断开"
        title.toolTip = nil
        window?.title = "文件传输 · " + alias
        table.reloadData()
        if terminal == nil { progress.doubleValue = 0 }
        status.stringValue = terminal ?? "会话已结束，未完成的传输已停止。"
        // A full byte count still needs a completion notice from the peer.
        progress.isHidden = true
        if let terminal {
            let hint = terminal + (receiptHash.map { "\nSHA-256\n" + $0 } ?? "")
            showNotice(finished ? "checkmark.circle" : "xmark.circle", finished ? "文件已传完" : "传输已结束", hint)
        } else {
            showNotice("link.badge.plus", "文件连接已结束", "需要传输文件时，请重新连接。")
        }
        direction = nil
        disconnect.rename("关闭")
        WorkspaceStyle.apply(.secondary, to: disconnect)
        if receivedFile != nil { WorkspaceStyle.apply(.primary, to: reveal) }
        WorkspaceStyle.help(disconnect, "关闭这个窗口，已保存的文件不会被删除。")
        enableButtons()
        finish?(DevicePresence(after: error))
    }

    func windowWillClose(_ notification: Notification) {
        receivedFile = nil
        terminal = nil
        receiptHash = nil
        stop()
        problem?.removeFromSuperview()
        problem = nil
        onConnectionAction = nil
        onClose?()
    }
}
