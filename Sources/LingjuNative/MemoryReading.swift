import Darwin
import Foundation

/// Physical footprint from this process and direct child Process instances
/// launched by Lingju. Avoid machine-wide process enumeration or adding RSS.
enum MemoryReading: Equatable, Sendable {
    case observed(UInt64)
    case inactive
    case unavailable

    var label: String {
        switch self {
        case .observed(let size): String(format: "%.1f MiB", Double(size) / 1_048_576)
        case .inactive: "未运行"
        case .unavailable: "未知"
        }
    }
    static var current: Self {
        var memory = task_vm_info_data_t()
        var words = mach_msg_type_number_t(MemoryLayout.size(ofValue: memory) / MemoryLayout<integer_t>.stride)
        let code = withUnsafeMutablePointer(to: &memory) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(words)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &words)
            }
        }
        return code == KERN_SUCCESS ? .observed(memory.phys_footprint) : .unavailable
    }
    static func child(_ child: Process) -> Self {
        guard child.isRunning else { return .inactive }
        let pid = child.processIdentifier
        guard pid > 0 else { return .unavailable }
        var info = rusage_info_v2()
        let code = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        guard child.isRunning, child.processIdentifier == pid else { return .inactive }
        return code == 0 ? .observed(info.ri_phys_footprint) : .unavailable
    }
}

struct AppMemory: Sendable {
    let main, viewer, host, transfer: MemoryReading
    private var readings: [MemoryReading] { [main, host, viewer, transfer] }
    var labels: [String] { readings.map(\.label) }
    var total: MemoryReading {
        var total: UInt64 = 0
        var present = false
        for item in readings {
            switch item {
            case .inactive: continue
            case .unavailable: return .unavailable
            case .observed(let size):
                let (sum, overflow) = total.addingReportingOverflow(size)
                guard !overflow else { return .unavailable }
                total = sum
                present = true
            }
        }
        return present ? .observed(total) : .inactive
    }
    var summary: String {
        let parts = zip(["主程序", "被控连接", "控制端连接", "文件连接"], labels).map { $0 + "　" + $1 }
        return (["进程合计　" + total.label] + parts).joined(separator: "\n")
    }
}

/// Peak of complete same-sample totals while the inspector is open.
struct MemorySamples {
    private(set) var peak: MemoryReading = .unavailable

    mutating func record(_ sample: AppMemory) {
        guard case .observed(let bytes) = sample.total else { return }
        if case .observed(let prior) = peak, prior >= bytes { return }
        peak = .observed(bytes)
    }
}
