import Foundation
@preconcurrency import ScreenCaptureKit

/// A lookup alone only lets the owner try one attended session. The system
/// picker can supply a filter for the current run. Never persist that filter.
@MainActor
final class ScreenVerification {
    enum Result: Equatable, Sendable {
        case idle, checking, expired, timedOut
        case displays(Set<CGDirectDisplayID>)
        case denied, unavailable(Int), displayMissing
        case pickerTimedOut, pickerUnavailable
        case choosing, chosen(HostDisplay), pickerBusy, pickerCancelled, pickerMismatch

        static func failure(_ error: Error) -> Self {
            if let stream = error as? SCStreamError, stream.code == .userDeclined { return .denied }
            return .unavailable((error as NSError).code)
        }

        var message: String {
            switch self {
            case .idle: "点击上方显示器，直接验证本次共享。可能需要本人批准录屏。选中后不会自动开启被控。"
            case .choosing: "等待 macOS 确认单块显示器。也可取消后直接点击上方显示器。"
            case .pickerTimedOut: "90 秒内未收到系统选屏结果。请直接点击上方显示器。"
            case .pickerUnavailable: "系统选屏当前不可用。可在被控设置中发测试图，验证连接。"
            case .chosen(let screen): "已选「" + String(screen.name.prefix(22)) + "」。请在 3 分钟内到被控设置，批准一次连接或明确开启本次无人值守。整屏内容均可能可见。"
            case .pickerBusy: "系统选择器正在使用。请先停止窗口预览，再选屏。"
            case .pickerCancelled: "已取消本次选屏。没有新增录屏授权。"
            case .pickerMismatch: "无法确认唯一显示器或选择已更改，已停止。请重新选屏。"
            case .displayMissing: "系统可共享列表中没有这块屏幕。请检查显示器连接后重试。"
            case .checking: "正在查询可共享屏幕。若系统询问，请本人处理后返回。"
            case .expired: "本次验证已过期。请在开始被控前重新验证。"
            case .timedOut: "系统未及时响应。请处理系统提示，再点「验证录屏」。"
            case .denied:
                if #available(macOS 15.2, *) {
                    "系统拒绝录屏（−3801）。可用「系统选屏」由本人指定本次共享的屏幕，或核对录屏设置后重试。"
                } else {
                    "系统拒绝录屏（−3801）。请核对录屏设置后重试。"
                }
            case .unavailable(let code): "系统查询失败（\(code)）。请检查显示器和当前登录状态，稍后再验证。"
            case .displays(let ids):
                ids.isEmpty ? "系统未返回可共享屏幕。请检查显示器是否唤醒。" :
                    "可列出 \(ids.count) 块屏幕。若预检仍未通过，3 分钟内可用「每次询问」尝试一次。共享仍需系统允许。"
            }
        }
    }

    private(set) var result = Result.idle
    private var pickerCall: String?
    private struct LocalChoice {
        let display: HostDisplay
        let available: @MainActor () -> [HostDisplay]

        @MainActor func stillMatches() -> Bool {
            ScreenVerification.match([display.id], available: available()) == display
        }
    }
    private var localChoice: LocalChoice?
    var checkingChoice: Bool { localChoice != nil && result == .checking }
    var message: String {
        if standbyID != nil { return "本次无人值守仅使用系统选中的屏幕。停止被控、睡眠或系统撤权即失效。" }
        if let localChoice {
            let name = "「" + String(localChoice.display.name.prefix(22)) + "」"
            switch result {
            case .checking: return "已点选\(name)，正在核对系统可共享列表。尚未开始录屏。"
            case .chosen where attached: return "本次来访已绑定\(name)。请在共享窗口查看状态或断开。"
            case .chosen: return "应用内已选\(name) · 系统列表已核对。请在 3 分钟内到「被控设置」用「每次询问」批准来访。"
            case .denied: return "\(name)未获准共享 · 系统拒绝录屏（−3801）。请本人核对录屏设置，授权后重新点选。"
            case .timedOut: return "\(name)验证超时，未选中。请处理系统录屏提示后重新点选。"
            default: return "\(name)未选中 · " + result.message
            }
        }
        guard let pickerCall else { return result.message }
        switch result {
        case .choosing, .pickerTimedOut: return pickerCall + "\n" + result.message
        case .unavailable(let code): return pickerCall + "\n系统选择器启动失败（\(code)）。可换入口重试。"
        default: return result.message
        }
    }
    private var deadline: ContinuousClock.Instant?
    private var revision = 0
    private var timeout: Task<Void, Never>?
    private var lookup: Task<Void, Never>?
    var changed: (() -> Void)?
    private var picker: (any AttendedDisplayPicking)?
    private(set) var selectionID: UUID?
    private(set) var standbyID: UUID?
    var systemSelection: UUID? { picker != nil && chosen != nil ? selectionID : nil }
    private var attached = false
    var chosen: HostDisplay? {
        if case .chosen(let screen) = result { return screen }
        return nil
    }

    static func match(_ ids: [CGDirectDisplayID], available: [HostDisplay]) -> HostDisplay? {
        guard ids.count == 1 else { return nil }
        let matching = available.filter { $0.id == ids[0] }
        return matching.count == 1 ? matching.first : nil
    }

    func choose(using service: any AttendedDisplayPicking, limit: Duration = .seconds(90)) {
        guard picker == nil, chosen == nil, result != .checking else { return }
        reset()
        picker = service
        result = .choosing
        let token = revision
        armTimeout(until: .now.advanced(by: limit))
        changed?()
        service.present(didCall: { [weak self] call in
            guard let self, revision == token, result == .choosing else { return }
            pickerCall = call
            changed?()
        }) { [weak self] value in
            guard let self, revision == token else { return }
            if result == .choosing, let deadline, .now >= deadline {
                reset(keepingCall: true)
                result = .pickerTimedOut
            } else if case .chosen = value, result == .choosing {
                selectionID = UUID()
                result = value
                armTimeout(until: .now.advanced(by: .seconds(180)))
            } else {
                reset(keepingCall: true)
                switch value {
                case .pickerBusy, .pickerCancelled, .pickerUnavailable, .unavailable: result = value
                default: result = .pickerMismatch
                }
            }
            changed?()
        }
    }

    func cancelPicker() {
        guard picker != nil || checkingChoice || chosen != nil else { return }
        reset()
        result = .pickerCancelled
        changed?()
    }

    func displaysChanged() {
        guard let localChoice, checkingChoice || chosen != nil, !localChoice.stillMatches() else { return }
        reset()
        self.localChoice = localChoice
        result = .pickerMismatch
        changed?()
    }

    // An explicit, owner-authenticated choice for this host run only. A
    // successful in-app display lookup cannot stand in for a picker filter.
    func permitsStandby(_ id: UUID, options: HostOptions, screens: [HostDisplay],
                        now: ContinuousClock.Instant = .now) -> Bool {
        guard systemSelection == id, options.mode == .unattended, !options.resume,
              let chosen, screens == [chosen], options.displayIDs == [chosen.uuid] else { return false }
        return standbyID == id || deadline.map { now < $0 } == true
    }

    func beginStandby(_ id: UUID, options: HostOptions, screens: [HostDisplay]) throws {
        guard standbyID == nil, !attached, permitsStandby(id, options: options, screens: screens)
        else { throw HostIssue.noScreenAccess }
        standbyID = id
        timeout?.cancel()
        timeout = nil
        deadline = nil
    }

    func endStream(_ id: UUID) {
        if standbyID == id { attached = false }
    }

    func attach(_ id: UUID, to source: any HostCapture, display: HostDisplay) -> Bool {
        guard selectionID == id, !attached, standbyID == id || deadline.map({ .now < $0 }) == true,
              display == chosen else { return false }
        if let localChoice {
            // No picker filter. MacDisplayCapture must query ScreenCaptureKit
            // again after approval and build a filter for this display only.
            guard display == localChoice.display, localChoice.stillMatches() else { return false }
        } else {
            guard picker?.attach(to: source, display: display) == true else { return false }
        }
        attached = true
        timeout?.cancel()
        timeout = nil
        self.deadline = nil
        return true
    }

    private func armTimeout(until end: ContinuousClock.Instant) {
        timeout?.cancel()
        deadline = end
        timeout = Task { [weak self] in
            do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            guard let self, self.deadline == end else { return }
            let waiting = self.result == .choosing
            self.reset(keepingCall: waiting)
            self.result = waiting ? .pickerTimedOut : .expired
            self.changed?()
        }
    }

    // Unlike CGPreflightScreenCaptureAccess, this can prompt. Only the
    // explicit local button may initiate it. No SCStream or image is made.
    static func query() async -> Result {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            return .displays(Set(content.displays.map(\.displayID)))
        } catch { return .failure(error) }
    }

    func start(query: @escaping @MainActor () async -> Result = ScreenVerification.query,
               limit: Duration = .seconds(45)) {
        lookupDisplays(nil, query: query, limit: limit)
    }

    func chooseInApp(_ display: HostDisplay, available: @escaping @MainActor () -> [HostDisplay],
                     query: @escaping @MainActor () async -> Result = ScreenVerification.query,
                     limit: Duration = .seconds(45)) {
        lookupDisplays(LocalChoice(display: display, available: available), query: query, limit: limit)
    }

    private func lookupDisplays(_ choice: LocalChoice?, query: @escaping @MainActor () async -> Result,
                                limit: Duration) {
        guard result != .checking, picker == nil, chosen == nil else { return }
        reset()
        localChoice = choice
        result = .checking
        let token = revision
        let end = ContinuousClock.now.advanced(by: limit)
        deadline = end
        timeout = Task { [weak self] in
            do { try await Task.sleep(until: end, clock: .continuous) } catch { return }
            self?.complete(.timedOut, token: token)
        }
        lookup = Task { [weak self] in
            guard !Task.isCancelled else { return }
            if let choice, !choice.stillMatches() {
                self?.complete(.pickerMismatch, token: token)
                return
            }
            let value = await query()
            self?.complete(value, token: token)
        }
        changed?()
    }

    private func complete(_ value: Result, token: Int) {
        guard revision == token, result == .checking, let deadline else { return }
        timeout?.cancel()
        timeout = nil
        lookup?.cancel()
        lookup = nil
        self.deadline = nil
        result = .now >= deadline ? .timedOut : value
        if case .displays(let ids) = result, let localChoice {
            if !localChoice.stillMatches() { result = .pickerMismatch }
            else if !ids.contains(localChoice.display.id) { result = .displayMissing }
            else {
                result = .chosen(localChoice.display)
                selectionID = UUID()
                armTimeout(until: .now.advanced(by: .seconds(180)))
            }
        } else if case .displays(let ids) = result, !ids.isEmpty {
            armTimeout(until: .now.advanced(by: .seconds(180)))
        }
        changed?()
    }

    func reset(keepingCall: Bool = false) {
        if !keepingCall { pickerCall = nil }
        revision &+= 1
        picker?.close()
        picker = nil
        localChoice = nil
        selectionID = nil
        standbyID = nil
        attached = false
        timeout?.cancel()
        timeout = nil
        lookup?.cancel()
        lookup = nil
        deadline = nil
        result = .idle
    }

    func permitsAttempt(_ options: HostOptions, screens: [HostDisplay],
                        now: ContinuousClock.Instant = .now) -> Bool {
        guard options.mode == .ask, !options.resume, let deadline, now < deadline,
              !screens.isEmpty else { return false }
        if let chosen {
            return selectionID != nil && screens == [chosen] && !options.allowsFiles
        }
        guard case .displays(let ids) = result else { return false }
        return screens.allSatisfy { ids.contains($0.id) }
    }
}
