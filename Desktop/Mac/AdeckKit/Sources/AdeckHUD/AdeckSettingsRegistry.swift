import AppKit
import Foundation

// MARK: - Unified Settings Types

public enum AdeckSettingCategory: String, CaseIterable, Sendable {
    case general = "general"
    case terminalAppearance = "terminal.appearance"
    case terminalWindow = "terminal.window"
    case terminalInput = "terminal.input"
    case terminalKeybindings = "terminal.keybindings"
    case agent = "agent"
    case filePreview = "file-preview"
    case quickPalette = "quick-palette"
    case performance = "performance"
    case experimental = "experimental"
    case adeckDaemon = "adeck_daemon"
    case remoteAccess = "remote-access"
}

public enum AdeckSettingValueType: Equatable, Sendable {
    case bool
    case int(min: Int? = nil, max: Int? = nil)
    case double(min: Double? = nil, max: Double? = nil)
    case string
    case enumeration([String])
    case stringList

    public var typeName: String {
        switch self {
        case .bool: "bool"
        case .int: "int"
        case .double: "double"
        case .string: "string"
        case .enumeration: "enum"
        case .stringList: "string_list"
        }
    }

    public func metadataDictionary() -> [String: Any] {
        var out: [String: Any] = ["type": typeName]
        switch self {
        case .int(let min, let max):
            if let min { out["min"] = min }
            if let max { out["max"] = max }
        case .double(let min, let max):
            if let min { out["min"] = min }
            if let max { out["max"] = max }
        case .enumeration(let values):
            out["allowed_values"] = values
        case .bool, .string, .stringList:
            break
        }
        return out
    }
}

public enum AdeckSettingValue: Equatable, Sendable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case stringList([String])

    public var jsonObject: Any {
        switch self {
        case .bool(let v): v
        case .int(let v): v
        case .double(let v): v
        case .string(let v): v
        case .stringList(let v): v
        }
    }

    public var displayString: String {
        switch self {
        case .bool(let v):
            return v ? "true" : "false"
        case .int(let v):
            return "\(v)"
        case .double(let v):
            if v.rounded() == v {
                return "\(Int(v))"
            }
            return String(format: "%.2f", v)
        case .string(let v):
            return v
        case .stringList(let v):
            return v.joined(separator: ",")
        }
    }
}

public enum AdeckSettingBacking: Equatable, Sendable {
    case userDefaults(String)
    case terminalConfig(String)
    case custom(String)
}

public struct AdeckSettingApplyOutcome: Sendable {
    public let applied: Bool
    public let notice: String?

    public init(applied: Bool = true, notice: String? = nil) {
        self.applied = applied
        self.notice = notice
    }
}

@MainActor
public struct AdeckSettingDescriptor {
    public let key: String
    public let aliases: [String]
    public let category: AdeckSettingCategory
    public let valueType: AdeckSettingValueType
    public let effect: SettingEffectTiming
    public let defaultValue: AdeckSettingValue
    public let backing: AdeckSettingBacking
    public let description: String
    public let restartReason: String?
    public let getter: @MainActor () -> AdeckSettingValue
    public let setter: @MainActor (AdeckSettingValue) async throws -> AdeckSettingApplyOutcome
    public let resetter: (@MainActor () async throws -> AdeckSettingApplyOutcome)?

    public init(
        key: String,
        aliases: [String] = [],
        category: AdeckSettingCategory,
        valueType: AdeckSettingValueType,
        effect: SettingEffectTiming,
        defaultValue: AdeckSettingValue,
        backing: AdeckSettingBacking,
        description: String,
        restartReason: String? = nil,
        getter: @escaping @MainActor () -> AdeckSettingValue,
        setter: @escaping @MainActor (AdeckSettingValue) async throws -> AdeckSettingApplyOutcome,
        resetter: (@MainActor () async throws -> AdeckSettingApplyOutcome)? = nil
    ) {
        self.key = key
        self.aliases = aliases
        self.category = category
        self.valueType = valueType
        self.effect = effect
        self.defaultValue = defaultValue
        self.backing = backing
        self.description = description
        self.restartReason = restartReason
        self.getter = getter
        self.setter = setter
        self.resetter = resetter
    }
}

public enum AdeckSettingsError: Error, LocalizedError, Equatable, Sendable {
    case unknownKey(String)
    case invalidValue(key: String, message: String)
    case terminalConfigUnavailable
    case applyFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unknownKey(let key):
            return "Unknown setting key '\(key)'. Run `adeck +ctl config list` to see available settings."
        case .invalidValue(let key, let message):
            return "Invalid value for '\(key)': \(message)"
        case .terminalConfigUnavailable:
            return "Terminal configuration file path is unavailable."
        case .applyFailed(let message):
            return message
        }
    }
}

// MARK: - Compile-Time Exhaustive Built-In Settings IDs

/// Every built-in `AdeckHUD` setting exposed through Settings UI MUST be declared
/// here so `AdeckSettingsRegistry` exposes it automatically to `adeck +ctl config`.
enum AdeckBuiltInSettingID: CaseIterable {
    // General
    case generalLanguage
    case generalLaunchAtLogin
    case generalOnboardingBubblesEnabled
    case generalKeepAwake
    case generalKeepAwakePreventDisplaySleep

    // Terminal Appearance (Ghostty config)
    case terminalFontFamily
    case terminalFontSize
    case terminalTheme
    case terminalWindowColorSpace
    case terminalBackgroundOpacity
    case terminalBackgroundOpacityCells
    case terminalBackgroundBlur
    case terminalMinimumContrast
    case terminalCursorStyle
    case terminalCursorStyleBlink
    case terminalUnfocusedSplitOpacity
    case terminalFontThicken
    case terminalFontThickenStrength

    // Terminal Window & Layout
    case terminalMacosTitlebarStyle
    case terminalOpenToolPanelsInTabs
    case terminalTabCloseReturnOrder
    case terminalSidebarTreeGuideWidth
    case terminalWindowPaddingX
    case terminalWindowPaddingY
    case terminalWindowPaddingBalance
    case terminalWindowPaddingColor
    case terminalMouseHideWhileTyping
    case terminalQuickTerminalPosition
    case terminalQuickTerminalScreen
    case terminalQuickTerminalAutohide

    // Terminal Input & Safety
    case terminalMacosOptionAsAlt
    case terminalCopyOnSelect
    case terminalClipboardPasteProtection
    case terminalConfirmCloseSurface
    case terminalAutosuggestion
    case terminalSessionRestore

    // Agents & Automation
    case agentHooksEnabled
    case agentHandleApprovalsInStatus
    case terminalAgentAPI
    case terminalIsolatedSessionPreview
    case agentHistoryFilterEmptySessions
    case agentVisualStreamingOutputEnabled
    case agentStatusBarShowTerminal
    case agentStatusBarShowBot
    case agentStatusBarAutoExpandOnCompletion
    case agentStatusBarNotifyTerminal
    case agentStatusBarNotifyBot
    case agentStatusBarSmartSuppress
    case agentPluginSessionMode
    case agentSessionTimeout
    case agentRotationInterval
    case agentMaxToolHistory
    case agentAutoApproveTools
    case agentExcludedHookCwdSubstrings
    case agentWebhookEnabled
    case agentWebhookURL
    case agentWebhookEventFilter

    // File Preview
    case filePreviewAll

    // QuickPalette
    case quickPaletteEnabled
    case quickPaletteHotkeyKeyCode
    case quickPaletteHotkeyModifiers
    case quickPaletteFeatureFileSearch
    case quickPaletteFeatureSlashSkills
    case quickPaletteFeatureNotes
    case quickPaletteFeatureSystemActions
    case quickPaletteFeatureWindowCommands
    case quickPaletteFeatureHyperKey
    case quickPaletteFeatureInputSource
    case quickPaletteClipboardEnabled
    case quickPaletteClipboardMaxText
    case quickPaletteClipboardMaxImage
    case quickPaletteSnippetsEnabled

    // Performance
    case performanceBackgroundOnlyWhenInactive
    case performanceMemoryReclamationMB
    case performanceAgentHibernationEnabled
    case performanceAgentHibernationIdleMinutes

    // Experimental
    case experimentalAdeckDaemon
    case experimentalPersonalAIVault
    case experimentalSplitPaneVisualAgent
    case experimentalAgentSideChat

    // Remote Access & Channels
    case remoteAccessEnabled
    case remoteAccessStandaloneMode
    case remoteAccessServerURL
    case remoteAccessDeviceLabel
    case channelWeChatEnabled
}

// MARK: - Canonical Settings Registry

/// Single source of truth for reading, validating, mutating, and resetting
/// Adeck settings across both the Settings UI and the `adeck +ctl config` CLI.
///
/// Any change performed through `AdeckSettingsRegistry` runs the exact same
/// persistence and live-reload / notification hooks as toggling the control
/// inside Settings, and reports accurate `SettingEffectTiming` metadata
/// (`instant`, `new_window`, or `restart`).
@MainActor
public final class AdeckSettingsRegistry {
    public static let shared = AdeckSettingsRegistry()

    public static let didChangeNotification = Notification.Name("dev.adeck.settings.registryDidChange")

    private static let agenticLauncherHotkeyDidChange = Notification.Name(
        "dev.adeck.mac.agenticLauncherHotkeyDidChange"
    )
    private static let agenticLauncherFeaturesDidChange = Notification.Name(
        "dev.adeck.mac.agenticLauncherFeaturesDidChange"
    )

    private let defaults: UserDefaults
    private let terminalConfigPathProvider: () -> String?
    private let reloadTerminalConfig: () -> Void
    private let refreshSettingsUI: () -> Void
    private let readLaunchAtLogin: () -> Bool
    private let applyLaunchAtLogin: (Bool) -> LaunchAtLoginUpdateResult
    private let readAgentHooks: () -> Bool
    private let applyAgentHooks: (Bool) async -> Bool
    private let applyHandleApprovals: (Bool) -> Void
    private let applyPluginSessionMode: () -> Void
    private let readExperimentalAdeckDaemon: () -> Bool
    private let writeExperimentalAdeckDaemon: (Bool) -> Void
    private let readExperimentalPersonalAIVault: () -> Bool
    private let writeExperimentalPersonalAIVault: (Bool) -> Void
    private let readExperimentalSplitPaneVisualAgent: () -> Bool
    private let writeExperimentalSplitPaneVisualAgent: (Bool) -> Void
    private let readExperimentalAgentSideChat: () -> Bool
    private let writeExperimentalAgentSideChat: (Bool) -> Void
    private let remoteAccessProvider: () -> RemoteAccessIntegration
    private let readWeChatEnabled: () -> Bool
    private let writeWeChatEnabled: (Bool) -> Void
    private let currentRunningLanguage: () -> String

    private var externalDescriptors: [AdeckSettingDescriptor] = []

    public convenience init() {
        self.init(
            defaults: .standard,
            terminalConfigPathProvider: {
                SettingsWindowController.shared.terminalSettings.configPathProvider?()
            },
            reloadTerminalConfig: {
                SettingsWindowController.shared.terminalSettings.reloadConfig?()
            },
            refreshSettingsUI: {
                SettingsWindowController.shared.refreshTerminalSettingsFromDisk()
            },
            readLaunchAtLogin: {
                SettingsManager.shared.launchAtLogin
            },
            applyLaunchAtLogin: { enabled in
                SettingsManager.shared.setLaunchAtLogin(enabled)
            },
            readAgentHooks: {
                AgentHooksSettings.shared.isEnabled
            },
            applyAgentHooks: { enabled in
                if enabled {
                    return await AdeckHUDManager.shared.enableAgentHooks(markOnboardingCompleted: true)
                } else {
                    await AdeckHUDManager.shared.disableAgentHooks()
                    return true
                }
            },
            applyHandleApprovals: { enabled in
                AdeckHUDManager.shared.setHandlesApprovalsInAgentStatus(enabled)
            },
            applyPluginSessionMode: {
                AdeckHUDManager.shared.appState.applyCurrentPluginSessionMode()
            },
            readExperimentalAdeckDaemon: {
                ExperimentalFeaturesSettings.shared.adeckDaemonEnabled
            },
            writeExperimentalAdeckDaemon: { enabled in
                ExperimentalFeaturesSettings.shared.adeckDaemonEnabled = enabled
            },
            readExperimentalPersonalAIVault: {
                ExperimentalFeaturesSettings.shared.personalAIVaultEnabled
            },
            writeExperimentalPersonalAIVault: { enabled in
                ExperimentalFeaturesSettings.shared.personalAIVaultEnabled = enabled
            },
            readExperimentalSplitPaneVisualAgent: {
                ExperimentalFeaturesSettings.shared.splitPaneVisualAgentEnabled
            },
            writeExperimentalSplitPaneVisualAgent: { enabled in
                ExperimentalFeaturesSettings.shared.splitPaneVisualAgentEnabled = enabled
            },
            readExperimentalAgentSideChat: {
                ExperimentalFeaturesSettings.shared.agentSideChatEnabled
            },
            writeExperimentalAgentSideChat: { enabled in
                ExperimentalFeaturesSettings.shared.agentSideChatEnabled = enabled
            },
            remoteAccessProvider: {
                SettingsWindowController.shared.remoteAccess
            },
            readWeChatEnabled: {
                ChannelCoordinator.shared.enabled
            },
            writeWeChatEnabled: { enabled in
                ChannelCoordinator.shared.enabled = enabled
            },
            currentRunningLanguage: {
                L10n.shared.language
            }
        )
    }

    init(
        defaults: UserDefaults,
        terminalConfigPathProvider: @escaping () -> String?,
        reloadTerminalConfig: @escaping () -> Void,
        refreshSettingsUI: @escaping () -> Void = {},
        readLaunchAtLogin: @escaping () -> Bool = { false },
        applyLaunchAtLogin: @escaping (Bool) -> LaunchAtLoginUpdateResult = {
            .updated($0 ? .enabled : .disabled)
        },
        readAgentHooks: @escaping () -> Bool = { false },
        applyAgentHooks: @escaping (Bool) async -> Bool = { _ in true },
        applyHandleApprovals: @escaping (Bool) -> Void = { _ in },
        applyPluginSessionMode: @escaping () -> Void = {},
        readExperimentalAdeckDaemon: @escaping () -> Bool = { false },
        writeExperimentalAdeckDaemon: @escaping (Bool) -> Void = { _ in },
        readExperimentalPersonalAIVault: @escaping () -> Bool = { false },
        writeExperimentalPersonalAIVault: @escaping (Bool) -> Void = { _ in },
        readExperimentalSplitPaneVisualAgent: @escaping () -> Bool = { false },
        writeExperimentalSplitPaneVisualAgent: @escaping (Bool) -> Void = { _ in },
        readExperimentalAgentSideChat: @escaping () -> Bool = { false },
        writeExperimentalAgentSideChat: @escaping (Bool) -> Void = { _ in },
        remoteAccessProvider: (@MainActor () -> RemoteAccessIntegration)? = nil,
        readWeChatEnabled: @escaping () -> Bool = { false },
        writeWeChatEnabled: @escaping (Bool) -> Void = { _ in },
        currentRunningLanguage: @escaping () -> String = { AdeckAppLanguage.english.rawValue }
    ) {
        self.defaults = defaults
        self.terminalConfigPathProvider = terminalConfigPathProvider
        self.reloadTerminalConfig = reloadTerminalConfig
        self.refreshSettingsUI = refreshSettingsUI
        self.readLaunchAtLogin = readLaunchAtLogin
        self.applyLaunchAtLogin = applyLaunchAtLogin
        self.readAgentHooks = readAgentHooks
        self.applyAgentHooks = applyAgentHooks
        self.applyHandleApprovals = applyHandleApprovals
        self.applyPluginSessionMode = applyPluginSessionMode
        self.readExperimentalAdeckDaemon = readExperimentalAdeckDaemon
        self.writeExperimentalAdeckDaemon = writeExperimentalAdeckDaemon
        self.readExperimentalPersonalAIVault = readExperimentalPersonalAIVault
        self.writeExperimentalPersonalAIVault = writeExperimentalPersonalAIVault
        self.readExperimentalSplitPaneVisualAgent = readExperimentalSplitPaneVisualAgent
        self.writeExperimentalSplitPaneVisualAgent = writeExperimentalSplitPaneVisualAgent
        self.readExperimentalAgentSideChat = readExperimentalAgentSideChat
        self.writeExperimentalAgentSideChat = writeExperimentalAgentSideChat
        self.remoteAccessProvider = remoteAccessProvider ?? { RemoteAccessIntegration() }
        self.readWeChatEnabled = readWeChatEnabled
        self.writeWeChatEnabled = writeWeChatEnabled
        self.currentRunningLanguage = currentRunningLanguage
    }

    /// Registers host-app settings (such as `AdeckDaemonSettings`) into the
    /// canonical registry so `adeck +ctl config` exposes them alongside HUD and
    /// terminal settings. Replacing an existing key updates it idempotently.
    public func registerExternal(_ descriptors: [AdeckSettingDescriptor]) {
        for descriptor in descriptors {
            if let idx = externalDescriptors.firstIndex(where: { $0.key == descriptor.key }) {
                externalDescriptors[idx] = descriptor
            } else {
                externalDescriptors.append(descriptor)
            }
        }
    }

    public func allDescriptors() -> [AdeckSettingDescriptor] {
        var result: [AdeckSettingDescriptor] = AdeckBuiltInSettingID.allCases.map {
            builtInDescriptor(for: $0)
        }
        // Automatically expose every FilePreviewCategory case so adding a new
        // category immediately works from CLI without extra plumbing.
        for category in FilePreviewCategory.allCases {
            result.append(filePreviewCategoryDescriptor(for: category))
        }
        result.append(contentsOf: externalDescriptors)
        return result
    }

    /// Returns all UserDefaults keys covered by registered descriptors.
    /// Used by automated coverage audit tests to enforce CLI parity.
    public func allRegisteredUserDefaultsKeys() -> Set<String> {
        var keys = Set<String>()
        for descriptor in allDescriptors() {
            if case .userDefaults(let key) = descriptor.backing {
                keys.insert(key)
            }
        }
        return keys
    }

    /// Returns all Ghostty terminal config keys covered by registered descriptors.
    public func allRegisteredTerminalConfigKeys() -> Set<String> {
        var keys = Set<String>()
        for descriptor in allDescriptors() {
            if case .terminalConfig(let key) = descriptor.backing {
                keys.insert(key)
            }
        }
        return keys
    }

    // MARK: - Public Operations (IPC / CLI Surface)

    public func list(category: String? = nil, query: String? = nil) -> [String: Any] {
        let catFilter = category?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let queryTerms = (query ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(separator: " ")
            .map(String.init)

        let descriptors = allDescriptors().filter { desc in
            if let catFilter, !catFilter.isEmpty {
                let rawCat = desc.category.rawValue.lowercased()
                if rawCat != catFilter && !rawCat.hasPrefix(catFilter + ".") {
                    return false
                }
            }
            if !queryTerms.isEmpty {
                let haystack = ([desc.key, desc.category.rawValue, desc.description] + desc.aliases)
                    .joined(separator: " ")
                    .lowercased()
                if !queryTerms.allSatisfy({ haystack.contains($0) }) {
                    return false
                }
            }
            return true
        }

        let items = descriptors.map { serializeDescriptor($0, value: $0.getter()) }
        return [
            "count": items.count,
            "categories": AdeckSettingCategory.allCases.map(\.rawValue),
            "dynamic_namespaces": [
                "file-preview.format.<ext>",
                "terminal.keybind.<action>",
                "terminal.<ghostty-key>",
            ],
            "settings": items,
        ]
    }

    public func get(key rawKey: String) throws -> [String: Any] {
        let descriptor = try resolveDescriptor(for: rawKey)
        return serializeDescriptor(descriptor, value: descriptor.getter())
    }

    public func set(key rawKey: String, rawValue: Any) async throws -> [String: Any] {
        let descriptor = try resolveDescriptor(for: rawKey)
        let previous = descriptor.getter()
        let parsed = try parseValue(rawValue, for: descriptor)
        let outcome = try await descriptor.setter(parsed)
        let updated = descriptor.getter()
        let changed = previous != updated

        NotificationCenter.default.post(
            name: Self.didChangeNotification,
            object: self,
            userInfo: ["key": descriptor.key]
        )

        return buildMutationResponse(
            descriptor: descriptor,
            previous: previous,
            current: updated,
            changed: changed,
            outcome: outcome,
            wasReset: false
        )
    }

    public func reset(key rawKey: String) async throws -> [String: Any] {
        let descriptor = try resolveDescriptor(for: rawKey)
        let previous = descriptor.getter()
        let outcome: AdeckSettingApplyOutcome
        if let resetter = descriptor.resetter {
            outcome = try await resetter()
        } else {
            outcome = try await descriptor.setter(descriptor.defaultValue)
        }
        let updated = descriptor.getter()
        let changed = previous != updated

        NotificationCenter.default.post(
            name: Self.didChangeNotification,
            object: self,
            userInfo: ["key": descriptor.key]
        )

        return buildMutationResponse(
            descriptor: descriptor,
            previous: previous,
            current: updated,
            changed: changed,
            outcome: outcome,
            wasReset: true
        )
    }

    public func reload() -> [String: Any] {
        reloadTerminalConfig()
        refreshSettingsUI()
        NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        return [
            "reloaded": true,
            "config_path": terminalConfigPathProvider() ?? "",
        ]
    }

    // MARK: - Descriptor Resolution (Static + Dynamic Namespaces)

    public func resolveDescriptor(for rawKey: String) throws -> AdeckSettingDescriptor {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AdeckSettingsError.unknownKey(rawKey)
        }
        let normalized = trimmed.lowercased()

        let descriptors = allDescriptors()
        if let exact = descriptors.first(where: { $0.key.lowercased() == normalized }) {
            return exact
        }
        if let byAlias = descriptors.first(where: {
            $0.aliases.contains(where: { $0.lowercased() == normalized })
        }) {
            return byAlias
        }

        // Dynamic namespace 1: `file-preview.format.<ext>`
        if normalized.hasPrefix("file-preview.format.") {
            let ext = String(normalized.dropFirst("file-preview.format.".count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if let group = FilePreviewSettings.formatGroups.first(where: { $0.formats.contains(ext) }) {
                return filePreviewFormatDescriptor(format: ext, category: group.category)
            }
            throw AdeckSettingsError.unknownKey(trimmed)
        }

        // Dynamic namespace 2: `terminal.keybind.<action>`
        if normalized.hasPrefix("terminal.keybind.") {
            let action = String(trimmed.dropFirst("terminal.keybind.".count))
            if let spec = TerminalKeybindCatalog.spec(forAction: action) {
                return terminalKeybindDescriptor(for: spec)
            }
            throw AdeckSettingsError.unknownKey(trimmed)
        }

        // Dynamic namespace 3: arbitrary Ghostty config key `terminal.<ghostty-key>`
        if normalized.hasPrefix("terminal.") {
            let ghosttyKey = String(normalized.dropFirst("terminal.".count))
            if Self.isValidGhosttyConfigKey(ghosttyKey) {
                return arbitraryTerminalConfigDescriptor(ghosttyKey: ghosttyKey)
            }
        }

        throw AdeckSettingsError.unknownKey(trimmed)
    }

    private static func isValidGhosttyConfigKey(_ key: String) -> Bool {
        guard !key.isEmpty, key != "window-theme", key != "keybind" else { return false }
        guard let first = key.first, first.isASCII && (first.isLetter || first.isNumber) else {
            return false
        }
        return key.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-")
        }
    }

    // MARK: - Value Parsing & Validation

    private func parseValue(
        _ rawValue: Any,
        for descriptor: AdeckSettingDescriptor
    ) throws -> AdeckSettingValue {
        // Special domain-friendly shorthand parsing for memory reclamation MB.
        if descriptor.key == "performance.memory-reclamation-mb",
           let str = rawValue as? String {
            let lower = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "auto" { return .int(MemoryReclamationSettings.autoSentinelMB) }
            if lower == "off" || lower == "disabled" || lower == "none" {
                return .int(MemoryReclamationSettings.disabledSentinelMB)
            }
        }

        // Special domain-friendly shorthand parsing for language codes.
        if descriptor.key == "general.language",
           let str = rawValue as? String {
            let lower = str.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "zh" || lower == "zh-hans" || lower == "zh-cn" || lower == "chinese" {
                return .string(AdeckAppLanguage.simplifiedChinese.rawValue)
            }
            if lower == "en" || lower == "en-us" || lower == "english" {
                return .string(AdeckAppLanguage.english.rawValue)
            }
            throw AdeckSettingsError.invalidValue(
                key: descriptor.key,
                message: "expected one of: en, zh-Hans"
            )
        }

        switch descriptor.valueType {
        case .bool:
            if let b = rawValue as? Bool {
                return .bool(b)
            }
            if let n = rawValue as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
                return .bool(n.boolValue)
            }
            if let s = rawValue as? String {
                switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "true", "1", "yes", "on": return .bool(true)
                case "false", "0", "no", "off": return .bool(false)
                default: break
                }
            }
            throw AdeckSettingsError.invalidValue(
                key: descriptor.key,
                message: "expected a boolean (true|false)"
            )

        case .int(let minVal, let maxVal):
            let parsed: Int?
            if let n = rawValue as? Int {
                parsed = n
            } else if let n = rawValue as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                let d = n.doubleValue
                parsed = (d.rounded() == d) ? Int(d) : nil
            } else if let s = rawValue as? String {
                parsed = Int(s.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                parsed = nil
            }
            guard let value = parsed else {
                throw AdeckSettingsError.invalidValue(
                    key: descriptor.key,
                    message: "expected an integer"
                )
            }
            if let minVal, value < minVal {
                throw AdeckSettingsError.invalidValue(
                    key: descriptor.key,
                    message: "must be >= \(minVal)"
                )
            }
            if let maxVal, value > maxVal {
                throw AdeckSettingsError.invalidValue(
                    key: descriptor.key,
                    message: "must be <= \(maxVal)"
                )
            }
            return .int(value)

        case .double(let minVal, let maxVal):
            let parsed: Double?
            if let d = rawValue as? Double {
                parsed = d
            } else if let n = rawValue as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                parsed = n.doubleValue
            } else if let s = rawValue as? String {
                parsed = Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
            } else {
                parsed = nil
            }
            guard let value = parsed, value.isFinite else {
                throw AdeckSettingsError.invalidValue(
                    key: descriptor.key,
                    message: "expected a number"
                )
            }
            if let minVal, value < minVal {
                throw AdeckSettingsError.invalidValue(
                    key: descriptor.key,
                    message: "must be >= \(minVal)"
                )
            }
            if let maxVal, value > maxVal {
                throw AdeckSettingsError.invalidValue(
                    key: descriptor.key,
                    message: "must be <= \(maxVal)"
                )
            }
            return .double(value)

        case .string:
            if let s = rawValue as? String {
                return .string(s)
            }
            if let b = rawValue as? Bool {
                return .string(b ? "true" : "false")
            }
            if let n = rawValue as? NSNumber {
                return .string(n.stringValue)
            }
            throw AdeckSettingsError.invalidValue(
                key: descriptor.key,
                message: "expected a string"
            )

        case .enumeration(let allowed):
            let rawStr: String
            if let s = rawValue as? String {
                rawStr = s.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let b = rawValue as? Bool {
                rawStr = b ? "true" : "false"
            } else if let n = rawValue as? NSNumber {
                rawStr = n.stringValue
            } else {
                throw AdeckSettingsError.invalidValue(
                    key: descriptor.key,
                    message: "expected one of: \(allowed.joined(separator: ", "))"
                )
            }
            if let match = allowed.first(where: { $0.caseInsensitiveCompare(rawStr) == .orderedSame }) {
                return .string(match)
            }
            throw AdeckSettingsError.invalidValue(
                key: descriptor.key,
                message: "expected one of: \(allowed.joined(separator: ", "))"
            )

        case .stringList:
            if let arr = rawValue as? [String] {
                return .stringList(arr)
            }
            if let arr = rawValue as? [Any] {
                let strings = arr.compactMap { $0 as? String }
                if strings.count == arr.count {
                    return .stringList(strings)
                }
            }
            if let s = rawValue as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    return .stringList([])
                }
                if trimmed.hasPrefix("["),
                   let data = trimmed.data(using: .utf8),
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [String] {
                    return .stringList(arr)
                }
                let items = trimmed
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                return .stringList(items)
            }
            throw AdeckSettingsError.invalidValue(
                key: descriptor.key,
                message: "expected a JSON string array or comma-separated list"
            )
        }
    }

    // MARK: - Serialization & Effect Timing Messaging

    private func serializeDescriptor(
        _ descriptor: AdeckSettingDescriptor,
        value: AdeckSettingValue
    ) -> [String: Any] {
        var entry = descriptor.valueType.metadataDictionary()
        entry["key"] = descriptor.key
        if !descriptor.aliases.isEmpty {
            entry["aliases"] = descriptor.aliases
        }
        entry["category"] = descriptor.category.rawValue
        entry["value"] = value.jsonObject
        entry["default"] = descriptor.defaultValue.jsonObject
        entry["effect"] = descriptor.effect.rawValue
        entry["restart_required"] = descriptor.effect.requiresRestart
        entry["description"] = descriptor.description
        if let reason = descriptor.restartReason {
            entry["restart_reason"] = reason
        }
        return entry
    }

    private func buildMutationResponse(
        descriptor: AdeckSettingDescriptor,
        previous: AdeckSettingValue,
        current: AdeckSettingValue,
        changed: Bool,
        outcome: AdeckSettingApplyOutcome,
        wasReset: Bool
    ) -> [String: Any] {
        let effectiveRestartRequired: Bool
        if descriptor.key == "general.language" {
            effectiveRestartRequired = current.displayString != currentRunningLanguage()
        } else {
            effectiveRestartRequired = descriptor.effect.requiresRestart && changed
        }

        let defaultNotice: String?
        if let custom = outcome.notice {
            defaultNotice = custom
        } else if effectiveRestartRequired {
            let reason = descriptor.restartReason.map { " (\($0))" } ?? ""
            defaultNotice = "Saved '\(descriptor.key)'. Restart Adeck to apply this change\(reason)."
        } else if descriptor.effect == .newWindow && changed {
            defaultNotice = "Saved '\(descriptor.key)'. This setting applies to newly opened windows."
        } else {
            defaultNotice = nil
        }

        var response: [String: Any] = [
            "key": descriptor.key,
            "value": current.jsonObject,
            "previous_value": previous.jsonObject,
            "changed": changed,
            "reset": wasReset,
            "applied": outcome.applied,
            "effect": descriptor.effect.rawValue,
            "restart_required": effectiveRestartRequired,
        ]
        if let notice = defaultNotice {
            response["notice"] = notice
        }
        return response
    }

    // MARK: - Terminal Config Helpers

    private func terminalStore() throws -> TerminalConfigStore {
        guard let path = terminalConfigPathProvider(), !path.isEmpty else {
            throw AdeckSettingsError.terminalConfigUnavailable
        }
        return TerminalConfigStore(path: path)
    }

    private func readTerminalConfigRaw(key: String) -> String {
        guard let store = try? terminalStore(),
              let raw = try? store.readValue(forKey: key) else {
            return ""
        }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func writeTerminalConfigRaw(key: String, value: String) throws -> AdeckSettingApplyOutcome {
        let store = try terminalStore()
        try store.writeValue(value, forKey: key)
        reloadTerminalConfig()
        refreshSettingsUI()
        return AdeckSettingApplyOutcome(applied: true)
    }

    // MARK: - Dynamic Descriptors

    private func filePreviewCategoryDescriptor(
        for category: FilePreviewCategory
    ) -> AdeckSettingDescriptor {
        let key = "file-preview.\(category.rawValue)"
        let storageKey = FilePreviewSettings.key(for: category)
        return AdeckSettingDescriptor(
            key: key,
            aliases: [storageKey],
            category: .filePreview,
            valueType: .bool,
            effect: .instant,
            defaultValue: .bool(FilePreviewSettings.defaultEnabled),
            backing: .userDefaults(storageKey),
            description: "Enable in-app file preview for \(category.rawValue) files.",
            getter: { [defaults] in
                .bool(FilePreviewSettings.isEnabled(category, defaults: defaults))
            },
            setter: { [defaults] value in
                guard case .bool(let enabled) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected bool")
                }
                FilePreviewSettings.setEnabled(enabled, for: category, defaults: defaults)
                if let group = FilePreviewSettings.formatGroups.first(where: { $0.category == category }) {
                    for format in group.formats {
                        FilePreviewSettings.setEnabled(enabled, forFormat: format, defaults: defaults)
                    }
                }
                return AdeckSettingApplyOutcome()
            },
            resetter: { [defaults] in
                defaults.removeObject(forKey: storageKey)
                if let group = FilePreviewSettings.formatGroups.first(where: { $0.category == category }) {
                    for format in group.formats {
                        defaults.removeObject(forKey: FilePreviewSettings.key(forFormat: format))
                    }
                }
                defaults.synchronize()
                return AdeckSettingApplyOutcome()
            }
        )
    }

    private func filePreviewFormatDescriptor(
        format: String,
        category: FilePreviewCategory
    ) -> AdeckSettingDescriptor {
        let key = "file-preview.format.\(format)"
        let storageKey = FilePreviewSettings.key(forFormat: format)
        return AdeckSettingDescriptor(
            key: key,
            aliases: [storageKey],
            category: .filePreview,
            valueType: .bool,
            effect: .instant,
            defaultValue: .bool(FilePreviewSettings.defaultEnabled),
            backing: .userDefaults(storageKey),
            description: "Enable in-app file preview for .\(format) files.",
            getter: { [defaults] in
                .bool(FilePreviewSettings.isEnabled(format: format, category: category, defaults: defaults))
            },
            setter: { [defaults] value in
                guard case .bool(let enabled) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected bool")
                }
                FilePreviewSettings.setEnabled(enabled, forFormat: format, defaults: defaults)
                return AdeckSettingApplyOutcome()
            },
            resetter: { [defaults] in
                defaults.removeObject(forKey: storageKey)
                defaults.synchronize()
                return AdeckSettingApplyOutcome()
            }
        )
    }

    private func terminalKeybindDescriptor(for spec: TerminalKeybindSpec) -> AdeckSettingDescriptor {
        let key = "terminal.keybind.\(spec.action)"
        let defaultTrigger = spec.primaryDefaultTrigger ?? ""
        return AdeckSettingDescriptor(
            key: key,
            aliases: spec.aliases.map { "terminal.keybind.\($0)" },
            category: .terminalKeybindings,
            valueType: .string,
            effect: .instant,
            defaultValue: .string(defaultTrigger),
            backing: .custom("keybind:\(spec.action)"),
            description: "Ghostty keybinding trigger for '\(spec.action)' (use 'disabled' to unbind, or 'reset' to restore default).",
            getter: { [weak self] in
                guard let self, let store = try? self.terminalStore() else {
                    return .string(defaultTrigger)
                }
                switch try? store.readManagedKeybind(action: spec.action) {
                case .custom(let trigger): return .string(trigger)
                case .disabled: return .string("disabled")
                case nil: return .string(defaultTrigger)
                }
            },
            setter: { [weak self] value in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                guard case .string(let raw) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected keybind trigger string")
                }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let store = try self.terminalStore()
                let override: TerminalKeybindOverride?
                if trimmed.isEmpty || trimmed.caseInsensitiveCompare("default") == .orderedSame {
                    override = nil
                } else if trimmed.caseInsensitiveCompare("disabled") == .orderedSame
                    || trimmed.caseInsensitiveCompare("unbind") == .orderedSame {
                    override = spec.defaultTriggers.isEmpty ? nil : .disabled
                } else {
                    guard let parsed = GhosttyKeybindSyntax.parseTrigger(trimmed) else {
                        throw AdeckSettingsError.invalidValue(
                            key: key,
                            message: "invalid Ghostty keybind trigger '\(trimmed)'"
                        )
                    }
                    if let def = spec.primaryDefaultTrigger,
                       GhosttyKeybindSyntax.parseTrigger(def)?.canonicalString == parsed.canonicalString {
                        override = nil
                    } else {
                        override = .custom(parsed.canonicalString)
                    }
                }
                try store.writeManagedKeybind(action: spec.action, override: override)
                self.reloadTerminalConfig()
                self.refreshSettingsUI()
                return AdeckSettingApplyOutcome()
            },
            resetter: { [weak self] in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                let store = try self.terminalStore()
                try store.writeManagedKeybind(action: spec.action, override: nil)
                self.reloadTerminalConfig()
                self.refreshSettingsUI()
                return AdeckSettingApplyOutcome()
            }
        )
    }

    private func arbitraryTerminalConfigDescriptor(ghosttyKey: String) -> AdeckSettingDescriptor {
        let key = "terminal.\(ghosttyKey)"
        return AdeckSettingDescriptor(
            key: key,
            aliases: [],
            category: .terminalAppearance,
            valueType: .string,
            effect: .instant,
            defaultValue: .string(""),
            backing: .terminalConfig(ghosttyKey),
            description: "Raw Ghostty terminal configuration option '\(ghosttyKey)'.",
            getter: { [weak self] in
                .string(self?.readTerminalConfigRaw(key: ghosttyKey) ?? "")
            },
            setter: { [weak self] value in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                guard case .string(let raw) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected string")
                }
                return try self.writeTerminalConfigRaw(key: ghosttyKey, value: raw)
            },
            resetter: { [weak self] in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                return try self.writeTerminalConfigRaw(key: ghosttyKey, value: "")
            }
        )
    }

    // MARK: - Built-In Descriptors (Exhaustive Switch)

    private func builtInDescriptor(for id: AdeckBuiltInSettingID) -> AdeckSettingDescriptor {
        switch id {
        // MARK: General
        case .generalLanguage:
            return AdeckSettingDescriptor(
                key: "general.language",
                aliases: ["language", AdeckAppLanguage.defaultsKey],
                category: .general,
                valueType: .enumeration(AdeckAppLanguage.allCases.map(\.rawValue)),
                effect: .restart,
                defaultValue: .string(AdeckAppLanguage.english.rawValue),
                backing: .userDefaults(AdeckAppLanguage.defaultsKey),
                description: "Application display language (en | zh-Hans).",
                restartReason: "localized UI bundles are loaded at app startup",
                getter: { [defaults] in
                    .string(AdeckAppLanguage.normalize(defaults.string(forKey: AdeckAppLanguage.defaultsKey)).rawValue)
                },
                setter: { [defaults] value in
                    guard case .string(let raw) = value else {
                        throw AdeckSettingsError.invalidValue(key: "general.language", message: "expected en or zh-Hans")
                    }
                    let normalized = AdeckAppLanguage.normalize(raw)
                    defaults.set(normalized.rawValue, forKey: AdeckAppLanguage.defaultsKey)
                    return AdeckSettingApplyOutcome()
                }
            )

        case .generalLaunchAtLogin:
            return AdeckSettingDescriptor(
                key: "general.launch-at-login",
                aliases: ["launch-at-login", SettingsKey.launchAtLogin],
                category: .general,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(true),
                backing: .userDefaults(SettingsKey.launchAtLogin),
                description: "Automatically launch Adeck when signing in to macOS.",
                getter: { [readLaunchAtLogin] in .bool(readLaunchAtLogin()) },
                setter: { [applyLaunchAtLogin] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(key: "general.launch-at-login", message: "expected bool")
                    }
                    switch applyLaunchAtLogin(enabled) {
                    case .updated:
                        return AdeckSettingApplyOutcome()
                    case .requiresApproval:
                        return AdeckSettingApplyOutcome(
                            applied: true,
                            notice: "Launch at Login requires approval in macOS System Settings > General > Login Items."
                        )
                    case .failed(let error):
                        throw AdeckSettingsError.applyFailed(error.localizedDescription)
                    }
                }
            )

        case .generalOnboardingBubblesEnabled:
            return AdeckSettingDescriptor(
                key: "onboarding.bubbles-enabled",
                aliases: ["floating-bubbles", "onboarding-tips", FloatingBubbleSettings.enabledKey],
                category: .general,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(true),
                backing: .userDefaults(FloatingBubbleSettings.enabledKey),
                description: "Show non-blocking contextual floating guidance bubbles.",
                getter: { [defaults] in
                    .bool(FloatingBubbleSettings.isEnabled(defaults: defaults))
                },
                setter: { [defaults] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(
                            key: "onboarding.bubbles-enabled",
                            message: "expected bool"
                        )
                    }
                    FloatingBubbleSettings.setEnabled(enabled, defaults: defaults)
                    return AdeckSettingApplyOutcome()
                }
            )

        case .generalKeepAwake:
            return AdeckSettingDescriptor(
                key: "general.keep-awake",
                aliases: ["keep-awake", KeepAwakeSettings.modeKey],
                category: .general,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(true),
                backing: .userDefaults(KeepAwakeSettings.modeKey),
                description: "Prevent macOS system idle sleep while Adeck is running.",
                getter: { [defaults] in .bool(KeepAwakeSettings.isEnabled(defaults: defaults)) },
                setter: { [defaults] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(key: "general.keep-awake", message: "expected bool")
                    }
                    KeepAwakeSettings.setEnabled(enabled, defaults: defaults)
                    return AdeckSettingApplyOutcome()
                }
            )

        case .generalKeepAwakePreventDisplaySleep:
            return AdeckSettingDescriptor(
                key: "general.keep-awake.prevent-display-sleep",
                aliases: ["prevent-display-sleep", KeepAwakeSettings.preventDisplaySleepKey],
                category: .general,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(false),
                backing: .userDefaults(KeepAwakeSettings.preventDisplaySleepKey),
                description: "Also keep the display awake while Keep Awake is active.",
                getter: { [defaults] in .bool(KeepAwakeSettings.isPreventDisplaySleepEnabled(defaults: defaults)) },
                setter: { [defaults] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(
                            key: "general.keep-awake.prevent-display-sleep",
                            message: "expected bool"
                        )
                    }
                    KeepAwakeSettings.setPreventDisplaySleep(enabled, defaults: defaults)
                    return AdeckSettingApplyOutcome()
                }
            )

        // MARK: Terminal Appearance
        case .terminalFontFamily:
            return terminalStringDescriptor(
                ghosttyKey: "font-family",
                category: .terminalAppearance,
                effect: .instant,
                defaultValue: "",
                description: "Primary terminal font family name (empty restores Ghostty default)."
            )

        case .terminalFontSize:
            return terminalDoubleDescriptor(
                ghosttyKey: "font-size",
                category: .terminalAppearance,
                effect: .instant,
                defaultValue: 13.0,
                min: 6.0,
                max: 72.0,
                format: { $0.rounded() == $0 ? "\(Int($0.rounded()))" : String(format: "%.1f", $0) },
                description: "Terminal font size in points."
            )

        case .terminalTheme:
            return terminalStringDescriptor(
                ghosttyKey: "theme",
                category: .terminalAppearance,
                effect: .instant,
                defaultValue: "",
                description: "Terminal theme name or adaptive expression (e.g. 'light:Catppuccin Latte,dark:Catppuccin Mocha')."
            )

        case .terminalWindowColorSpace:
            return terminalEnumDescriptor(
                ghosttyKey: "window-colorspace",
                category: .terminalAppearance,
                effect: .newWindow,
                allowed: ["srgb", "display-p3"],
                defaultValue: "srgb",
                emptyMapsToDefault: true,
                description: "Color space used by terminal windows (srgb | display-p3)."
            )

        case .terminalBackgroundOpacity:
            return terminalDoubleDescriptor(
                ghosttyKey: "background-opacity",
                category: .terminalAppearance,
                effect: .restart,
                defaultValue: 1.0,
                min: 0.0,
                max: 1.0,
                format: { String(format: "%.2f", $0) },
                description: "Terminal background opacity from 0.0 to 1.0.",
                restartReason: "window transparency backing layers are created at app launch"
            )

        case .terminalBackgroundOpacityCells:
            return terminalBoolDescriptor(
                ghosttyKey: "background-opacity-cells",
                category: .terminalAppearance,
                effect: .instant,
                defaultValue: false,
                description: "Apply background opacity to cells with explicit background colors."
            )

        case .terminalBackgroundBlur:
            return AdeckSettingDescriptor(
                key: "terminal.background-blur",
                aliases: ["background-blur"],
                category: .terminalAppearance,
                valueType: .string,
                effect: .instant,
                defaultValue: .string("false"),
                backing: .terminalConfig("background-blur"),
                description: "Background blur mode (false | true | macos-glass-regular | macos-glass-clear | 0..100).",
                getter: { [weak self] in
                    let raw = self?.readTerminalConfigRaw(key: "background-blur") ?? ""
                    return .string(raw.isEmpty ? "false" : raw)
                },
                setter: { [weak self] value in
                    guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                    guard case .string(let raw) = value else {
                        throw AdeckSettingsError.invalidValue(key: "terminal.background-blur", message: "expected string")
                    }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    let validKeywords: Set<String> = [
                        "", "false", "true", "macos-glass-regular", "macos-glass-clear",
                    ]
                    if !validKeywords.contains(trimmed) {
                        guard let radius = Int(trimmed), (0...100).contains(radius) else {
                            throw AdeckSettingsError.invalidValue(
                                key: "terminal.background-blur",
                                message: "expected false, true, macos-glass-regular, macos-glass-clear, or integer 0..100"
                            )
                        }
                    }
                    let serialized = (trimmed == "false") ? "" : trimmed
                    return try self.writeTerminalConfigRaw(key: "background-blur", value: serialized)
                },
                resetter: { [weak self] in
                    guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                    return try self.writeTerminalConfigRaw(key: "background-blur", value: "")
                }
            )

        case .terminalMinimumContrast:
            return terminalDoubleDescriptor(
                ghosttyKey: "minimum-contrast",
                category: .terminalAppearance,
                effect: .instant,
                defaultValue: 1.0,
                min: 1.0,
                max: 21.0,
                format: { String(format: "%.1f", $0) },
                description: "Minimum WCAG contrast ratio between foreground and background (1.0..21.0)."
            )

        case .terminalCursorStyle:
            return terminalEnumDescriptor(
                ghosttyKey: "cursor-style",
                category: .terminalAppearance,
                effect: .instant,
                allowed: ["block", "bar", "underline", "block_hollow"],
                defaultValue: "block",
                emptyMapsToDefault: true,
                description: "Terminal cursor shape (block | bar | underline | block_hollow)."
            )

        case .terminalCursorStyleBlink:
            return terminalEnumDescriptor(
                ghosttyKey: "cursor-style-blink",
                category: .terminalAppearance,
                effect: .instant,
                allowed: ["auto", "true", "false"],
                defaultValue: "auto",
                emptyMapsToDefault: true,
                description: "Cursor blink override (auto | true | false)."
            )

        case .terminalUnfocusedSplitOpacity:
            return terminalDoubleDescriptor(
                ghosttyKey: "unfocused-split-opacity",
                category: .terminalAppearance,
                effect: .instant,
                defaultValue: 0.7,
                min: 0.15,
                max: 1.0,
                format: { String(format: "%.2f", $0) },
                description: "Opacity of unfocused terminal splits (0.15..1.0)."
            )

        case .terminalFontThicken:
            return terminalBoolDescriptor(
                ghosttyKey: "font-thicken",
                category: .terminalAppearance,
                effect: .instant,
                defaultValue: false,
                description: "Draw terminal glyphs slightly thicker on macOS."
            )

        case .terminalFontThickenStrength:
            return terminalIntDescriptor(
                ghosttyKey: "font-thicken-strength",
                category: .terminalAppearance,
                effect: .instant,
                defaultValue: 255,
                min: 0,
                max: 255,
                description: "Glyph thickening strength (0..255)."
            )

        // MARK: Terminal Window & Layout
        case .terminalMacosTitlebarStyle:
            return terminalEnumDescriptor(
                ghosttyKey: "macos-titlebar-style",
                category: .terminalWindow,
                effect: .newWindow,
                allowed: ["native", "transparent", "tabs", "hidden"],
                defaultValue: "transparent",
                emptyMapsToDefault: false,
                description: "macOS window titlebar style (native | transparent | tabs | hidden)."
            )

        case .terminalOpenToolPanelsInTabs:
            return AdeckSettingDescriptor(
                key: "terminal.open-tool-panels-in-tabs",
                aliases: ["open-tool-panels-in-tabs", EmbeddedToolTabsSettings.enabledKey],
                category: .terminalWindow,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(EmbeddedToolTabsSettings.defaultEnabled),
                backing: .userDefaults(EmbeddedToolTabsSettings.enabledKey),
                description: "Open File Preview, Git Diff, and Agent Session panels as top tabs inside the terminal window.",
                getter: { [defaults] in .bool(EmbeddedToolTabsSettings.isEnabled(defaults: defaults)) },
                setter: { [defaults] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(
                            key: "terminal.open-tool-panels-in-tabs",
                            message: "expected bool"
                        )
                    }
                    EmbeddedToolTabsSettings.setEnabled(enabled, defaults: defaults)
                    return AdeckSettingApplyOutcome()
                }
            )

        case .terminalTabCloseReturnOrder:
            return AdeckSettingDescriptor(
                key: "terminal.tab-close-return-order",
                aliases: ["tab-close-return-order", TabNavigationSettings.closeReturnOrderKey],
                category: .terminalWindow,
                valueType: .enumeration(TabCloseReturnOrder.allCases.map(\.rawValue)),
                effect: .instant,
                defaultValue: .string(TabNavigationSettings.defaultCloseReturnOrder.rawValue),
                backing: .userDefaults(TabNavigationSettings.closeReturnOrderKey),
                description: "Tab activation order when closing the active tab (last_visited | natural).",
                getter: { [defaults] in
                    .string(TabNavigationSettings.closeReturnOrder(defaults: defaults).rawValue)
                },
                setter: { [defaults] value in
                    guard case .string(let raw) = value,
                          let order = TabCloseReturnOrder(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
                        throw AdeckSettingsError.invalidValue(
                            key: "terminal.tab-close-return-order",
                            message: "expected one of: last_visited, natural"
                        )
                    }
                    TabNavigationSettings.setCloseReturnOrder(order, defaults: defaults)
                    return AdeckSettingApplyOutcome()
                }
            )

        case .terminalSidebarTreeGuideWidth:
            return AdeckSettingDescriptor(
                key: "terminal.sidebar-tree-guide-width",
                aliases: [
                    "sidebar-tree-guide-width",
                    "sidebar.tree-guide-width",
                    SidebarAppearanceSettings.treeGuideWidthKey,
                ],
                category: .terminalWindow,
                valueType: .double(
                    min: SidebarAppearanceSettings.minTreeGuideWidth,
                    max: SidebarAppearanceSettings.maxTreeGuideWidth
                ),
                effect: .instant,
                defaultValue: .double(SidebarAppearanceSettings.defaultTreeGuideWidth),
                backing: .userDefaults(SidebarAppearanceSettings.treeGuideWidthKey),
                description: "Width in points (0 to 4, 0.5pt steps; 0 hides) of the colored vertical tree guide lines in the left sidebar for Bots and Projects.",
                getter: { [defaults] in
                    .double(SidebarAppearanceSettings.treeGuideWidth(defaults: defaults))
                },
                setter: { [defaults] value in
                    let parsed: Double
                    switch value {
                    case .double(let d):
                        parsed = d
                    case .int(let i):
                        parsed = Double(i)
                    default:
                        throw AdeckSettingsError.invalidValue(
                            key: "terminal.sidebar-tree-guide-width",
                            message: "expected number between 0 and 4"
                        )
                    }
                    guard parsed >= SidebarAppearanceSettings.minTreeGuideWidth,
                          parsed <= SidebarAppearanceSettings.maxTreeGuideWidth else {
                        throw AdeckSettingsError.invalidValue(
                            key: "terminal.sidebar-tree-guide-width",
                            message: "expected value between 0 and 4"
                        )
                    }
                    SidebarAppearanceSettings.setTreeGuideWidth(parsed, defaults: defaults)
                    return AdeckSettingApplyOutcome()
                },
                resetter: { [defaults] in
                    defaults.removeObject(forKey: SidebarAppearanceSettings.treeGuideWidthKey)
                    NotificationCenter.default.post(
                        name: SidebarAppearanceSettings.didChangeNotification,
                        object: defaults
                    )
                    return AdeckSettingApplyOutcome()
                }
            )

        case .terminalWindowPaddingX:
            return terminalIntDescriptor(
                ghosttyKey: "window-padding-x",
                category: .terminalWindow,
                effect: .newWindow,
                defaultValue: 2,
                min: 0,
                max: 200,
                description: "Horizontal terminal window padding in points."
            )

        case .terminalWindowPaddingY:
            return terminalIntDescriptor(
                ghosttyKey: "window-padding-y",
                category: .terminalWindow,
                effect: .newWindow,
                defaultValue: 2,
                min: 0,
                max: 200,
                description: "Vertical terminal window padding in points."
            )

        case .terminalWindowPaddingBalance:
            return terminalEnumDescriptor(
                ghosttyKey: "window-padding-balance",
                category: .terminalWindow,
                effect: .newWindow,
                allowed: ["false", "true", "equal"],
                defaultValue: "false",
                emptyMapsToDefault: true,
                description: "Distribute leftover window space evenly across padding (false | true | equal)."
            )

        case .terminalWindowPaddingColor:
            return terminalEnumDescriptor(
                ghosttyKey: "window-padding-color",
                category: .terminalWindow,
                effect: .newWindow,
                allowed: ["background", "extend", "extend-always"],
                defaultValue: "background",
                emptyMapsToDefault: true,
                description: "Color fill strategy for window padding (background | extend | extend-always)."
            )

        case .terminalMouseHideWhileTyping:
            return terminalBoolDescriptor(
                ghosttyKey: "mouse-hide-while-typing",
                category: .terminalWindow,
                effect: .instant,
                defaultValue: false,
                description: "Hide the mouse pointer while typing in the terminal."
            )

        case .terminalQuickTerminalPosition:
            return terminalEnumDescriptor(
                ghosttyKey: "quick-terminal-position",
                category: .terminalWindow,
                effect: .instant,
                allowed: ["top", "bottom", "left", "right", "center"],
                defaultValue: "top",
                emptyMapsToDefault: true,
                description: "Screen edge where the Quick Terminal appears."
            )

        case .terminalQuickTerminalScreen:
            return terminalEnumDescriptor(
                ghosttyKey: "quick-terminal-screen",
                category: .terminalWindow,
                effect: .instant,
                allowed: ["main", "mouse", "macos-menu-bar"],
                defaultValue: "main",
                emptyMapsToDefault: true,
                description: "Display where the Quick Terminal opens (main | mouse | macos-menu-bar)."
            )

        case .terminalQuickTerminalAutohide:
            return terminalBoolDescriptor(
                ghosttyKey: "quick-terminal-autohide",
                category: .terminalWindow,
                effect: .instant,
                defaultValue: true,
                description: "Automatically hide the Quick Terminal when it loses focus."
            )

        // MARK: Terminal Input & Safety
        case .terminalMacosOptionAsAlt:
            return terminalEnumDescriptor(
                ghosttyKey: "macos-option-as-alt",
                category: .terminalInput,
                effect: .instant,
                allowed: ["auto", "true", "false", "left", "right"],
                defaultValue: "auto",
                emptyMapsToDefault: true,
                description: "Treat macOS Option key(s) as Alt/Meta (auto | true | false | left | right)."
            )

        case .terminalCopyOnSelect:
            return terminalEnumDescriptor(
                ghosttyKey: "copy-on-select",
                category: .terminalInput,
                effect: .instant,
                allowed: ["none", "clipboard", "primary", "both", "false", "true"],
                defaultValue: "none",
                emptyMapsToDefault: true,
                description: "Automatically copy selected terminal text (none | clipboard | primary | both)."
            )

        case .terminalClipboardPasteProtection:
            return terminalBoolDescriptor(
                ghosttyKey: "clipboard-paste-protection",
                category: .terminalInput,
                effect: .instant,
                defaultValue: true,
                description: "Warn before pasting potentially dangerous multi-line commands."
            )

        case .terminalConfirmCloseSurface:
            return terminalEnumDescriptor(
                ghosttyKey: "confirm-close-surface",
                category: .terminalInput,
                effect: .instant,
                allowed: ["true", "false", "always"],
                defaultValue: "true",
                emptyMapsToDefault: true,
                description: "Confirm before closing a terminal surface (true | false | always)."
            )

        case .terminalAutosuggestion:
            return terminalBoolDescriptor(
                ghosttyKey: "autosuggestion",
                category: .terminalInput,
                effect: .instant,
                defaultValue: true,
                description: "Show inline shell command autosuggestions from history."
            )

        case .terminalSessionRestore:
            return terminalBoolDescriptor(
                ghosttyKey: "session-restore",
                category: .terminalInput,
                effect: .instant,
                defaultValue: true,
                description: "Restore terminal tabs and working directories across restarts."
            )

        // MARK: Agents & Automation
        case .agentHooksEnabled:
            return AdeckSettingDescriptor(
                key: "agent.hooks.enabled",
                aliases: ["agent-hooks", AgentHooksSettings.enabledKey],
                category: .agent,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(false),
                backing: .userDefaults(AgentHooksSettings.enabledKey),
                description: "Enable Agent Hooks for live Agent Status monitoring and Session History.",
                getter: { [readAgentHooks] in .bool(readAgentHooks()) },
                setter: { [applyAgentHooks] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(key: "agent.hooks.enabled", message: "expected bool")
                    }
                    let ok = await applyAgentHooks(enabled)
                    if enabled && !ok {
                        return AdeckSettingApplyOutcome(
                            applied: true,
                            notice: "Agent Hooks enabled, though one or more CLI hook files could not be installed."
                        )
                    }
                    return AdeckSettingApplyOutcome()
                }
            )

        case .agentHandleApprovalsInStatus:
            return AdeckSettingDescriptor(
                key: "agent.handle-approvals-in-status",
                aliases: [SettingsKey.handleApprovalsInAgentStatus],
                category: .agent,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(SettingsDefaults.handleApprovalsInAgentStatus),
                backing: .userDefaults(SettingsKey.handleApprovalsInAgentStatus),
                description: "Handle CLI permission/question prompts inside Agent Status instead of the terminal.",
                getter: { [defaults] in
                    .bool(Self.readBool(defaults, key: SettingsKey.handleApprovalsInAgentStatus, defaultValue: SettingsDefaults.handleApprovalsInAgentStatus))
                },
                setter: { [defaults, applyHandleApprovals] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(key: "agent.handle-approvals-in-status", message: "expected bool")
                    }
                    defaults.set(enabled, forKey: SettingsKey.handleApprovalsInAgentStatus)
                    applyHandleApprovals(enabled)
                    return AdeckSettingApplyOutcome()
                }
            )

        case .terminalAgentAPI:
            return terminalBoolDescriptor(
                ghosttyKey: "agent-api",
                extraAliases: ["agent.api"],
                category: .agent,
                effect: .restart,
                defaultValue: true,
                description: "Enable the local Unix-domain socket API used by `adeck +ctl`.",
                restartReason: "the Agent Control IPC sockets are bound at app startup"
            )

        case .terminalIsolatedSessionPreview:
            return terminalBoolDescriptor(
                ghosttyKey: "isolated-session-preview",
                extraAliases: ["agent.isolated-session-preview"],
                category: .agent,
                effect: .instant,
                defaultValue: false,
                description: "Open Agent Session previews in an isolated view instead of sharing the terminal window."
            )

        case .agentHistoryFilterEmptySessions:
            return userDefaultsBoolDescriptor(
                key: "agent.history.filter-empty-sessions",
                aliases: ["filter-empty-sessions", AgentHistorySettings.filterEmptySessionsKey],
                storageKey: AgentHistorySettings.filterEmptySessionsKey,
                category: .agent,
                defaultValue: AgentHistorySettings.filterEmptySessionsDefault,
                description: "Hide empty Agent sessions from the session history sidebar."
            )

        case .agentVisualStreamingOutputEnabled:
            return userDefaultsBoolDescriptor(
                key: "agent.visual.streaming-output",
                aliases: ["visual-agent-streaming-output", VisualAgentSettings.streamingOutputEnabledKey],
                storageKey: VisualAgentSettings.streamingOutputEnabledKey,
                category: .agent,
                defaultValue: VisualAgentSettings.streamingOutputEnabledDefault,
                description: "Stream replies live via AdeckDaemon for new visual Agent sessions; switching back to Terminal is disabled after launch."
            )

        case .agentStatusBarShowTerminal:
            return userDefaultsBoolDescriptor(
                key: "agent.status-bar.show-terminal",
                aliases: [SettingsKey.statusBarShowTerminal],
                storageKey: SettingsKey.statusBarShowTerminal,
                category: .agent,
                defaultValue: SettingsDefaults.statusBarShowTerminal,
                description: "Show terminal Agent sessions in the top status bar.",
                onDidChange: { AgentStatusPresentationSettings.postDidChange() }
            )

        case .agentStatusBarShowBot:
            return userDefaultsBoolDescriptor(
                key: "agent.status-bar.show-bot",
                aliases: [SettingsKey.statusBarShowBot],
                storageKey: SettingsKey.statusBarShowBot,
                category: .agent,
                defaultValue: SettingsDefaults.statusBarShowBot,
                description: "Show AdeckDaemon Bot tasks in the top status bar.",
                onDidChange: { AgentStatusPresentationSettings.postDidChange() }
            )

        case .agentStatusBarAutoExpandOnCompletion:
            return userDefaultsBoolDescriptor(
                key: "agent.status-bar.auto-expand-on-completion",
                aliases: [SettingsKey.autoExpandOnCompletion],
                storageKey: SettingsKey.autoExpandOnCompletion,
                category: .agent,
                defaultValue: SettingsDefaults.autoExpandOnCompletion,
                description: "Automatically show completion notifications when Agent tasks finish.",
                onDidChange: { AgentStatusPresentationSettings.postDidChange() }
            )

        case .agentStatusBarNotifyTerminal:
            return userDefaultsBoolDescriptor(
                key: "agent.status-bar.notify-terminal",
                aliases: [SettingsKey.statusBarNotifyTerminal],
                storageKey: SettingsKey.statusBarNotifyTerminal,
                category: .agent,
                defaultValue: SettingsDefaults.statusBarNotifyTerminal,
                description: "Notify when terminal Agent tasks complete.",
                onDidChange: { AgentStatusPresentationSettings.postDidChange() }
            )

        case .agentStatusBarNotifyBot:
            return userDefaultsBoolDescriptor(
                key: "agent.status-bar.notify-bot",
                aliases: [SettingsKey.statusBarNotifyBot],
                storageKey: SettingsKey.statusBarNotifyBot,
                category: .agent,
                defaultValue: SettingsDefaults.statusBarNotifyBot,
                description: "Notify when AdeckDaemon Bot tasks complete.",
                onDidChange: { AgentStatusPresentationSettings.postDidChange() }
            )

        case .agentStatusBarSmartSuppress:
            return userDefaultsBoolDescriptor(
                key: "agent.status-bar.smart-suppress",
                aliases: [SettingsKey.smartSuppress],
                storageKey: SettingsKey.smartSuppress,
                category: .agent,
                defaultValue: SettingsDefaults.smartSuppress,
                description: "Suppress completion notifications when the relevant terminal or conversation is already focused."
            )

        case .agentPluginSessionMode:
            return userDefaultsEnumDescriptor(
                key: "agent.plugin-session-mode",
                aliases: [SettingsKey.pluginSessionMode],
                storageKey: SettingsKey.pluginSessionMode,
                category: .agent,
                allowed: ["separate", "merge", "hide"],
                defaultValue: SettingsDefaults.pluginSessionMode,
                description: "How plugin-owned Agent sessions are displayed (separate | merge | hide).",
                onDidChange: { [applyPluginSessionMode] in applyPluginSessionMode() }
            )

        case .agentSessionTimeout:
            return userDefaultsIntDescriptor(
                key: "agent.session-timeout",
                aliases: [SettingsKey.sessionTimeout],
                storageKey: SettingsKey.sessionTimeout,
                category: .agent,
                defaultValue: SettingsDefaults.sessionTimeout,
                min: 0,
                max: 1440,
                description: "Idle session cleanup timeout in minutes (0 disables automatic cleanup)."
            )

        case .agentRotationInterval:
            return userDefaultsIntDescriptor(
                key: "agent.rotation-interval",
                aliases: [SettingsKey.rotationInterval],
                storageKey: SettingsKey.rotationInterval,
                category: .agent,
                defaultValue: SettingsDefaults.rotationInterval,
                min: 1,
                max: 60,
                description: "Status bar session rotation interval in seconds."
            )

        case .agentMaxToolHistory:
            return userDefaultsIntDescriptor(
                key: "agent.max-tool-history",
                aliases: [SettingsKey.maxToolHistory],
                storageKey: SettingsKey.maxToolHistory,
                category: .agent,
                defaultValue: SettingsDefaults.maxToolHistory,
                min: 5,
                max: 500,
                description: "Maximum number of tool call entries retained per Agent session."
            )

        case .agentAutoApproveTools:
            return userDefaultsStringDescriptor(
                key: "agent.auto-approve-tools",
                aliases: [SettingsKey.autoApproveTools],
                storageKey: SettingsKey.autoApproveTools,
                category: .agent,
                defaultValue: SettingsDefaults.autoApproveTools,
                description: "Comma-separated list of tool names to auto-approve in Agent Status."
            )

        case .agentExcludedHookCwdSubstrings:
            return userDefaultsStringDescriptor(
                key: "agent.excluded-hook-cwd-substrings",
                aliases: [SettingsKey.excludedHookCwdSubstrings],
                storageKey: SettingsKey.excludedHookCwdSubstrings,
                category: .agent,
                defaultValue: SettingsDefaults.excludedHookCwdSubstrings,
                description: "Comma-separated cwd substrings whose hook events are ignored."
            )

        case .agentWebhookEnabled:
            return userDefaultsBoolDescriptor(
                key: "agent.webhook.enabled",
                aliases: [SettingsKey.webhookEnabled],
                storageKey: SettingsKey.webhookEnabled,
                category: .agent,
                defaultValue: SettingsDefaults.webhookEnabled,
                description: "Forward Agent hook events to an external webhook URL."
            )

        case .agentWebhookURL:
            return userDefaultsStringDescriptor(
                key: "agent.webhook.url",
                aliases: [SettingsKey.webhookURL],
                storageKey: SettingsKey.webhookURL,
                category: .agent,
                defaultValue: SettingsDefaults.webhookURL,
                description: "Destination URL for outgoing Agent hook webhooks."
            )

        case .agentWebhookEventFilter:
            return userDefaultsStringDescriptor(
                key: "agent.webhook.event-filter",
                aliases: [SettingsKey.webhookEventFilter],
                storageKey: SettingsKey.webhookEventFilter,
                category: .agent,
                defaultValue: SettingsDefaults.webhookEventFilter,
                description: "Comma-separated allow-list of hook event names for webhooks (empty forwards all)."
            )

        // MARK: File Preview
        case .filePreviewAll:
            return AdeckSettingDescriptor(
                key: "file-preview.all",
                category: .filePreview,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(FilePreviewSettings.defaultEnabled),
                backing: .custom("file-preview.all"),
                description: "Enable or disable in-app file preview for all supported formats.",
                getter: { [defaults] in
                    let allOn = FilePreviewSettings.formatGroups.allSatisfy { group in
                        group.formats.allSatisfy {
                            FilePreviewSettings.isEnabled(format: $0, category: group.category, defaults: defaults)
                        }
                    }
                    return .bool(allOn)
                },
                setter: { [defaults] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(key: "file-preview.all", message: "expected bool")
                    }
                    for category in FilePreviewCategory.allCases {
                        FilePreviewSettings.setEnabled(enabled, for: category, defaults: defaults)
                    }
                    for format in FilePreviewSettings.allFormats {
                        FilePreviewSettings.setEnabled(enabled, forFormat: format, defaults: defaults)
                    }
                    return AdeckSettingApplyOutcome()
                },
                resetter: { [defaults] in
                    FilePreviewSettings.reset(defaults: defaults)
                    return AdeckSettingApplyOutcome()
                }
            )

        // MARK: QuickPalette
        case .quickPaletteEnabled:
            return userDefaultsBoolDescriptor(
                key: "quick-palette.enabled",
                aliases: ["AgenticLauncherEnabled"],
                storageKey: "AgenticLauncherEnabled",
                category: .quickPalette,
                defaultValue: true,
                description: "Enable the QuickPalette launcher."
            )

        case .quickPaletteHotkeyKeyCode:
            return userDefaultsIntDescriptor(
                key: "quick-palette.hotkey-key-code",
                aliases: ["AgenticLauncher.hotkeyKeyCode"],
                storageKey: "AgenticLauncher.hotkeyKeyCode",
                category: .quickPalette,
                defaultValue: 49,
                min: 0,
                max: 255,
                description: "Virtual key code for the QuickPalette global hotkey (default 49 = Space).",
                onDidChange: {
                    NotificationCenter.default.post(name: Self.agenticLauncherHotkeyDidChange, object: nil)
                }
            )

        case .quickPaletteHotkeyModifiers:
            return userDefaultsIntDescriptor(
                key: "quick-palette.hotkey-modifiers",
                aliases: ["AgenticLauncher.hotkeyModifiers"],
                storageKey: "AgenticLauncher.hotkeyModifiers",
                category: .quickPalette,
                defaultValue: 2304,
                min: 0,
                max: nil,
                description: "Carbon modifier mask for the QuickPalette global hotkey.",
                onDidChange: {
                    NotificationCenter.default.post(name: Self.agenticLauncherHotkeyDidChange, object: nil)
                }
            )

        case .quickPaletteFeatureFileSearch:
            return userDefaultsBoolDescriptor(
                key: "quick-palette.feature.file-search",
                aliases: ["AgenticLauncher.featureFileSearch"],
                storageKey: "AgenticLauncher.featureFileSearch",
                category: .quickPalette,
                defaultValue: true,
                description: "Enable File Search inside QuickPalette."
            )

        case .quickPaletteFeatureSlashSkills:
            return userDefaultsBoolDescriptor(
                key: "quick-palette.feature.slash-skills",
                aliases: ["AgenticLauncher.featureSlashSkills"],
                storageKey: "AgenticLauncher.featureSlashSkills",
                category: .quickPalette,
                defaultValue: false,
                description: "Enable typing '/' in QuickPalette to search and run Agent skills."
            )

        case .quickPaletteFeatureNotes:
            return userDefaultsBoolDescriptor(
                key: "quick-palette.feature.notes",
                aliases: ["AgenticLauncher.featureNotes"],
                storageKey: "AgenticLauncher.featureNotes",
                category: .quickPalette,
                defaultValue: true,
                description: "Enable Notes inside QuickPalette."
            )

        case .quickPaletteFeatureSystemActions:
            return userDefaultsBoolDescriptor(
                key: "quick-palette.feature.system-actions",
                aliases: ["AgenticLauncher.featureSystemActions"],
                storageKey: "AgenticLauncher.featureSystemActions",
                category: .quickPalette,
                defaultValue: true,
                description: "Enable macOS System Actions inside QuickPalette."
            )

        case .quickPaletteFeatureWindowCommands:
            return userDefaultsBoolDescriptor(
                key: "quick-palette.feature.window-commands",
                aliases: ["AgenticLauncher.featureWindowCommands"],
                storageKey: "AgenticLauncher.featureWindowCommands",
                category: .quickPalette,
                defaultValue: true,
                description: "Enable Window Management commands inside QuickPalette."
            )

        case .quickPaletteFeatureHyperKey:
            return userDefaultsBoolDescriptor(
                key: "quick-palette.feature.hyper-key",
                aliases: ["AgenticLauncher.featureHyperKey"],
                storageKey: "AgenticLauncher.featureHyperKey",
                category: .quickPalette,
                defaultValue: false,
                description: "Enable Caps Lock Hyper Key remapping.",
                onDidChange: {
                    NotificationCenter.default.post(name: Self.agenticLauncherFeaturesDidChange, object: nil)
                }
            )

        case .quickPaletteFeatureInputSource:
            return userDefaultsBoolDescriptor(
                key: "quick-palette.feature.input-source",
                aliases: ["AgenticLauncher.featureInputSource"],
                storageKey: "AgenticLauncher.featureInputSource",
                category: .quickPalette,
                defaultValue: false,
                description: "Enable automatic per-app input source switching.",
                onDidChange: {
                    NotificationCenter.default.post(name: Self.agenticLauncherFeaturesDidChange, object: nil)
                }
            )

        case .quickPaletteClipboardEnabled:
            return userDefaultsBoolDescriptor(
                key: "quick-palette.clipboard.enabled",
                aliases: ["AgenticLauncher.clipboardMonitorEnabled"],
                storageKey: "AgenticLauncher.clipboardMonitorEnabled",
                category: .quickPalette,
                defaultValue: true,
                description: "Enable QuickPalette clipboard history monitoring."
            )

        case .quickPaletteClipboardMaxText:
            return userDefaultsIntDescriptor(
                key: "quick-palette.clipboard.max-text",
                aliases: ["AgenticLauncher.clipboardMaxText"],
                storageKey: "AgenticLauncher.clipboardMaxText",
                category: .quickPalette,
                defaultValue: 500,
                min: 50,
                max: 5000,
                description: "Maximum text items retained in QuickPalette clipboard history."
            )

        case .quickPaletteClipboardMaxImage:
            return userDefaultsIntDescriptor(
                key: "quick-palette.clipboard.max-image",
                aliases: ["AgenticLauncher.clipboardMaxImage"],
                storageKey: "AgenticLauncher.clipboardMaxImage",
                category: .quickPalette,
                defaultValue: 100,
                min: 10,
                max: 1000,
                description: "Maximum image items retained in QuickPalette clipboard history."
            )

        case .quickPaletteSnippetsEnabled:
            return userDefaultsBoolDescriptor(
                key: "quick-palette.snippets.enabled",
                aliases: ["AgenticLauncher.snippetExpanderEnabled"],
                storageKey: "AgenticLauncher.snippetExpanderEnabled",
                category: .quickPalette,
                defaultValue: true,
                description: "Enable QuickPalette text snippet expansion."
            )

        // MARK: Performance
        case .performanceBackgroundOnlyWhenInactive:
            return userDefaultsBoolDescriptor(
                key: "performance.background-only-when-inactive",
                aliases: [TerminalRenderingSettings.backgroundOnlyWhenInactiveKey],
                storageKey: TerminalRenderingSettings.backgroundOnlyWhenInactiveKey,
                category: .performance,
                defaultValue: TerminalRenderingSettings.backgroundOnlyWhenInactiveDefault,
                description: "Throttle terminal rendering frame rate when Adeck is in the background.",
                onDidChangeWithBool: { enabled in
                    NotificationCenter.default.post(
                        name: TerminalRenderingSettings.didChangeNotification,
                        object: enabled
                    )
                }
            )

        case .performanceMemoryReclamationMB:
            return AdeckSettingDescriptor(
                key: "performance.memory-reclamation-mb",
                aliases: ["memory-reclamation-mb", MemoryReclamationSettings.thresholdMBKey],
                category: .performance,
                valueType: .int(min: MemoryReclamationSettings.autoSentinelMB, max: MemoryReclamationSettings.maximumStepMB),
                effect: .instant,
                defaultValue: .int(MemoryReclamationSettings.autoSentinelMB),
                backing: .userDefaults(MemoryReclamationSettings.thresholdMBKey),
                description: "Memory reclamation threshold in MB (-1 or 'auto', 0 or 'off', or 512..10240).",
                getter: { [defaults] in
                    .int(MemoryReclamationSettings.configuredSettingMB(defaults: defaults))
                },
                setter: { [defaults] value in
                    guard case .int(let raw) = value else {
                        throw AdeckSettingsError.invalidValue(
                            key: "performance.memory-reclamation-mb",
                            message: "expected -1 (auto), 0 (off), or 512..10240"
                        )
                    }
                    let normalized: Int
                    if raw < 0 {
                        normalized = MemoryReclamationSettings.autoSentinelMB
                    } else if raw == 0 {
                        normalized = MemoryReclamationSettings.disabledSentinelMB
                    } else {
                        let step = Double(MemoryReclamationSettings.stepMB)
                        let snapped = Int((Double(raw) / step).rounded()) * MemoryReclamationSettings.stepMB
                        normalized = min(
                            max(snapped, MemoryReclamationSettings.minimumStepMB),
                            MemoryReclamationSettings.maximumStepMB
                        )
                    }
                    defaults.set(normalized, forKey: MemoryReclamationSettings.thresholdMBKey)
                    NotificationCenter.default.post(
                        name: MemoryReclamationSettings.didChangeNotification,
                        object: normalized
                    )
                    return AdeckSettingApplyOutcome()
                }
            )

        case .performanceAgentHibernationEnabled:
            return userDefaultsBoolDescriptor(
                key: "performance.agent-hibernation.enabled",
                aliases: [SettingsKey.agentHibernationEnabled],
                storageKey: SettingsKey.agentHibernationEnabled,
                category: .performance,
                defaultValue: SettingsDefaults.agentHibernationEnabled,
                description: "Hibernate idle Agent terminal tabs to reclaim memory."
            )

        case .performanceAgentHibernationIdleMinutes:
            return userDefaultsIntDescriptor(
                key: "performance.agent-hibernation.idle-minutes",
                aliases: [SettingsKey.agentHibernationIdleMinutes],
                storageKey: SettingsKey.agentHibernationIdleMinutes,
                category: .performance,
                defaultValue: SettingsDefaults.agentHibernationIdleMinutes,
                min: 1,
                max: 1440,
                description: "Idle duration in minutes before hibernating inactive Agent tabs."
            )

        // MARK: Experimental
        case .experimentalAdeckDaemon:
            return AdeckSettingDescriptor(
                key: "experimental.adeck_daemon",
                aliases: [ExperimentalFeaturesSettings.adeckDaemonEnabledKey],
                category: .experimental,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(false),
                backing: .userDefaults(ExperimentalFeaturesSettings.adeckDaemonEnabledKey),
                description: "Enable the experimental AdeckDaemon workspace and channel features.",
                getter: { [readExperimentalAdeckDaemon] in .bool(readExperimentalAdeckDaemon()) },
                setter: { [writeExperimentalAdeckDaemon] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(key: "experimental.adeck_daemon", message: "expected bool")
                    }
                    writeExperimentalAdeckDaemon(enabled)
                    return AdeckSettingApplyOutcome()
                }
            )

        case .experimentalPersonalAIVault:
            return AdeckSettingDescriptor(
                key: "experimental.personal-ai-vault",
                aliases: ["experimental.adeck-cloud", ExperimentalFeaturesSettings.personalAIVaultEnabledKey],
                category: .experimental,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(false),
                backing: .userDefaults(ExperimentalFeaturesSettings.personalAIVaultEnabledKey),
                description: "Enable the experimental Adeck Cloud feature.",
                getter: { [readExperimentalPersonalAIVault] in .bool(readExperimentalPersonalAIVault()) },
                setter: { [writeExperimentalPersonalAIVault] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(key: "experimental.personal-ai-vault", message: "expected bool")
                    }
                    writeExperimentalPersonalAIVault(enabled)
                    return AdeckSettingApplyOutcome()
                }
            )

        case .experimentalSplitPaneVisualAgent:
            return AdeckSettingDescriptor(
                key: "experimental.split-pane-visual-agent",
                aliases: [ExperimentalFeaturesSettings.splitPaneVisualAgentEnabledKey],
                category: .experimental,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(false),
                backing: .userDefaults(ExperimentalFeaturesSettings.splitPaneVisualAgentEnabledKey),
                description: "Switch only the active split pane to the Visual Agent view when opening Current Session inside a split terminal tab.",
                getter: { [readExperimentalSplitPaneVisualAgent] in .bool(readExperimentalSplitPaneVisualAgent()) },
                setter: { [writeExperimentalSplitPaneVisualAgent] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(key: "experimental.split-pane-visual-agent", message: "expected bool")
                    }
                    writeExperimentalSplitPaneVisualAgent(enabled)
                    return AdeckSettingApplyOutcome()
                }
            )

        case .experimentalAgentSideChat:
            return AdeckSettingDescriptor(
                key: "experimental.agent-side-chat",
                aliases: ["experimental.btw", ExperimentalFeaturesSettings.agentSideChatEnabledKey],
                category: .experimental,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(false),
                backing: .userDefaults(ExperimentalFeaturesSettings.agentSideChatEnabledKey),
                description: "Enable the experimental BTW / Side Chat companion panel inside Agent sessions (default off).",
                getter: { [readExperimentalAgentSideChat] in .bool(readExperimentalAgentSideChat()) },
                setter: { [writeExperimentalAgentSideChat] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(key: "experimental.agent-side-chat", message: "expected bool")
                    }
                    writeExperimentalAgentSideChat(enabled)
                    return AdeckSettingApplyOutcome()
                }
            )

        // MARK: Remote Access & Channels
        case .remoteAccessEnabled:
            return AdeckSettingDescriptor(
                key: "remote-access.enabled",
                category: .remoteAccess,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(false),
                backing: .custom("remote-access.enabled"),
                description: "Enable Adeck Remote Access relay connection when signed in.",
                getter: { [remoteAccessProvider] in .bool(remoteAccessProvider().enabled) },
                setter: { [remoteAccessProvider] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(key: "remote-access.enabled", message: "expected bool")
                    }
                    let integration = remoteAccessProvider()
                    guard let setEnabled = integration.setEnabled else {
                        throw AdeckSettingsError.applyFailed("Remote Access controller is not configured.")
                    }
                    setEnabled(enabled)
                    return AdeckSettingApplyOutcome()
                }
            )

        case .remoteAccessStandaloneMode:
            return AdeckSettingDescriptor(
                key: "remote-access.standalone-mode",
                category: .remoteAccess,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(false),
                backing: .custom("remote-access.standalone-mode"),
                description: "Connect to a self-hosted adeck-gateway (--standalone) server instead of Adeck Cloud.",
                getter: { [remoteAccessProvider] in .bool(remoteAccessProvider().standaloneMode) },
                setter: { [remoteAccessProvider] value in
                    guard case .bool(let standalone) = value else {
                        throw AdeckSettingsError.invalidValue(key: "remote-access.standalone-mode", message: "expected bool")
                    }
                    let integration = remoteAccessProvider()
                    guard let setStandaloneMode = integration.setStandaloneMode else {
                        throw AdeckSettingsError.applyFailed("Remote Access controller is not configured.")
                    }
                    setStandaloneMode(standalone)
                    return AdeckSettingApplyOutcome()
                }
            )

        case .remoteAccessServerURL:
            return AdeckSettingDescriptor(
                key: "remote-access.server-url",
                category: .remoteAccess,
                valueType: .string,
                effect: .instant,
                defaultValue: .string(""),
                backing: .custom("remote-access.server-url"),
                description: "Server base URL for Adeck Remote Access.",
                getter: { [remoteAccessProvider] in .string(remoteAccessProvider().serverURL) },
                setter: { [remoteAccessProvider] value in
                    guard case .string(let url) = value else {
                        throw AdeckSettingsError.invalidValue(key: "remote-access.server-url", message: "expected string")
                    }
                    let integration = remoteAccessProvider()
                    guard let setServerURL = integration.setServerURL else {
                        throw AdeckSettingsError.applyFailed("Remote Access controller is not configured.")
                    }
                    setServerURL(url.trimmingCharacters(in: .whitespacesAndNewlines))
                    return AdeckSettingApplyOutcome()
                }
            )

        case .remoteAccessDeviceLabel:
            return AdeckSettingDescriptor(
                key: "remote-access.device-label",
                category: .remoteAccess,
                valueType: .string,
                effect: .instant,
                defaultValue: .string(""),
                backing: .custom("remote-access.device-label"),
                description: "Custom display name for this Mac in Adeck Remote Access.",
                getter: { [remoteAccessProvider] in .string(remoteAccessProvider().effectiveDeviceLabel) },
                setter: { [remoteAccessProvider] value in
                    guard case .string(let label) = value else {
                        throw AdeckSettingsError.invalidValue(key: "remote-access.device-label", message: "expected string")
                    }
                    let integration = remoteAccessProvider()
                    guard let setDeviceLabel = integration.setDeviceLabel else {
                        throw AdeckSettingsError.applyFailed("Remote Access controller is not configured.")
                    }
                    let ok = await setDeviceLabel(label.trimmingCharacters(in: .whitespacesAndNewlines))
                    if !ok {
                        throw AdeckSettingsError.applyFailed(
                            integration.errorMessage ?? "Failed to update Remote Access device label."
                        )
                    }
                    return AdeckSettingApplyOutcome()
                }
            )

        case .channelWeChatEnabled:
            return AdeckSettingDescriptor(
                key: "channel.wechat.enabled",
                category: .remoteAccess,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(false),
                backing: .userDefaults(SettingsKey.weChatChannelEnabled),
                description: "Enable the legacy HUD WeChat channel integration.",
                getter: { [readWeChatEnabled] in .bool(readWeChatEnabled()) },
                setter: { [writeWeChatEnabled] value in
                    guard case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(key: "channel.wechat.enabled", message: "expected bool")
                    }
                    writeWeChatEnabled(enabled)
                    return AdeckSettingApplyOutcome()
                }
            )
        }
    }

    // MARK: - Descriptor Factories

    private func terminalStringDescriptor(
        ghosttyKey: String,
        extraAliases: [String] = [],
        category: AdeckSettingCategory,
        effect: SettingEffectTiming,
        defaultValue: String,
        description: String,
        restartReason: String? = nil
    ) -> AdeckSettingDescriptor {
        let key = "terminal.\(ghosttyKey)"
        return AdeckSettingDescriptor(
            key: key,
            aliases: [ghosttyKey] + extraAliases,
            category: category,
            valueType: .string,
            effect: effect,
            defaultValue: .string(defaultValue),
            backing: .terminalConfig(ghosttyKey),
            description: description,
            restartReason: restartReason,
            getter: { [weak self] in
                let raw = self?.readTerminalConfigRaw(key: ghosttyKey) ?? ""
                return .string(raw.isEmpty ? defaultValue : raw)
            },
            setter: { [weak self] value in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                guard case .string(let raw) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected string")
                }
                return try self.writeTerminalConfigRaw(key: ghosttyKey, value: raw)
            },
            resetter: { [weak self] in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                return try self.writeTerminalConfigRaw(key: ghosttyKey, value: "")
            }
        )
    }

    private func terminalBoolDescriptor(
        ghosttyKey: String,
        extraAliases: [String] = [],
        category: AdeckSettingCategory,
        effect: SettingEffectTiming,
        defaultValue: Bool,
        description: String,
        restartReason: String? = nil
    ) -> AdeckSettingDescriptor {
        let key = "terminal.\(ghosttyKey)"
        return AdeckSettingDescriptor(
            key: key,
            aliases: [ghosttyKey] + extraAliases,
            category: category,
            valueType: .bool,
            effect: effect,
            defaultValue: .bool(defaultValue),
            backing: .terminalConfig(ghosttyKey),
            description: description,
            restartReason: restartReason,
            getter: { [weak self] in
                let raw = self?.readTerminalConfigRaw(key: ghosttyKey).lowercased() ?? ""
                if raw == "true" { return .bool(true) }
                if raw == "false" { return .bool(false) }
                return .bool(defaultValue)
            },
            setter: { [weak self] value in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                guard case .bool(let enabled) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected bool")
                }
                return try self.writeTerminalConfigRaw(key: ghosttyKey, value: enabled ? "true" : "false")
            },
            resetter: { [weak self] in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                return try self.writeTerminalConfigRaw(key: ghosttyKey, value: "")
            }
        )
    }

    private func terminalIntDescriptor(
        ghosttyKey: String,
        extraAliases: [String] = [],
        category: AdeckSettingCategory,
        effect: SettingEffectTiming,
        defaultValue: Int,
        min: Int?,
        max: Int?,
        description: String,
        restartReason: String? = nil
    ) -> AdeckSettingDescriptor {
        let key = "terminal.\(ghosttyKey)"
        return AdeckSettingDescriptor(
            key: key,
            aliases: [ghosttyKey] + extraAliases,
            category: category,
            valueType: .int(min: min, max: max),
            effect: effect,
            defaultValue: .int(defaultValue),
            backing: .terminalConfig(ghosttyKey),
            description: description,
            restartReason: restartReason,
            getter: { [weak self] in
                let raw = self?.readTerminalConfigRaw(key: ghosttyKey) ?? ""
                return .int(Int(raw) ?? defaultValue)
            },
            setter: { [weak self] value in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                guard case .int(let num) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected integer")
                }
                return try self.writeTerminalConfigRaw(key: ghosttyKey, value: "\(num)")
            },
            resetter: { [weak self] in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                return try self.writeTerminalConfigRaw(key: ghosttyKey, value: "")
            }
        )
    }

    private func terminalDoubleDescriptor(
        ghosttyKey: String,
        extraAliases: [String] = [],
        category: AdeckSettingCategory,
        effect: SettingEffectTiming,
        defaultValue: Double,
        min: Double?,
        max: Double?,
        format: @escaping @Sendable (Double) -> String,
        description: String,
        restartReason: String? = nil
    ) -> AdeckSettingDescriptor {
        let key = "terminal.\(ghosttyKey)"
        return AdeckSettingDescriptor(
            key: key,
            aliases: [ghosttyKey] + extraAliases,
            category: category,
            valueType: .double(min: min, max: max),
            effect: effect,
            defaultValue: .double(defaultValue),
            backing: .terminalConfig(ghosttyKey),
            description: description,
            restartReason: restartReason,
            getter: { [weak self] in
                let raw = self?.readTerminalConfigRaw(key: ghosttyKey) ?? ""
                return .double(Double(raw) ?? defaultValue)
            },
            setter: { [weak self] value in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                guard case .double(let num) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected number")
                }
                return try self.writeTerminalConfigRaw(key: ghosttyKey, value: format(num))
            },
            resetter: { [weak self] in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                return try self.writeTerminalConfigRaw(key: ghosttyKey, value: "")
            }
        )
    }

    private func terminalEnumDescriptor(
        ghosttyKey: String,
        extraAliases: [String] = [],
        category: AdeckSettingCategory,
        effect: SettingEffectTiming,
        allowed: [String],
        defaultValue: String,
        emptyMapsToDefault: Bool,
        description: String,
        restartReason: String? = nil
    ) -> AdeckSettingDescriptor {
        let key = "terminal.\(ghosttyKey)"
        return AdeckSettingDescriptor(
            key: key,
            aliases: [ghosttyKey] + extraAliases,
            category: category,
            valueType: .enumeration(allowed),
            effect: effect,
            defaultValue: .string(defaultValue),
            backing: .terminalConfig(ghosttyKey),
            description: description,
            restartReason: restartReason,
            getter: { [weak self] in
                let raw = self?.readTerminalConfigRaw(key: ghosttyKey) ?? ""
                return .string(raw.isEmpty ? defaultValue : raw)
            },
            setter: { [weak self] value in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                guard case .string(let selected) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected string")
                }
                let serialized: String
                if emptyMapsToDefault && (selected == "auto" || selected == defaultValue) {
                    serialized = ""
                } else {
                    serialized = selected
                }
                return try self.writeTerminalConfigRaw(key: ghosttyKey, value: serialized)
            },
            resetter: { [weak self] in
                guard let self else { throw AdeckSettingsError.terminalConfigUnavailable }
                return try self.writeTerminalConfigRaw(key: ghosttyKey, value: "")
            }
        )
    }

    private func userDefaultsBoolDescriptor(
        key: String,
        aliases: [String] = [],
        storageKey: String,
        category: AdeckSettingCategory,
        defaultValue: Bool,
        description: String,
        onDidChange: (@MainActor () -> Void)? = nil,
        onDidChangeWithBool: (@MainActor (Bool) -> Void)? = nil
    ) -> AdeckSettingDescriptor {
        AdeckSettingDescriptor(
            key: key,
            aliases: aliases,
            category: category,
            valueType: .bool,
            effect: .instant,
            defaultValue: .bool(defaultValue),
            backing: .userDefaults(storageKey),
            description: description,
            getter: { [defaults] in
                .bool(Self.readBool(defaults, key: storageKey, defaultValue: defaultValue))
            },
            setter: { [defaults] value in
                guard case .bool(let enabled) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected bool")
                }
                defaults.set(enabled, forKey: storageKey)
                onDidChange?()
                onDidChangeWithBool?(enabled)
                return AdeckSettingApplyOutcome()
            },
            resetter: { [defaults] in
                defaults.removeObject(forKey: storageKey)
                onDidChange?()
                onDidChangeWithBool?(defaultValue)
                return AdeckSettingApplyOutcome()
            }
        )
    }

    private func userDefaultsIntDescriptor(
        key: String,
        aliases: [String] = [],
        storageKey: String,
        category: AdeckSettingCategory,
        defaultValue: Int,
        min: Int?,
        max: Int?,
        description: String,
        onDidChange: (@MainActor () -> Void)? = nil
    ) -> AdeckSettingDescriptor {
        AdeckSettingDescriptor(
            key: key,
            aliases: aliases,
            category: category,
            valueType: .int(min: min, max: max),
            effect: .instant,
            defaultValue: .int(defaultValue),
            backing: .userDefaults(storageKey),
            description: description,
            getter: { [defaults] in
                .int(Self.readInt(defaults, key: storageKey, defaultValue: defaultValue))
            },
            setter: { [defaults] value in
                guard case .int(let num) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected integer")
                }
                defaults.set(num, forKey: storageKey)
                onDidChange?()
                return AdeckSettingApplyOutcome()
            },
            resetter: { [defaults] in
                defaults.removeObject(forKey: storageKey)
                onDidChange?()
                return AdeckSettingApplyOutcome()
            }
        )
    }

    private func userDefaultsStringDescriptor(
        key: String,
        aliases: [String] = [],
        storageKey: String,
        category: AdeckSettingCategory,
        defaultValue: String,
        description: String,
        onDidChange: (@MainActor () -> Void)? = nil
    ) -> AdeckSettingDescriptor {
        AdeckSettingDescriptor(
            key: key,
            aliases: aliases,
            category: category,
            valueType: .string,
            effect: .instant,
            defaultValue: .string(defaultValue),
            backing: .userDefaults(storageKey),
            description: description,
            getter: { [defaults] in
                .string(defaults.string(forKey: storageKey) ?? defaultValue)
            },
            setter: { [defaults] value in
                guard case .string(let str) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected string")
                }
                defaults.set(str, forKey: storageKey)
                onDidChange?()
                return AdeckSettingApplyOutcome()
            },
            resetter: { [defaults] in
                defaults.removeObject(forKey: storageKey)
                onDidChange?()
                return AdeckSettingApplyOutcome()
            }
        )
    }

    private func userDefaultsEnumDescriptor(
        key: String,
        aliases: [String] = [],
        storageKey: String,
        category: AdeckSettingCategory,
        allowed: [String],
        defaultValue: String,
        description: String,
        onDidChange: (@MainActor () -> Void)? = nil
    ) -> AdeckSettingDescriptor {
        AdeckSettingDescriptor(
            key: key,
            aliases: aliases,
            category: category,
            valueType: .enumeration(allowed),
            effect: .instant,
            defaultValue: .string(defaultValue),
            backing: .userDefaults(storageKey),
            description: description,
            getter: { [defaults] in
                .string(defaults.string(forKey: storageKey) ?? defaultValue)
            },
            setter: { [defaults] value in
                guard case .string(let selected) = value else {
                    throw AdeckSettingsError.invalidValue(key: key, message: "expected string")
                }
                defaults.set(selected, forKey: storageKey)
                onDidChange?()
                return AdeckSettingApplyOutcome()
            },
            resetter: { [defaults] in
                defaults.removeObject(forKey: storageKey)
                onDidChange?()
                return AdeckSettingApplyOutcome()
            }
        )
    }

    private static func readBool(_ defaults: UserDefaults, key: String, defaultValue: Bool) -> Bool {
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        return defaults.bool(forKey: key)
    }

    private static func readInt(_ defaults: UserDefaults, key: String, defaultValue: Int) -> Int {
        guard defaults.object(forKey: key) != nil else { return defaultValue }
        return defaults.integer(forKey: key)
    }
}
