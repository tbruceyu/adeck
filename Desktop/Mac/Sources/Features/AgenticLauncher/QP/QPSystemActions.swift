import AppKit
import Darwin

struct QPSystemAction: Identifiable, Hashable, Sendable {
    enum ID: String, CaseIterable, Sendable {
        case lockScreen, sleep, sleepDisplays, restart, shutDown, logOut
        case showScreenSaver, playPause, nextTrack, previousTrack
        case toggleMute, volumeUp, volumeDown
        case volume0, volume25, volume50, volume75, volume100
        case showDesktop, toggleAppearance, toggleStageManager
        case openTrash, emptyTrash, ejectAllDisks, toggleHiddenFiles
        case hideOtherApps, unhideAllApps, quitAllApps
        case dismissNotifications, toggleBluetooth
    }

    let id: ID
    var entryID: String { "qp-sys:\(id.rawValue)" }

    var title: String {
        switch id {
        case .lockScreen: return String(localized: "Lock Screen")
        case .sleep: return String(localized: "Sleep")
        case .sleepDisplays: return String(localized: "Sleep Displays")
        case .restart: return String(localized: "Restart")
        case .shutDown: return String(localized: "Shut Down")
        case .logOut: return String(localized: "Log Out")
        case .showScreenSaver: return String(localized: "Start Screen Saver")
        case .playPause: return String(localized: "Play/Pause")
        case .nextTrack: return String(localized: "Next Track")
        case .previousTrack: return String(localized: "Previous Track")
        case .toggleMute: return String(localized: "Toggle Mute")
        case .volumeUp: return String(localized: "Volume Up")
        case .volumeDown: return String(localized: "Volume Down")
        case .volume0: return String(localized: "Volume 0%")
        case .volume25: return String(localized: "Volume 25%")
        case .volume50: return String(localized: "Volume 50%")
        case .volume75: return String(localized: "Volume 75%")
        case .volume100: return String(localized: "Volume 100%")
        case .showDesktop: return String(localized: "Show Desktop")
        case .toggleAppearance: return String(localized: "Toggle Appearance")
        case .toggleStageManager: return String(localized: "Toggle Stage Manager")
        case .openTrash: return String(localized: "Open Trash")
        case .emptyTrash: return String(localized: "Empty Trash")
        case .ejectAllDisks: return String(localized: "Eject All Disks")
        case .toggleHiddenFiles: return String(localized: "Toggle Hidden Files")
        case .hideOtherApps: return String(localized: "Hide Other Apps")
        case .unhideAllApps: return String(localized: "Unhide All Apps")
        case .quitAllApps: return String(localized: "Quit All Apps")
        case .dismissNotifications: return String(localized: "Dismiss Notifications")
        case .toggleBluetooth: return String(localized: "Toggle Bluetooth")
        }
    }

    var systemImage: String {
        switch id {
        case .lockScreen: return "lock.fill"
        case .sleep, .sleepDisplays: return "moon.fill"
        case .restart: return "arrow.clockwise"
        case .shutDown: return "power"
        case .logOut: return "rectangle.portrait.and.arrow.right"
        case .showScreenSaver: return "display"
        case .playPause: return "playpause.fill"
        case .nextTrack: return "forward.fill"
        case .previousTrack: return "backward.fill"
        case .toggleMute: return "speaker.slash.fill"
        case .volumeUp: return "speaker.plus.fill"
        case .volumeDown: return "speaker.minus.fill"
        case .volume0, .volume25, .volume50, .volume75, .volume100: return "speaker.wave.2.fill"
        case .showDesktop: return "menubar.dock.rectangle"
        case .toggleAppearance: return "circle.lefthalf.filled"
        case .toggleStageManager: return "rectangle.3.group"
        case .openTrash, .emptyTrash: return "trash"
        case .ejectAllDisks: return "eject.fill"
        case .toggleHiddenFiles: return "eye"
        case .hideOtherApps: return "eye.slash"
        case .unhideAllApps: return "eye.fill"
        case .quitAllApps: return "xmark.app"
        case .dismissNotifications: return "bell.slash"
        case .toggleBluetooth: return "antenna.radiowaves.left.and.right"
        }
    }

    var aliases: [String] {
        switch id {
        case .lockScreen: return ["lock", "lock screen", "锁屏", "锁定屏幕"]
        case .sleep: return ["sleep", "休眠", "睡眠"]
        case .sleepDisplays: return ["sleep displays", "display sleep", "息屏", "关闭显示器", "黑屏"]
        case .restart: return ["restart", "reboot", "重启"]
        case .shutDown: return ["shut down", "shutdown", "power off", "关机"]
        case .logOut: return ["log out", "logout", "sign out", "注销", "退出登录"]
        case .showScreenSaver: return ["screen saver", "screensaver", "屏保", "屏幕保护"]
        case .playPause: return ["play", "pause", "music", "播放", "暂停"]
        case .nextTrack: return ["next track", "next song", "下一首"]
        case .previousTrack: return ["previous track", "prev song", "上一首"]
        case .toggleMute: return ["mute", "unmute", "静音", "取消静音"]
        case .volumeUp: return ["volume up", "louder", "增大音量", "调大音量"]
        case .volumeDown: return ["volume down", "quieter", "减小音量", "调小音量"]
        case .volume0: return ["volume 0", "音量 0"]
        case .volume25: return ["volume 25", "音量 25"]
        case .volume50: return ["volume 50", "音量 50"]
        case .volume75: return ["volume 75", "音量 75"]
        case .volume100: return ["volume 100", "max volume", "最大音量", "音量 100"]
        case .showDesktop: return ["desktop", "show desktop", "显示桌面"]
        case .toggleAppearance: return ["dark mode", "light mode", "appearance", "深色模式", "浅色模式", "切换外观", "暗黑模式"]
        case .toggleStageManager: return ["stage manager", "台前调度"]
        case .openTrash: return ["open trash", "废纸篓", "打开废纸篓"]
        case .emptyTrash: return ["empty trash", "清空废纸篓"]
        case .ejectAllDisks: return ["eject", "eject all", "推出磁盘", "弹出磁盘"]
        case .toggleHiddenFiles: return ["hidden files", "dotfiles", "隐藏文件", "显示隐藏文件"]
        case .hideOtherApps: return ["hide others", "隐藏其他应用"]
        case .unhideAllApps: return ["unhide all", "显示全部应用"]
        case .quitAllApps: return ["quit all", "退出所有应用"]
        case .dismissNotifications: return ["notifications", "dismiss", "清除通知", "关闭通知"]
        case .toggleBluetooth: return ["bluetooth", "蓝牙"]
        }
    }

    var needsConfirm: Bool {
        switch id {
        case .restart, .shutDown, .logOut, .emptyTrash, .quitAllApps, .ejectAllDisks:
            return true
        default:
            return false
        }
    }

    func asItem(relevanceScore: Int? = nil) -> ALItem {
        ALItem(
            id: entryID,
            kind: .systemAction,
            title: title,
            subtitle: String(localized: "System"),
            systemImage: systemImage,
            accentColor: .orange,
            payload: id.rawValue,
            relevanceScore: relevanceScore
        )
    }
}

enum QPSystemActions {
    static let all: [QPSystemAction] = QPSystemAction.ID.allCases.map { QPSystemAction(id: $0) }

    static func items(matching query: String) -> [ALItem] {
        guard QPKeys.systemActionsEnabled else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return [] }
        return all.compactMap { action -> (ALItem, Int)? in
            let fields = [action.title] + action.aliases
            guard let best = fields.compactMap({ QPSearch.score(query: trimmed, candidate: $0) }).max() else {
                return nil
            }
            return (action.asItem(relevanceScore: best), best)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    static func action(forItemID id: String) -> QPSystemAction? {
        guard id.hasPrefix("qp-sys:") else { return nil }
        let raw = String(id.dropFirst("qp-sys:".count))
        guard let actionID = QPSystemAction.ID(rawValue: raw) else { return nil }
        return QPSystemAction(id: actionID)
    }

    @MainActor
    static func run(_ action: QPSystemAction) {
        if action.needsConfirm {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = action.title
            alert.informativeText = String(localized: "Are you sure you want to continue?")
            alert.addButton(withTitle: String(localized: "Continue"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            if alert.runModal() != .alertFirstButtonReturn { return }
        }
        execute(action.id)
    }

    @MainActor
    private static func execute(_ id: QPSystemAction.ID) {
        switch id {
        case .lockScreen:
            lockScreenImmediately()
        case .sleep:
            run("/usr/bin/pmset", ["sleepnow"])
        case .sleepDisplays:
            run("/usr/bin/pmset", ["displaysleepnow"])
        case .restart:
            run("/usr/bin/osascript", ["-e", "tell application \"System Events\" to restart"])
        case .shutDown:
            run("/usr/bin/osascript", ["-e", "tell application \"System Events\" to shut down"])
        case .logOut:
            run("/usr/bin/osascript", ["-e", "tell application \"System Events\" to log out"])
        case .showScreenSaver:
            run("/usr/bin/open", ["-a", "ScreenSaverEngine"])
        case .playPause:
            mediaKey(.systemDefined, subtype: 8, data1: 16 << 16)
        case .nextTrack:
            mediaKey(.systemDefined, subtype: 8, data1: 19 << 16)
        case .previousTrack:
            mediaKey(.systemDefined, subtype: 8, data1: 20 << 16)
        case .toggleMute:
            mediaKey(.systemDefined, subtype: 8, data1: 7 << 16)
        case .volumeUp:
            mediaKey(.systemDefined, subtype: 8, data1: 0 << 16)
        case .volumeDown:
            mediaKey(.systemDefined, subtype: 8, data1: 1 << 16)
        case .volume0: setVolume(0)
        case .volume25: setVolume(0.25)
        case .volume50: setVolume(0.5)
        case .volume75: setVolume(0.75)
        case .volume100: setVolume(1)
        case .showDesktop:
            run("/usr/bin/osascript", ["-e", "tell application \"System Events\" to key code 103 using {command down}"])
        case .toggleAppearance:
            run("/usr/bin/osascript", ["-e", """
                tell application "System Events"
                  tell appearance preferences
                    set dark mode to not dark mode
                  end tell
                end tell
                """])
        case .toggleStageManager:
            let domain = "com.apple.WindowManager" as CFString
            let key = "GloballyEnabled" as CFString
            let current = (CFPreferencesCopyAppValue(key, domain) as? NSNumber)?.boolValue ?? false
            let next = !current
            CFPreferencesSetAppValue(key, next as CFBoolean, domain)
            CFPreferencesAppSynchronize(domain)
            run("/usr/bin/defaults", ["write", "com.apple.WindowManager", "GloballyEnabled", "-bool", next ? "true" : "false"])
        case .openTrash:
            NSWorkspace.shared.open(URL(fileURLWithPath: NSHomeDirectory() + "/.Trash"))
        case .emptyTrash:
            run("/usr/bin/osascript", ["-e", "tell application \"Finder\" to empty trash"])
        case .ejectAllDisks:
            run("/usr/sbin/diskutil", ["eject", "all"])
        case .toggleHiddenFiles:
            let domain = "com.apple.finder" as CFString
            let key = "AppleShowAllFiles" as CFString
            let rawValue = CFPreferencesCopyAppValue(key, domain)
            let current: Bool
            if let num = rawValue as? NSNumber {
                current = num.boolValue
            } else if let str = rawValue as? String {
                current = ["yes", "true", "1"].contains(str.lowercased())
            } else {
                current = false
            }
            let next = !current
            CFPreferencesSetAppValue(key, next as CFBoolean, domain)
            CFPreferencesAppSynchronize(domain)
            run("/usr/bin/killall", ["Finder"])
        case .hideOtherApps:
            let keepPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            for app in NSWorkspace.shared.runningApplications
            where app.activationPolicy == .regular && app.processIdentifier != keepPID && !app.isTerminated {
                app.hide()
            }
        case .unhideAllApps:
            for app in NSWorkspace.shared.runningApplications { app.unhide() }
        case .quitAllApps:
            let ours = Bundle.main.bundleIdentifier
            for app in NSWorkspace.shared.runningApplications
            where app.activationPolicy == .regular && app.bundleIdentifier != ours {
                app.terminate()
            }
        case .dismissNotifications:
            run("/usr/bin/osascript", ["-e", """
                tell application "System Events"
                  tell process "NotificationCenter"
                    click menu bar item 1 of menu bar 1
                  end tell
                end tell
                """])
        case .toggleBluetooth:
            run("/usr/bin/osascript", ["-e", """
                tell application "System Settings" to reveal pane id "com.apple.BluetoothSettings"
                """])
        }
    }

    private static func lockScreenImmediately() {
        typealias SACLockFn = @convention(c) () -> Void
        let path = "/System/Library/PrivateFrameworks/login.framework/Versions/A/login"
        if let handle = dlopen(path, RTLD_LAZY),
           let sym = dlsym(handle, "SACLockScreenImmediate") {
            let fn = unsafeBitCast(sym, to: SACLockFn.self)
            fn()
            dlclose(handle)
            return
        }
        run("/usr/bin/pmset", ["displaysleepnow"])
    }

    private static func run(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    private static func setVolume(_ fraction: Double) {
        let pct = Int((fraction * 100).rounded())
        run("/usr/bin/osascript", ["-e", "set volume output volume \(pct)"])
    }

    private static func mediaKey(_ type: NSEvent.EventType, subtype: Int16, data1: Int) {
        let down = NSEvent.otherEvent(
            with: type, location: .zero, modifierFlags: .init(rawValue: 0xA00),
            timestamp: 0, windowNumber: 0, context: nil, subtype: subtype, data1: data1 | (0xA << 8), data2: -1
        )
        let up = NSEvent.otherEvent(
            with: type, location: .zero, modifierFlags: .init(rawValue: 0xB00),
            timestamp: 0, windowNumber: 0, context: nil, subtype: subtype, data1: data1 | (0xB << 8), data2: -1
        )
        down?.cgEvent?.post(tap: .cghidEventTap)
        up?.cgEvent?.post(tap: .cghidEventTap)
    }
}
