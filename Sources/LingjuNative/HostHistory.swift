import Foundation

/// In-memory diagnostic history. Accept only fixed events; neither the peer
/// nor system error descriptions can supply strings or parameters to the log.
struct HostHistory {
    enum Event: String {
        case started = "已启动本机被控，等待注册"
        case directStart = "正在开启本机直连"
        case directListening = "已开启直连接听"
        case directTest = "已发送合成测试图，未共享桌面"
        case directStop = "已停止直连接听"
        case directExpired = "直连验证到期，已停止监听"
        case directBindFailure = "本机直连端口无法监听"
        case registered = "ID 服务已确认注册"
        case offline = "注册暂不可用，正在重试"
        case offer = "收到桌面请求"
        case approvalExpired = "等待批准超时，未授予访问"
        case approvalDeclined = "本机已拒绝来访请求"
        case controlled = "已授权本次键鼠控制"
        case viewed = "已授权本次仅查看"
        case screen = "切换已授权的屏幕"
        case readOnly = "已撤销键鼠控制"
        case file = "收到单文件请求"
        case fileDone = "单文件传输完成"
        case finished = "本次请求或连接已结束"
        case suspended = "已暂停，等待系统恢复"
        case waitingDisplay = "原显示器暂不可用，暂停接听"
        case waitingKeychain = "钥匙串暂不可用，暂停接听"
        case cooldown = "多次验证未通过，暂缓接听"
        case resumed = "暂缓接听已结束"
        case soundEnded = "本次系统声音已停止"
        case stopped = "本机已停止被控"
        case recording = "屏幕录制权限不可用"
        case accessibility = "辅助功能权限不可用"
        case noDisplay = "共享屏幕不可用，已停止被控"
        case noFrames = "画面处理超时或中断"
        case conflict = "设备 ID 已被占用"
        case refused = "服务端未允许注册"
        case identity = "无法核对原授权，已停止被控"
        case occupied = "另一份应用正在管理本机被控"
        case stoppedUnexpectedly = "被控组件异常或连接已中断"
        var level: ClientSettings.LogLevel {
            switch self {
            case .started, .directStart, .directListening, .directTest, .directStop, .directExpired, .registered,
                .controlled, .viewed, .finished, .suspended, .stopped, .readOnly, .resumed, .fileDone:
                .info
            case .offer, .screen, .soundEnded, .file: .debug
            case .offline, .cooldown, .waitingDisplay, .waitingKeychain, .approvalExpired, .approvalDeclined: .warning
            default: .error
            }
        }
    }
    struct Entry: Equatable {
        let event: Event
        var time: Date
        var count = 1
    }
    private(set) var entries = [Entry]()
    private(set) var level: ClientSettings.LogLevel = .warning
    private func accepts(_ event: Event) -> Bool {
        switch level {
        case .debug: true
        case .info: event.level != .debug
        case .warning: event.level == .error || event.level == .warning
        case .error: event.level == .error
        }
    }
    mutating func configure(_ value: ClientSettings.LogLevel) {
        guard level != value else { return }
        level = value
        entries = entries.filter { accepts($0.event) }
    }
    mutating func clear() { entries = [] }
    mutating func record(_ event: Event, at time: Date = Date()) {
        guard accepts(event) else { return }
        if let i = entries.indices.last, entries[i].event == event {
            entries[i].time = time
            entries[i].count = min(99999, entries[i].count + 1)
            return
        }
        if entries.count == 48 { entries.removeFirst() }
        entries.append(Entry(event: event, time: time))
    }
    mutating func failure(_ error: Error) {
        if let reason = error as? PeerIssue {
            if reason == .expired { record(.directExpired); return }
            if reason == .listen || reason == .changedInterface { record(.directBindFailure); return }
        }
        let event: Event =
            switch error as? HostIssue {
            case .anotherHost: .occupied
            case .noScreenAccess: .recording
            case .noInputAccess: .accessibility
            case .displayUnavailable: .noDisplay
            case .noFrames: .noFrames
            case .collision: .conflict
            case .refused: .refused
            case .invalidIdentity, .keychain, .keychainLocked: .identity
            case .cancelled: .stopped
            default: .stoppedUnexpectedly
            }
        record(event)
    }
    var summary: String {
        guard !entries.isEmpty else { return "本次运行在所选级别下暂无记录。" }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "MM-dd HH:mm:ss"
        return entries.reversed().map {
            let n = $0.count > 1 ? "　×\($0.count)" : ""
            return format.string(from: $0.time) + "　" + $0.event.rawValue + n
        }.joined(separator: "\n")
    }
}
