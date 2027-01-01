import AppKit
import Carbon.HIToolbox
import Foundation

/// AgenticLauncher 全局热键管理器。
///
/// 直接绕过 Ghostty 引擎的 keybind 体系，用 Carbon `RegisterEventHotKey`
/// 注册一个进程级热键；用户在 QuickPalette › Shortcuts 里录制的组合键会持
/// 久化到 UserDefaults：
///
///   * `AgenticLauncher.hotkeyKeyCode`   Int (kVK_ANSI_*, kVK_Space, ...)
///   * `AgenticLauncher.hotkeyModifiers` Int (Carbon modifier mask,
///                                            cmdKey/optionKey/controlKey/shiftKey 的位或)
///
/// 默认值：`⌘⌥Space`（kVK_Space + cmdKey | optionKey）。
///
/// 命中时向 `NotificationCenter` 发 `.agenticLauncherToggle`，与状态栏图标点击走同一入口。
@MainActor
final class ALHotkey {
    static let shared = ALHotkey()

    static let keyCodeDefaultsKey = "AgenticLauncher.hotkeyKeyCode"
    static let modifiersDefaultsKey = "AgenticLauncher.hotkeyModifiers"

    /// 默认 ⌘⌥Space。
    static let defaultKeyCode: Int = kVK_Space
    static let defaultModifiers: Int = (cmdKey | optionKey)

    private var handlerRef: EventHandlerRef?
    private var hotKeyRef: EventHotKeyRef?
    private let hotKeyID: EventHotKeyID = EventHotKeyID(signature: OSType(0x414C4B59) /* "ALKY" */, id: 1)

    private init() {
        UserDefaults.standard.register(defaults: [
            Self.keyCodeDefaultsKey: Self.defaultKeyCode,
            Self.modifiersDefaultsKey: Self.defaultModifiers,
        ])
    }

    // MARK: - Lifecycle

    /// 由 ALManager.start() 调用。幂等。
    func install() {
        installHandlerIfNeeded()
        register()
    }

    /// 由 ALManager.stop() 调用。
    func uninstall() {
        unregister()
        if let h = handlerRef {
            RemoveEventHandler(h)
            handlerRef = nil
        }
    }

    /// 用户在设置里改了 keycode / modifiers 后调用；会取消旧的，注册新的。
    func reload() {
        unregister()
        register()
    }

    // MARK: - Register / Unregister

    private func register() {
        guard hotKeyRef == nil else { return }
        let keyCode = UserDefaults.standard.integer(forKey: Self.keyCodeDefaultsKey)
        let modifiers = UserDefaults.standard.integer(forKey: Self.modifiersDefaultsKey)
        // 至少要带一个 modifier；否则拒绝注册，避免占用 Space 这种普通键。
        guard modifiers != 0 else { return }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(keyCode),
            UInt32(modifiers),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr {
            hotKeyRef = ref
        } else {
            NSLog("[AgenticLauncher] RegisterEventHotKey failed status=\(status)")
        }
    }

    private func unregister() {
        if let r = hotKeyRef {
            UnregisterEventHotKey(r)
            hotKeyRef = nil
        }
    }

    // MARK: - Event handler

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var ref: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            ALHotkey.handleEvent,
            1,
            &eventType,
            refcon,
            &ref
        )
        if status == noErr {
            handlerRef = ref
        } else {
            NSLog("[AgenticLauncher] InstallEventHandler failed status=\(status)")
        }
    }

    /// Carbon C 回调：只处理我们注册的那个 id，命中就转成 Notification。
    private static let handleEvent: EventHandlerUPP = { _, event, userData -> OSStatus in
        guard let event, let userData else { return OSStatus(eventNotHandledErr) }
        var hkid = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hkid
        )
        guard status == noErr else { return status }
        let this = Unmanaged<ALHotkey>.fromOpaque(userData).takeUnretainedValue()
        if hkid.signature == this.hotKeyID.signature, hkid.id == this.hotKeyID.id {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .agenticLauncherToggle, object: nil)
            }
            return noErr
        }
        return OSStatus(eventNotHandledErr)
    }

    // MARK: - Display helpers

    /// 把 keycode + modifiers 拼成 `⌘⌥Space` 这种可读字符串。
    static func displayString(keyCode: Int, modifiers: Int) -> String {
        var out = ""
        if modifiers & controlKey != 0 { out += "⌃" }
        if modifiers & optionKey != 0 { out += "⌥" }
        if modifiers & shiftKey != 0 { out += "⇧" }
        if modifiers & cmdKey != 0 { out += "⌘" }
        out += keyLabel(for: keyCode)
        return out.isEmpty ? "—" : out
    }

    private static func keyLabel(for code: Int) -> String {
        switch code {
        case kVK_Space: return "Space"
        case kVK_Return: return "↵"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_Escape: return "⎋"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default:
            // 走 TISCopyCurrentKeyboardInputSource + UCKeyTranslate 太重，
            // 这里直接查一个 hard-coded 表；覆盖不到就退到 "keyCode <n>"。
            if let s = ansiTable[code] { return s }
            return "keyCode \(code)"
        }
    }

    /// ANSI 键位表（kVK_ANSI_*）
    private static let ansiTable: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D",
        kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
        kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
        kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
        kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
        kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7",
        kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=",
        kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]",
        kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'",
        kVK_ANSI_Backslash: "\\", kVK_ANSI_Slash: "/",
        kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".",
        kVK_ANSI_Grave: "`",
    ]

    /// 从 NSEvent.modifierFlags 转成 Carbon modifier mask。
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> Int {
        var m = 0
        if flags.contains(.command) { m |= cmdKey }
        if flags.contains(.option) { m |= optionKey }
        if flags.contains(.control) { m |= controlKey }
        if flags.contains(.shift) { m |= shiftKey }
        return m
    }
}
