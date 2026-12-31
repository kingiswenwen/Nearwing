import AppKit
import CryptoKit
import Darwin

/// Refuse links and non-regular files throughout the settings lifecycle,
/// including dangling links that FileManager.fileExists would miss.
private struct FileRevision: Equatable {
    let device: dev_t
    let number: ino_t
    let length: off_t
    let changed: Int
    let nanos: Int
    let digest: Data?

    static func read(_ url: URL) throws -> FileRevision? {
        var value = stat()
        if lstat(url.path, &value) != 0 {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard (value.st_mode & S_IFMT) == S_IFREG, value.st_nlink == 1 else { throw SettingsIssue.format }
        let hash = value.st_size <= 65536 ? Data(SHA256.hash(data: try SettingsStore.read(url))) : nil
        return Self(
            device: value.st_dev, number: value.st_ino, length: value.st_size,
            changed: value.st_ctimespec.tv_sec, nanos: value.st_ctimespec.tv_nsec, digest: hash)
    }
}

extension SettingsStore {
    var previousFile: URL { file.deletingPathExtension().appendingPathExtension("previous.json") }
    var resumeMarker: URL { file.deletingLastPathComponent().appendingPathComponent("host-resume.json") }

    func previous() throws -> ClientSettings? {
        guard try FileRevision.read(previousFile) != nil else { return nil }
        return try ClientSettings.parse(Self.read(previousFile))
    }

    func save(_ settings: ClientSettings, replacing previous: ClientSettings? = nil) throws {
        try settings.validate()
        let revision = try FileRevision.read(file)
        let current = revision == nil && previous == nil ? nil : try load()
        if let previous, current != previous { throw SettingsIssue.changedOnDisk }
        let bytes = try SettingsJSON.encode(settings)
        let oldBackup = try FileRevision.read(previousFile)
        if revision != nil && current == settings { return }
        if settings.server == nil {
            if oldBackup != nil { try FileManager.default.removeItem(at: previousFile) }
        } else if let current, revision != nil {
            try Self.write(SettingsJSON.encode(current), to: previousFile)
        }
        guard try FileRevision.read(file) == revision else { throw SettingsIssue.changedOnDisk }
        try Self.write(bytes, to: file)
    }
}

struct StartupRepair {
    enum Kind { case settings, bookmarks }
    let kind: Kind
    let damaged: URL
    let previous: ClientSettings?
    private let store: SettingsStore
    private let revision: FileRevision

    static func inspect(_ store: SettingsStore) throws -> Self? {
        let config: ClientSettings
        do { config = try store.load() } catch {
            guard let file = try FileRevision.read(store.file) else { throw error }
            var previous = try? store.previous()
            previous?.access = .init(input: false, clipboard: false, files: false, audio: false)
            return Self(kind: .settings, damaged: store.file, previous: previous, store: store, revision: file)
        }
        let book = DeviceBook(store: store, server: config.server)
        do { _ = try book.list() } catch {
            guard let file = try FileRevision.read(book.file) else { throw error }
            return Self(kind: .bookmarks, damaged: book.file, previous: nil, store: store, revision: file)
        }
        return nil
    }

    /// Caller explicitly selected recovery. Check the exact file again after
    /// the modal confirmation, preserve its bytes and revoke any old autostart
    /// intent before opening a new home window.
    @discardableResult
    func repair(restore: Bool) throws -> URL {
        guard let latest = try Self.inspect(store), latest.kind == kind, latest.damaged == damaged,
            latest.revision == revision, !restore || latest.previous == previous
        else { throw SettingsIssue.changedOnDisk }
        let target: ClientSettings?
        if restore {
            guard kind == .settings, let previous else { throw SettingsIssue.format }
            target = previous
        } else if kind == .settings {
            target = try ClientSettings.defaults()
        } else {
            target = nil
        }
        if try FileRevision.read(store.resumeMarker) != nil {
            try FileManager.default.removeItem(at: store.resumeMarker)
        }
        let name = damaged.deletingPathExtension().lastPathComponent + "-unreadable-" + UUID().uuidString + ".json"
        let archived = damaged.deletingLastPathComponent().appendingPathComponent(name)
        guard try FileRevision.read(damaged) == revision else { throw SettingsIssue.changedOnDisk }
        let manager = FileManager.default
        try manager.moveItem(at: damaged, to: archived)
        do {
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archived.path)
            if let target {
                guard try FileRevision.read(store.file) == nil else { throw SettingsIssue.changedOnDisk }
                try store.save(target)
            }
        } catch {
            if !manager.fileExists(atPath: damaged.path) { try? manager.moveItem(at: archived, to: damaged) }
            throw error
        }
        return archived
    }

    @MainActor func askToRepair() throws -> Bool {
        let alert = WorkspaceStyle.alert("externaldrive.badge.exclamationmark", warning: true)
        let bookmark = kind == .bookmarks
        alert.messageText = bookmark ? "当前设备收藏无法读取" : "本机设置无法读取"
        alert.informativeText = (bookmark ? "可保留原件并重建当前收藏，其他服务器的收藏和连接设置保持不变。" : "可保留原件并使用离线默认设置。") + "修复后不会自动启动被控。"
        alert.alertStyle = .warning
        let repairButton = alert.addButton(withTitle: bookmark ? "保留原件并重建" : "离线启动")
        WorkspaceStyle.help(repairButton, bookmark
            ? "保存损坏的原文件，重新建立空的收藏列表。其他服务器的收藏不会改变。"
            : "保留原件，改用离线默认设置。暂时不需要 ID 连接时建议选这项。")
        WorkspaceStyle.help(alert.addButton(withTitle: "退出"), "关闭邻翼，保留所有文件。想先备份时建议退出。")
        if previous != nil {
            WorkspaceStyle.help(alert.addButton(withTitle: "查看上一版…"), "先查看上一次保存的设置。确认恢复前不会改动文件。")
        }
        WorkspaceStyle.help(alert.addButton(withTitle: "在访达中查看"), "在访达中定位无法读取的文件，本次不修复。")
        let answer = alert.runModal()
        if answer == .alertFirstButtonReturn {
            _ = try repair(restore: false)
            return true
        }
        if answer == .alertSecondButtonReturn || answer == .cancel || answer == .abort { return false }
        if answer == .alertThirdButtonReturn, let previous {
            let confirm = WorkspaceStyle.alert("clock.arrow.circlepath")
            confirm.messageText = "恢复上一版设置？"
            confirm.informativeText =
                SettingsDiff.describe(from: try .defaults(), to: previous) + "\n\n原文件会保留。访问权限全部关闭，恢复后不会自动连接。"
            WorkspaceStyle.help(confirm.addButton(withTitle: "确认恢复"), "保留损坏的原件，恢复上一版设置。访问权限全部关闭，不会自动启动被控。")
            WorkspaceStyle.help(confirm.addButton(withTitle: "取消"), "放弃这次恢复，原来的设置文件保持不变。")
            guard confirm.runModal() == .alertFirstButtonReturn else { return false }
            _ = try repair(restore: true)
            return true
        }
        NSWorkspace.shared.activateFileViewerSelecting([damaged])
        return false
    }
}

enum SettingsDiff {
    static func describe(from a: ClientSettings, to b: ClientSettings) -> String {
        var changes = [String]()
        func add(_ name: String, _ before: String, _ after: String) {
            if before != after { changes.append(name + "　" + before + " → " + after) }
        }
        func toggle(_ name: String, _ x: Bool, _ y: Bool) { add(name, x ? "开" : "关", y ? "开" : "关") }
        add("ID 服务器", a.server?.idServer ?? "未配置", b.server?.idServer ?? "未配置")
        add("注册方式", a.server?.protocolName ?? "未配置", b.server?.protocolName ?? "未配置")
        add("中转视频上限", a.server?.relayVideoKbps.map(String.init) ?? "跟随本机",
            b.server?.relayVideoKbps.map(String.init) ?? "跟随本机")
        add("中转", a.server?.relayServer.nonEmpty ?? "自动", b.server?.relayServer.nonEmpty ?? "自动")
        if a.server?.publicKey != b.server?.publicKey {
            changes.append("公钥指纹将变更\n" + (b.server?.fingerprint ?? "已清空"))
        }
        add("连接策略", route(a.connection.strategy), route(b.connection.strategy))
        toggle("IPv6", a.connection.ipv6, b.connection.ipv6)
        toggle("自动重连", a.connection.reconnect, b.connection.reconnect)
        if a.connection.proxy != b.connection.proxy || a.connection.socks5 != b.connection.socks5 {
            changes.append("代理设置将变更")
        }
        if a.deviceName != b.deviceName { changes.append("本机名称将变更") }
        add("目标帧率", String(a.display.maxFPS), String(b.display.maxFPS))
        add("码率上限", String(a.display.maxKbps), String(b.display.maxKbps))
        add("编码", a.display.codec.rawValue, b.display.codec.rawValue)
        toggle("H.264 低延迟", a.display.prefersH264LowLatency, b.display.prefersH264LowLatency)
        toggle("60 帧平滑显示", a.display.prefersSmoothPlayback, b.display.prefersSmoothPlayback)
        toggle("4:4:4", a.display.chroma444, b.display.chroma444)
        toggle("全屏隐藏工具栏", a.display.prefersHiddenBars, b.display.prefersHiddenBars)
        toggle("自动更新", a.automaticUpdates, b.automaticUpdates)
        if a.display.screen != b.display.screen || a.display.scale != b.display.scale
            || a.display.quality != b.display.quality
        {
            changes.append("画质、缩放或默认显示器将变更")
        }
        toggle("键盘与鼠标", a.access.input, b.access.input)
        toggle("共享剪贴板", a.access.clipboard, b.access.clipboard)
        toggle("双向自动同步文本", a.access.syncsText, b.access.syncsText)
        toggle("文件传输", a.access.files, b.access.files)
        toggle("音频", a.access.audio, b.access.audio)
        toggle("配对连接请求声音", a.access.playsPairedAudio, b.access.playsPairedAudio)
        if a.logLevel != b.logLevel { changes.append("诊断级别将变更") }
        return changes.isEmpty ? "内容相同" : changes.joined(separator: "\n")
    }
    private static func route(_ r: ClientSettings.Strategy) -> String {
        switch r {
        case .preferDirect: "优先直连"
        case .directOnly: "仅直连"
        case .forceRelay: "强制中转"
        }
    }
}
extension String {
    fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}

extension SettingsStore {
    func permitsExport(to output: URL) -> Bool {
        guard output.isFileURL else { return false }
        let parent = output.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let root = file.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: output.path)) == nil else { return false }
        let name = output.lastPathComponent.lowercased()
        if parent.path.lowercased() == root.path.lowercased() {
            let reserved = [file, previousFile, resumeMarker].map { $0.lastPathComponent.lowercased() }
            if reserved.contains(name) || name.hasPrefix("devices-") || name.contains("-unreadable-") {
                return false
            }
        }
        return true
    }
}
