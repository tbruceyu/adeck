import AppKit
import Carbon.HIToolbox
import os.log

/// 检测 AgenticLauncher 的全局唤起热键（QuickPalette › Shortcuts 里录制、
/// 由主 app 的 `ALHotkey` 通过 Carbon `RegisterEventHotKey` 注册）是否与
/// **系统级快捷键**冲突。
///
/// 为什么不能靠 `RegisterEventHotKey` 的返回值判断：
/// 系统快捷键（输入法切换、聚焦、访达搜索等）走的是更上游的 CGEvent 拦截层，
/// 不是通过 `RegisterEventHotKey` 注册的。因此当用户的组合与系统快捷键撞车时，
/// `RegisterEventHotKey` 仍返回 `noErr`（"注册成功"），但按键在到达我们的
/// handler 前就被系统消费掉了——热键"没生效"。
///
/// 唯一可靠的检测方式是主动读取系统的 `com.apple.symbolichotkeys` 偏好表，
/// 把用户设的 keyCode + modifiers 跟系统里 `enabled == 1` 的项做比对。
///
/// 存储侧（与 `ALHotkey` / `QPShortcutsPage` 保持一致）：
///   * `AgenticLauncher.hotkeyKeyCode`   Int (虚拟键码，kVK_*)
///   * `AgenticLauncher.hotkeyModifiers` Int (Carbon modifier mask: cmdKey/optionKey/...)
public enum HotkeyConflictDetector {
    private static let log = Logger(subsystem: "dev.adeck.hud", category: "HotkeyConflict")

    private static let keyCodeDefaultsKey = "AgenticLauncher.hotkeyKeyCode"
    private static let modifiersDefaultsKey = "AgenticLauncher.hotkeyModifiers"

    /// 一次冲突命中的信息。
    struct Conflict {
        /// 冲突来源的可读名称，如「在访达中显示搜索窗口」。
        let sourceName: String
    }

    // MARK: - Public

    /// 检查当前 AgenticLauncher 热键是否与系统快捷键冲突。无冲突返回 nil。
    static func detectConflict() -> Conflict? {
        let defaults = UserDefaults.standard
        let keyCode = defaults.integer(forKey: keyCodeDefaultsKey)
        let carbonMods = defaults.integer(forKey: modifiersDefaultsKey)
        // 没有 modifier 的组合根本不会被 ALHotkey 注册，也谈不上系统冲突。
        guard carbonMods != 0 else { return nil }

        let normalized = normalizedModifierMask(fromCarbon: carbonMods)
        for entry in enabledSystemHotkeys() where entry.keyCode == keyCode
            && entry.normalizedModifiers == normalized {
            return Conflict(sourceName: entry.name)
        }
        return nil
    }

    /// 有冲突则在主线程稍后打开设置窗口，定位到 QuickPalette › Shortcuts 页并
    /// 高亮冲突提示。窗口系统需就绪，故延后到下一轮 runloop。
    @MainActor
    public static func checkAndPromptIfConflict() {
        guard let conflict = detectConflict() else { return }
        log.warning("AgenticLauncher hotkey conflicts with system shortcut: \(conflict.sourceName, privacy: .public)")
        DispatchQueue.main.async {
            SettingsWindowController.shared.presentHotkeyConflict(conflict.sourceName)
        }
    }

    // MARK: - System shortcut table

    private struct SystemHotkey {
        let keyCode: Int
        /// 已归一化为 Carbon mask（见 normalizedModifierMask）。
        let normalizedModifiers: Int
        let name: String
    }

    /// 从 `com.apple.symbolichotkeys` 读取所有 `enabled == 1` 的系统快捷键。
    ///
    /// 每一项的 `value.parameters` 是 `[asciiOrKeyChar, keyCode, cocoaModifierMask]`。
    /// 只保留我们内置了可读名称的常见项（见 knownSystemHotkeyNames）。
    private static func enabledSystemHotkeys() -> [SystemHotkey] {
        guard let table = UserDefaults.standard.persistentDomain(forName: "com.apple.symbolichotkeys"),
            let hotkeys = table["AppleSymbolicHotKeys"] as? [String: Any] else {
            return []
        }

        var result: [SystemHotkey] = []
        for (idString, raw) in hotkeys {
            guard let id = Int(idString),
                let name = knownSystemHotkeyNames[id],
                let dict = raw as? [String: Any],
                (dict["enabled"] as? Bool) == true || (dict["enabled"] as? Int) == 1,
                let value = dict["value"] as? [String: Any],
                let params = value["parameters"] as? [Any],
                params.count >= 3,
                let keyCode = (params[1] as? NSNumber)?.intValue,
                let cocoaMods = (params[2] as? NSNumber)?.intValue else {
                continue
            }
            // keyCode 65535 表示"无键、仅 modifier"这类项，跳过。
            guard keyCode != 65535 else { continue }
            result.append(SystemHotkey(
                keyCode: keyCode,
                normalizedModifiers: normalizedModifierMask(fromCocoa: cocoaMods),
                name: name
            ))
        }
        return result
    }

    /// 常见系统快捷键项 ID → 可读名称。Apple 未公开这张表，这里只覆盖最容易与
    /// ⌘/⌥ 组合撞车的项；覆盖不到的项即使冲突也不会误报。
    private static let knownSystemHotkeyNames: [Int: String] = [
        7: "关闭辅助功能缩放",
        15: "缩放（辅助功能）",
        59: "切换到上一个输入法",
        60: "选择上一个输入源",
        61: "选择下一个输入源",
        64: "显示聚焦搜索",
        65: "在访达中显示搜索窗口",
        160: "显示启动台",
        162: "显示通知中心",
        163: "显示程序坞",
    ]

    // MARK: - Modifier normalization

    /// 把 Carbon modifier mask（cmdKey=256 / optionKey=2048 / controlKey=4096 /
    /// shiftKey=512）归一化为一个仅含四个基本修饰键的紧凑 mask。
    private static func normalizedModifierMask(fromCarbon mask: Int) -> Int {
        var m = 0
        if mask & cmdKey != 0 { m |= Flag.command }
        if mask & optionKey != 0 { m |= Flag.option }
        if mask & controlKey != 0 { m |= Flag.control }
        if mask & shiftKey != 0 { m |= Flag.shift }
        return m
    }

    /// 把 symbolichotkeys 里的 Cocoa modifier mask（NSEvent.ModifierFlags 的
    /// device-independent 位）归一化到同一套紧凑 mask。
    private static func normalizedModifierMask(fromCocoa mask: Int) -> Int {
        let flags = NSEvent.ModifierFlags(rawValue: UInt(mask))
        var m = 0
        if flags.contains(.command) { m |= Flag.command }
        if flags.contains(.option) { m |= Flag.option }
        if flags.contains(.control) { m |= Flag.control }
        if flags.contains(.shift) { m |= Flag.shift }
        return m
    }

    private enum Flag {
        static let command = 1 << 0
        static let option = 1 << 1
        static let control = 1 << 2
        static let shift = 1 << 3
    }
}
