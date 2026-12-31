import AppKit
@preconcurrency import ScreenCaptureKit

/// A picker grant belongs to one local selection. Keep the framework's
/// original filter. A display ID alone never conveys permission to capture.
@MainActor
protocol AttendedDisplayPicking: AnyObject {
    func present(didCall: @escaping @MainActor (String) -> Void,
                 notify: @escaping @MainActor (ScreenVerification.Result) -> Void)
    func attach(to source: any HostCapture, display: HostDisplay) -> Bool
    func close()
}

@MainActor
protocol DisplayPickerAPI: AnyObject {
    var isActive: Bool { get set }
    var available: Bool { get }
    var defaultConfiguration: SCContentSharingPickerConfiguration { get set }
    func add(_ observer: any SCContentSharingPickerObserver)
    func remove(_ observer: any SCContentSharingPickerObserver)
    func present()
    func present(using style: SCShareableContentStyle)
}

extension SCContentSharingPicker: DisplayPickerAPI {
    var available: Bool {
        if #available(macOS 27, *) { return isAvailable }
        return true
    }
}

@available(macOS 15.2, *)
@MainActor
final class AttendedDisplayPicker: NSObject, AttendedDisplayPicking, SCContentSharingPickerObserver {
    private let picker: any DisplayPickerAPI
    private var notify: (@MainActor (ScreenVerification.Result) -> Void)?
    private var filter: SCContentFilter?
    private var active = false
    private var selected = false

    private let activateWindow: () -> Void
    private let focus: () -> (active: Bool, key: Bool)
    private let usePanel: Bool
    private var presentation: Task<Void, Never>?

    convenience init(window: NSWindow, usePanel: Bool) {
        self.init(picker: SCContentSharingPicker.shared, usePanel: usePanel, activateWindow: { [weak window] in
            NSApp.activate()
            window?.deminiaturize(nil)
            window?.makeKeyAndOrderFront(nil)
        }, focus: { [weak window] in (NSApp.isActive, window?.isKeyWindow == true) })
    }

    init(picker: any DisplayPickerAPI, usePanel: Bool, activateWindow: @escaping () -> Void,
         focus: @escaping () -> (active: Bool, key: Bool)) {
        self.picker = picker
        self.usePanel = usePanel
        self.activateWindow = activateWindow
        self.focus = focus
    }

    static func configuration() -> SCContentSharingPickerConfiguration {
        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = [.singleDisplay]
        config.allowsChangingSelectedContent = false
        return config
    }

    func present(didCall: @escaping @MainActor (String) -> Void,
                 notify: @escaping @MainActor (ScreenVerification.Result) -> Void) {
        guard !picker.isActive else { notify(.pickerBusy); return }
        self.notify = notify
        // Finish the local click first. AppKit focus can lag an accessibility
        // press. Only the system picker can supply the actual selection.
        activateWindow()
        presentation = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, let notify = self.notify else { return }
            guard !picker.isActive else { notify(.pickerBusy); return }
            guard picker.available else { notify(.pickerUnavailable); return }
            active = true
            picker.defaultConfiguration = Self.configuration()
            picker.add(self)
            picker.isActive = true
            let state = focus()
            if usePanel { picker.present() } else { picker.present(using: .display) }
            let entry = usePanel ? "选屏面板" : "系统选屏"
            didCall("已调用「\(entry)」 · 应用活跃 \(state.active ? "是" : "否") · 窗口焦点 \(state.key ? "是" : "否")")
        }
    }

    func close() {
        presentation?.cancel()
        presentation = nil
        notify = nil
        filter = nil
        guard active else { return }
        active = false
        picker.remove(self)
        picker.isActive = false
    }

    func attach(to source: any HostCapture, display: HostDisplay) -> Bool {
        guard let source = source as? MacDisplayCapture, active, selected, let filter,
              filter.style == .display, filter.includedDisplays.map(\.displayID) == [display.id],
              HostDisplay.available().contains(display) else { return false }
        source.selectedFilter = filter
        // Keep the system's exact filter until close(). ScreenVerification
        // only allows a second attachment for explicit temporary standby.
        // macOS still approves or rejects each new SCStream.startCapture.
        return true
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                                         didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        let initial = stream == nil
        Task { @MainActor [weak self] in
            guard let self, active else { return }
            guard initial, !selected, filter.style == .display,
                  let screen = ScreenVerification.match(filter.includedDisplays.map(\.displayID),
                                                        available: HostDisplay.available()) else {
                notify?(.pickerMismatch)
                return
            }
            selected = true
            self.filter = filter
            notify?(.chosen(screen))
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor [weak self] in self?.notify?(.pickerCancelled) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        let code = (error as NSError).code
        Task { @MainActor [weak self] in self?.notify?(.unavailable(code)) }
    }
}
