import Foundation
import Testing

@testable import LingjuNative

struct HostFileTests {
    private func packet(_ value: String) throws -> HostNotice { try HostNotice.parse(Data(value.utf8)) }
    private let offer = #"{"kind":"fileOffer","token":32,"peer":"访客","direct":true}"#
    private let registered = #"{"kind":"registered"}"#
    private let ready = #"{"kind":"fileReady","token":32,"direction":"upload"}"#
    private let proposed = #"{"kind":"fileIncoming","token":32,"name":"example.txt","job":3,"size":5}"#
    private let progress = #"{"kind":"fileProgress","token":32,"size":5,"completed":5}"#
    private let done = #"{"kind":"fileDone","token":32}"#

    private func start() throws -> HostSessionGate {
        var options = HostOptions()
        options.mode = .unattended
        options.exchange = HostExchange(clipboard: false, files: true)
        var gate = HostSessionGate(options: options)
        _ = try gate.receive(packet(registered))
        _ = try gate.receive(packet(offer))
        return gate
    }
    @Test func passwordApprovalAloneCannotAccessFilesOrStartADesktop() throws {
        var blocked = HostSessionGate(options: HostOptions())
        _ = try blocked.receive(packet(registered))
        #expect(throws: ViewerError.protocolViolation) { try blocked.receive(packet(offer)) }
        var gate = try start()
        #expect(gate.file?.stage == .requested && gate.active == nil && gate.offer == nil)
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(packet(ready)) }
        #expect(throws: ViewerError.protocolViolation) {
            try gate.approve(token: 32, width: 1280, height: 720, input: true)
        }
        #expect(throws: ViewerError.protocolViolation) { try gate.selectFile(token: 33, source: nil) }
        #expect(throws: ViewerError.protocolViolation) {
            try gate.receive(packet(#"{"kind":"text","token":32,"text":"bad"}"#))
        }
        let command = try gate.selectFile(token: 32, source: nil)
        #expect(command.kind == .shareFile && command.path == nil && command.token == 32)
        _ = try gate.receive(packet(ready))
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(packet(progress)) }
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(packet(done)) }
        _ = try gate.receive(packet(proposed))
        #expect(gate.file?.stage == .destination && gate.file?.name == "example.txt")
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(packet(proposed)) }
    }
    @Test func onlyTheCurrentJobCanUseALocallySelectedEmptyDestination() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        var gate = try start()
        _ = try gate.selectFile(token: 32, source: nil)
        _ = try gate.receive(packet(ready))
        _ = try gate.receive(packet(proposed))
        #expect(throws: ViewerError.protocolViolation) { try gate.destination(token: 32, job: 9, folder: temp) }
        let target = temp.appendingPathComponent("example.txt")
        try Data([1]).write(to: target)
        #expect(throws: ViewerError.existingFile) { try gate.destination(token: 32, job: 3, folder: temp) }
        try FileManager.default.removeItem(at: target)
        let cmd = try gate.destination(token: 32, job: 3, folder: temp)
        #expect(cmd.path == target.path && cmd.job == 3 && cmd.token == 32)
        _ = try gate.receive(packet(progress))
        #expect(gate.file?.receipt == nil)
        #expect(throws: ViewerError.protocolViolation) {
            try gate.receive(packet(#"{"kind":"fileDone","token":32,"sha256":"not a checksum"}"#))
        }
        var checked = gate
        let digest = String(repeating: "0123456789abcdef", count: 4)
        _ = try checked.receive(packet(#"{"kind":"fileDone","token":32,"sha256":"\#(digest)"}"#))
        #expect(checked.file?.receipt?.contains("SHA-256") == true)
        #expect(checked.file?.verified == true)
        _ = try gate.receive(packet(done))
        #expect(gate.file?.stage == .completed)
        #expect(gate.file?.receipt?.contains("SHA-256") == false)
        #expect(gate.file?.verified == false)
        _ = try gate.receive(packet(#"{"kind":"ended","cooldown":false}"#))
        #expect(gate.file == nil)
        #expect(throws: ViewerError.protocolViolation) { try gate.destination(token: 32, job: 3, folder: temp) }
    }
    @Test func rejectNamesOutsideOneVisibleFileAndScopeInconsistencies() throws {
        var gate = try start()
        _ = try gate.selectFile(token: 32, source: nil)
        _ = try gate.receive(packet(ready))
        for name in ["../no", ".hidden", "a:b", "目录/文件", "spoof\u{202E}txt"] {
            let bad = proposed.replacingOccurrences(of: "example.txt", with: name)
            #expect(throws: ViewerError.protocolViolation) { try gate.receive(packet(bad)) }
        }
        let entry =
            #"{"state":"list","epoch":1,"directory":"/Lingju","atRoot":true,"direction":"download","entries":[{"name":"file.txt","directory":false,"size":5}]}"#
        #expect(try TransferNotice.parse(Data(entry.utf8)).direction == .download)
        #expect(throws: ViewerError.protocolViolation) {
            try TransferNotice.parse(Data(entry.replacingOccurrences(of: "download", with: "upload").utf8))
        }
    }

    @Test func onlyExplicitDecisionsForTheLiveFileCanIdentifyWhyItEnded() throws {
        let ended = try packet(#"{"kind":"ended"}"#)
        let cancelled = try packet(#"{"kind":"fileCancelled","token":32}"#)
        var gate = try start()
        #expect(throws: ViewerError.protocolViolation) { try gate.receive(cancelled) }
        for expired in [false, true] {
            var approval = gate
            _ = try approval.close(token: 32, expired: expired)
            #expect(approval.fileInterruption == (expired ? .expired : .declined))
            _ = try approval.receive(ended)
            #expect(approval.fileInterruption == nil)
        }
        _ = try gate.selectFile(token: 32, source: nil)
        _ = try gate.receive(packet(ready))
        _ = try gate.receive(packet(proposed))
        #expect(throws: ViewerError.protocolViolation) {
            try gate.receive(packet(#"{"kind":"fileCancelled","token":33}"#))
        }
        var interrupted = gate
        _ = try interrupted.receive(ended)
        #expect(interrupted.fileInterruption == nil)
        var local = gate
        _ = try local.close(token: 32)
        #expect(local.fileInterruption == .receiverCancelled)
        var timedOut = gate
        _ = try timedOut.receive(packet(#"{"kind":"fileExpired","token":32}"#))
        #expect(timedOut.fileInterruption == .expired)
        _ = try gate.receive(cancelled)
        #expect(gate.file == nil && gate.fileInterruption == .senderCancelled)
        _ = try gate.receive(ended)
        #expect(gate.fileInterruption == nil)
    }
}
