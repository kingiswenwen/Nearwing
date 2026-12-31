import Foundation

struct HostNotice: Decodable, Sendable {
    enum Kind: String, Decodable {
        case registered, offline, resumed, refused, collision, offer, active, sent, pointer, key, text, quality,
            refresh, readOnly, clipboard, clipboardOff, ended
        case display, audioSent, audioOff, listening, listenFailed
        case fileOffer, fileReady, fileIncoming, fileProgress, fileDone, fileCancelled, fileExpired
    }
    let kind: Kind
    let token: UInt64?
    let directoryUnverified: Bool?
    let stream: UInt64?
    let index: Int?
    let size, completed: UInt64?
    let job: Int?
    let name: String?
    let sha256: String?
    let direction: ExchangeDirection?
    let input, automatic, direct, down, press, cooldown, clipboard, audio, autoClipboard, paired: Bool?
    let codec, peer, text, quality: String?
    let fps, retry, x, y, mask, flags, code: Int?

    // In a JSON string a control character can occupy six bytes.
    static let maxBytes = 6 * 65_536 + 1024
    static func parse(_ data: Data) throws -> Self {
        guard (1...maxBytes).contains(data.count),
            let event = try? JSONDecoder().decode(Self.self, from: data)
        else { throw ViewerError.protocolViolation }
        return event
    }
}

struct HostOffer: Equatable, Sendable {
    let token: UInt64
    let peer: String
    let input, automatic, direct: Bool
    let codec: MovieCodec
    let fps: Int
    let quality: ClientSettings.Quality
    var clipboard = false
    var audio = false
    var autoClipboard = false
}

struct HostSize: Encodable, Equatable, Sendable {
    let width, height: Int
    var valid: Bool {
        (2...8192).contains(width) && (2...8192).contains(height) && width.isMultiple(of: 2)
            && height.isMultiple(of: 2) && width * height <= 33_554_432
    }
}

struct HostGrant: Equatable, Sendable {
    let offer: HostOffer
    var width, height: Int
    var input: Bool
    var clipboard = false
    var audio = false
    var autoClipboard = false
    // Set only by the authenticated transport's active notice for this token.
    var paired = false
    var audioStopped = false
    var index = 0
    var stream: UInt64?
    var frameToken: UInt64 { stream ?? token }
    var token: UInt64 { offer.token }
}

enum HostOperation: Equatable, Sendable {
    case pointer(mask: Int, x: Int, y: Int, flags: Int)
    case key(code: Int, down: Bool, press: Bool)
    case text(String)
}

enum HostEffect: Sendable {
    case availability
    case offer(HostOffer)
    case open(HostGrant)
    case display(HostGrant)
    case input(HostOperation)
    case refresh(ClientSettings.Quality?)
    case readOnly
    case clipboard(String)
    case clipboardOff, audioOff
    case file(HostFileSession)
    case closed(cooldown: Bool)
    case none
}

struct HostCommand: Encodable, Sendable {
    enum Kind: String, Encodable { case accept, expire, reject, disconnect, shareFile, receiveFile, mute, stopClipboard }
    let kind: Kind
    let token: UInt64
    var width, height: Int?
    var input: Bool?
    var audio: Bool?
    var autoClipboard: Bool?
    var path: String?
    var size: UInt64?
    var job: Int?
    var others: [HostSize]?

    func frame() throws -> Data {
        let payload = try JSONEncoder().encode(self)
        guard (1...8192).contains(payload.count) else { throw ViewerError.protocolViolation }
        var size = UInt32(payload.count).bigEndian
        var data = withUnsafeBytes(of: &size) { Data($0) }
        data.append(payload)
        return data
    }

    static func clipboard(_ text: String, token: UInt64) throws -> Data {
        guard token > 0, (1...65_536).contains(text.utf8.count), !text.contains("\0")
        else { throw ViewerError.protocolViolation }
        var n = UInt32(text.utf8.count + 9).bigEndian
        var number = token.bigEndian
        var frame = Data(capacity: text.utf8.count + 13)
        withUnsafeBytes(of: &n) { frame.append(contentsOf: $0) }
        frame.append(1)
        withUnsafeBytes(of: &number) { frame.append(contentsOf: $0) }
        frame.append(contentsOf: text.utf8)
        return frame
    }

    static func audio(_ packets: [Data], token: UInt64) throws -> Data {
        guard token > 0, (1...6).contains(packets.count), packets.allSatisfy({ (1...1276).contains($0.count) })
        else {
            throw ViewerError.protocolViolation
        }
        var n = UInt32(packets.reduce(9) { $0 + 2 + $1.count }).bigEndian
        var frame = withUnsafeBytes(of: &n) { Data($0) }
        frame.append(2)
        var id = token.bigEndian
        withUnsafeBytes(of: &id) { frame.append(contentsOf: $0) }
        for packet in packets {
            var length = UInt16(packet.count).bigEndian
            withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
            frame.append(packet)
        }
        return frame
    }

    static func video(_ packet: DeskPacket, token: UInt64) throws -> Data {
        try videoParts(packet, token: token).joined()
    }

    // Construct the envelope only after the gate reserved this exact stream.
    static func videoParts(_ packet: DeskPacket, token: UInt64) throws -> VideoParts {
        guard token > 0 else { throw ViewerError.protocolViolation }
        do {
            return try packet.videoParts { wireBytes in
                var length = UInt32(wireBytes + 9).bigEndian
                var id = token.bigEndian
                var data = Data(capacity: 13 + 32)
                withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
                data.append(0)
                withUnsafeBytes(of: &id) { data.append(contentsOf: $0) }
                return data
            }
        } catch { throw ViewerError.protocolViolation }
    }
}

/// The key-verified transport makes an offer. Only the Mac UI can grant an
/// exact display and input scope, even when the password was already verified.
struct HostSessionGate {
    private let options: HostOptions
    private let hasTrustedViewer: Bool
    private(set) var registered = false
    private(set) var directoryUnverified = false
    private(set) var retryAfter: Int?
    private(set) var offer: HostOffer?
    private var prepared: HostGrant?
    private(set) var file: HostFileSession?
    // The panel disappears as soon as we revoke its grant. Keep only the
    // reason until the matching transport finishes, never a path or name.
    private(set) var fileInterruption: FileInterruption?
    private(set) var active: HostGrant?
    private var retiring: UInt64?
    private var pendingAudio = false
    private var pendingFrame = false
    private var hasPicture = false
    private var dimensions = [HostSize]()

    init(options: HostOptions, hasTrustedViewer: Bool = false) {
        self.options = options
        self.hasTrustedViewer = hasTrustedViewer
    }

    mutating func approve(
        token: UInt64, width: Int, height: Int, input: Bool, others: [HostSize] = [], audio: Bool = false
    ) throws
        -> HostCommand
    {
        try options.validateDisplays()
        guard others.count == (options.additionalDisplays?.count ?? 0), others.allSatisfy({ $0.valid }) else {
            throw ViewerError.protocolViolation
        }
        guard let offer, token == offer.token, prepared == nil, active == nil, retiring == nil,
            !input || (offer.input && options.input),
            !audio || (options.allowsAudio && offer.audio),
            (2...8192).contains(width), (2...8192).contains(height),
            width.isMultiple(of: 2), height.isMultiple(of: 2), width * height <= 33_554_432
        else { throw ViewerError.protocolViolation }
        dimensions = [HostSize(width: width, height: height)] + others
        let clipboard = input && offer.clipboard && options.allowsClipboard
        let sync = clipboard && offer.autoClipboard && options.allowsAutoClipboard
        prepared = HostGrant(
            offer: offer, width: width, height: height, input: input,
            clipboard: clipboard, audio: audio, autoClipboard: sync)
        return HostCommand(
            kind: .accept, token: token, width: width, height: height, input: input, audio: audio,
            autoClipboard: sync, others: others)
    }

    mutating func selectFile(token: UInt64, source: URL?) throws -> HostCommand {
        guard file?.token == token, retiring == nil, let cmd = try file?.choose(source: source) else {
            throw ViewerError.protocolViolation
        }
        return cmd
    }

    mutating func destination(token: UInt64, job: Int, folder: URL) throws -> HostCommand {
        guard file?.token == token, retiring == nil, let cmd = try file?.accept(job: job, folder: folder) else {
            throw ViewerError.protocolViolation
        }
        return cmd
    }

    mutating func close(token: UInt64, expired: Bool = false) throws -> HostCommand {
        guard offer?.token == token || file?.token == token, retiring == nil else {
            throw ViewerError.protocolViolation
        }
        let waiting = active == nil && prepared == nil && (file == nil || file?.stage == .requested)
        guard !expired || waiting else { throw ViewerError.protocolViolation }
        let kind: HostCommand.Kind = waiting ? (expired ? .expire : .reject) : .disconnect
        if let file, file.stage != .completed {
            fileInterruption = waiting ? (expired ? .expired : .declined) : file.direction?.cancellation(byViewer: false)
        }
        retire()
        retiring = token
        return .init(kind: kind, token: token)
    }

    private mutating func retire() {
        offer = nil
        dimensions = []
        file = nil
        active = nil
        prepared = nil
        pendingFrame = false
        pendingAudio = false
        hasPicture = false
    }

    var canSendAudio: Bool { active?.audio == true && hasPicture && !pendingAudio }
    mutating func reserveAudio(token: UInt64) -> Bool {
        guard canSendAudio, active?.frameToken == token else { return false }
        pendingAudio = true
        return true
    }
    mutating func mute() -> HostCommand? {
        guard let grant = active, grant.audio else { return nil }
        pendingAudio = false
        active?.audio = false
        active?.audioStopped = true
        return HostCommand(kind: .mute, token: grant.token)
    }

    var canSendFrame: Bool { active != nil && !pendingFrame }

    mutating func reserveFrame(token: UInt64) -> Bool {
        guard active?.frameToken == token, !pendingFrame else { return false }
        pendingFrame = true
        return true
    }

    private func operation(_ event: HostNotice, grant: HostGrant) throws -> HostOperation {
        guard grant.input && hasPicture else { throw ViewerError.protocolViolation }
        switch event.kind {
        case .pointer:
            guard let mask = event.mask, let x = event.x, let y = event.y, let flags = event.flags,
                (0...15).contains(flags)
            else { throw ViewerError.protocolViolation }
            if mask == 3 {
                guard (-512...512).contains(x), (-512...512).contains(y) else {
                    throw ViewerError.protocolViolation
                }
            } else {
                guard [0, 9, 10, 17, 18].contains(mask), (0..<grant.width).contains(x),
                    (0..<grant.height).contains(y)
                else { throw ViewerError.protocolViolation }
            }
            return .pointer(mask: mask, x: x, y: y, flags: flags)
        case .key:
            guard let code = event.code, (0..<128).contains(code), let down = event.down, let press = event.press
            else { throw ViewerError.protocolViolation }
            return .key(code: code, down: down, press: press)
        case .text:
            guard let text = event.text, (1...4096).contains(text.utf8.count), !text.contains("\0")
            else { throw ViewerError.protocolViolation }
            return .text(text)
        default: throw ViewerError.protocolViolation
        }
    }

    mutating func receive(_ event: HostNotice) throws -> HostEffect {
        switch event.kind {
        case .listenFailed: throw PeerIssue.listen
        case .registered, .listening:
            registered = true
            directoryUnverified = false
            retryAfter = nil
            return .availability
        case .offline:
            registered = false
            directoryUnverified = event.directoryUnverified == true
            retryAfter = event.retry.flatMap { (1...60).contains($0) ? $0 : nil }
            return .availability
        case .resumed:
            guard offer == nil, retiring == nil else { throw ViewerError.protocolViolation }
            return .availability
        case .collision: throw HostIssue.collision
        case .refused: throw HostIssue.refused
        case .ended:
            retire()
            retiring = nil
            fileInterruption = nil
            return .closed(cooldown: event.cooldown == true)
        default: break
        }
        guard let token = event.token, token > 0 else { throw ViewerError.protocolViolation }
        if token == retiring { return .none }
        if var session = file {
            if event.kind == .fileCancelled || event.kind == .fileExpired {
                guard session.token == token, event.sha256 == nil, let direction = session.direction,
                    session.stage != .preparing, session.stage != .completed
                else { throw ViewerError.protocolViolation }
                fileInterruption = event.kind == .fileExpired ? .expired : direction.cancellation(byViewer: true)
                retire()
                retiring = token
                return .none
            }
            try session.handle(event)
            file = session
            return .file(session)
        }
        switch event.kind {
        case .fileOffer:
            guard registered, retiring == nil, offer == nil, options.allowsFiles,
                let direct = event.direct, let name = event.peer, name.count <= 64,
                name.rangeOfCharacter(from: .controlCharacters) == nil
            else { throw ViewerError.protocolViolation }
            let session = HostFileSession(token: token, peer: name, direct: direct)
            file = session
            return .file(session)
        case .offer:
            guard options.allowsDesktop, registered, offer == nil, retiring == nil,
                let automatic = event.automatic, automatic == (options.mode == .unattended),
                let input = event.input, !input || options.input,
                event.audio != true || options.allowsAudio,
                event.autoClipboard != true || (options.allowsAutoClipboard && event.clipboard == true),
                event.clipboard != true || (options.allowsClipboard && input), let direct = event.direct,
                let fps = event.fps, (1...120).contains(fps),
                let codec = event.codec, ["h264", "h265"].contains(codec),
                let name = event.peer, name.count <= 64, name.rangeOfCharacter(from: .controlCharacters) == nil,
                let value = event.quality, let quality = ClientSettings.Quality(rawValue: value)
            else { throw ViewerError.protocolViolation }
            let request = HostOffer(
                token: token, peer: name.isEmpty ? "未命名设备" : name,
                input: input, automatic: automatic, direct: direct,
                codec: codec == "h265" ? .hevc : .h264, fps: fps, quality: quality,
                clipboard: event.clipboard == true, audio: event.audio == true, autoClipboard: event.autoClipboard == true)
            offer = request
            return .offer(request)
        case .active:
            guard var prepared, prepared.token == token, active == nil, event.input == prepared.input,
                event.paired != true || (hasTrustedViewer && prepared.offer.automatic),
                (event.audio ?? false) == prepared.audio,
                (event.autoClipboard ?? false) == prepared.autoClipboard,
                (event.clipboard ?? false) == prepared.clipboard
            else { throw ViewerError.protocolViolation }
            prepared.paired = event.paired == true
            active = prepared
            self.prepared = nil
            return .open(prepared)
        default: break
        }
        guard let grant = active, grant.token == token else { throw ViewerError.protocolViolation }
        switch event.kind {
        case .display:
            guard let target = event.index, dimensions.indices.contains(target), target != grant.index,
                let stream = event.stream, stream > grant.frameToken
            else { throw ViewerError.protocolViolation }
            var selected = grant
            selected.index = target
            selected.width = dimensions[target].width
            selected.height = dimensions[target].height
            selected.stream = stream
            pendingFrame = false
            pendingAudio = false
            hasPicture = false
            active = selected
            return .display(selected)
        case .audioSent:
            guard grant.audio, event.stream == grant.frameToken else { return .none }
            guard pendingAudio else { throw ViewerError.protocolViolation }
            pendingAudio = false
            return .none
        case .audioOff:
            guard grant.audio else { return .none }
            _ = mute()
            return .audioOff
        case .sent:
            guard (event.stream ?? token) == grant.frameToken else { return .none }
            guard pendingFrame else { throw ViewerError.protocolViolation }
            pendingFrame = false
            hasPicture = true
            return .none
        case .clipboard:
            guard hasPicture, grant.input, grant.clipboard, let text = event.text,
                (1...65_536).contains(text.utf8.count), !text.contains("\0")
            else { throw ViewerError.protocolViolation }
            return .clipboard(text)
        case .clipboardOff:
            active?.autoClipboard = false
            active?.clipboard = false
            return .clipboardOff
        case .readOnly:
            active?.autoClipboard = false
            active?.clipboard = false
            active?.input = false
            return .readOnly
        case .pointer, .key, .text: return .input(try operation(event, grant: grant))
        case .refresh: return .refresh(nil)
        case .quality:
            guard let raw = event.quality, let value = ClientSettings.Quality(rawValue: raw)
            else { throw ViewerError.protocolViolation }
            return .refresh(value)
        default: throw ViewerError.protocolViolation
        }
    }
}
