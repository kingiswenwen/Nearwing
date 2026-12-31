import AppKit

/// These actions only open a local page or a fresh confirmation. A prior
/// grant, challenge answer or selected file cannot be reused by this view.
enum ConnectionAction: Equatable {
    case server, network, editID, review, home, display, permissions

    var label: String {
        switch self {
        case .server: "检查服务器设置"
        case .network: "检查连接策略"
        case .editID: "核对设备 ID"
        case .review: "重新连接…"
        case .home: "回到主窗口"
        case .display: "检查画面设置"
        case .permissions: "查看访问权限"
        }
    }

    var help: String {
        switch self {
        case .server: "打开服务器设置，核对两端的地址和公钥。不会自动重试。"
        case .network: "查看本机的连接方式，通常建议先尝试直连。不会修改系统网络。"
        case .editID: "回到设备信息，向对方核实正确的 ID 后再连接。"
        case .review: "重新确认连接对象和访问方式。上一次连接的授权不会沿用。"
        case .home: "返回主窗口，查看收藏或选择其他设备。"
        case .display: "检查画面编码和帧率。遇到兼容问题，建议先试自动编码和 30 帧。"
        case .permissions: "打开本机访问权限设置。只需开启本次要用的功能，不会自动连接。"
        }
    }
}

struct ConnectionProblemDescription {
    let title: String
    let detail: String
    let action: ConnectionAction
    let symbol: String

    init(_ error: Error, registration: String? = nil) {
        let reason = error as? ViewerError ?? .ended
        detail = reason == .directoryIdentity ? (registration ?? reason.localizedDescription) : reason.localizedDescription
        (title, action, symbol) =
            switch reason {
            case .peerPassword: ("直连密码错误", .review, "lock")
            case .peerDNS: ("域名解析失败", .review, "network.slash")
            case .peerOutsidePrivate: ("没有可用的私网地址", .review, "network.slash")
            case .peerNoRoute: ("没有可用路由", .review, "network.slash")
            case .peerTimeout: ("目标端口连接超时", .review, "clock")
            case .peerHandshake: ("直连握手未完成", .review, "network")
            case .peerPort: ("目标端口不通", .review, "network.slash")
            case .peerVersion: ("直连协议不兼容", .review, "exclamationmark.triangle")
            case .peerIdentity: ("主机校验未通过", .review, "lock.trianglebadge.exclamationmark")
            case .peerBusy: ("对方正忙", .review, "clock")
            case .peerLimited: ("暂缓直连接听", .review, "clock")
            case .peerFamily, .peerSynthetic: ("请核对 IP 地址", .review, "network.slash")
            case .unverified, .directoryIdentity: ("身份验证未通过", .server, "lock.trianglebadge.exclamationmark")
            case .directoryUnavailable: ("无法连接 ID 服务器", .server, "server.rack")
            case .directoryRejected: ("服务器未接受连接", .server, "server.rack")
            case .unknownDevice: ("没有找到这台设备", .editID, "magnifyingglass")
            case .offlineDevice: ("对方设备离线", .review, "desktopcomputer")
            case .timedOut: ("连接超时", .review, "clock")
            case .interrupted: ("连接已中断", .review, "network")
            case .directUnavailable, .policyRejected, .proxy: ("没有可用的连接路径", .network, "network")
            case .relayUnavailable: ("中转服务不可用", .server, "server.rack")
            case .pairingUnavailable: ("本机配对密钥不可用", .home, "lock")
            case .pairingRejected, .authenticationFailed, .passwordRequired, .invalidCredential: ("需要重新验证", .review, "lock")
            case .filesDisabled: ("文件传输未开启", .permissions, "folder")
            case .codec: ("无法显示画面", .display, "display")
            case .approvalExpired: ("等待批准超时", .review, "clock")
            case .approvalDeclined: ("对方已拒绝", .home, "hand.raised")
            case .fileAccessDeclined: ("文件访问未获批准", .review, "folder")
            case .declined: ("访问未获批准", .home, "hand.raised")
            case .cancelled: ("已取消验证", .home, "xmark.circle")
            case .revoked: ("控制权限已撤销", .home, "hand.raised")
            case .setupLost: ("连接在握手时中断", .network, "network.slash")
            case .approvalLost: ("确认前已断开", .review, "person.badge.clock")
            case .ended: ("连接已结束", .review, "display")
            default: ("本次连接已停止", .home, "exclamationmark.circle")
            }
    }
}

/// Allocate this only after a session has stopped. No polling or background
/// connection; a single button dispatches through the window's owner.
@MainActor
final class ConnectionProblem: NSView {
    let problem: ConnectionProblemDescription
    let actionButton = NSButton(title: "", target: nil, action: nil)
    var onChoose: ((ConnectionAction) -> Void)?
    private let icon = NSImageView()
    private let heading = NSTextField(labelWithString: "")
    private let info = NSTextField(wrappingLabelWithString: "")
    override var isFlipped: Bool { true }

    init(error: Error, registration: String? = nil) {
        problem = ConnectionProblemDescription(error, registration: registration)
        super.init(frame: .zero)
        icon.image =
            NSImage(systemSymbolName: problem.symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil)
        icon.contentTintColor = .controlAccentColor
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        heading.font = WorkspaceStyle.heading
        heading.alignment = .center
        heading.stringValue = problem.title
        info.font = .systemFont(ofSize: 13)
        info.textColor = .secondaryLabelColor
        info.alignment = .center
        info.stringValue = problem.detail
        info.toolTip = problem.detail
        actionButton.title = problem.action.label
        actionButton.controlSize = .large
        actionButton.bezelColor = .controlAccentColor
        WorkspaceStyle.help(actionButton, problem.action.help)
        actionButton.target = self
        actionButton.action = #selector(chosen)
        [icon, heading, info, actionButton].forEach(addSubview)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    @objc private func chosen() { onChoose?(problem.action) }

    func cover(_ target: NSView) {
        guard let root = target.superview else { return }
        translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(self)
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: target.leadingAnchor),
            topAnchor.constraint(equalTo: target.topAnchor),
            trailingAnchor.constraint(equalTo: target.trailingAnchor),
            bottomAnchor.constraint(equalTo: target.bottomAnchor),
        ])
    }
    override func layout() {
        super.layout()
        // A failed file request has a shorter viewport than a desktop. Give
        // the explanation its measured height before allocating icon space.
        let width = min(476, bounds.width - 32)
        let height = ceil(info.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 300)).height ?? 38)
        let buttonWidth = max(136, actionButton.intrinsicContentSize.width + 8)
        let compact = bounds.height < height + 168
        let symbol: CGFloat = compact ? 32 : 48
        let gap: CGFloat = compact ? 8 : 16
        let y = max(0, floor((bounds.height - (symbol + gap + 32 + 6 + height + gap + 40)) / 2))
        let x = bounds.midX
        icon.frame = NSRect(x: x - symbol / 2, y: y, width: symbol, height: symbol)
        heading.frame = NSRect(x: x - width / 2, y: icon.frame.maxY + gap, width: width, height: 32)
        info.frame = NSRect(x: x - width / 2, y: heading.frame.maxY + 6, width: width, height: height)
        actionButton.frame = NSRect(x: x - buttonWidth / 2, y: info.frame.maxY + gap, width: buttonWidth, height: 40)
    }

    override func draw(_ dirtyRect: NSRect) {
        WorkspaceStyle.surface.setFill()
        bounds.fill()
    }
}
