import os
import SwiftUI
import GhosttyKit
#if canImport(AppKit)
import AppKit
#endif

// MARK: C Extensions

extension Ghostty {
    // The default user notification category identifier (non-agent or
    // unclassified notifications, and "completed"/"error" agent events).
    static let userNotificationCategory = "dev.adeck.mac.userNotification"

    // The category for agent events that need user confirmation. This category
    // carries Approve/Reject quick actions in addition to "Show".
    static let userNotificationCategoryConfirm = "dev.adeck.mac.userNotification.confirm"

    // The user notification "Show" action.
    static let userNotificationActionShow = "dev.adeck.mac.userNotification.Show"

    // Quick actions for agent confirmation prompts. These send a keystroke to
    // the originating surface so the user can respond without switching apps.
    static let userNotificationActionApprove = "dev.adeck.mac.userNotification.Approve"
    static let userNotificationActionReject = "dev.adeck.mac.userNotification.Reject"
}

// MARK: Agent Events

extension Ghostty {
    /// The semantic kind of an agent event. Mirrors `agent.Classifier.EventKind`
    /// in the core and is delivered with each desktop notification so the app
    /// can render a richer, actionable alert.
    enum AgentEventKind {
        case unknown
        case info
        case needsConfirmation
        case turnComplete
        case error

        init(_ c: ghostty_agent_event_kind_e) {
            switch c {
            case GHOSTTY_AGENT_EVENT_INFO: self = .info
            case GHOSTTY_AGENT_EVENT_NEEDS_CONFIRMATION: self = .needsConfirmation
            case GHOSTTY_AGENT_EVENT_TURN_COMPLETE: self = .turnComplete
            case GHOSTTY_AGENT_EVENT_ERROR: self = .error
            default: self = .unknown
            }
        }

        /// Whether this represents a recognized agent event as opposed to a
        /// plain notification we couldn't classify.
        var isAgentEvent: Bool {
            switch self {
            case .unknown, .info: return false
            default: return true
            }
        }

        /// A short symbol prefixed to the notification title.
        var symbol: String {
            switch self {
            case .needsConfirmation: return "🟠"
            case .turnComplete: return "🟢"
            case .error: return "🔴"
            case .info, .unknown: return ""
            }
        }

        /// A short human label for the event.
        var label: String {
            switch self {
            case .needsConfirmation: return "Needs your input"
            case .turnComplete: return "Done"
            case .error: return "Error"
            case .info, .unknown: return ""
            }
        }

        /// The notification category identifier to use (controls which quick
        /// actions are attached).
        var notificationCategory: String {
            switch self {
            case .needsConfirmation: return Ghostty.userNotificationCategoryConfirm
            default: return Ghostty.userNotificationCategory
            }
        }
    }

    /// Which agent produced an event. Mirrors `agent.Classifier.Agent`.
    enum AgentKind {
        case unknown
        case claude
        case codex
        case cursor
        case gemini
        case aider
        case trae
        case agy

        init(_ c: ghostty_agent_e) {
            switch c {
            case GHOSTTY_AGENT_CLAUDE: self = .claude
            case GHOSTTY_AGENT_CODEX: self = .codex
            case GHOSTTY_AGENT_CURSOR: self = .cursor
            case GHOSTTY_AGENT_GEMINI: self = .gemini
            case GHOSTTY_AGENT_AIDER: self = .aider
            case GHOSTTY_AGENT_TRAE: self = .trae
            case GHOSTTY_AGENT_AGY: self = .agy
            default: self = .unknown
            }
        }

        /// A human display name, or nil when unknown.
        var displayName: String? {
            id.flatMap { AgentCapabilityStore.agent(id: $0)?.displayName } ?? fallbackDisplayName
        }

        private var id: String? {
            switch self {
            case .claude: return "claude"
            case .codex: return "codex"
            case .cursor: return "cursor"
            case .gemini: return "gemini"
            case .aider: return "aider"
            case .trae: return "traecli"
            case .agy: return "agy"
            case .unknown: return nil
            }
        }

        private var fallbackDisplayName: String? {
            switch self {
            case .claude: return "Claude"
            case .codex: return "Codex"
            case .cursor: return "Cursor"
            case .gemini: return "Gemini"
            case .aider: return "Aider"
            case .trae: return "TraeCli"
            case .agy: return "Antigravity"
            case .unknown: return nil
            }
        }
    }
}

#if canImport(AppKit)
// MARK: Agent Attention

extension Ghostty {
    /// Tracks which surfaces have an unhandled agent event awaiting the user
    /// and reflects the total as a Dock tile badge. A surface is cleared as
    /// soon as it gains focus (see `SurfaceView.focusDidChange`), reusing the
    /// same focus-to-clear lifecycle as delivered notifications.
    @MainActor
    final class AgentAttentionCenter {
        static let shared = AgentAttentionCenter()

        /// Surfaces (by id) with a pending, unseen agent event.
        private var pending: Set<UUID> = []

        private init() {}

        /// Number of sessions currently awaiting the user.
        var count: Int { pending.count }

        /// True if the given surface currently has a pending, unseen agent event.
        /// Used by the vertical tab rail to show a per-tab attention dot.
        func contains(_ id: UUID) -> Bool {
            pending.contains(id)
        }

        func mark(_ id: UUID) {
            let (inserted, _) = pending.insert(id)
            if inserted { update() }
        }

        func clear(_ id: UUID) {
            if pending.remove(id) != nil { update() }
        }

        private func update() {
            NSApp.dockTile.badgeLabel = pending.isEmpty ? nil : String(pending.count)

            // Let observers (e.g. the vertical tab rail) refresh per-tab dots.
            NotificationCenter.default.post(
                name: .ghosttyAgentAttentionDidChange,
                object: nil)
        }
    }
}
#endif

// MARK: Build Info

extension Ghostty {
    struct Info {
        var mode: ghostty_build_mode_e
        var version: String
    }

    static var info: Info {
        let raw = ghostty_info()
        let version = NSString(
            bytes: raw.version,
            length: Int(raw.version_len),
            encoding: NSUTF8StringEncoding
        ) ?? "unknown"

        return Info(mode: raw.build_mode, version: String(version))
    }
}

// MARK: General Helpers

extension Ghostty {
    enum LaunchSource: String {
        case cli
        case app
        case zig_run
    }

    /// Returns the mechanism that launched the app. This is based on an env var so
    /// its up to the env var being set in the correct circumstance.
    static var launchSource: LaunchSource {
        guard let envValue = ProcessInfo.processInfo.environment["GHOSTTY_MAC_LAUNCH_SOURCE"] else {
            // We default to the CLI because the app bundle always sets the
            // source. If its unset we assume we're in a CLI environment.
            return .cli
        }

        // If the env var is set but its unknown then we default back to the app.
        return LaunchSource(rawValue: envValue) ?? .app
    }
}

// MARK: Swift Types for C Types

extension Ghostty {
    class AllocatedString {
        private let cString: ghostty_string_s

        init(_ c: ghostty_string_s) {
            self.cString = c
        }

        var string: String {
            guard let ptr = cString.ptr else { return "" }
            let data = Data(bytes: ptr, count: Int(cString.len))
            return String(data: data, encoding: .utf8) ?? ""
        }

        deinit {
            ghostty_string_free(cString)
        }
    }
}

extension Ghostty {
    enum SetFloatWIndow {
        case on
        case off
        case toggle

        static func from(_ c: ghostty_action_float_window_e) -> Self? {
            switch c {
            case GHOSTTY_FLOAT_WINDOW_ON:
                return .on

            case GHOSTTY_FLOAT_WINDOW_OFF:
                return .off

            case GHOSTTY_FLOAT_WINDOW_TOGGLE:
                return .toggle

            default:
                return nil
            }
        }
    }

    enum SetSecureInput {
        case on
        case off
        case toggle

        static func from(_ c: ghostty_action_secure_input_e) -> Self? {
            switch c {
            case GHOSTTY_SECURE_INPUT_ON:
                return .on

            case GHOSTTY_SECURE_INPUT_OFF:
                return .off

            case GHOSTTY_SECURE_INPUT_TOGGLE:
                return .toggle

            default:
                return nil
            }
        }
    }

    /// An enum that is used for the directions that a split focus event can change.
    enum SplitFocusDirection {
        case previous, next, up, down, left, right

        /// Initialize from a Ghostty API enum.
        static func from(direction: ghostty_action_goto_split_e) -> Self? {
            switch direction {
            case GHOSTTY_GOTO_SPLIT_PREVIOUS:
                return .previous

            case GHOSTTY_GOTO_SPLIT_NEXT:
                return .next

            case GHOSTTY_GOTO_SPLIT_UP:
                return .up

            case GHOSTTY_GOTO_SPLIT_DOWN:
                return .down

            case GHOSTTY_GOTO_SPLIT_LEFT:
                return .left

            case GHOSTTY_GOTO_SPLIT_RIGHT:
                return .right

            default:
                return nil
            }
        }

        func toNative() -> ghostty_action_goto_split_e {
            switch self {
            case .previous:
                return GHOSTTY_GOTO_SPLIT_PREVIOUS

            case .next:
                return GHOSTTY_GOTO_SPLIT_NEXT

            case .up:
                return GHOSTTY_GOTO_SPLIT_UP

            case .down:
                return GHOSTTY_GOTO_SPLIT_DOWN

            case .left:
                return GHOSTTY_GOTO_SPLIT_LEFT

            case .right:
                return GHOSTTY_GOTO_SPLIT_RIGHT
            }
        }
    }

    /// Enum used for resizing splits. This is the direction the split divider will move.
    enum SplitResizeDirection {
        case up, down, left, right

        static func from(direction: ghostty_action_resize_split_direction_e) -> Self? {
            switch direction {
            case GHOSTTY_RESIZE_SPLIT_UP:
                return .up
            case GHOSTTY_RESIZE_SPLIT_DOWN:
                return .down
            case GHOSTTY_RESIZE_SPLIT_LEFT:
                return .left
            case GHOSTTY_RESIZE_SPLIT_RIGHT:
                return .right
            default:
                return nil
            }
        }

        func toNative() -> ghostty_action_resize_split_direction_e {
            switch self {
            case .up:
                return GHOSTTY_RESIZE_SPLIT_UP
            case .down:
                return GHOSTTY_RESIZE_SPLIT_DOWN
            case .left:
                return GHOSTTY_RESIZE_SPLIT_LEFT
            case .right:
                return GHOSTTY_RESIZE_SPLIT_RIGHT
            }
        }
    }
}

// MARK: SplitFocusDirection Extensions

extension Ghostty.SplitFocusDirection {
    /// Convert to a SplitTree.FocusDirection for the given ViewType.
    func toSplitTreeFocusDirection<ViewType>() -> SplitTree<ViewType>.FocusDirection {
        switch self {
        case .previous:
            return .previous

        case .next:
            return .next

        case .up:
            return .spatial(.up)

        case .down:
            return .spatial(.down)

        case .left:
            return .spatial(.left)

        case .right:
            return .spatial(.right)
        }
    }
}

extension Ghostty {
    /// One representation of clipboard contents. The data is binary-safe;
    /// textual consumers use `string`.
    struct ClipboardContent {
        let mime: String
        let data: Data

        /// The data as text, if it is valid UTF-8.
        var string: String? { String(data: data, encoding: .utf8) }

        static func from(content: ghostty_clipboard_content_s) -> ClipboardContent? {
            guard let mimePtr = content.mime,
                  let dataPtr = content.data else {
                return nil
            }

            let data: Data = if content.len > 0 {
                Data(bytes: dataPtr, count: content.len)
            } else {
                Data()
            }

            return ClipboardContent(
                mime: String(cString: mimePtr),
                data: data
            )
        }
    }

    /// Enum for the macos-window-buttons config option
    enum MacOSWindowButtons: String {
        case visible
        case hidden
    }

    /// Enum for the macos-titlebar-proxy-icon config option
    enum MacOSTitlebarProxyIcon: String {
        case visible
        case hidden
    }

    /// Enum for auto-update-channel config option
    enum AutoUpdateChannel: String {
        case tip
        case stable
    }
}

// MARK: Surface Notification

extension Notification.Name {
    /// Request a Sparkle update check via Adeck's UpdateController.
    /// Posted by overlays (e.g. AdeckHUD About) that must not own their own updater.
    static let checkForUpdates = Notification.Name("dev.adeck.mac.checkForUpdates")

    /// Request an explicit one-click upgrade from Adeck Standalone to Adeck Official (Cloud).
    static let upgradeToOfficialEdition = Notification.Name("dev.adeck.mac.upgradeToOfficialEdition")

    /// Configuration change. If the object is nil then it is app-wide. Otherwise its surface-specific.
    static let ghosttyConfigDidChange = Notification.Name("dev.adeck.mac.configDidChange")
    static let GhosttyConfigChangeKey = ghosttyConfigDidChange.rawValue

    /// Color change. Object is the surface changing.
    static let ghosttyColorDidChange = Notification.Name("dev.adeck.mac.ghosttyColorDidChange")
    static let GhosttyColorChangeKey = ghosttyColorDidChange.rawValue

    /// Goto tab. Has tab index in the userinfo.
    static let ghosttyMoveTab = Notification.Name("dev.adeck.mac.moveTab")
    static let GhosttyMoveTabKey = ghosttyMoveTab.rawValue

    /// Close tab
    static let ghosttyCloseTab = Notification.Name("dev.adeck.mac.closeTab")

    /// Close other tabs
    static let ghosttyCloseOtherTabs = Notification.Name("dev.adeck.mac.closeOtherTabs")

    /// Close tabs to the right of the focused tab
    static let ghosttyCloseTabsOnTheRight = Notification.Name("dev.adeck.mac.closeTabsOnTheRight")

    /// Close window
    static let ghosttyCloseWindow = Notification.Name("dev.adeck.mac.closeWindow")

    /// Resize the window to a default size.
    static let ghosttyResetWindowSize = Notification.Name("dev.adeck.mac.resetWindowSize")

    /// Ring the bell
    static let ghosttyBellDidRing = Notification.Name("dev.adeck.mac.ghosttyBellDidRing")

    /// A shell command finished. Object is the surface view. Used to refresh
    /// the history sidebar.
    static let ghosttyCommandDidFinish = Notification.Name("dev.adeck.mac.ghosttyCommandDidFinish")

    /// The core event loop received an edge-triggered remote terminal update.
    /// RemoteAccessController coalesces these wakeups and reads only attached
    /// surfaces with pending dirty state.
    static let ghosttyRemoteContentDidChange = Notification.Name("dev.adeck.mac.remoteContentDidChange")

    /// The active selection changed
    static let ghosttySelectionDidChange = Notification.Name("dev.adeck.mac.ghosttySelectionDidChange")

    /// Readonly mode changed
    static let ghosttyDidChangeReadonly = Notification.Name("dev.adeck.mac.didChangeReadonly")
    static let ReadonlyKey = ghosttyDidChangeReadonly.rawValue + ".readonly"
    static let ghosttyCommandPaletteDidToggle = Notification.Name("dev.adeck.mac.commandPaletteDidToggle")

    /// Toggle maximize of current window
    static let ghosttyMaximizeDidToggle = Notification.Name("dev.adeck.mac.maximizeDidToggle")

    /// Notification sent when scrollbar updates
    static let ghosttyDidUpdateScrollbar = Notification.Name("dev.adeck.mac.didUpdateScrollbar")
    static let ScrollbarKey = ghosttyDidUpdateScrollbar.rawValue + ".scrollbar"

    /// Focus the search field
    static let ghosttySearchFocus = Notification.Name("dev.adeck.mac.searchFocus")

    /// The set of native window tabs (membership, order, or selection) changed.
    /// Posted from `TerminalController.relabelTabs()`, which is the canonical
    /// chokepoint for tab add/remove/reorder and key-window changes. The
    /// vertical tab rail observes this to refresh its tab list.
    static let ghosttyTabsDidChange = Notification.Name("dev.adeck.mac.tabsDidChange")

    /// A surface's pending agent-attention state changed. Posted from
    /// `Ghostty.AgentAttentionCenter`. The vertical tab rail observes this to
    /// refresh per-tab attention dots.
    static let ghosttyAgentAttentionDidChange = Notification.Name("dev.adeck.mac.agentAttentionDidChange")

    /// A terminal surface was torn down for good (its `SurfaceView` deallocated:
    /// split / tab / window close, not a move between windows which reuses the
    /// view). `userInfo[SurfaceIDKey]` carries the surface UUID string (matching
    /// `ADECK_SURFACE_ID`). The AppDelegate observes this to drop any agent
    /// session bound to the surface from the Agent Status panel.
    static let ghosttySurfaceDidDealloc = Notification.Name("dev.adeck.mac.surfaceDidDealloc")

    /// userInfo key carrying the surface UUID string for `ghosttySurfaceDidDealloc`
    /// and `ghosttySurfaceWorkingDirectory`.
    static let SurfaceIDKey = "dev.adeck.mac.surfaceID"

    /// The terminal pane's working directory changed (OSC 7 / pwd action).
    /// `userInfo[SurfaceIDKey]` is the surface UUID; `userInfo[SurfaceWorkingDirectoryKey]`
    /// is the new path. AdeckHUD prefers this over an agent process cwd.
    static let ghosttySurfaceWorkingDirectory = Notification.Name("dev.adeck.mac.surfaceWorkingDirectory")

    /// userInfo key carrying the pwd path for `ghosttySurfaceWorkingDirectory`.
    static let SurfaceWorkingDirectoryKey = "dev.adeck.mac.surfaceWorkingDirectory"

    /// A remote SSH surface reported its working directory via OSC 7 (`file://<remote-host><path>` or `ssh://`).
    static let ghosttySurfaceRemoteWorkingDirectory = Notification.Name("dev.adeck.mac.surfaceRemoteWorkingDirectory")
    static let SurfaceRemoteHostKey = "dev.adeck.mac.surfaceRemoteHost"
    static let SurfaceRemoteWorkingDirectoryKey = "dev.adeck.mac.surfaceRemoteWorkingDirectory"

    /// A terminal surface gained focus (became first responder). The sending
    /// object is the `SurfaceView` that gained focus. Posted from
    /// `SurfaceView.focusDidChange` — the one focus signal that fires reliably
    /// for *every* focus path (mouse click, programmatic `moveFocus`, split
    /// creation, focus-follows-mouse, keyboard split navigation). SwiftUI's
    /// `@FocusedValue` does NOT reliably update for the first-responder-driven
    /// paths, so surfaces that need to track split focus (e.g. the right
    /// sidebar) observe this instead of relying on `@FocusedValue` alone.
    static let ghosttySurfaceDidBecomeFocused = Notification.Name("dev.adeck.mac.surfaceDidBecomeFocused")
}

// NOTE: I am moving all of these to Notification.Name extensions over time. This
// namespace was the old namespace.
extension Ghostty.Notification {
    /// Used to pass a configuration along when creating a new tab/window/split.
    static let NewSurfaceConfigKey = "dev.adeck.mac.newSurfaceConfig"

    /// Posted when a new split is requested. The sending object will be the surface that had focus. The
    /// userdata has one key "direction" with the direction to split to.
    static let ghosttyNewSplit = Notification.Name("dev.adeck.mac.newSplit")

    /// Close the calling surface.
    static let ghosttyCloseSurface = Notification.Name("dev.adeck.mac.closeSurface")

    /// Focus previous/next split. Has a SplitFocusDirection in the userinfo.
    static let ghosttyFocusSplit = Notification.Name("dev.adeck.mac.focusSplit")
    static let SplitDirectionKey = ghosttyFocusSplit.rawValue

    /// Goto tab. Has tab index in the userinfo.
    static let ghosttyGotoTab = Notification.Name("dev.adeck.mac.gotoTab")
    static let GotoTabKey = ghosttyGotoTab.rawValue

    /// New tab. Has base surface config requested in userinfo.
    static let ghosttyNewTab = Notification.Name("dev.adeck.mac.newTab")

    /// New window. Has base surface config requested in userinfo.
    static let ghosttyNewWindow = Notification.Name("dev.adeck.mac.newWindow")

    /// Present terminal. Bring the surface's window to focus without activating the app.
    static let ghosttyPresentTerminal = Notification.Name("dev.adeck.mac.presentTerminal")

    /// Toggle fullscreen of current window
    static let ghosttyToggleFullscreen = Notification.Name("dev.adeck.mac.toggleFullscreen")
    static let FullscreenModeKey = ghosttyToggleFullscreen.rawValue

    /// Notification sent to toggle split maximize/unmaximize.
    static let didToggleSplitZoom = Notification.Name("dev.adeck.mac.didToggleSplitZoom")

    /// Notification
    static let didReceiveInitialWindowFrame = Notification.Name("dev.adeck.mac.didReceiveInitialWindowFrame")
    static let FrameKey = "dev.adeck.mac.frame"

    /// Notification to render the inspector for a surface
    static let inspectorNeedsDisplay = Notification.Name("dev.adeck.mac.inspectorNeedsDisplay")

    /// Notification to show/hide the inspector
    static let didControlInspector = Notification.Name("dev.adeck.mac.didControlInspector")

    /// Notification sent to the active split view to resize the split.
    static let didResizeSplit = Notification.Name("dev.adeck.mac.didResizeSplit")
    static let ResizeSplitDirectionKey = didResizeSplit.rawValue + ".direction"
    static let ResizeSplitAmountKey = didResizeSplit.rawValue + ".amount"

    /// Notification sent to the split root to equalize split sizes
    static let didEqualizeSplits = Notification.Name("dev.adeck.mac.didEqualizeSplits")

    /// Notification that renderer health changed
    static let didUpdateRendererHealth = Notification.Name("dev.adeck.mac.didUpdateRendererHealth")

    /// Notifications related to key sequences
    static let didContinueKeySequence = Notification.Name("dev.adeck.mac.didContinueKeySequence")
    static let didEndKeySequence = Notification.Name("dev.adeck.mac.didEndKeySequence")
    static let KeySequenceKey = didContinueKeySequence.rawValue + ".key"

    /// Notifications related to key tables
    static let didChangeKeyTable = Notification.Name("dev.adeck.mac.didChangeKeyTable")
    static let KeyTableKey = didChangeKeyTable.rawValue + ".action"
}

// Make the input enum hashable.
extension ghostty_input_key_e: @retroactive Hashable {}
