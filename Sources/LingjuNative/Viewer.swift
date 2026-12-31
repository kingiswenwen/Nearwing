import Darwin
import Foundation

/// One allocation per validated message. The dedicated pipe readers own their
/// read descriptors; no producer can reuse the storage while it is decoded.
enum SharedPipe {
    static func readExactly(_ length: Int, from file: FileHandle, onEOF: Error) throws -> Data {
        guard (1...8_388_608).contains(length) else { throw ViewerError.protocolViolation }
        var data = Data(count: length)
        _ = try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            try fill(buffer, from: file, onEOF: onEOF)
        }
        return data
    }

    static func fill(_ buffer: UnsafeMutableRawBufferPointer, from file: FileHandle, onEOF: Error) throws -> Int {
        let descriptor = file.fileDescriptor
        guard descriptor >= 0, let first = buffer.baseAddress else { throw onEOF }
        var offset = 0
        while offset < buffer.count {
            let n = Darwin.read(descriptor, first.advanced(by: offset), buffer.count - offset)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw onEOF }
            offset += n
        }
        return offset
    }
}

enum ViewerError: Error, LocalizedError, Equatable {
    case unverified, timedOut, declined, approvalExpired, approvalDeclined, policyRejected
    case setupLost, approvalLost, fileAccessDeclined
    case unknownDevice, offlineDevice, directoryUnavailable, directoryIdentity
    case directoryRejected, relayUnavailable, directUnavailable
    case pairingUnavailable, pairingRejected, authenticationFailed, passwordRequired, invalidCredential, cancelled, revoked, interrupted
    case peerDNS, peerPort, peerVersion, peerIdentity, peerBusy, peerLimited, peerFamily, peerSynthetic, peerPassword
    case peerNoRoute, peerTimeout, peerHandshake, peerOutsidePrivate
    case proxy, codec, unavailable, protocolViolation, ended, busy, filesDisabled, invalidFile, existingFile
    var errorDescription: String? {
        switch self {
        case .peerPassword: "直连密码错误。请核对被控 Mac 本次设置的独立访问密码。"
        case .peerDNS: "域名解析失败。请检查 Mac 的 DDNS 名称和系统 DNS。"
        case .peerOutsidePrivate: "没有可用的私网地址。请确认两台 Mac 已加入同一个局域网或虚拟网络，并使用对应的地址。"
        case .peerNoRoute: "系统找不到通往对方的可用路由。请检查本机是否有对应的 IPv6 或 IPv4 地址和网络出口。"
        case .peerTimeout: "连接目标 TCP 端口超时。请核对目标地址、监听状态和入站路径。"
        case .peerHandshake: "TCP 已连通，但直连握手没有完成。请确认端口属于\(Identity.chinese)，且对方仍在接听。"
        case .peerPort: "无法连接目标 TCP 端口。请核对被控端是否正在监听，以及所选 IP 版本的入站路径。"
        case .peerVersion: "端口已连通，但未收到兼容的\(Identity.chinese)直连协议。请核对端口与两端版本。"
        case .peerIdentity: "主机身份校验失败。请通过可信渠道核对被控 Mac 本次开启时的校验码。未发送密码。"
        case .peerBusy: "被控端正在处理另一条直连请求，请稍后再试。"
        case .peerLimited: "连续验证失败，直连被控端已暂缓接听，请稍后再试。"
        case .peerFamily: "域名没有所选 IP 版本的可用记录。IPv6 需要 AAAA 记录，IPv4 需要 A 记录。"
        case .peerSynthetic: "系统解析返回保留或映射地址，请核对域名或直接填写对方网卡的真实 IP。"
        case .unverified: "无法确认对方身份，连接已停止。请通过可信方式核对服务器公钥和设备 ID。"
        case .timedOut: "建连或访问确认超时，本次请求已结束。"
        case .approvalExpired: "对方未在时限内确认，本次请求已过期。请等对方就位后重新发起。"
        case .approvalDeclined: "对方已明确拒绝本次访问。"
        case .fileAccessDeclined: "文件访问未获批准。请确认对方已开启「单文件传输」，且桌面连接已经结束。使用配对时，两端都需要支持文件配对验证。"
        case .declined: "本次访问未获批准。对方版本或访问策略未提供具体原因。"
        case .policyRejected: "可用路径不符合所选的直连或中转策略，已停止连接。"
        case .unknownDevice: "当前服务器找不到这个设备 ID。请核对 ID，并确认两台 Mac 使用相同的服务器配置。"
        case .offlineDevice: "对方设备当前离线。请确认另一台 Mac 已唤醒，且\(Identity.chinese)显示「等待连接」。"
        case .directoryUnavailable: "无法连接 ID 服务器。请检查网络、服务器地址和端口。"
        case .directoryIdentity: "无法验证 ID 服务器。请核对服务器地址、公钥指纹和注册方式。"
        case .directoryRejected: "ID 服务器未接受请求。请核对服务器配置和访问权限。"
        case .relayUnavailable: "无法连接中转服务器。请核对中转地址、端口和当前网络。"
        case .directUnavailable: "未能建立直连。请确认两台 Mac 均已联网，并查看「连接与网络」中的连接策略。"
        case .proxy: "当前连接仅支持不使用代理。未启动连接，也不会自动修改你的网络偏好。"
        case .codec: "视频消息不完整或此编码暂不支持。"
        case .unavailable: "未找到连接组件。请使用包含连接组件的构建版本。"
        case .protocolViolation: "连接消息不完整或顺序异常，已停止接收。"
        case .invalidFile: "仅支持单个普通文件，不接受隐藏文件、文件夹或符号链接。"
        case .existingFile: "该目录已有同名文件。请选择其他保存位置。"
        case .filesDisabled: "文件传输已关闭，可在设置的「访问权限」中开启。"
        case .busy: "连接处理过慢。为避免发送过期操作，本次会话已停止。"
        case .interrupted: "连接因网络中断或超时而结束。请检查网络后重新连接。"
        case .revoked: "对方在按键或拖动过程中关闭了控制权限。本次连接已断开，以便对方重置键鼠状态。"
        case .cancelled: "已取消本次验证。"
        case .invalidCredential: "请填写有效的远程访问密码或六位数字验证码。"
        case .passwordRequired: "这台 Mac 开启了无人值守。已配对时请从收藏选择「使用设备配对」，也可以选择「使用远程访问密码」。"
        case .pairingUnavailable: "无法读取本机配对密钥。请解锁钥匙串后重试，或在连接时手动选择其他验证方式。"
        case .pairingRejected: "设备配对未通过。请从收藏重新显示配对公钥，在对方 Mac 的无人值守设置中核对信任。旧版公钥已停用时请点「重新配对」。"
        case .authenticationFailed: "远程访问验证未通过，已断开。请核对密码或验证码后重新连接。"
        case .setupLost: "还没完成加密握手，尚未进入对方确认环节。请检查连接策略和两端的注册方式。"
        case .approvalLost: "已建立加密通道，但尚未获得访问许可。请核对对方是否仍在接听，由对方确认新请求。"
        case .ended: "会话已结束。需要继续时请重新连接。"
        }
    }
}

struct ViewerRequest: Encodable, Sendable {
    let peer: PeerEndpoint?
    let directoryProtocol: ServerProfile.DirectoryProtocol?
    let id, idServer, relayServer, publicKey, name, codec, quality: String
    let chroma444: Bool
    let strategy: ClientSettings.Strategy
    let ipv6: Bool
    let fps, screen: Int
    let control, clipboard, autoClipboard, files, usePassword, audio: Bool
    let trusted: Bool
    let peerOffice: Bool

    // Keep the diagnosis tied to the actual request even if settings change
    // while connecting. No endpoint, key, ID or credentials in the message.
    var registrationDiagnostic: String? {
        guard peer == nil else { return nil }
        if directoryProtocol == .rustDeskOSS {
            return "开源版（UDP）未能验证服务器签发的设备身份。请核对两端的配置核对码、设备 ID 和公钥指纹。"
        }
        return "加密注册（TCP）未完成服务器验证。若对端为开源版（UDP），请在两端导入同一份 .lingju 配置并保存。"
    }

    // Request manual text when allowed. Polling and sound each require their
    // own saved opt-in and the host still has the final say on every visit.
    static func paired(_ device: Device, settings: ClientSettings) throws -> Self {
        let access = settings.access
        return try Self(device, settings, control: access.input, clipboard: access.exchangesText,
                        usePassword: true, audio: access.playsPairedAudio, trusted: true)
    }

    init(
        _ device: Device, _ settings: ClientSettings, control: Bool = false, clipboard: Bool = false,
        files: Bool = false, usePassword: Bool = false, audio: Bool = false, trusted: Bool = false
    ) throws {
        try settings.validate()
        peer = nil
        guard let server = settings.server else { throw SettingsIssue.noServer }
        guard settings.connection.proxy == .direct else { throw ViewerError.proxy }
        guard !files || settings.access.files else { throw ViewerError.filesDisabled }
        guard !trusted || usePassword else { throw ViewerError.protocolViolation }
        self.trusted = trusted
        peerOffice = false
        self.files = files
        self.usePassword = usePassword
        self.control = !files && control && settings.access.input
        self.audio = !files && audio && settings.access.audio
        self.clipboard = self.control && clipboard && settings.access.clipboard
        autoClipboard = self.clipboard && settings.access.syncsText
        screen = settings.display.screen
        id = device.id
        directoryProtocol = server.directoryProtocol
        idServer = server.idServer
        relayServer = server.relayServer
        publicKey = server.publicKey
        name = settings.deviceName.isEmpty ? Identity.english : settings.deviceName
        strategy = settings.connection.strategy
        ipv6 = settings.connection.ipv6
        fps = settings.display.maxFPS
        codec = settings.display.codec.rawValue
        quality = settings.display.quality.rawValue
        chroma444 = settings.display.chroma444
    }

    init(peer: PeerEndpoint, identity: PeerIdentity, settings: ClientSettings, control: Bool = false,
         exchange: HostExchange = HostExchange()) throws {
        try peer.check(settings)
        self.peer = peer
        id = identity.id
        directoryProtocol = nil
        idServer = ""
        relayServer = ""
        publicKey = identity.key
        strategy = .directOnly
        ipv6 = peer.family == .ipv6
        name = settings.deviceName.isEmpty ? Identity.english : settings.deviceName
        fps = settings.display.maxFPS
        screen = 0
        codec = settings.display.codec.rawValue
        quality = settings.display.quality.rawValue
        chroma444 = false
        trusted = false
        usePassword = peer.role == .connect
        files = usePassword && exchange.files
        guard !files || settings.access.files else { throw ViewerError.filesDisabled }
        self.control = usePassword && !files && control && settings.access.input
        clipboard = self.control && exchange.clipboard && settings.access.clipboard
        autoClipboard = clipboard && exchange.autoClipboard == true && settings.access.syncsText
        audio = usePassword && !files && exchange.audio == true && settings.access.audio
        peerOffice = peer.role == .listen ? exchange.requested : (files || clipboard || audio)
    }

    func initialFrame() throws -> Data {
        let data = try JSONEncoder().encode(self)
        guard data.count <= 4096 else { throw ViewerError.protocolViolation }
        var size = UInt32(data.count).bigEndian
        var message = withUnsafeBytes(of: &size) { Data($0) }
        message.append(data)
        return message
    }
}

struct ViewerGate {
    private enum State { case establishing, waiting, viewing, ended }
    private var state: State = .establishing
    private let files: Bool
    private let usePassword: Bool
    private let peerOnly: Bool
    private let trusted: Bool
    private var requestedPassword = false
    private var requestedCode = false
    private var audioAllowed: Bool
    private var audioReady = false
    init(files: Bool = false, usePassword: Bool = false, audio: Bool = false, peerOnly: Bool = false, trusted: Bool = false) {
        self.trusted = trusted
        self.peerOnly = peerOnly
        audioAllowed = audio && !files
        self.files = files
        self.usePassword = usePassword
    }

    mutating func accept(kind: UInt8, size: Int) throws {
        if !peerOnly && (32...43).contains(kind) { throw ViewerError.protocolViolation }
        if peerOnly && (kind == 3 || kind == 10 || (25...31).contains(kind) || !usePassword) {
            throw ViewerError.protocolViolation
        }
        if kind == 5 && size == 0 {
            let phase = state
            state = .ended
            switch phase {
            case .establishing: throw ViewerError.setupLost
            case .waiting: throw ViewerError.approvalLost
            case .viewing, .ended: throw ViewerError.ended
            }
        }
        if size == 0 {
            let reason: ViewerError?
            switch (state, kind) {
            case (.establishing, 17): reason = .unverified
            case (.establishing, 18), (.waiting, 18): reason = .timedOut
            case (.establishing, 19): reason = .declined
            case (.waiting, 19): reason = files ? .fileAccessDeclined : .declined
            case (.waiting, 45): reason = .approvalExpired
            case (.waiting, 46): reason = .approvalDeclined
            case (.establishing, 20): reason = .policyRejected
            case (.establishing, 25): reason = .unknownDevice
            case (.establishing, 26): reason = .offlineDevice
            case (.establishing, 27): reason = .directoryUnavailable
            case (.establishing, 28): reason = .directoryIdentity
            case (.establishing, 29): reason = .directoryRejected
            case (.establishing, 30): reason = .relayUnavailable
            case (.establishing, 31): reason = .directUnavailable
            case (.establishing, 32): reason = .peerDNS
            case (.establishing, 33): reason = .peerPort
            case (.establishing, 34): reason = .peerVersion
            case (.establishing, 35): reason = .peerIdentity
            case (.establishing, 36): reason = .peerBusy
            case (.establishing, 37): reason = .peerLimited
            case (.establishing, 38): reason = .peerFamily
            case (.establishing, 39): reason = .peerSynthetic
            case (.establishing, 40): reason = .peerNoRoute
            case (.establishing, 41): reason = .peerTimeout
            case (.establishing, 42): reason = .peerHandshake
            case (.establishing, 43): reason = .peerOutsidePrivate
            default: reason = nil
            }
            if let reason {
                state = .ended
                throw reason
            }
        }
        switch (state, kind) {
        case (.establishing, 1) where size == 0: state = .waiting
        case (.waiting, 44) where size == 64 && trusted && !peerOnly && usePassword && !requestedPassword:
            requestedPassword = true
        case (.waiting, 9) where size == 0 && !trusted && usePassword && !requestedPassword && !requestedCode:
            requestedPassword = true
        case (.waiting, 10) where !trusted && size == 0 && (!usePassword || requestedPassword) && !requestedCode:
            requestedCode = true
        case (.waiting, 16) where size == 0 && !usePassword && !requestedCode:
            state = .ended
            throw ViewerError.passwordRequired
        case (.waiting, 11) where size == 0:
            state = .ended
            throw trusted ? ViewerError.pairingRejected : ViewerError.authenticationFailed
        case (.waiting, 2), (.waiting, 3):
            guard size == 0, !usePassword || requestedPassword else { throw ViewerError.protocolViolation }
            state = .viewing
        case (.viewing, 15) where !files && size == 0:
            state = .ended
            throw ViewerError.interrupted
        case (.viewing, 12) where !files && size == 0:
            state = .ended
            throw ViewerError.revoked
        case (.viewing, 22) where audioAllowed && !audioReady && size == 5: audioReady = true
        case (.viewing, 23) where audioAllowed && audioReady && (1...1276).contains(size): break
        case (.viewing, 24) where audioAllowed && size == 0: audioAllowed = false
        case (.viewing, 13) where !files && (1...256).contains(size): break
        case (.viewing, 14) where !files && (size == 8 || size == 0): break
        case (.viewing, 8) where files && (1...2_097_152).contains(size): break
        case (.viewing, 4) where !files && (1...8_388_608).contains(size): break
        case (.viewing, 6) where !files && (1...16_384).contains(size): break
        case (.viewing, 7) where !files && (1...65_536).contains(size): break
        default: throw ViewerError.protocolViolation
        }
    }
}

enum ViewerEvent: Sendable {
    case audioFormat
    case audio(Data)
    case audioOff
    case statistics(LinkSample)
    case cursor(CGPoint?)
    case credential(second: Bool)
    case deviceProof(Data)
    case files(TransferNotice)
    case capabilities(ViewerCapabilities)
    case clipboard(String, UInt64)
    case waiting
    case approved(direct: Bool)
    case recovering
    case picture(FinishedImage, MovieCodec)
}

/// A single blocking reader on a dedicated queue. A pipe bounds producer
/// memory and an awaited read keeps decoded frames from piling up in AppKit.
final class ViewerReader: @unchecked Sendable {
    private let output: FileHandle
    private let queue: DispatchQueue
    private let decode = FrameDecoder(nativeOutput: true)
    private var gate: ViewerGate
    private var missedFrames = 0
    private var capabilities: ViewerCapabilities?

    init(output: FileHandle, files: Bool = false, usePassword: Bool = false, audio: Bool = false,
         fps: Int = 0, peerOnly: Bool = false, trusted: Bool = false) {
        self.output = output
        queue = DispatchQueue(label: "Lingju.videoReader", qos: VideoWork.priority(fps: files ? 0 : fps))
        gate = ViewerGate(files: files, usePassword: usePassword, audio: audio, peerOnly: peerOnly, trusted: trusted)
        // Query support during connection setup, without creating a decoder.
        if !files { queue.async { FrameDecoder.primeForDesktop() } }
    }

    func next() async throws -> ViewerEvent {
        try await withCheckedThrowingContinuation { result in
            queue.async {
                result.resume(with: Result { try autoreleasepool { try self.read() } })
            }
        }
    }

    private func receive(_ count: Int) throws -> Data {
        try SharedPipe.readExactly(count, from: output, onEOF: ViewerError.ended)
    }

    private func read() throws -> ViewerEvent {
        let header = try receive(5)
        let length = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        try gate.accept(kind: header[0], size: length)
        switch header[0] {
        case 22:
            guard try receive(5) == Data([0, 0, 187, 128, 2]) else { throw ViewerError.protocolViolation }
            return .audioFormat
        case 23: return .audio(try receive(length))
        case 24: return .audioOff
        case 1: return .waiting
        case 44: return .deviceProof(try receive(length))
        case 9, 10: return .credential(second: header[0] == 10)
        case 2, 3: return .approved(direct: header[0] == 2)
        case 13:
            return .statistics(try LinkSample.parse(receive(length)))
        case 14:
            guard length > 0 else { return .cursor(nil) }
            let bytes = try receive(length)
            let x = bytes.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            let y = bytes.suffix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard let scope = capabilities, let screen = scope.screens.first(where: { $0.index == scope.current }),
                x < screen.width, y < screen.height
            else { throw ViewerError.protocolViolation }
            return .cursor(CGPoint(x: CGFloat(x) / CGFloat(screen.width), y: CGFloat(y) / CGFloat(screen.height)))
        case 8: return .files(try TransferNotice.parse(receive(length)))
        case 6:
            let value = try ViewerCapabilities.parse(receive(length), after: capabilities)
            if value.current != capabilities?.current || value.screens != capabilities?.screens {
                decode.reset()
                missedFrames = 0
            }
            capabilities = value
            return .capabilities(value)
        case 7:
            guard let scope = capabilities, scope.clipboard else { throw ViewerError.protocolViolation }
            let bytes = try receive(length)
            // The payload is already typed UTF-8. Foundation's file decoder
            // strips a leading U+FEFF. Reject lossy decoding on macOS 14 too.
            let text = String(decoding: bytes, as: UTF8.self)
            guard text.utf8.elementsEqual(bytes), !bytes.contains(0) else { throw ViewerError.protocolViolation }
            return .clipboard(text, scope.epoch)
        case 4:
            let video: IncomingVideo
            do {
                video = try IncomingVideo.read(length) {
                    try SharedPipe.fill($0, from: output, onEOF: ViewerError.ended)
                }
            } catch MediaFailure.invalidPacket {
                throw ViewerError.codec
            }
            func picture(_ codec: MovieCodec, _ makeImage: () throws -> FinishedImage) throws -> ViewerEvent {
                do {
                    let image = try makeImage()
                    missedFrames = 0
                    return .picture(image, codec)
                } catch MediaFailure.needsKeyframe {
                    missedFrames += 1
                    guard missedFrames <= 120 else { throw ViewerError.codec }
                    return .recovering
                }
            }
            switch video {
            case .sample(let pts, let headers, let block):
                return try picture(headers.codec) {
                    FinishedImage(pixel: try decode.decode(pts: pts, headers: headers, block: block), sourcePTS: pts)
                }
            case .general(let packets):
                var result: ViewerEvent?
                for packet in packets {
                    guard case .video(let codec, _, let pts, _, _) = packet else { throw ViewerError.protocolViolation }
                    result = try picture(codec) {
                        FinishedImage(pixel: try decode.decode(packet), sourcePTS: pts)
                    }
                }
                guard let result else { throw ViewerError.protocolViolation }
                return result
            }
        default: throw ViewerError.protocolViolation
        }
    }
}

@MainActor
final class ViewerProcess {
    private let process = Process()
    var footprint: MemoryReading { stopped ? .inactive : .child(process) }
    private let commands = Pipe()
    private let events = Pipe()
    let reader: ViewerReader
    let writer: CommandWriter
    private var stopped = false
    let authentication = AuthenticationPrompt()
    let usePassword: Bool
    let deviceID: String
    let peerFamily: PeerFamily?

    init(request: ViewerRequest) throws {
        guard request.peer?.role != .listen else { throw ViewerError.protocolViolation }
        usePassword = request.usePassword
        deviceID = request.id
        peerFamily = request.peer?.family
        reader = ViewerReader(
            output: events.fileHandleForReading, files: request.files, usePassword: request.usePassword,
            audio: request.audio, fps: request.fps, peerOnly: request.peer != nil, trusted: request.trusted)
        writer = CommandWriter(commands.fileHandleForWriting)
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/lingju-transport")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw ViewerError.unavailable }
        let message = try request.initialFrame()
        process.executableURL = helper
        process.environment = [:]
        process.standardInput = commands
        process.standardOutput = events
        process.standardError = FileHandle.nullDevice
        // A failed helper launch must not terminate AppKit on a broken pipe.
        _ = fcntl(commands.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        do { try commands.fileHandleForWriting.write(contentsOf: message) } catch {
            stop()
            throw error
        }
    }

    // During authentication, input and file commands cannot be enqueued.
    // A single short frame is written directly, outside the JSON command buffer.
    func answer(_ value: String, second: Bool) throws {
        guard !stopped, process.isRunning else { throw ViewerError.ended }
        try CredentialFrame.withBytes(value, second: second) {
            try commands.fileHandleForWriting.write(contentsOf: $0)
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        authentication.dismiss()
        writer.cancel()
        let child = process
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            if child.isRunning { child.terminate() }
        }
    }
}
