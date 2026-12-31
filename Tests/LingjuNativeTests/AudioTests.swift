@preconcurrency import AVFAudio
import AppKit
import CoreMedia
import Foundation
import Testing

@testable import LingjuNative

struct AudioTests {
    @Test func silenceIsFramedIntoTenMillisecondOpusPacketsWithoutAnAudioDevice() throws {
        let encoder = try SystemOpusEncoder()
        let decoder = try SystemOpusDecoder()
        var collected = [Data]()
        for count in [93, 385, 2, 512, 448, 480] {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: encoder.format, frameCapacity: AVAudioFrameCount(count)),
                let data = buffer.floatChannelData
            else {
                Issue.record("Missing PCM buffer")
                return
            }
            buffer.frameLength = AVAudioFrameCount(count)
            for channel in 0..<2 { data[channel].initialize(repeating: 0, count: count) }
            try encoder.append(buffer) { collected.append($0) }
        }
        #expect(collected.count == 4)
        for (i, packet) in collected.enumerated() {
            #expect((1...1276).contains(packet.count))
            let decoded = try decoder.decode(packet)
            #expect(decoded.format.channelCount == 2 && decoded.format.sampleRate == 48000)
            #expect(i == 0 ? decoded.frameLength > 0 : decoded.frameLength == 480)
        }
        #expect(throws: AudioIssue.self) { try decoder.decode(Data()) }
        #expect(throws: AudioIssue.self) { try decoder.decode(Data(repeating: 0, count: 1277)) }
    }

    @Test func audioBufferDropsOldFramesAndCannotBeReopened() {
        let queue = AudioMailbox()
        for byte in 0..<24 { queue.push(Data([UInt8(byte)])) }
        let recent = queue.take()
        #expect(recent.count <= 6 && recent.last == Data([23]) && recent.first == Data([18]))
        #expect(queue.take().isEmpty)
        queue.push(Data([1]))
        queue.stop()
        queue.push(Data([2]))
        #expect(queue.take().isEmpty)
    }

    @Test func audioIsPerConnectionAndNeverAvailableOnAFileConnection() throws {
        var settings = try ClientSettings.defaults()
        settings.server = .init(
            idServer: "id.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        let peer = try Device(id: "123456789", alias: "示例")
        #expect(try !ViewerRequest(peer, settings, audio: true).audio)
        settings.access.audio = true
        settings.access.files = true
        #expect(try !ViewerRequest(peer, settings, files: true, audio: true).audio)
        #expect(try !ViewerRequest(peer, settings).audio)
        #expect(try ViewerRequest(peer, settings, audio: true).audio)
        var options = HostOptions()
        options.exchange = HostExchange(audio: true)
        #expect(options.allowsAudio)
        options.mode = .unattended
        #expect(!options.allowsAudio)
        options.exchange = HostExchange(unattendedAudio: true)
        #expect(options.allowsAudio)
        options.mode = .files
        #expect(!options.allowsAudio)
    }

    @Test func automaticAudioRequiresItsOwnConsentAndAnActualRequest() throws {
        let notice = try HostNotice.parse(Data(
            #"{"kind":"offer","token":3,"peer":"临时设备","input":false,"direct":false,"automatic":true,"fps":30,"codec":"h264","quality":"balanced","audio":true}"#.utf8))
        let registered = try HostNotice.parse(Data(#"{"kind":"registered"}"#.utf8))
        var legacy = HostSessionGate(options: HostOptions(mode: .unattended, exchange: HostExchange(audio: true)))
        _ = try legacy.receive(registered)
        #expect(throws: ViewerError.protocolViolation) { try legacy.receive(notice) }

        let options = HostOptions(mode: .unattended, exchange: HostExchange(unattendedAudio: true))
        var silent = HostSessionGate(options: options)
        _ = try silent.receive(registered)
        _ = try silent.receive(HostNotice.parse(Data(
            #"{"kind":"offer","token":3,"peer":"临时设备","input":false,"direct":false,"automatic":true,"fps":30,"codec":"h264","quality":"balanced"}"#.utf8)))
        #expect(throws: ViewerError.protocolViolation) {
            try silent.approve(token: 3, width: 640, height: 360, input: false, audio: true)
        }

        var authorized = HostSessionGate(options: options)
        _ = try authorized.receive(registered)
        _ = try authorized.receive(notice)
        let approval = try authorized.approve(token: 3, width: 640, height: 360, input: false, audio: true)
        #expect(approval.audio == true)
        _ = try authorized.receive(HostNotice.parse(Data(#"{"kind":"active","token":3,"input":false,"audio":true}"#.utf8)))
        #expect(!authorized.canSendAudio)
        let reserved = authorized.reserveFrame(token: 3)
        #expect(reserved)
        _ = try authorized.receive(HostNotice.parse(Data(#"{"kind":"sent","token":3}"#.utf8)))
        #expect(authorized.canSendAudio)
        let revoked = authorized.mute()
        #expect(revoked?.kind == .mute && !authorized.canSendAudio && authorized.active != nil)
    }

    @Test func audioRequiresAnAuthorizedSessionAndAnApprovedFormat() throws {
        var off = ViewerGate()
        try off.accept(kind: 1, size: 0)
        try off.accept(kind: 2, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try off.accept(kind: 22, size: 5) }
        var gate = ViewerGate(audio: true)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 22, size: 5) }
        try gate.accept(kind: 1, size: 0)
        try gate.accept(kind: 2, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 23, size: 2) }
        try gate.accept(kind: 22, size: 5)
        try gate.accept(kind: 23, size: 123)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 23, size: 1277) }
        try gate.accept(kind: 24, size: 0)
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 23, size: 3) }
        #expect(throws: ViewerError.protocolViolation) { try gate.accept(kind: 22, size: 5) }
    }

    @Test func audioQueueHasAtMostOneUnacknowledgedBatch() throws {
        var options = HostOptions()
        options.exchange = HostExchange(audio: true)
        var gate = HostSessionGate(options: options)
        func send(_ text: String) throws -> HostEffect { try gate.receive(HostNotice.parse(Data(text.utf8))) }
        _ = try send(#"{"kind":"registered"}"#)
        _ = try send(
            #"{"kind":"offer","token":8,"peer":"本机","input":false,"direct":true,"automatic":false,"fps":30,"codec":"h264","quality":"balanced","audio":true}"#
        )
        let cmd = try gate.approve(token: 8, width: 640, height: 360, input: false, audio: true)
        #expect(cmd.audio == true)
        _ = try send(#"{"kind":"active","token":8,"input":false,"audio":true}"#)
        let tooEarly = gate.reserveAudio(token: 8)
        #expect(!tooEarly)
        _ = gate.reserveFrame(token: 8)
        _ = try send(#"{"kind":"sent","token":8}"#)
        let one = gate.reserveAudio(token: 8)
        let two = gate.reserveAudio(token: 8)
        #expect(one && !two)
        _ = try send(#"{"kind":"audioSent","token":8,"stream":8}"#)
        let third = gate.reserveAudio(token: 8)
        #expect(third)
        _ = try send(#"{"kind":"audioOff","token":8}"#)
        #expect(gate.active?.audio == false && gate.active != nil)
        let revoked = gate.reserveAudio(token: 8)
        #expect(!revoked)
        #expect(throws: ViewerError.protocolViolation) {
            try HostCommand.audio([Data(repeating: 0, count: 1277)], token: 8)
        }
    }
}

extension AudioTests {
    @Test func ignoresOtherPacketDurationsAndCapBoundsDecoderBacklog() throws {
        let decoder = try SystemOpusDecoder()
        for first: UInt8 in [0xFC, 0xF7, 0xF5, 0xEC, 0x14] {
            #expect(throws: AudioIssue.invalidPacket) { try decoder.decode(Data([first, 0xFF, 0xFE])) }
        }
        let capacity = SoundBacklog()
        for _ in 0..<8 { #expect(capacity.reserve()) }
        #expect(!capacity.reserve())
        capacity.complete()
        #expect(capacity.reserve())
        #expect(capacity.finish())
        #expect(!capacity.finish())
        #expect(!capacity.reserve())
        capacity.complete()
        #expect(!capacity.running)
    }

    @MainActor @Test func screenConfigurationIsSilentByDefaultAndAlwaysExcludesTheMicrophone() throws {
        var offer = HostOffer(
            token: 45, peer: "示例", input: false, automatic: false, direct: true, codec: .h264, fps: 30,
            quality: .balanced, audio: true)
        var grant = HostGrant(offer: offer, width: 640, height: 360, input: false)
        #expect(!MacDisplayCapture.configuration(grant, sound: true).capturesAudio)
        grant.audio = true
        #expect(!MacDisplayCapture.configuration(grant, sound: false).capturesAudio)
        let active = MacDisplayCapture.configuration(grant, sound: true)
        #expect(
            active.capturesAudio && active.excludesCurrentProcessAudio && active.channelCount == 2
                && active.sampleRate == 48000)
        if #available(macOS 15.0, *) { #expect(!active.captureMicrophone) }
        offer = HostOffer(
            token: 45, peer: "示例", input: false, automatic: true, direct: true, codec: .h264, fps: 30,
            quality: .balanced, audio: true)
        grant = HostGrant(offer: offer, width: 640, height: 360, input: false, audio: true)
        #expect(!MacDisplayCapture.configuration(grant, sound: false).capturesAudio)
        let automatic = MacDisplayCapture.configuration(grant, sound: true)
        #expect(automatic.capturesAudio && automatic.excludesCurrentProcessAudio)
        if #available(macOS 15.0, *) { #expect(!automatic.captureMicrophone) }
        offer.audio = false
        grant = HostGrant(offer: offer, width: 640, height: 360, input: false, audio: true)
        #expect(!MacDisplayCapture.configuration(grant, sound: true).capturesAudio)
    }
}

extension AudioTests {
    /// Build buffers in memory, never ask the system for a real audio device.
    private func sample(interleaved: Bool, rate: Double = 48000) throws -> CMSampleBuffer {
        guard
            let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: interleaved),
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960), let channels = pcm.floatChannelData
        else { throw AudioIssue.format }
        pcm.frameLength = 960
        if interleaved {
            channels[0].initialize(repeating: 0, count: 1920)
        } else {
            for c in 0..<2 { channels[c].initialize(repeating: 0, count: 960) }
        }
        var time = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(rate)), presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid)
        var output: CMSampleBuffer?
        guard
            CMSampleBufferCreate(
                allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil,
                refcon: nil, formatDescription: format.formatDescription, sampleCount: 960,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &time, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &output)
                == noErr,
            let output,
            CMSampleBufferSetDataBufferFromAudioBufferList(
                output, blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: pcm.audioBufferList)
                == noErr,
            CMSampleBufferSetDataReady(output) == noErr
        else { throw AudioIssue.unavailable }
        return output
    }
    @Test func bothSystemBufferLayoutsFeedTheSameOpusStreamAndMismatchesStopOnlySound() throws {
        for interleaved in [false, true] {
            let target = try SharedSystemOutput(encoder: SystemOpusEncoder())
            let silence = try sample(interleaved: interleaved)
            target.consume(silence)
            let batch = target.pending.take()
            #expect(batch.count == 2 && !target.pending.failed)
            let decoder = try SystemOpusDecoder()
            for packet in batch {
                let output = try decoder.decode(packet)
                let samples = try #require(output.floatChannelData)
                for c in 0..<2 {
                    let channel = UnsafeBufferPointer(start: samples[c], count: Int(output.frameLength))
                    #expect(channel.allSatisfy { abs($0) < 0.001 })
                }
            }
            target.consume(try sample(interleaved: interleaved, rate: 44100))
            #expect(target.pending.failed)
            target.consume(silence)
            #expect(target.pending.take().isEmpty)
        }
    }
}

extension AudioTests {
    @MainActor @Test func passwordAudioMustBeRequestedAfterChangingModesAndRequiresViewerConsent() throws {
        _ = NSApplication.shared
        let alert = WorkspaceAlert()
        var access = try ClientSettings.defaults().access
        access.audio = true
        let choice = AuthenticationPrompt.attachDesktopChoice(to: alert, access: access)
        let button = choice.audio
        #expect(button.state == .off && button.isEnabled)
        button.state = .on
        #expect(choice.requestsAudio)
        choice.method.selectItem(at: 1)
        choice.syncChoice()
        #expect(!choice.requestsAudio && button.isEnabled && button.state == .off)
        button.state = .on
        #expect(choice.requestsAudio)
        choice.method.selectItem(at: 0)
        choice.syncChoice()
        #expect(!choice.requestsAudio && button.isEnabled)
        var settings = try ClientSettings.defaults()
        settings.server = .init(
            idServer: "id.example.test", relayServer: "", publicKey: Data(1...32).base64EncodedString())
        settings.access.audio = true
        let device = try Device(id: "123456789", alias: "示例")
        #expect(try ViewerRequest(device, settings, usePassword: true, audio: true).audio)
        #expect(try !ViewerRequest(device, settings, usePassword: true).audio)
        #expect(try !ViewerRequest.paired(device, settings: settings).audio)
        // An explicit one-visit request is independent of the shortcut's default.
        #expect(try ViewerRequest(device, settings, usePassword: true, audio: true, trusted: true).audio)
        settings.access.pairedAudio = true
        #expect(try ViewerRequest.paired(device, settings: settings).audio)
        settings.access.pairedAudio = false
        settings.access.audio = false
        #expect(try !ViewerRequest(device, settings, usePassword: true, audio: true).audio)
        let disabled = AuthenticationPrompt.attachDesktopChoice(to: WorkspaceAlert(), access: settings.access)
        disabled.audio.state = .on
        #expect(disabled.audio.isHidden && !disabled.requestsAudio)
    }

    @Test func soundButtonNamesEveryStageAndExplainsHowToRequestWhenOff() {
        let stages = SessionSoundStatus.allCases
        #expect(Set(stages.map(\.buttonTitle)).count == stages.count)
        for stage in stages {
            #expect(stage.buttonTitle.contains("声音") && !stage.help.isEmpty)
            if stage.canStop {
                #expect(stage.buttonTitle.contains(stage == .requested ? "取消" : "停止"))
            } else {
                #expect(stage.buttonTitle.hasSuffix("…"))
            }
        }
        #expect(SessionSoundStatus.off.help.contains("配对连接请求声音"))
        #expect(SessionSoundStatus.off.help.contains("重新连接…"))
        #expect(SessionSoundStatus.denied.help.contains("被控设置"))
    }

    @Test func viewerDistinguishesDeniedStoppedAndPlaybackFailure() {
        var status = SessionSoundStatus.requested
        #expect(status.canStop)
        status.peerStopped()
        #expect(status == .denied && !status.canStop)
        for current in [SessionSoundStatus.approved, .receiving, .rendering] {
            status = current
            #expect(status.canStop)
            status.peerStopped()
            #expect(status == .stopped && !status.canStop)
        }
        status = .unavailable
        status.peerStopped()
        #expect(status == .unavailable && !status.canStop)
    }

    @Test func firstRenderIsDistinctFromReceivingAndCannotUndoStop() {
        let backlog = SoundBacklog()
        #expect(!backlog.complete())
        #expect(backlog.reserve())
        #expect(backlog.reserve())
        #expect(backlog.complete())
        #expect(!backlog.complete())
        let cancelled = SoundBacklog()
        #expect(cancelled.reserve())
        #expect(cancelled.finish())
        #expect(!cancelled.complete())

        var status = SessionSoundStatus.receiving
        let before = status.label
        status.didRender()
        #expect(status == .rendering && status.label != before && status.acceptsPackets && status.canStop)
        status.peerStopped()
        status.didRender()
        #expect(status == .stopped && !status.acceptsPackets && !status.canStop)
        for silent in [SessionSoundStatus.off, .requested, .denied, .unavailable] {
            status = silent
            status.didRender()
            #expect(status == silent && !status.acceptsPackets)
        }
    }

    @Test func decodedPeakUsesBothChannelsAndIgnoresTheUnusedPartOfTheBuffer() throws {
        // Isolated meter input only. Nothing is encoded, transmitted or played.
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4))
        let data = try #require(pcm.floatChannelData)
        pcm.frameLength = 3
        for side in 0..<2 {
            data[side].initialize(repeating: 0, count: 4)
            data[side][3] = 1
        }
        #expect(try SoundProgress.magnitude(pcm) == 0)
        data[1][2] = -0.25
        #expect(try SoundProgress.magnitude(pcm) == 0.25)
        data[0][0] = 0.5
        #expect(try SoundProgress.magnitude(pcm) == 0.5)
    }

    @Test func nonSilentPacketsRequireARenderCallbackBeforeStop() throws {
        let queue = SoundBacklog()
        #expect(queue.snapshot.peakLabel == "—")
        for peak: Float in [0, 0.00099, 0.001, 0.5] {
            #expect(queue.reserve())
            #expect(queue.decoded(peak: peak))
        }
        #expect(queue.snapshot.decoded == 4 && queue.snapshot.rendered == 0)
        #expect(queue.snapshot.peakLabel == "-6.0 dBFS")
        #expect(queue.complete(peak: 0))
        #expect(!queue.complete(peak: 0.00099))
        #expect(queue.snapshot.withSignal == 0)
        #expect(!queue.complete(peak: 0.001))
        #expect(queue.finish())
        #expect(!queue.complete(peak: 0.5))
        #expect(!queue.decoded(peak: 1))
        let report = queue.snapshot
        #expect(report.rendered == 3 && report.withSignal == 1)
        #expect(report.decoded == 4 && report.peak == 0.5)
        #expect(SoundBacklog().snapshot.withSignal == 0)
    }

    @MainActor @Test func soundDiagnosticsShowSilentProgressAndKeepCountsWhenStopped() throws {
        _ = NSApplication.shared
        let panel = ConnectionPanel()
        defer { panel.close() }
        let queue = SoundBacklog()
        var report = SessionMetrics().snapshot()
        #expect(queue.reserve())
        #expect(queue.decoded(peak: 0))
        queue.complete(peak: 0)
        report.soundStatus = .rendering
        report.soundPackets = 2
        report.soundProgress = queue.snapshot
        panel.render(report, ended: false)
        #expect(panel.summary.contains("2 / 1 / 1 包"))
        #expect(panel.summary.contains("0 包 / < −60 dBFS"))
        #expect(panel.summary.contains("渲染不代表扬声器实际发声"))
        report.soundStatus = .stopped
        panel.render(report, ended: true)
        let root = try #require(panel.window?.contentView)
        let fields = root.subviews.compactMap { $0 as? NSTextField }
        for row in ConnectionSnapshot.soundLabels + report.soundValues {
            let label = try #require(fields.first { $0.stringValue == row })
            #expect(root.bounds.contains(label.frame))
            #expect(label.intrinsicContentSize.width <= label.frame.width)
        }
        #expect(panel.summary.contains("声音已停止"))
        #expect(SessionMetrics().snapshot().text.contains("0 / 0 / 0 包"))
    }

    @MainActor @Test func newVisitMustOptInToSoundAgainEvenWhenReusingTheApprovalPanel() throws {
        _ = NSApplication.shared
        let panel = HostSessionPanel()
        defer { panel.close() }
        let buttons = try #require(panel.window?.contentView).subviews.compactMap { $0 as? NSButton }
        let sound = try #require(buttons.first { $0.accessibilityIdentifier() == "host-approve-audio" })
        let control = try #require(buttons.first { $0.title == "允许控制" })
        var decisions: [Bool] = []
        panel.decide = { input, audio in
            #expect(input)
            decisions.append(audio)
        }
        for token: UInt64 in [1, 2] {
            let offer = HostOffer(token: token, peer: "示例", input: true, automatic: false, direct: false,
                                  codec: .h264, fps: 30, quality: .balanced, audio: true)
            panel.configure(offer, pending: true, control: true)
            #expect(!sound.isHidden && sound.state == .off && panel.controlVisible)
            if token == 1 { sound.state = .on }
            panel.configure(offer, pending: true, control: true)
            control.performClick(nil)
        }
        #expect(decisions == [true, false])
    }

    @MainActor @Test func decliningSoundOrStoppingItKeepsTheDesktopVisible() throws {
        _ = NSApplication.shared
        let panel = HostSessionPanel()
        defer { panel.close() }
        let request = HostOffer(
            token: 1, peer: "示例", input: true, automatic: false, direct: false,
            codec: .h264, fps: 30, quality: .balanced, audio: true)
        let views = try #require(panel.window?.contentView).subviews
        let stop = try #require(views.compactMap { $0 as? NSButton }.first { $0.title == "停止声音" })
        for sharing in [false, true, false] {
            panel.configure(request, pending: false, control: true, audio: sharing)
            let title = try #require(views.compactMap { $0 as? NSTextField }.first {
                $0.stringValue.contains("正在被控制")
            })
            #expect(title.stringValue.contains(sharing ? "含声音" : "未共享声音"))
            #expect(stop.isHidden != sharing && panel.canDecline)
        }
    }
}
