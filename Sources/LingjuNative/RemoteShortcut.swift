import AppKit

/// A deliberate one-shot alternative when macOS handles a shortcut locally.
/// Use the same physical key codes and modifier state as the focused surface.
struct RemoteShortcut: Sendable {
    let title: String
    let code: UInt16
    let flags: NSEvent.ModifierFlags

    private init(_ action: String, _ key: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = .command) {
        self.code = code
        self.flags = flags
        var chord = ""
        if flags.contains(.control) { chord += "⌃" }
        if flags.contains(.option) { chord += "⌥" }
        if flags.contains(.shift) { chord += "⇧" }
        if flags.contains(.command) { chord += "⌘" }
        title = action + "   " + chord + key
    }

    static let selectAll = RemoteShortcut("全选", "A", 0)
    static let copy = RemoteShortcut("复制", "C", 8)
    static let paste = RemoteShortcut("粘贴", "V", 9)

    static let groups: [[RemoteShortcut]] = [
        [
            .selectAll, .init("剪切", "X", 7), .copy, .paste,
            .init("撤销", "Z", 6), .init("重做", "Z", 6, [.shift, .command]),
            .init("查找", "F", 3), .init("保存", "S", 1)
        ],
        [
            .init("切换应用", "Tab", 48), .init("切换窗口", "`", 50),
            .init("切换全屏", "F", 3, [.control, .command]), .init("最小化窗口", "M", 46),
            .init("隐藏应用", "H", 4), .init("应用设置", ",", 43),
            .init("关闭窗口", "W", 13), .init("退出应用", "Q", 12)
        ],
        [
            .init("聚焦搜索", "空格", 49), .init("切换输入法", "空格", 49, .control),
            .init("调度中心", "↑", 126, .control), .init("上一个桌面", "←", 123, .control),
            .init("下一个桌面", "→", 124, .control)
        ]
    ]
}
