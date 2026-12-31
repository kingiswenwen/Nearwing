import Foundation

enum ExchangeDirection: String, Decodable, Sendable {
    // Relative to the caller. Uploads always require a second, local choice
    // of a destination once the name and byte count are known.
    case upload, download

    func cancellation(byViewer: Bool) -> FileInterruption {
        (self == .upload) == byViewer ? .senderCancelled : .receiverCancelled
    }
}

enum FileInterruption: Equatable {
    case senderCancelled, receiverCancelled, declined, expired

    var message: String {
        switch self {
        case .senderCancelled: "发送方已取消传输。"
        case .receiverCancelled: "接收方已取消传输。"
        case .declined: "本机已拒绝文件请求。"
        case .expired: "文件请求已过期，请重新发起。"
        }
    }
}

enum SharedFilePolicy {
    // A legacy peer can finish a counted transfer without a SHA-256 receipt.
    // Never label it as verified, or show arbitrary text as a file hash.
    static func validChecksum(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func receipt(verified: Bool) -> String {
        verified ? "传输完成，双方 SHA-256 一致。" : "传输完成，仅核对了文件大小。"
    }

    static func valid(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 255, !name.hasPrefix("."),
            name.rangeOfCharacter(from: .controlCharacters) == nil,
            !name.contains(":"), !name.contains("/"), !name.contains("\\")
        else { return false }
        return !name.unicodeScalars.contains {
            (0x202a...0x202e).contains($0.value) || (0x2066...0x2069).contains($0.value)
        }
    }

    static func source(_ url: URL) throws -> UInt64 {
        guard url.isFileURL, valid(url.lastPathComponent) else { throw ViewerError.invalidFile }
        let metadata = try url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .isHiddenKey, .fileSizeKey, .isAliasFileKey
        ])
        guard metadata.isRegularFile == true, metadata.isSymbolicLink != true, metadata.isHidden != true,
            metadata.isAliasFile != true,
            let count = metadata.fileSize, count >= 0
        else { throw ViewerError.invalidFile }
        return UInt64(count)
    }

    static func destination(folder: URL, name: String, size: UInt64) throws -> URL {
        guard folder.isFileURL, valid(name), size <= UInt64(Int64.max) else { throw ViewerError.invalidFile }
        let info = try folder.resourceValues(forKeys: [
            .isDirectoryKey, .isSymbolicLinkKey, .volumeAvailableCapacityKey
        ])
        guard info.isDirectory == true, info.isSymbolicLink != true else { throw ViewerError.invalidFile }
        if let free = info.volumeAvailableCapacity, size > UInt64(max(0, free)) {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let url = folder.appendingPathComponent(name, isDirectory: false)
        guard !FileManager.default.fileExists(atPath: url.path),
            (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil
        else { throw ViewerError.existingFile }
        return url
    }
}

struct HostFileSession: Sendable {
    enum Stage: Sendable { case requested, preparing, waiting, destination, transferring, completed }
    let token: UInt64
    let peer: String
    let direct: Bool
    private(set) var stage: Stage = .requested
    private(set) var direction: ExchangeDirection?
    private(set) var name: String?
    private(set) var size: UInt64?
    private(set) var completed: UInt64 = 0
    private(set) var job: Int?
    private(set) var verified = false
    var receipt: String? {
        stage == .completed ? SharedFilePolicy.receipt(verified: verified) : nil
    }

    init(token: UInt64, peer: String, direct: Bool) {
        self.token = token
        self.peer = peer.isEmpty ? "未命名设备" : peer
        self.direct = direct
    }

    mutating func choose(source: URL?) throws -> HostCommand {
        guard stage == .requested else { throw ViewerError.protocolViolation }
        if let source {
            size = try SharedFilePolicy.source(source)
            name = source.lastPathComponent
            direction = .download
        } else {
            direction = .upload
        }
        stage = .preparing
        return HostCommand(kind: .shareFile, token: token, path: source?.path, size: size)
    }

    mutating func accept(job: Int, folder: URL) throws -> HostCommand {
        guard stage == .destination, direction == .upload, job == self.job, let name, let size else {
            throw ViewerError.protocolViolation
        }
        let url = try SharedFilePolicy.destination(folder: folder, name: name, size: size)
        stage = .transferring
        return HostCommand(kind: .receiveFile, token: token, path: url.path, job: job)
    }

    mutating func handle(_ notice: HostNotice) throws {
        guard token == notice.token, notice.sha256 == nil || notice.kind == .fileDone else {
            throw ViewerError.protocolViolation
        }
        switch notice.kind {
        case .fileReady:
            guard stage == .preparing, let direction, notice.direction == direction else {
                throw ViewerError.protocolViolation
            }
            stage = .waiting
        case .fileIncoming:
            guard stage == .waiting, direction == .upload, let name = notice.name, SharedFilePolicy.valid(name),
                let id = notice.job, (1...Int(Int32.max)).contains(id), let count = notice.size,
                count <= UInt64(Int64.max)
            else { throw ViewerError.protocolViolation }
            self.job = id
            self.size = count
            self.name = name
            stage = .destination
        case .fileProgress:
            guard stage == .transferring || (stage == .waiting && direction == .download),
                let size, size == notice.size, let count = notice.completed, count >= completed, count <= size
            else { throw ViewerError.protocolViolation }
            completed = count
            stage = .transferring
        case .fileDone:
            guard stage == .transferring, completed == size else { throw ViewerError.protocolViolation }
            if let checksum = notice.sha256 {
                guard SharedFilePolicy.validChecksum(checksum) else { throw ViewerError.protocolViolation }
                verified = true
            }
            stage = .completed
        default: throw ViewerError.protocolViolation
        }
    }
}
