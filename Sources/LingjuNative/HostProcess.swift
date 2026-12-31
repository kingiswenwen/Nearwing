import Darwin
import Foundation

/// Reading the child is serialized and demand-driven. Never collect an
/// unbounded array of keyboard events while AppKit is busy.
final class HostReader: @unchecked Sendable {
    private let queue: DispatchQueue
    private let file: FileHandle
    init(file: FileHandle, fps: Int = 0) {
        self.file = file
        queue = DispatchQueue(label: "Lingju.host.events", qos: VideoWork.priority(fps: fps))
    }

    private func receive(_ count: Int) throws -> Data {
        try SharedPipe.readExactly(count, from: file, onEOF: HostIssue.interrupted)
    }

    private func read() throws -> HostNotice {
        let header = try receive(5)
        let count = header.dropFirst().reduce(0) { ($0 << 8) | Int($1) }
        guard header[0] == 21, (1...HostNotice.maxBytes).contains(count) else {
            throw ViewerError.protocolViolation
        }
        return try HostNotice.parse(receive(count))
    }
    func next() async throws -> HostNotice {
        try await withCheckedThrowingContinuation { result in
            queue.async { result.resume(with: Result { try autoreleasepool { try self.read() } }) }
        }
    }
}

@MainActor
protocol HostTransport: AnyObject {
    func next() async throws -> HostNotice
    func send(_ data: Data)
    func sendVideo(_ parts: VideoParts)
    func stop()
}

extension HostTransport {
    func sendVideo(_ parts: VideoParts) { send(parts.joined()) }
}

extension VideoParts {
    // Keep all three borrows inside this call. writev can accept fewer bytes
    // than requested, including a partial length or stream identifier.
    func write(to handle: FileHandle) throws {
        let fd = handle.fileDescriptor
        guard fd >= 0 else { throw POSIXError(.EBADF) }
        try writeAll { chunks, count in
            let written = Darwin.writev(fd, chunks, count)
            if written < 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return written
        }
    }

    func writeAll(_ write: (UnsafePointer<iovec>, Int32) throws -> Int) throws {
        try prefix.withUnsafeBytes { (lead: UnsafeRawBufferPointer) in
            try payload.withUnsafeBytes { (frame: UnsafeRawBufferPointer) in
                try suffix.withUnsafeBytes { (tail: UnsafeRawBufferPointer) in
                    try withUnsafeTemporaryAllocation(of: iovec.self, capacity: 3) { chunks in
                        // Darwin's iovec is shared with readv. writev only reads these bytes.
                        func slice(_ bytes: UnsafeRawBufferPointer) -> iovec {
                            iovec(
                                iov_base: UnsafeMutableRawPointer(mutating: bytes.baseAddress), iov_len: bytes.count
                            )
                        }
                        chunks[0] = slice(lead)
                        chunks[1] = slice(frame)
                        chunks[2] = slice(tail)
                        let end = tail.isEmpty ? 2 : 3
                        var index = 0
                        var remaining = count
                        while remaining > 0 {
                            let written: Int
                            do {
                                written = try write(chunks.baseAddress!.advanced(by: index), Int32(end - index))
                            } catch let e as POSIXError where e.code == .EINTR {
                                continue
                            }
                            guard written > 0, written <= remaining else { throw POSIXError(.EIO) }
                            remaining -= written
                            var n = written
                            while n > 0 && index < end {
                                let part = min(n, chunks[index].iov_len)
                                chunks[index].iov_base = chunks[index].iov_base?.advanced(by: part)
                                chunks[index].iov_len -= part
                                n -= part
                                if chunks[index].iov_len == 0 { index += 1 }
                            }
                        }
                    }
                }
            }
        }
    }
}

@MainActor
final class HostProcess: HostTransport {
    private let child = Process()
    var footprint: MemoryReading { stopped ? .inactive : .child(child) }
    private let commands = Pipe()
    private let events = Pipe()
    private let reader: HostReader
    private let writes: DispatchQueue
    private var stopped = false

    private let direct: Bool
    init(settings: ClientSettings, record: HostRecord, listener: PeerEndpoint? = nil) throws {
        let request = try HostBootstrap(settings: settings, record: record, listener: listener)
        direct = listener != nil
        var message = try request.initialFrame(record)
        defer { message.resetBytes(in: 0..<message.count) }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/lingju-transport")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw ViewerError.unavailable }
        let fps = record.options.allowsDesktop ? settings.display.maxFPS : 0
        reader = HostReader(file: events.fileHandleForReading, fps: fps)
        writes = DispatchQueue(label: "Lingju.host.video", qos: VideoWork.priority(fps: fps))
        child.executableURL = helper
        child.arguments = ["--host"]
        child.environment = [:]
        child.standardInput = commands
        child.standardOutput = events
        child.standardError = FileHandle.nullDevice
        _ = fcntl(commands.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try child.run()
        do { try commands.fileHandleForWriting.write(contentsOf: message) } catch {
            stop()
            throw HostIssue.interrupted
        }
    }

    func next() async throws -> HostNotice { try await reader.next() }

    func send(_ data: Data) {
        guard !stopped else { return }
        let file = commands.fileHandleForWriting
        writes.async {
            do { try file.write(contentsOf: data) } catch { try? file.close() }
        }
    }

    func sendVideo(_ parts: VideoParts) {
        guard !stopped else { return }
        let file = commands.fileHandleForWriting
        writes.async {
            do { try parts.write(to: file) } catch { try? file.close() }
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        if direct && child.isRunning { child.terminate() }
        let file = commands.fileHandleForWriting
        writes.async { try? file.close() }
        // EOF cancels the Rust future and removes any incomplete download.
        let process = child
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if process.isRunning { process.terminate() }
        }
    }
}
