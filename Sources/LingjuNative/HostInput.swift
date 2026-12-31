import AppKit
import ApplicationServices

enum HostSystemEvent: Equatable {
    case mouse(mask: Int, point: CGPoint, flags: Int)
    case scroll(x: Int, y: Int)
    case key(code: Int, down: Bool, flags: Int, repeatKey: Bool)
    case text(String)
}

/// Coordinates stay local to an in-progress gesture. Report only aggregate
/// movement, and avoid redrawing the UI on every pointer sample.
struct LeftGesture {
    private let unit: String
    private var start: CGPoint?
    private(set) var last: CGPoint?
    private var moves = 0

    init(unit: String = "点") { self.unit = unit }

    mutating func observe(mask: Int, point: CGPoint) -> String? {
        switch mask {
        case 9:
            start = point
            last = point
            moves = 0
            return "左键按下"
        case 0, 1:
            guard start != nil, point != last else { return nil }
            last = point
            moves += 1
            return moves == 1 ? "左键按住 · 正在移动" : nil
        case 10:
            guard let origin = start else { return nil }
            let distance = Int(hypot(point.x - origin.x, point.y - origin.y).rounded())
            start = nil
            last = nil
            return "已松开 · 移动 \(moves) 次 · 位移 \(distance) \(unit)"
        default: return nil
        }
    }
}

/// Track only keys and buttons pressed by this session. Unmatched releases,
/// out-of-display clicks and requests that outlive their grant are discarded.
struct HostInputState {
    private var keys = [Int]()
    private var buttons = [Int]()
    private var last = CGPoint.zero

    private var flags: Int {
        var bits = 0
        for key in keys {
            switch key {
            case 56, 60: bits |= 1
            case 59, 62: bits |= 2
            case 58, 61: bits |= 4
            case 54, 55: bits |= 8
            default: break
            }
        }
        return bits
    }

    mutating func translate(_ action: HostOperation, screen: HostDisplay, grant: HostGrant) -> [HostSystemEvent] {
        guard grant.input else { return [] }
        switch action {
        case .pointer(let mask, let x, let y, let modifiers):
            if mask == 3 {
                guard (-512...512).contains(x) && (-512...512).contains(y) else { return [] }
                return [.scroll(x: x, y: y)]
            }
            guard let p = screen.map(x: x, y: y, grant: grant), (0...15).contains(modifiers) else { return [] }
            var kind = mask
            switch mask {
            case 0: kind = buttons.last == 9 ? 1 : (buttons.last == 17 ? 2 : 0)
            case 9, 17:
                guard !buttons.contains(mask) else { return [] }
                buttons.append(mask)
            case 10, 18:
                guard let i = buttons.firstIndex(of: mask - 1) else { return [] }
                buttons.remove(at: i)
                // A sparse stream can carry the final position only on up.
                // Keep that motion inside the press. The normal positioning
                // packet before up already updated last and needs no repeat.
                if p != last {
                    last = p
                    return [
                        .mouse(mask: mask == 10 ? 1 : 2, point: p, flags: modifiers),
                        .mouse(mask: mask, point: p, flags: modifiers)
                    ]
                }
            default: return []
            }
            last = p
            return [.mouse(mask: kind, point: p, flags: modifiers)]
        case .key(let code, let down, let press):
            guard (0..<128).contains(code) else { return [] }
            let held = keys.contains(code)
            if press {
                guard !held else { return [] }
                return [
                    .key(code: code, down: true, flags: flags, repeatKey: false),
                    .key(code: code, down: false, flags: flags, repeatKey: false)
                ]
            }
            if down {
                if !held { keys.append(code) }
            } else {
                guard let index = keys.firstIndex(of: code) else { return [] }
                keys.remove(at: index)
            }
            return [.key(code: code, down: down, flags: flags, repeatKey: held && down)]
        case .text(let text):
            guard (1...4096).contains(text.utf8.count), !text.contains("\0") else { return [] }
            return [.text(text)]
        }
    }

    mutating func release() -> [HostSystemEvent] {
        var events = buttons.reversed().map { HostSystemEvent.mouse(mask: $0 + 1, point: last, flags: 0) }
        buttons.removeAll()
        while let code = keys.popLast() {
            events.append(.key(code: code, down: false, flags: flags, repeatKey: false))
        }
        return events
    }
}

@MainActor
protocol HostInputSink: AnyObject {
    func submit(_ events: [HostSystemEvent]) throws
}

/// Only invoked after local authorization and first-frame acknowledgment.
/// This sink posts CGEvents, it does not inspect or drive AXUIElements.
/// Check the current process's event-posting grant on every submission.
/// General AX trust is advisory and cannot substitute for that grant.
@MainActor
final class MacInputSink: HostInputSink {
    static var permitted: Bool { CGPreflightPostEventAccess() }
    var onLeftGesture: ((String) -> Void)?
    private var leftGesture = LeftGesture()
    private let source = CGEventSource(stateID: .privateState)
    private var lastClick: (button: Int, point: CGPoint, time: TimeInterval, count: Int64)?
    private var lastPoint: CGPoint?
    private var eventNumber: Int64 = 0
    private var presses = [CGMouseButton: (number: Int64, count: Int64)]()

    private func flags(_ bits: Int) -> CGEventFlags {
        var result: CGEventFlags = []
        if bits & 1 != 0 { result.insert(.maskShift) }
        if bits & 2 != 0 { result.insert(.maskControl) }
        if bits & 4 != 0 { result.insert(.maskAlternate) }
        if bits & 8 != 0 { result.insert(.maskCommand) }
        return result
    }

    // Build separately so tests can inspect the exact Quartz events without posting input.
    func mouseEvent(mask: Int, point: CGPoint, modifiers bits: Int) throws -> CGEvent? {
        guard let source else { throw HostIssue.noInputAccess }
        let kind: CGEventType
        switch mask {
        case 0: kind = .mouseMoved
        case 1: kind = .leftMouseDragged
        case 2: kind = .rightMouseDragged
        case 9: kind = .leftMouseDown
        case 10: kind = .leftMouseUp
        case 17: kind = .rightMouseDown
        case 18: kind = .rightMouseUp
        default: return nil
        }
        let button: CGMouseButton = mask == 2 || mask == 17 || mask == 18 ? .right : .left
        let dragging = kind == .leftMouseDragged || kind == .rightMouseDragged
        // RustDesk sends a positioning move before every up, including clicks.
        if dragging && point == lastPoint { return nil }
        guard
            let e = CGEvent(
                mouseEventSource: source, mouseType: kind, mouseCursorPosition: point,
                mouseButton: button)
        else { throw HostIssue.noInputAccess }
        e.flags = flags(bits)
        if mask == 9 || mask == 17 {
            let now = ProcessInfo.processInfo.systemUptime
            var n: Int64 = 1
            if let lastClick, lastClick.button == mask, now - lastClick.time <= NSEvent.doubleClickInterval,
                hypot(point.x - lastClick.point.x, point.y - lastClick.point.y) < 4
            {
                n = min(3, lastClick.count + 1)
            }
            lastClick = (mask, point, now, n)
            eventNumber = eventNumber % Int64(Int16.max) + 1
            presses[button] = (eventNumber, n)
        } else if dragging, let lastPoint {
            // Quartz doesn't infer deltas from absolute positions. Round the
            // endpoints separately so successive Retina half-steps accumulate.
            e.setIntegerValueField(.mouseEventDeltaX, value: Int64(point.x.rounded() - lastPoint.x.rounded()))
            e.setIntegerValueField(.mouseEventDeltaY, value: Int64(point.y.rounded() - lastPoint.y.rounded()))
            e.flags.insert(.maskNonCoalesced)
            if let start = lastClick?.point, hypot(point.x - start.x, point.y - start.y) >= 4 {
                lastClick = nil
            }
        }
        if kind != .mouseMoved, let press = presses[button] {
            e.setIntegerValueField(.mouseEventNumber, value: press.number)
            e.setIntegerValueField(.mouseEventClickState, value: press.count)
            if mask == 10 || mask == 18 { presses[button] = nil }
        }
        lastPoint = point
        return e
    }

    func submitMouse(mask: Int, point: CGPoint, modifiers: Int, post: (CGEvent) -> Void) throws {
        guard let event = try mouseEvent(mask: mask, point: point, modifiers: modifiers) else { return }
        post(event)
        // Posting doesn't acknowledge that the destination app accepted the event.
        if let summary = leftGesture.observe(mask: mask, point: point) {
            onLeftGesture?(summary)
        }
    }

    // Keep event creation separate so a shortcut can be verified through
    // Quartz and AppKit without posting anything to the user's Mac.
    func keyEvent(code: Int, down: Bool, modifiers: Int, repeated: Bool) throws -> CGEvent {
        guard let source, (0..<128).contains(code),
            let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
        else { throw HostIssue.noInputAccess }
        event.flags = flags(modifiers)
        if repeated { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        return event
    }

    func submit(_ events: [HostSystemEvent]) throws {
        guard !events.isEmpty else { return }
        guard Self.permitted, let source else { throw HostIssue.noInputAccess }
        for event in events {
            switch event {
            case .mouse(let mask, let point, let bits):
                try submitMouse(mask: mask, point: point, modifiers: bits) { $0.post(tap: .cgSessionEventTap) }
            case .scroll(let x, let y):
                guard
                    let e = CGEvent(
                        scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                        wheel1: Int32(y), wheel2: Int32(x), wheel3: 0)
                else { throw HostIssue.noInputAccess }
                e.post(tap: .cgSessionEventTap)
            case .key(let code, let down, let bits, let repeated):
                let key = try keyEvent(code: code, down: down, modifiers: bits, repeated: repeated)
                key.post(tap: .cgSessionEventTap)
            case .text(let text):
                let units = Array(text.utf16)
                var i = 0
                while i < units.count {
                    var end = min(i + 20, units.count)
                    if end < units.count && (0xD800...0xDBFF).contains(units[end - 1]) { end -= 1 }
                    let part = Array(units[i..<end])
                    for down in [true, false] {
                        guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                        else { throw HostIssue.noInputAccess }
                        e.flags = []
                        e.keyboardSetUnicodeString(stringLength: part.count, unicodeString: part)
                        e.post(tap: .cgSessionEventTap)
                    }
                    i = end
                }
            }
        }
    }
}
