import CoreGraphics
import Darwin
import Foundation
@preconcurrency import ScreenCaptureKit

/// One mailbox per explicit selection. Late samples are discarded after stop.
final class LatestImage: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var latest: FinishedImage?
    private var pending = false
    private var paused = false
    private var resumeTime: UInt64?
    private var callback: (@Sendable () -> Void)?
    func watch(_ handler: @escaping @Sendable () -> Void) {
        let ready = lock.withLock {
            guard !stopped else { return false }
            callback = handler
            return pending
        }
        if ready { handler() }
    }
    var hasPicture: Bool { lock.withLock { pending } }
    // Drop prompt-era pixels at the producer. Even a delayed ScreenCaptureKit
    // callback must not replace the last refreshable, pre-prompt picture.
    func pauseForPrompt(_ value: Bool, at time: UInt64 = mach_absolute_time()) {
        lock.withLock {
            guard !stopped, paused != value else { return }
            paused = value
            if value { pending = false } else { resumeTime = time }
        }
    }

    func put(_ pixel: CVPixelBuffer, displayedAt time: UInt64 = mach_absolute_time()) {
        let observer: (@Sendable () -> Void)? = lock.withLock {
            guard !stopped, !paused, resumeTime.map({ time > $0 }) ?? true else { return nil }
            let wake = pending ? nil : callback
            latest = FinishedImage(pixel: pixel, arrivedAt: .now)
            pending = true
            return wake
        }
        observer?()
    }
    func take() -> FinishedImage? {
        lock.withLock {
            guard pending else { return nil }
            pending = false
            defer { latest = nil }
            return latest
        }
    }

    /// A static shared desktop can be refreshed on request. As soon as a
    /// newer capture arrives it replaces that reference, even while the
    /// sender is waiting for an acknowledgement. Never keep two mailboxes.
    func takeForSharing(refresh: Bool) -> FinishedImage? {
        lock.withLock {
            guard !paused, pending || refresh else { return nil }
            pending = false
            return latest
        }
    }

    func stop() {
        lock.withLock {
            latest = nil
            pending = false
            stopped = true
            callback = nil
        }
    }
}

final class CaptureOutput: NSObject, SCStreamOutput {
    let frames = LatestImage()
    func stream(
        _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, sampleBuffer.isValid,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
            let status = attachments.first?[.status] as? Int,
            status == SCFrameStatus.complete.rawValue,
            let pixel = sampleBuffer.imageBuffer
        else { return }
        let displayTime = (attachments.first?[.displayTime] as? NSNumber)?.uint64Value
        frames.put(pixel, displayedAt: displayTime ?? mach_absolute_time())
    }
}

@MainActor
protocol PreviewSource: AnyObject {
    var started: ((LatestImage) -> Void)? { get set }
    var ended: ((String?) -> Void)? { get set }
    func choose()
    func stop()
}

/// Only the window explicitly selected in Apple's picker is eligible for local preview.
@MainActor
final class WindowSource: NSObject, PreviewSource, SCContentSharingPickerObserver, SCStreamDelegate {
    private let picker = SCContentSharingPicker.shared
    private var stream: SCStream?
    private var output: CaptureOutput?
    private var active = false
    private let fps: Int
    private let maxSize: CGSize
    var started: ((LatestImage) -> Void)?
    var ended: ((String?) -> Void)?

    init(fps: Int, maxSize: CGSize) {
        self.fps = fps
        self.maxSize = maxSize
    }

    func choose() {
        guard !active else { return }
        guard !picker.isActive else { ended?("请先结束本机的系统选屏。"); return }
        active = true
        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = [.singleWindow]
        if let id = Bundle.main.bundleIdentifier { config.excludedBundleIDs = [id] }
        config.allowsChangingSelectedContent = false
        picker.defaultConfiguration = config
        picker.add(self)
        picker.isActive = true
        picker.present(using: .window)
    }

    func stop() {
        guard active else { return }
        active = false
        picker.remove(self)
        picker.isActive = false
        output?.frames.stop()
        output = nil
        stream?.stopCapture(completionHandler: { _ in })
        stream = nil
    }

    private func finish(_ message: String?) {
        guard active else { return }
        stop()
        ended?(message)
    }

    static func configuration(width: Int, height: Int, fps: Int, packed: Bool = false) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))
        config.pixelFormat = packed ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        if !packed {
            config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            config.colorSpaceName = CGColorSpace.itur_709
        }
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.showsCursor = true
        config.capturesAudio = false
        if #available(macOS 15.0, *) { config.captureMicrophone = false }
        config.queueDepth = 3
        return config
    }

    private func begin(_ filter: SCContentFilter, packed: Bool = false) {
        guard active, stream == nil else { return }
        guard filter.style == .window else {
            finish("仅支持选择单个窗口。")
            return
        }
        let size = filter.contentRect.size
        guard size.width > 0, size.height > 0 else {
            finish("此窗口暂时没有画面。")
            return
        }
        let scale = min(CGFloat(filter.pointPixelScale), maxSize.width / size.width, maxSize.height / size.height)
        let config = Self.configuration(
            width: max(2, Int(size.width * scale) / 2 * 2),
            height: max(2, Int(size.height * scale) / 2 * 2), fps: fps, packed: packed)
        let source = CaptureOutput()
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(
                source, type: .screen, sampleHandlerQueue: DispatchQueue(label: "Lingju.capture", qos: VideoWork.priority(fps: fps)))
            self.stream = stream
            output = source
            let id = ObjectIdentifier(stream)
            stream.startCapture { [weak self] error in
                Task { @MainActor in
                    guard let self, self.active, let current = self.stream, ObjectIdentifier(current) == id,
                        let output = self.output
                    else { return }
                    if let error {
                        guard !packed, MacDisplayCapture.canRetryPacked(error) else {
                            self.finish(error.localizedDescription)
                            return
                        }
                        // Retry only the very same picker selection, never a display.
                        output.frames.stop()
                        try? current.removeStreamOutput(output, type: .screen)
                        self.stream = nil
                        self.output = nil
                        self.begin(filter, packed: true)
                    } else {
                        self.started?(output.frames)
                    }
                }
            }
        } catch { finish(error.localizedDescription) }
    }

    nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker,
        didCancelFor stream: SCStream?
    ) {
        Task { @MainActor [weak self] in self?.finish(nil) }
    }
    nonisolated func contentSharingPicker(
        _ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
        for stream: SCStream?
    ) {
        Task { @MainActor [weak self] in self?.begin(filter) }
    }
    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor [weak self] in self?.finish(error.localizedDescription) }
    }
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let id = ObjectIdentifier(stream)
        Task { @MainActor [weak self] in
            guard let self, let current = self.stream, ObjectIdentifier(current) == id else { return }
            self.finish("窗口共享已结束")
        }
    }
}
