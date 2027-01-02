import AppKit
import OSLog
import ServiceManagement
import AdeckCore

enum AppVersion {
    /// Update this each release. Used as fallback when Info.plist is unavailable (debug builds).
    static let fallback = "0.1.4"

    static var current: String {
        AppBuildInfo.current.shortVersion ?? fallback
    }

    static var build: String? {
        AppBuildInfo.current.build
    }

    static var commit: String? {
        AppBuildInfo.current.commit
    }

    static var shortCommit: String? {
        AppBuildInfo.current.shortCommit
    }

    static var edition: AppBuildEdition {
        CloudExtensionBootstrap.buildEdition
    }

    static var displayWithMetadata: String {
        AppBuildInfo.current.displayVersion(fallback: fallback, edition: edition)
    }

    static var diagnosticSummary: String {
        AppBuildInfo.current.diagnosticSummary(
            fallbackVersion: fallback,
            includeFullCommit: true,
            edition: edition
        )
    }
}

enum NotchHeightMode: String, CaseIterable {
    case matchNotch = "matchNotch"
    case matchMenuBar = "matchMenuBar"
    case custom = "custom"
}

enum SettingsKey {
    // Language
    static let appLanguage = "appLanguage"                 // "en" | "zh-Hans"

    // General - System
    static let launchAtLogin = "launchAtLogin"
    static let displayChoice = "displayChoice"             // "auto", "builtin", "main"
    static let allowHorizontalDrag = "allowHorizontalDrag"
    static let panelHorizontalOffset = "panelHorizontalOffset"

    // General - Behavior
    static let hideInFullscreen = "hideInFullscreen"
    static let hideWhenNoSession = "hideWhenNoSession"
    static let smartSuppress = "smartSuppress"
    static let collapseOnMouseLeave = "collapseOnMouseLeave"
    static let autoCollapseAfterSessionJump = "autoCollapseAfterSessionJump"
    static let autoExpandOnCompletion = "autoExpandOnCompletion"
    static let statusBarShowTerminal = "statusBarShowTerminal"
    static let statusBarShowBot = "statusBarShowBot"
    static let statusBarNotifyTerminal = "statusBarNotifyTerminal"
    static let statusBarNotifyBot = "statusBarNotifyBot"
    static let pluginSessionMode = "pluginSessionMode"  // "separate" | "merge" | "hide"
    static let hapticOnHover = "hapticOnHover"
    static let hapticIntensity = "hapticIntensity"      // 1=light, 2=medium, 3=strong
    static let sessionTimeout = "sessionTimeout"
    static let agentHibernationEnabled = "agentHibernationEnabled"
    static let agentHibernationIdleMinutes = "agentHibernationIdleMinutes"

    // Display
    static let maxPanelHeight = "maxPanelHeight"
    static let maxVisibleSessions = "maxVisibleSessions"
    static let contentFontSize = "contentFontSize"
    static let aiMessageLines = "aiMessageLines"
    static let showAgentDetails = "showAgentDetails"
    static let notchHeightMode = "notchHeightMode"
    static let customNotchHeight = "customNotchHeight"

    // Sound
    static let soundEnabled = "soundEnabled"
    static let soundVolume = "soundVolume"
    static let soundSessionStart = "soundSessionStart"
    static let soundTaskComplete = "soundTaskComplete"
    static let soundTaskError = "soundTaskError"
    static let soundApprovalNeeded = "soundApprovalNeeded"
    static let soundPromptSubmit = "soundPromptSubmit"
    static let soundBoot = "soundBoot"

    // Shortcuts (per-action: shortcut_{action}_enabled, shortcut_{action}_keyCode, shortcut_{action}_modifiers)
    static func shortcutEnabled(_ action: String) -> String { "shortcut_\(action)_enabled" }
    static func shortcutKeyCode(_ action: String) -> String { "shortcut_\(action)_keyCode" }
    static func shortcutModifiers(_ action: String) -> String { "shortcut_\(action)_modifiers" }

    // Custom sound paths (keyed by sound name, e.g. "soundCustomPath_8bit_start")
    static func soundCustomPath(_ soundName: String) -> String { "soundCustomPath_\(soundName)" }

    // Session rotation
    static let rotationInterval = "rotationInterval"

    // Advanced
    static let maxToolHistory = "maxToolHistory"

    // Mascot
    static let mascotSpeed = "mascotSpeed"

    // Session grouping
    static let sessionGroupingMode = "sessionGroupingMode"

    // Tool status display
    static let showToolStatus = "showToolStatus"              // true = detailed, false = simple

    // Island collapsed width scale (percentage: 50–150, default 100)
    static let collapsedWidthScale = "collapsedWidthScale"

    // Default mascot source when no sessions exist (falls back to this instead of always "claude")
    static let defaultSource = "defaultSource"

    // Auto-approve tools (comma-separated tool names)
    static let autoApproveTools = "autoApproveTools"

    // Handle CLI permission/question prompts inside Agent Status instead of the terminal.
    static let handleApprovalsInAgentStatus = "handleApprovalsInAgentStatus"

    // Hook cwd exclusion (comma-separated substrings; cwd containing any drops the event)
    static let excludedHookCwdSubstrings = "excludedHookCwdSubstrings"

    // Webhook forwarding: POST hook events to an external URL
    static let webhookEnabled = "webhookEnabled"
    static let webhookURL = "webhookURL"
    static let webhookEventFilter = "webhookEventFilter"  // comma-separated allow-list; empty = forward all
    static let weChatChannelEnabled = "Channel.wechat.enabled"
    static let weChatChannelOnline = "Channel.wechat.online"
    static let channelInteractiveOnline = "Channel.interactive.online"
    static let channelRoutedHookSessions = "Channel.router.hookSessions"
}

enum LaunchAtLoginStatus: Equatable {
    case disabled
    case enabled
    case requiresApproval
    case unavailable

    var isOn: Bool {
        switch self {
        case .enabled, .requiresApproval: true
        case .disabled, .unavailable: false
        }
    }
}

enum LaunchAtLoginUpdateResult {
    case updated(LaunchAtLoginStatus)
    case requiresApproval
    case failed(Error)
}

public enum AgentHistorySettings {
    public static let filterEmptySessionsKey = "AgentHistory.filterEmptySessions"
    public static let filterEmptySessionsDefault = true
}

public enum VisualAgentSettings {
    public static let streamingOutputEnabledKey = "VisualAgent.streamingOutputEnabled"
    public static let streamingOutputEnabledDefault = false
}

public enum FilePreviewCategory: String, CaseIterable, Sendable {
    case markdown
    case document
    case html
    case image
    case svg
    case audio
    case code
}

public struct FilePreviewFormatGroup: Identifiable, Sendable {
    public let category: FilePreviewCategory
    public let formats: [String]

    public var id: FilePreviewCategory { category }
}

public enum FilePreviewSettings {
    public static let markdownKey = "FilePreview.markdownEnabled"
    public static let documentKey = "FilePreview.documentEnabled"
    public static let htmlKey = "FilePreview.htmlEnabled"
    public static let imageKey = "FilePreview.imageEnabled"
    public static let svgKey = "FilePreview.svgEnabled"
    public static let audioKey = "FilePreview.audioEnabled"
    public static let codeKey = "FilePreview.codeEnabled"
    public static let defaultEnabled = true
    public static let otherTextIdentifier = "_other_text"

    public static let markdownExtensions = [
        "md", "markdown", "mdown", "mkd", "mkdn", "mdwn", "mdx", "qmd", "rmd",
    ]
    public static let documentExtensions = [
        "pdf", "docx", "docm", "dotx", "dotm", "epub", "xlsx", "xlsm",
    ]
    public static let htmlExtensions = [
        "html", "htm", "xhtml",
    ]
    public static let imageExtensions = [
        "png", "jpg", "jpeg", "gif", "bmp", "tiff", "tif", "heic", "heif", "webp", "ico", "icns",
    ]
    public static let audioExtensions = [
        "mp3", "m4a", "wav", "aac", "flac", "aiff", "aif", "caf", "m4b", "m4r", "mp2", "opus",
    ]
    public static let codeExtensions = [
        "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "hxx", "m", "mm",
        "swift", "zig", "rs", "go", "java", "kt", "kts", "scala", "cs", "objc", "d", "nim", "v", "odin",
        "py", "pyi", "rb", "php", "pl", "pm", "lua", "tcl", "r", "jl", "sh", "bash", "zsh", "fish",
        "ps1", "bat", "cmd", "js", "jsx", "mjs", "cjs", "ts", "tsx", "css",
        "scss", "sass", "less", "vue", "svelte", "astro", "json", "jsonc", "json5", "yaml", "yml", "toml",
        "ini", "cfg", "conf", "config", "properties", "env", "xml", "plist", "csv", "tsv", "gradle", "sql",
        "graphql", "gql", "proto", "make", "mk", "cmake", "dockerfile", "gitignore", "gitattributes",
        "editorconfig", "lock", "txt", "text", "log", "diff", "patch", "asm", "s", "vim", "el", "clj",
        "cljs", "ex", "exs", "erl", "hrl", "hs", "elm", "dart", "f", "f90", "for", "tex", "bib", "rst", "adoc",
    ]

    public static let formatGroups = [
        FilePreviewFormatGroup(category: .markdown, formats: markdownExtensions),
        FilePreviewFormatGroup(category: .document, formats: documentExtensions),
        FilePreviewFormatGroup(category: .html, formats: htmlExtensions),
        FilePreviewFormatGroup(category: .image, formats: imageExtensions),
        FilePreviewFormatGroup(category: .svg, formats: ["svg"]),
        FilePreviewFormatGroup(category: .audio, formats: audioExtensions),
        FilePreviewFormatGroup(category: .code, formats: codeExtensions + [otherTextIdentifier]),
    ]

    public static var allFormats: [String] { formatGroups.flatMap(\.formats) }

    public static func key(for category: FilePreviewCategory) -> String {
        switch category {
        case .markdown: markdownKey
        case .document: documentKey
        case .html: htmlKey
        case .image: imageKey
        case .svg: svgKey
        case .audio: audioKey
        case .code: codeKey
        }
    }

    public static func isEnabled(
        _ category: FilePreviewCategory,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let key = key(for: category)
        guard defaults.object(forKey: key) != nil else { return defaultEnabled }
        return defaults.bool(forKey: key)
    }

    public static func setEnabled(
        _ enabled: Bool,
        for category: FilePreviewCategory,
        defaults: UserDefaults = .standard
    ) {
        defaults.set(enabled, forKey: key(for: category))
        defaults.synchronize()
    }

    public static func key(forFormat format: String) -> String {
        "FilePreview.format.\(normalized(format)).enabled"
    }

    public static func isEnabled(
        format: String,
        category: FilePreviewCategory,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let formatKey = key(forFormat: format)
        if defaults.object(forKey: formatKey) != nil {
            return defaults.bool(forKey: formatKey)
        }
        return isEnabled(category, defaults: defaults)
    }

    public static func setEnabled(
        _ enabled: Bool,
        forFormat format: String,
        defaults: UserDefaults = .standard
    ) {
        defaults.set(enabled, forKey: key(forFormat: format))
        defaults.synchronize()
    }

    public static func reset(defaults: UserDefaults = .standard) {
        for format in allFormats {
            defaults.removeObject(forKey: key(forFormat: format))
        }
        for category in FilePreviewCategory.allCases {
            defaults.removeObject(forKey: key(for: category))
        }
        defaults.synchronize()
    }

    private static func normalized(_ format: String) -> String {
        format.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }
}

public enum TerminalRenderingSettings {
    public static let backgroundOnlyWhenInactiveKey =
        "TerminalRendering.backgroundOnlyWhenInactive"
    public static let backgroundOnlyWhenInactiveDefault = true
    public static let didChangeNotification = Notification.Name(
        "TerminalRendering.backgroundOnlyWhenInactiveDidChange"
    )
}

/// Controls whether auxiliary popup views (File Preview, Git Diff/Log/Conflicts,
/// Agent Session Detail/History, Token Usage) open as tabs inside the current
/// terminal window's top tab bar and support unified `Cmd+[` / `Cmd+]` navigation
/// across splits and tabs. Defaults to `false` so users opt in explicitly.
public enum EmbeddedToolTabsSettings {
    public static let enabledKey = "Terminal.openToolPanelsInTabs"
    public static let defaultEnabled = false
    public static let didChangeNotification = Notification.Name(
        "Terminal.openToolPanelsInTabsDidChange"
    )

    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: enabledKey) != nil else {
            return defaultEnabled
        }
        return defaults.bool(forKey: enabledKey)
    }

    public static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
        NotificationCenter.default.post(name: didChangeNotification, object: defaults)
    }
}

/// Determines which tab becomes active after closing the currently active tab.
public enum TabCloseReturnOrder: String, CaseIterable, Sendable, Equatable {
    /// Return to the most recently visited remaining tab (MRU order).
    case lastVisited = "last_visited"
    /// Activate the adjacent tab in visual/natural tab bar order.
    case natural = "natural"
}

/// User preference controlling tab activation order when closing the active tab.
/// Applies consistently to both embedded top tool tabs and native terminal tabs.
public enum TabNavigationSettings {
    public static let closeReturnOrderKey = "Terminal.tabCloseReturnOrder"
    public static let defaultCloseReturnOrder: TabCloseReturnOrder = .lastVisited
    public static let didChangeNotification = Notification.Name(
        "Terminal.tabCloseReturnOrderDidChange"
    )

    public static func closeReturnOrder(defaults: UserDefaults = .standard) -> TabCloseReturnOrder {
        guard let raw = defaults.string(forKey: closeReturnOrderKey),
              let order = TabCloseReturnOrder(rawValue: raw) else {
            return defaultCloseReturnOrder
        }
        return order
    }

    public static func setCloseReturnOrder(
        _ order: TabCloseReturnOrder,
        defaults: UserDefaults = .standard
    ) {
        defaults.set(order.rawValue, forKey: closeReturnOrderKey)
        NotificationCenter.default.post(name: didChangeNotification, object: defaults)
    }
}

/// User preferences controlling the left sidebar's tree guide appearance across
/// both the Bots roster and the grouped Projects tab list.
public enum SidebarAppearanceSettings {
    public static let treeGuideWidthKey = "Sidebar.treeGuideLineWidth"
    public static let minTreeGuideWidth: Double = 0.0
    public static let maxTreeGuideWidth: Double = 4.0
    public static let treeGuideWidthStep: Double = 0.5
    public static let defaultTreeGuideWidth: Double = 1.5
    public static let didChangeNotification = Notification.Name(
        "Sidebar.treeGuideLineWidthDidChange"
    )

    /// Clamps and snaps to 0.5pt Retina grid increments (`0, 0.5, 1, ..., 4`).
    public static func normalizedTreeGuideWidth(_ value: Double) -> Double {
        let clamped = min(max(value, minTreeGuideWidth), maxTreeGuideWidth)
        let steps = (clamped / treeGuideWidthStep).rounded()
        return min(max(steps * treeGuideWidthStep, minTreeGuideWidth), maxTreeGuideWidth)
    }

    public static func treeGuideWidth(defaults: UserDefaults = .standard) -> Double {
        guard let stored = defaults.object(forKey: treeGuideWidthKey) as? NSNumber else {
            return defaultTreeGuideWidth
        }
        return normalizedTreeGuideWidth(stored.doubleValue)
    }

    public static func setTreeGuideWidth(
        _ width: Double,
        defaults: UserDefaults = .standard
    ) {
        let normalized = normalizedTreeGuideWidth(width)
        defaults.set(normalized, forKey: treeGuideWidthKey)
        NotificationCenter.default.post(name: didChangeNotification, object: defaults)
    }
}

/// Opt-in gate for in-progress experimental features (AdeckDaemon, Personal AI Vault,
/// and Split-Pane Visual Agent). All default to `false` until stabilized so regular
/// users see a clean, predictable workspace.
@MainActor
public final class ExperimentalFeaturesSettings: ObservableObject {
    public static let shared = ExperimentalFeaturesSettings()

    nonisolated public static let adeckDaemonEnabledKey = "ExperimentalFeatures.adeckDaemonEnabled"
    nonisolated public static let personalAIVaultEnabledKey = "ExperimentalFeatures.personalAIVaultEnabled"
    nonisolated public static let splitPaneVisualAgentEnabledKey = "ExperimentalFeatures.splitPaneVisualAgentEnabled"
    nonisolated public static let agentSideChatEnabledKey = "ExperimentalFeatures.agentSideChatEnabled"
    nonisolated public static let didChangeNotification = Notification.Name("ExperimentalFeatures.didChange")

    private let defaults: UserDefaults

    @Published public var adeckDaemonEnabled: Bool {
        didSet {
            guard adeckDaemonEnabled != oldValue else { return }
            defaults.set(adeckDaemonEnabled, forKey: Self.adeckDaemonEnabledKey)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    @Published public var personalAIVaultEnabled: Bool {
        didSet {
            guard personalAIVaultEnabled != oldValue else { return }
            defaults.set(personalAIVaultEnabled, forKey: Self.personalAIVaultEnabledKey)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    @Published public var splitPaneVisualAgentEnabled: Bool {
        didSet {
            guard splitPaneVisualAgentEnabled != oldValue else { return }
            defaults.set(splitPaneVisualAgentEnabled, forKey: Self.splitPaneVisualAgentEnabledKey)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    @Published public var agentSideChatEnabled: Bool {
        didSet {
            guard agentSideChatEnabled != oldValue else { return }
            defaults.set(agentSideChatEnabled, forKey: Self.agentSideChatEnabledKey)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.adeckDaemonEnabled = Self.isAdeckDaemonEnabled(defaults: defaults)
        self.personalAIVaultEnabled = Self.isPersonalAIVaultEnabled(defaults: defaults)
        self.splitPaneVisualAgentEnabled = Self.isSplitPaneVisualAgentEnabled(defaults: defaults)
        self.agentSideChatEnabled = Self.isAgentSideChatEnabled(defaults: defaults)
    }

    nonisolated public static func isAdeckDaemonEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: adeckDaemonEnabledKey) != nil else { return false }
        return defaults.bool(forKey: adeckDaemonEnabledKey)
    }

    nonisolated public static func isPersonalAIVaultEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: personalAIVaultEnabledKey) != nil else { return false }
        return defaults.bool(forKey: personalAIVaultEnabledKey)
    }

    nonisolated public static func isSplitPaneVisualAgentEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: splitPaneVisualAgentEnabledKey) != nil else { return false }
        return defaults.bool(forKey: splitPaneVisualAgentEnabledKey)
    }

    nonisolated public static func isAgentSideChatEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: agentSideChatEnabledKey) != nil else { return false }
        return defaults.bool(forKey: agentSideChatEnabledKey)
    }
}

/// Canonical opt-in gate for Agent Hooks, Agent Status monitoring, and Agent
/// Session History. Defaults to `false` until the user explicitly enables Hooks
/// via startup onboarding, Settings, or any gated Agent Status / History view.
@MainActor
public final class AgentHooksSettings: ObservableObject {
    public static let shared = AgentHooksSettings()

    nonisolated public static let enabledKey = "AgentHooks.enabled"
    nonisolated public static let onboardingCompletedKey = "AgentHooks.onboardingCompleted"
    nonisolated public static let didChangeNotification = Notification.Name("AgentHooks.didChange")

    private let defaults: UserDefaults

    @Published public var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.enabledKey)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    @Published public var hasCompletedOnboarding: Bool {
        didSet {
            guard hasCompletedOnboarding != oldValue else { return }
            defaults.set(hasCompletedOnboarding, forKey: Self.onboardingCompletedKey)
        }
    }

    @Published public internal(set) var isApplying: Bool = false
    @Published public internal(set) var lastError: String?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isEnabled = Self.isEnabled(defaults: defaults)
        self.hasCompletedOnboarding = Self.hasCompletedOnboarding(defaults: defaults)
    }

    nonisolated public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: enabledKey) != nil else { return false }
        return defaults.bool(forKey: enabledKey)
    }

    nonisolated public static func hasCompletedOnboarding(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: onboardingCompletedKey) != nil else { return false }
        return defaults.bool(forKey: onboardingCompletedKey)
    }

    nonisolated public static func shouldPresentOnboardingOnLaunch(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil { return false }
        if environment["ADECK_SKIP_HOOK_ONBOARDING"] == "1" { return false }
        return !isEnabled(defaults: defaults) && !hasCompletedOnboarding(defaults: defaults)
    }

    public func markOnboardingCompleted() {
        hasCompletedOnboarding = true
    }
}

/// Canonical settings gate for the cross-platform floating guidance bubble
/// system (`adeck-protocol::floating_bubble`). Defaults to `true`.
@MainActor
public final class FloatingBubbleSettings: ObservableObject {
    public static let shared = FloatingBubbleSettings()

    nonisolated public static let enabledKey = "FloatingBubbles.enabled"
    nonisolated public static let stateJSONKey = "FloatingBubbles.stateJSON"
    nonisolated public static let didChangeNotification = Notification.Name("FloatingBubbles.didChange")
    nonisolated public static let resetRequestedNotification = Notification.Name("FloatingBubbles.resetRequested")
    nonisolated public static let replayRequestedNotification = Notification.Name("FloatingBubbles.replayRequested")

    private let defaults: UserDefaults

    @Published public var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Self.enabledKey)
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isEnabled = Self.isEnabled(defaults: defaults)
    }

    nonisolated public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: enabledKey) != nil else { return true }
        return defaults.bool(forKey: enabledKey)
    }

    nonisolated public static func setEnabled(
        _ enabled: Bool,
        defaults: UserDefaults = .standard
    ) {
        defaults.set(enabled, forKey: enabledKey)
        if defaults === UserDefaults.standard {
            Task { @MainActor in
                if FloatingBubbleSettings.shared.isEnabled != enabled {
                    FloatingBubbleSettings.shared.isEnabled = enabled
                } else {
                    NotificationCenter.default.post(name: didChangeNotification, object: nil)
                }
            }
        }
    }

    /// Returns true when automatic floating bubbles should run in this process.
    /// Unit test hosts and explicit opt-out environments suppress automatic bubbles
    /// unless `ADECK_FORCE_ONBOARDING_BUBBLES=1` is set.
    nonisolated public static func shouldRunAutomatically(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if environment["ADECK_FORCE_ONBOARDING_BUBBLES"] == "1" {
            return isEnabled(defaults: defaults)
        }
        if environment["XCTestConfigurationFilePath"] != nil { return false }
        if environment["ADECK_SKIP_ONBOARDING_BUBBLES"] == "1" { return false }
        if environment["ADECK_SKIP_HOOK_ONBOARDING"] == "1" { return false }
        return isEnabled(defaults: defaults)
    }

    public func requestReset(replayImmediately: Bool = false) {
        if !isEnabled {
            isEnabled = true
        }
        NotificationCenter.default.post(
            name: replayImmediately ? Self.replayRequestedNotification : Self.resetRequestedNotification,
            object: self
        )
    }
}

/// Computes unified linear navigation across tabs in a tab group and split panes
/// inside each terminal tab so `Cmd+[` and `Cmd+]` cycle through every split in
/// order before advancing to the adjacent tab (wrapping around the tab group).
public enum TerminalTabSplitOrder<TabID: Equatable, SplitID: Equatable> {
    public enum Direction: Equatable {
        case previous
        case next
    }

    public enum Slot: Equatable {
        case tab(TabID)
        case split(TabID, SplitID)

        public var tabID: TabID {
            switch self {
            case .tab(let id), .split(let id, _):
                return id
            }
        }

        public var splitID: SplitID? {
            switch self {
            case .tab:
                return nil
            case .split(_, let splitID):
                return splitID
            }
        }
    }

    public struct Entry: Equatable {
        public let tabID: TabID
        public let splits: [SplitID]

        public init(tabID: TabID, splits: [SplitID]) {
            self.tabID = tabID
            self.splits = splits
        }
    }

    public static func flattenedSlots(from entries: [Entry]) -> [Slot] {
        var result: [Slot] = []
        result.reserveCapacity(entries.reduce(0) { $0 + max(1, $1.splits.count) })
        for entry in entries {
            if entry.splits.isEmpty {
                result.append(.tab(entry.tabID))
            } else {
                for split in entry.splits {
                    result.append(.split(entry.tabID, split))
                }
            }
        }
        return result
    }

    public static func nextSlot(
        entries: [Entry],
        currentTab: TabID,
        currentSplit: SplitID?,
        direction: Direction
    ) -> Slot? {
        let slots = flattenedSlots(from: entries)
        guard slots.count > 1 else { return nil }

        let currentIndex: Int?
        if let currentSplit,
           let exact = slots.firstIndex(of: .split(currentTab, currentSplit)) {
            currentIndex = exact
        } else {
            currentIndex = slots.firstIndex(where: { $0.tabID == currentTab })
        }
        guard let currentIndex else { return nil }

        let nextIndex: Int
        switch direction {
        case .next:
            nextIndex = (currentIndex + 1) % slots.count
        case .previous:
            nextIndex = (currentIndex - 1 + slots.count) % slots.count
        }
        return slots[nextIndex]
    }
}

/// Shared preferences and change notification for macOS Keep Awake so the
/// Settings window, titlebar menu, and Global Status popover stay in sync.
public enum KeepAwakeSettings {
    public static let modeKey = "globalStatus.keepAwake.mode"
    public static let legacyAutoWhileAgentsRunningKey = "globalStatus.keepAwake.autoWhileAgentsRunning"
    public static let preventDisplaySleepKey = "globalStatus.keepAwake.preventDisplaySleep"
    public static let didChangeNotification = Notification.Name("globalStatus.keepAwake.didChange")

    public static let modeOnValue = "on"
    public static let modeOffValue = "off"

    /// Defaults to `true` so Remote Control remains reachable while Adeck runs.
    /// Migrates the legacy `"auto"` (Agent) mode to `true` while respecting an
    /// explicit `"off"` or legacy `autoWhileAgentsRunning == false` choice.
    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        if let rawMode = defaults.string(forKey: modeKey) {
            return rawMode != modeOffValue
        }
        if defaults.object(forKey: legacyAutoWhileAgentsRunningKey) != nil,
           !defaults.bool(forKey: legacyAutoWhileAgentsRunningKey) {
            return false
        }
        return true
    }

    public static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled ? modeOnValue : modeOffValue, forKey: modeKey)
        NotificationCenter.default.post(name: didChangeNotification, object: defaults)
    }

    public static func isPreventDisplaySleepEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: preventDisplaySleepKey)
    }

    public static func setPreventDisplaySleep(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: preventDisplaySleepKey)
        NotificationCenter.default.post(name: didChangeNotification, object: defaults)
    }

    /// Result of applying macOS closed-lid never-sleep (`pmset -a disablesleep 1|0`).
    public enum NeverSleepApplyResult: Equatable, Sendable {
        case succeeded(Bool)
        case cancelled
        case failed(String)
    }

    /// Parses `pmset -g` output and returns `true` when `SleepDisabled` is `1`.
    public static func parseSleepDisabled(from pmsetOutput: String) -> Bool {
        for rawLine in pmsetOutput.split(whereSeparator: \.isNewline) {
            let parts = rawLine
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2 else { continue }
            let key = parts[0].lowercased()
            if key == "sleepdisabled" || key == "disablesleep" {
                return parts[1] == "1"
            }
        }
        return false
    }

    /// Reads the live macOS `SleepDisabled` state via `pmset -g` (non-privileged).
    public static func readSystemNeverSleepEnabled() -> Bool {
        let output = runProcess(
            executable: "/usr/bin/pmset",
            arguments: ["-g"]
        )
        guard output.exitCode == 0 else { return false }
        return parseSleepDisabled(from: output.stdout)
    }

    /// Presents a native macOS warning dialog explaining thermal/battery risks
    /// and administrator (root) privilege requirements before enabling closed-lid
    /// never-sleep (`pmset -a disablesleep 1`).
    @MainActor
    public static func confirmEnableNeverSleep() -> Bool {
        let l10n = L10n.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l10n["keep_awake_never_sleep_confirm_title"]
        alert.informativeText = l10n["keep_awake_never_sleep_confirm_message"]
        alert.addButton(withTitle: l10n["keep_awake_never_sleep_confirm_enable"])
        let cancelButton = alert.addButton(withTitle: l10n["cancel"])
        cancelButton.keyEquivalent = "\u{1b}"
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Presents a native warning dialog when updating closed-lid sleep prevention
    /// (`pmset -a disablesleep`) fails outside Settings (e.g. from the titlebar menu).
    @MainActor
    public static func presentNeverSleepError(_ message: String) {
        let l10n = L10n.shared
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l10n["keep_awake_never_sleep_error_title"]
        alert.informativeText = message
        alert.addButton(withTitle: l10n["ok"])
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// Enables or disables closed-lid sleep prevention (`pmset -a disablesleep 1|0`).
    /// Attempts passwordless `sudo -n` first and falls back to the native macOS
    /// administrator authorization prompt via AppleScript.
    public static func setSystemNeverSleepEnabled(
        _ enabled: Bool,
        defaults: UserDefaults = .standard
    ) -> NeverSleepApplyResult {
        let value = enabled ? "1" : "0"

        // Fast path when passwordless sudo is configured for pmset.
        let sudoAttempt = runProcess(
            executable: "/usr/bin/sudo",
            arguments: ["-n", "/usr/bin/pmset", "-a", "disablesleep", value]
        )
        if sudoAttempt.exitCode == 0 {
            let actual = readSystemNeverSleepEnabled()
            postDidChangeOnMain(defaults: defaults)
            return .succeeded(actual)
        }

        // Standard macOS Touch ID / administrator authorization prompt.
        let script = "do shell script \"/usr/bin/pmset -a disablesleep \(value)\" with administrator privileges"
        let authAttempt = runProcess(
            executable: "/usr/bin/osascript",
            arguments: ["-e", script]
        )
        if authAttempt.exitCode == 0 {
            let actual = readSystemNeverSleepEnabled()
            postDidChangeOnMain(defaults: defaults)
            return .succeeded(actual)
        }

        let errLower = authAttempt.stderr.lowercased()
        if errLower.contains("-128") || errLower.contains("user canceled") || errLower.contains("user cancelled") {
            return .cancelled
        }

        let message = authAttempt.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed(message.isEmpty ? "pmset exited with status \(authAttempt.exitCode)" : message)
    }

    private static func postDidChangeOnMain(defaults: UserDefaults) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: didChangeNotification, object: defaults)
        } else {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: didChangeNotification, object: defaults)
            }
        }
    }

    private static func runProcess(
        executable: String,
        arguments: [String]
    ) -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return (-1, "", error.localizedDescription)
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8) ?? ""
        return (process.terminationStatus, stdout, stderr)
    }
}

/// Dynamic hardware-aware memory reclamation threshold controlling when idle
/// background terminal GPU buffers, allocator empty pages, and accelerated
/// idle-Agent hibernation trigger.
public enum MemoryReclamationSettings {
    public static let thresholdMBKey = "MemoryReclamation.thresholdMB"
    /// Sentinel value meaning "compute automatically from this Mac's physical RAM".
    public static let autoSentinelMB = -1
    /// Sentinel value meaning "disable threshold-based automatic reclamation".
    public static let disabledSentinelMB = 0
    public static let stepMB = 512
    public static let minimumStepMB = 512
    public static let maximumStepMB = 10_240 // 10 GB
    public static let stepOptionsMB: [Int] = Array(stride(from: minimumStepMB, through: maximumStepMB, by: stepMB))

    public static let didChangeNotification = Notification.Name(
        "MemoryReclamation.thresholdDidChange"
    )

    /// Computes a dynamic default threshold (~1/32 of physical RAM) snapped to
    /// 512 MB steps within [512 MB, 10 GB]:
    /// - 8–16 GB Mac -> 512 MB
    /// - 24–36 GB Mac -> 1 GB
    /// - 48 GB Mac -> 1.5 GB
    /// - 64 GB Mac -> 2 GB
    /// - 96 GB Mac -> 3 GB
    /// - 128 GB Mac -> 4 GB
    public static func recommendedThresholdMB(
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int {
        let totalMB = Double(physicalMemoryBytes) / (1024.0 * 1024.0)
        let targetMB = totalMB / 32.0
        let rawSteps = Int((targetMB / Double(stepMB)).rounded())
        let clampedSteps = min(max(rawSteps, 1), maximumStepMB / stepMB)
        return clampedSteps * stepMB
    }

    /// Stored preference: `-1` (Auto), `0` (Off), or a 512 MB step in `512...10240`.
    public static func configuredSettingMB(defaults: UserDefaults = .standard) -> Int {
        guard defaults.object(forKey: thresholdMBKey) != nil else {
            return autoSentinelMB
        }
        let raw = defaults.integer(forKey: thresholdMBKey)
        if raw < 0 { return autoSentinelMB }
        if raw == 0 { return disabledSentinelMB }
        let snapped = Int((Double(raw) / Double(stepMB)).rounded()) * stepMB
        return min(max(snapped, minimumStepMB), maximumStepMB)
    }

    /// Effective reclamation threshold in MB (`0` means disabled).
    public static func effectiveThresholdMB(
        defaults: UserDefaults = .standard,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int {
        let configured = configuredSettingMB(defaults: defaults)
        if configured == autoSentinelMB {
            return recommendedThresholdMB(physicalMemoryBytes: physicalMemoryBytes)
        }
        return configured
    }

    /// Hard threshold (used to also accelerate idle-Agent hibernation).
    public static func effectiveHardThresholdMB(
        defaults: UserDefaults = .standard,
        physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) -> Int {
        let soft = effectiveThresholdMB(defaults: defaults, physicalMemoryBytes: physicalMemoryBytes)
        guard soft > 0 else { return 0 }
        return max(soft + stepMB, (soft * 3) / 2)
    }

    public static func formatMB(_ mb: Int) -> String {
        if mb < 1024 {
            return "\(mb) MB"
        }
        if mb % 1024 == 0 {
            return "\(mb / 1024) GB"
        }
        return String(format: "%.1f GB", Double(mb) / 1024.0)
    }
}

enum AgentStatusPresentationSettings {
    static let didChangeNotification = Notification.Name("dev.adeck.hud.agentStatusPresentationDidChange")

    static func isBotSource(_ source: String) -> Bool {
        source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == AdeckHUDManager.botTaskSource
    }

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: SettingsKey.autoExpandOnCompletion) != nil else {
            return SettingsDefaults.autoExpandOnCompletion
        }
        return defaults.bool(forKey: SettingsKey.autoExpandOnCompletion)
    }

    static func showsTerminalInStatusBar(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: SettingsKey.statusBarShowTerminal) != nil else {
            return SettingsDefaults.statusBarShowTerminal
        }
        return defaults.bool(forKey: SettingsKey.statusBarShowTerminal)
    }

    static func showsBotInStatusBar(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: SettingsKey.statusBarShowBot) != nil else {
            return SettingsDefaults.statusBarShowBot
        }
        return defaults.bool(forKey: SettingsKey.statusBarShowBot)
    }

    static func notifiesTerminal(defaults: UserDefaults = .standard) -> Bool {
        guard isEnabled(defaults: defaults) else { return false }
        guard defaults.object(forKey: SettingsKey.statusBarNotifyTerminal) != nil else {
            return SettingsDefaults.statusBarNotifyTerminal
        }
        return defaults.bool(forKey: SettingsKey.statusBarNotifyTerminal)
    }

    static func notifiesBot(defaults: UserDefaults = .standard) -> Bool {
        guard isEnabled(defaults: defaults) else { return false }
        guard defaults.object(forKey: SettingsKey.statusBarNotifyBot) != nil else {
            return SettingsDefaults.statusBarNotifyBot
        }
        return defaults.bool(forKey: SettingsKey.statusBarNotifyBot)
    }

    static func isVisibleInStatusBar(
        source: String,
        defaults: UserDefaults = .standard
    ) -> Bool {
        if isBotSource(source) {
            return showsBotInStatusBar(defaults: defaults)
        }
        return showsTerminalInStatusBar(defaults: defaults)
    }

    static func isNotificationEnabled(
        source: String,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard isVisibleInStatusBar(source: source, defaults: defaults) else {
            return false
        }
        if isBotSource(source) {
            return notifiesBot(defaults: defaults)
        }
        return notifiesTerminal(defaults: defaults)
    }

    static func hasAnyNotificationEnabled(defaults: UserDefaults = .standard) -> Bool {
        notifiesTerminal(defaults: defaults) || notifiesBot(defaults: defaults)
    }

    static func postDidChange() {
        NotificationCenter.default.post(name: didChangeNotification, object: nil)
    }

    static func isSmartSuppressEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: SettingsKey.smartSuppress) != nil else {
            return SettingsDefaults.smartSuppress
        }
        return defaults.bool(forKey: SettingsKey.smartSuppress)
    }
}

struct SettingsDefaults {
    static let displayChoice = "auto"
    static let allowHorizontalDrag = false
    static let panelHorizontalOffset = 0.0
    static let hideInFullscreen = true
    static let hideWhenNoSession = false
    static let smartSuppress = true
    static let collapseOnMouseLeave = true
    static let autoCollapseAfterSessionJump = false
    static let autoExpandOnCompletion = true
    static let statusBarShowTerminal = true
    static let statusBarShowBot = true
    static let statusBarNotifyTerminal = true
    static let statusBarNotifyBot = true
    static let pluginSessionMode = "separate"
    static let hapticOnHover = false
    static let hapticIntensity = 1          // 1=light
    static let sessionTimeout = 30
    static let agentHibernationEnabled = false
    static let agentHibernationIdleMinutes = 30

    static let maxPanelHeight = 560
    static let maxVisibleSessions = 5
    static let contentFontSize = 11
    static let aiMessageLines = 1
    static let showAgentDetails = false
    static let notchHeightMode = NotchHeightMode.matchNotch.rawValue
    static let customNotchHeight = 37.0

    static let soundEnabled = false
    static let soundVolume = 50
    static let soundSessionStart = true
    static let soundTaskComplete = true
    static let soundTaskError = true
    static let soundApprovalNeeded = true
    static let soundPromptSubmit = false
    static let soundBoot = true

    static let rotationInterval = 5

    static let maxToolHistory = 20

    static let mascotSpeed = 100  // percentage: 0–300, 0 = silent

    static let sessionGroupingMode = "all"

    static let showToolStatus = true

    static let collapsedWidthScale = 100  // percentage

    static let defaultSource = "claude"

    // Default to no auto-approval — every tool call goes through the
    // approval flow and the user opts in per tool. The previous default
    // silently approved 9 internal agent tools (TaskCreate, TodoWrite,
    // EnterPlanMode etc.) which hid those calls from the panel.
    static let autoApproveTools = ""

    // Keep terminal-native prompts as the default. Agent Status remains a
    // read-only view of the request unless the user explicitly opts in.
    static let handleApprovalsInAgentStatus = false

    static let excludedHookCwdSubstrings = ""

    static let webhookEnabled = false
    static let webhookURL = ""
    static let webhookEventFilter = ""
}

@MainActor
class SettingsManager {
    static let shared = SettingsManager()
    private static let log = Logger(subsystem: "dev.adeck.mac", category: "LaunchAtLogin")

    private let defaults = UserDefaults.standard

    private init() {
        defaults.register(defaults: [
            SettingsKey.displayChoice: SettingsDefaults.displayChoice,
            SettingsKey.allowHorizontalDrag: SettingsDefaults.allowHorizontalDrag,
            SettingsKey.panelHorizontalOffset: SettingsDefaults.panelHorizontalOffset,
            SettingsKey.hideInFullscreen: SettingsDefaults.hideInFullscreen,
            SettingsKey.hideWhenNoSession: SettingsDefaults.hideWhenNoSession,
            SettingsKey.smartSuppress: SettingsDefaults.smartSuppress,
            SettingsKey.collapseOnMouseLeave: SettingsDefaults.collapseOnMouseLeave,
            SettingsKey.autoCollapseAfterSessionJump: SettingsDefaults.autoCollapseAfterSessionJump,
            SettingsKey.autoExpandOnCompletion: SettingsDefaults.autoExpandOnCompletion,
            SettingsKey.statusBarShowTerminal: SettingsDefaults.statusBarShowTerminal,
            SettingsKey.statusBarShowBot: SettingsDefaults.statusBarShowBot,
            SettingsKey.statusBarNotifyTerminal: SettingsDefaults.statusBarNotifyTerminal,
            SettingsKey.statusBarNotifyBot: SettingsDefaults.statusBarNotifyBot,
            SettingsKey.pluginSessionMode: SettingsDefaults.pluginSessionMode,
            SettingsKey.hapticOnHover: SettingsDefaults.hapticOnHover,
            SettingsKey.hapticIntensity: SettingsDefaults.hapticIntensity,
            SettingsKey.sessionTimeout: SettingsDefaults.sessionTimeout,
            SettingsKey.maxPanelHeight: SettingsDefaults.maxPanelHeight,
            SettingsKey.maxVisibleSessions: SettingsDefaults.maxVisibleSessions,
            SettingsKey.contentFontSize: SettingsDefaults.contentFontSize,
            SettingsKey.aiMessageLines: SettingsDefaults.aiMessageLines,
            SettingsKey.showAgentDetails: SettingsDefaults.showAgentDetails,
            SettingsKey.notchHeightMode: SettingsDefaults.notchHeightMode,
            SettingsKey.customNotchHeight: SettingsDefaults.customNotchHeight,
            SettingsKey.soundEnabled: SettingsDefaults.soundEnabled,
            SettingsKey.soundVolume: SettingsDefaults.soundVolume,
            SettingsKey.soundSessionStart: SettingsDefaults.soundSessionStart,
            SettingsKey.soundTaskComplete: SettingsDefaults.soundTaskComplete,
            SettingsKey.soundTaskError: SettingsDefaults.soundTaskError,
            SettingsKey.soundApprovalNeeded: SettingsDefaults.soundApprovalNeeded,
            SettingsKey.soundPromptSubmit: SettingsDefaults.soundPromptSubmit,
            SettingsKey.soundBoot: SettingsDefaults.soundBoot,
            SettingsKey.rotationInterval: SettingsDefaults.rotationInterval,
            SettingsKey.maxToolHistory: SettingsDefaults.maxToolHistory,
            SettingsKey.mascotSpeed: SettingsDefaults.mascotSpeed,
            SettingsKey.sessionGroupingMode: SettingsDefaults.sessionGroupingMode,
            SettingsKey.showToolStatus: SettingsDefaults.showToolStatus,
            SettingsKey.collapsedWidthScale: SettingsDefaults.collapsedWidthScale,
            SettingsKey.defaultSource: SettingsDefaults.defaultSource,
            SettingsKey.autoApproveTools: SettingsDefaults.autoApproveTools,
            SettingsKey.handleApprovalsInAgentStatus: SettingsDefaults.handleApprovalsInAgentStatus,
            SettingsKey.excludedHookCwdSubstrings: SettingsDefaults.excludedHookCwdSubstrings,
            SettingsKey.webhookEnabled: SettingsDefaults.webhookEnabled,
            SettingsKey.webhookURL: SettingsDefaults.webhookURL,
            SettingsKey.webhookEventFilter: SettingsDefaults.webhookEventFilter,
            AgentHistorySettings.filterEmptySessionsKey: AgentHistorySettings.filterEmptySessionsDefault,
            VisualAgentSettings.streamingOutputEnabledKey: VisualAgentSettings.streamingOutputEnabledDefault,
            TerminalRenderingSettings.backgroundOnlyWhenInactiveKey:
                TerminalRenderingSettings.backgroundOnlyWhenInactiveDefault,
        ])
    }

    var launchAtLoginStatus: LaunchAtLoginStatus {
        switch SMAppService.mainApp.status {
        case .notRegistered: .disabled
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notFound: .unavailable
        @unknown default: .unavailable
        }
    }

    var launchAtLogin: Bool { launchAtLoginStatus.isOn }

    /// Enable the login item for new installs while preserving an explicit
    /// choice made later through Settings or the status-bar menu.
    func ensureLaunchAtLoginDefault() {
        if defaults.object(forKey: SettingsKey.launchAtLogin) == nil {
            defaults.set(true, forKey: SettingsKey.launchAtLogin)
        }

        guard defaults.bool(forKey: SettingsKey.launchAtLogin),
              launchAtLoginStatus == .disabled else { return }
        _ = setLaunchAtLogin(true)
    }

    @discardableResult
    func setLaunchAtLogin(_ enabled: Bool) -> LaunchAtLoginUpdateResult {
        defaults.set(enabled, forKey: SettingsKey.launchAtLogin)

        do {
            if enabled {
                if SMAppService.mainApp.status != .enabled,
                   SMAppService.mainApp.status != .requiresApproval {
                    try SMAppService.mainApp.register()
                }
            } else if SMAppService.mainApp.status == .enabled ||
                        SMAppService.mainApp.status == .requiresApproval {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Self.log.error("Failed to update login item: \(error.localizedDescription, privacy: .public)")
            return .failed(error)
        }

        let status = launchAtLoginStatus
        if enabled && status == .requiresApproval {
            return .requiresApproval
        }
        return .updated(status)
    }

    func openLoginItemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    var displayChoice: String {
        get { defaults.string(forKey: SettingsKey.displayChoice) ?? SettingsDefaults.displayChoice }
        set { defaults.set(newValue, forKey: SettingsKey.displayChoice) }
    }

    var allowHorizontalDrag: Bool {
        get { defaults.bool(forKey: SettingsKey.allowHorizontalDrag) }
        set { defaults.set(newValue, forKey: SettingsKey.allowHorizontalDrag) }
    }

    var panelHorizontalOffset: Double {
        get { defaults.double(forKey: SettingsKey.panelHorizontalOffset) }
        set { defaults.set(newValue, forKey: SettingsKey.panelHorizontalOffset) }
    }

    var hideInFullscreen: Bool {
        get { defaults.bool(forKey: SettingsKey.hideInFullscreen) }
        set { defaults.set(newValue, forKey: SettingsKey.hideInFullscreen) }
    }

    var hideWhenNoSession: Bool {
        get { defaults.bool(forKey: SettingsKey.hideWhenNoSession) }
        set { defaults.set(newValue, forKey: SettingsKey.hideWhenNoSession) }
    }

    var smartSuppress: Bool {
        get { defaults.bool(forKey: SettingsKey.smartSuppress) }
        set { defaults.set(newValue, forKey: SettingsKey.smartSuppress) }
    }

    var collapseOnMouseLeave: Bool {
        get { defaults.bool(forKey: SettingsKey.collapseOnMouseLeave) }
        set { defaults.set(newValue, forKey: SettingsKey.collapseOnMouseLeave) }
    }

    var hapticOnHover: Bool {
        get { defaults.bool(forKey: SettingsKey.hapticOnHover) }
        set { defaults.set(newValue, forKey: SettingsKey.hapticOnHover) }
    }

    var hapticIntensity: Int {
        get { defaults.integer(forKey: SettingsKey.hapticIntensity) }
        set { defaults.set(newValue, forKey: SettingsKey.hapticIntensity) }
    }

    var sessionTimeout: Int {
        get { defaults.integer(forKey: SettingsKey.sessionTimeout) }
        set { defaults.set(newValue, forKey: SettingsKey.sessionTimeout) }
    }

    var maxPanelHeight: Int {
        get { defaults.integer(forKey: SettingsKey.maxPanelHeight) }
        set { defaults.set(newValue, forKey: SettingsKey.maxPanelHeight) }
    }

    var contentFontSize: Int {
        get { defaults.integer(forKey: SettingsKey.contentFontSize) }
        set { defaults.set(newValue, forKey: SettingsKey.contentFontSize) }
    }

    var showAgentDetails: Bool {
        get { defaults.bool(forKey: SettingsKey.showAgentDetails) }
        set { defaults.set(newValue, forKey: SettingsKey.showAgentDetails) }
    }

    var notchHeightMode: NotchHeightMode {
        get {
            let raw = defaults.string(forKey: SettingsKey.notchHeightMode) ?? SettingsDefaults.notchHeightMode
            return NotchHeightMode(rawValue: raw) ?? .matchNotch
        }
        set { defaults.set(newValue.rawValue, forKey: SettingsKey.notchHeightMode) }
    }

    var customNotchHeight: Double {
        get { defaults.double(forKey: SettingsKey.customNotchHeight) }
        set { defaults.set(newValue, forKey: SettingsKey.customNotchHeight) }
    }

    var maxToolHistory: Int {
        get { defaults.integer(forKey: SettingsKey.maxToolHistory) }
        set { defaults.set(newValue, forKey: SettingsKey.maxToolHistory) }
    }

    var rotationInterval: Int {
        get { defaults.integer(forKey: SettingsKey.rotationInterval) }
        set { defaults.set(newValue, forKey: SettingsKey.rotationInterval) }
    }

    var sessionGroupingMode: String {
        get { defaults.string(forKey: SettingsKey.sessionGroupingMode) ?? SettingsDefaults.sessionGroupingMode }
        set { defaults.set(newValue, forKey: SettingsKey.sessionGroupingMode) }
    }

    var defaultSource: String {
        get { defaults.string(forKey: SettingsKey.defaultSource) ?? SettingsDefaults.defaultSource }
        set { defaults.set(newValue, forKey: SettingsKey.defaultSource) }
    }

    var handleApprovalsInAgentStatus: Bool {
        get { defaults.bool(forKey: SettingsKey.handleApprovalsInAgentStatus) }
        set { defaults.set(newValue, forKey: SettingsKey.handleApprovalsInAgentStatus) }
    }

    /// All known auto-approvable tool names (for UI display).
    static let allAutoApproveTools: [(name: String, description: String)] = [
        ("TaskCreate", "Create task"),
        ("TaskUpdate", "Update task"),
        ("TaskGet", "Get task"),
        ("TaskList", "List tasks"),
        ("TaskOutput", "Get task output"),
        ("TaskStop", "Stop task"),
        ("TodoRead", "Read todos"),
        ("TodoWrite", "Write todos"),
        ("EnterPlanMode", "Enter plan mode"),
        ("ExitPlanMode", "Exit plan mode"),
    ]

    var autoApproveTools: Set<String> {
        get {
            let raw = defaults.string(forKey: SettingsKey.autoApproveTools) ?? SettingsDefaults.autoApproveTools
            return Set(raw.split(separator: ",").map(String.init))
        }
        set {
            defaults.set(newValue.sorted().joined(separator: ","), forKey: SettingsKey.autoApproveTools)
        }
    }

    /// Comma-separated list of substrings; any hook event whose `cwd` contains
    /// any of them is silently dropped by `HookServer` (#125 plugin / claude-mem).
    var excludedHookCwdSubstrings: String {
        get { defaults.string(forKey: SettingsKey.excludedHookCwdSubstrings) ?? SettingsDefaults.excludedHookCwdSubstrings }
        set { defaults.set(newValue, forKey: SettingsKey.excludedHookCwdSubstrings) }
    }
}

// MARK: - Shortcut Actions

struct ShortcutBinding {
    let keyCode: UInt16
    let modifiers: NSEvent.ModifierFlags

    var displayString: String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("⌃") }
        if modifiers.contains(.option) { parts.append("⌥") }
        if modifiers.contains(.shift) { parts.append("⇧") }
        if modifiers.contains(.command) { parts.append("⌘") }
        parts.append(Self.keyCodeToString(keyCode))
        return parts.joined()
    }

    static func keyCodeToString(_ code: UInt16) -> String {
        let map: [UInt16: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
            8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
            16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
            23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
            30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 37: "L",
            38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/",
            45: "N", 46: "M", 47: ".", 49: "Space", 50: "`",
            96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8",
            101: "F9", 109: "F10", 111: "F12", 103: "F11",
            118: "F4", 120: "F2", 122: "F1",
        ]
        return map[code] ?? "?"
    }
}

enum ShortcutAction: String, CaseIterable, Identifiable {
    case togglePanel
    case approve
    case approveAlways
    case deny
    case skipQuestion
    case jumpToTerminal

    var id: String { rawValue }

    var defaultBinding: ShortcutBinding? {
        switch self {
        case .togglePanel:    return ShortcutBinding(keyCode: 34, modifiers: [.command, .shift]) // ⌘⇧I
        case .approve:        return ShortcutBinding(keyCode: 0,  modifiers: [.command, .shift]) // ⌘⇧A
        case .deny:           return ShortcutBinding(keyCode: 2,  modifiers: [.command, .shift]) // ⌘⇧D
        case .approveAlways:  return nil
        case .skipQuestion:   return nil
        case .jumpToTerminal: return nil
        }
    }

    var defaultEnabled: Bool {
        switch self {
        case .togglePanel: return true
        default: return false
        }
    }

    var isEnabled: Bool {
        let key = SettingsKey.shortcutEnabled(rawValue)
        if UserDefaults.standard.object(forKey: key) == nil { return defaultEnabled }
        return UserDefaults.standard.bool(forKey: key)
    }

    var binding: ShortcutBinding {
        let kcKey = SettingsKey.shortcutKeyCode(rawValue)
        let modKey = SettingsKey.shortcutModifiers(rawValue)
        let fallback = defaultBinding ?? ShortcutBinding(keyCode: 0, modifiers: [.command, .shift])
        let keyCode = UInt16(UserDefaults.standard.object(forKey: kcKey) != nil
            ? UserDefaults.standard.integer(forKey: kcKey)
            : Int(fallback.keyCode))
        let modRaw = UserDefaults.standard.object(forKey: modKey) != nil
            ? UInt(UserDefaults.standard.integer(forKey: modKey))
            : fallback.modifiers.rawValue
        return ShortcutBinding(
            keyCode: keyCode,
            modifiers: NSEvent.ModifierFlags(rawValue: modRaw).intersection(.deviceIndependentFlagsMask)
        )
    }

    func setBinding(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        UserDefaults.standard.set(Int(keyCode), forKey: SettingsKey.shortcutKeyCode(rawValue))
        UserDefaults.standard.set(Int(modifiers.rawValue), forKey: SettingsKey.shortcutModifiers(rawValue))
    }

    func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: SettingsKey.shortcutEnabled(rawValue))
    }

    /// Returns the other action that conflicts with this one's binding, if any.
    func conflictingAction() -> ShortcutAction? {
        guard isEnabled else { return nil }
        let myBinding = binding
        for other in Self.allCases where other != self && other.isEnabled {
            let otherBinding = other.binding
            if otherBinding.keyCode == myBinding.keyCode && otherBinding.modifiers == myBinding.modifiers {
                return other
            }
        }
        return nil
    }
}
