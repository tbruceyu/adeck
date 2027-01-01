#if os(macOS)
import Foundation

// MARK: - Cross-Platform Rust Floating Bubble Schema Mirror

/// Canonical built-in bubble identifiers matching `adeck-protocol::floating_bubble`.
enum FloatingBubbleID {
    static let botMention = "bot_mention"
    static let resumeQuickRecall = "resume_quick_recall"
    static let agentHooks = "agent_hooks"
    static let remoteSSHInject = "remote_ssh_inject"
    static let inlineReviewAnnotation = "inline_review_annotation"
    static let visualAgent = "visual_agent"
    static let quickPaletteSearch = "quick_palette_search"
    static let terminalTableCopy = "terminal_table_copy"
    static let commandPaletteSearch = "command_palette_search"
    static let accountSignIn = "account_sign_in"
}

enum FloatingBubbleType: String, Codable, Equatable, Sendable {
    case guidance
}

enum FloatingBubblePriority: String, Codable, Equatable, Sendable {
    case p0
    case p1
}

enum FloatingBubbleSurfaceScope: String, Codable, Equatable, Sendable {
    case terminalOnly = "terminal_only"
    case workspace = "workspace"
    case codeOrDiffPreview = "code_or_diff_preview"
    case mobileWorkspace = "mobile_workspace"
    case mobileTerminal = "mobile_terminal"
}

enum FloatingBubbleActiveSurface: String, Codable, Equatable, Sendable {
    case rawTerminal = "raw_terminal"
    case visualAgent = "visual_agent"
    case codeOrDiffPreview = "code_or_diff_preview"
    case botsWorkspace = "bots_workspace"
    case otherOverlay = "other_overlay"
}

struct FloatingBubbleTimingSchedule: Codable, Equatable, Sendable {
    let minDaysSinceInstall: UInt32
    let triggerDelayMs: UInt64
    let contextualTriggerDelayMs: UInt64?
    let autoDismissMs: UInt64?
    let hoverResumeGraceMs: UInt64
    let dismissCooldownMs: UInt64?
    let maxAutoDismissalsBeforeSilent: UInt32?

    enum CodingKeys: String, CodingKey {
        case minDaysSinceInstall = "min_days_since_install"
        case triggerDelayMs = "trigger_delay_ms"
        case contextualTriggerDelayMs = "contextual_trigger_delay_ms"
        case autoDismissMs = "auto_dismiss_ms"
        case hoverResumeGraceMs = "hover_resume_grace_ms"
        case dismissCooldownMs = "dismiss_cooldown_ms"
        case maxAutoDismissalsBeforeSilent = "max_auto_dismissals_before_silent"
    }
}

struct FloatingBubbleDescriptor: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let bubbleType: FloatingBubbleType
    let priority: FloatingBubblePriority
    let surfaceScope: FloatingBubbleSurfaceScope
    let platforms: [String]
    let schedule: FloatingBubbleTimingSchedule
    let order: UInt32
    let immediateTriggerOnly: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case bubbleType = "bubble_type"
        case priority
        case surfaceScope = "surface_scope"
        case platforms
        case schedule
        case order
        case immediateTriggerOnly = "immediate_trigger_only"
    }
}

struct FloatingBubbleContextPayload: Encodable, Equatable, Sendable {
    var activeSurface: FloatingBubbleActiveSurface = .rawTerminal
    var isActiveWindow: Bool = true
    var isBlockingOverlayActive: Bool = false
    var agentHooksEnabled: Bool = false
    var hooksOnboardingCompleted: Bool = false
    var installedAgentCLICount: UInt32 = 0
    var activeForegroundAgentID: String? = nil
    var hasAnyRemoteHooksInstalled: Bool = false
    var remoteSSHHostNeedingHooks: String? = nil
    var previewSupportsReviewAnnotations: Bool = false
    var hasExistingReviewAnnotations: Bool = false
    var isCloudAvailable: Bool = false
    var isAccountSignedIn: Bool = false
    var hasMultipleTabsOrSplits: Bool = false
    var hasTerminalInteraction: Bool = false
    var tableSelectionDetected: Bool = false
    var preGraduatedIDs: [String] = []
    var simulatedInstallDaysOverride: UInt32? = nil
    var forceImmediate: Bool = false

    enum CodingKeys: String, CodingKey {
        case activeSurface = "active_surface"
        case isActiveWindow = "is_active_window"
        case isBlockingOverlayActive = "is_blocking_overlay_active"
        case agentHooksEnabled = "agent_hooks_enabled"
        case hooksOnboardingCompleted = "hooks_onboarding_completed"
        case installedAgentCLICount = "installed_agent_cli_count"
        case activeForegroundAgentID = "active_foreground_agent_id"
        case hasAnyRemoteHooksInstalled = "has_any_remote_hooks_installed"
        case remoteSSHHostNeedingHooks = "remote_ssh_host_needing_hooks"
        case previewSupportsReviewAnnotations = "preview_supports_review_annotations"
        case hasExistingReviewAnnotations = "has_existing_review_annotations"
        case isCloudAvailable = "is_cloud_available"
        case isAccountSignedIn = "is_account_signed_in"
        case hasMultipleTabsOrSplits = "has_multiple_tabs_or_splits"
        case hasTerminalInteraction = "has_terminal_interaction"
        case tableSelectionDetected = "table_selection_detected"
        case preGraduatedIDs = "pre_graduated_ids"
        case simulatedInstallDaysOverride = "simulated_install_days_override"
        case forceImmediate = "force_immediate"
    }
}

struct FloatingBubbleDecisionPayload: Decodable, Equatable, Sendable {
    let kind: String
    let bubbleID: String?
    let priority: FloatingBubblePriority?
    let surfaceScope: FloatingBubbleSurfaceScope?
    let delayMs: UInt64?
    let preemptCurrent: Bool?
    let preemptedPrevious: Bool?
    let autoDismissMs: UInt64?
    let hoverResumeGraceMs: UInt64?

    enum CodingKeys: String, CodingKey {
        case kind
        case bubbleID = "bubble_id"
        case priority
        case surfaceScope = "surface_scope"
        case delayMs = "delay_ms"
        case preemptCurrent = "preempt_current"
        case preemptedPrevious = "preempted_previous"
        case autoDismissMs = "auto_dismiss_ms"
        case hoverResumeGraceMs = "hover_resume_grace_ms"
    }
}

struct FloatingBubbleEvalOutcome: Decodable, Equatable, Sendable {
    let decision: FloatingBubbleDecisionPayload
    let stateChanged: Bool
    let persistentStateJSON: String?

    enum CodingKeys: String, CodingKey {
        case decision
        case stateChanged = "state_changed"
        case persistentStateJSON = "persistent_state_json"
    }
}

enum FloatingBubbleActionPayload: Encodable, Equatable, Sendable {
    case shown(bubbleID: String)
    case entryTriggered(bubbleID: String, graduate: Bool = true)
    case dismissed(bubbleID: String)
    case neverShowAgain(bubbleID: String)
    case autoDismissed(bubbleID: String)
    case featureGraduated(bubbleID: String)
    case setEnabled(Bool)
    case resetAll(preserveInstallDate: Bool = true)

    private enum CodingKeys: String, CodingKey {
        case action
        case bubbleID = "bubble_id"
        case graduate
        case enabled
        case preserveInstallDate = "preserve_install_date"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .shown(let id):
            try container.encode("shown", forKey: .action)
            try container.encode(id, forKey: .bubbleID)
        case .entryTriggered(let id, let graduate):
            try container.encode("entry_triggered", forKey: .action)
            try container.encode(id, forKey: .bubbleID)
            try container.encode(graduate, forKey: .graduate)
        case .dismissed(let id):
            try container.encode("dismissed", forKey: .action)
            try container.encode(id, forKey: .bubbleID)
        case .neverShowAgain(let id):
            try container.encode("never_show_again", forKey: .action)
            try container.encode(id, forKey: .bubbleID)
        case .autoDismissed(let id):
            try container.encode("auto_dismissed", forKey: .action)
            try container.encode(id, forKey: .bubbleID)
        case .featureGraduated(let id):
            try container.encode("feature_graduated", forKey: .action)
            try container.encode(id, forKey: .bubbleID)
        case .setEnabled(let enabled):
            try container.encode("set_enabled", forKey: .action)
            try container.encode(enabled, forKey: .enabled)
        case .resetAll(let preserveInstallDate):
            try container.encode("reset_all", forKey: .action)
            try container.encode(preserveInstallDate, forKey: .preserveInstallDate)
        }
    }
}

struct FloatingBubbleActionOutcome: Decodable, Equatable, Sendable {
    let stateChanged: Bool
    let shouldHideActive: Bool
    let persistentStateJSON: String?

    enum CodingKeys: String, CodingKey {
        case stateChanged = "state_changed"
        case shouldHideActive = "should_hide_active"
        case persistentStateJSON = "persistent_state_json"
    }
}

// MARK: - Thin Swift Handle Over Cross-Platform Rust `AdeckDeskBubbleEngine`

/// Owns a live cross-platform Rust `AdeckDeskBubbleEngine` handle created via
/// `Desktop/AdeckDeskCore` (`adeck-protocol::floating_bubble`).
final class DeskBubbleEngineHandle {
    private var pointer: OpaquePointer?

    init(
        platform: String = "macos",
        stateJSON: String? = nil,
        wallClockEpochMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) {
        self.pointer = platform.withCString { platformPtr in
            if let stateJSON {
                return stateJSON.withCString { statePtr in
                    adeck_desk_bubble_engine_new(platformPtr, statePtr, wallClockEpochMs)
                }
            }
            return adeck_desk_bubble_engine_new(platformPtr, nil, wallClockEpochMs)
        }
    }

    deinit {
        if let pointer {
            adeck_desk_bubble_engine_free(pointer)
            self.pointer = nil
        }
    }

    var isValid: Bool { pointer != nil }

    func catalog() -> [FloatingBubbleDescriptor] {
        guard let pointer,
              let raw = DeskCoreFFIJSON.takeString(adeck_desk_bubble_engine_catalog_json(pointer)) else {
            return []
        }
        return DeskCoreFFIJSON.decode([FloatingBubbleDescriptor].self, from: raw) ?? []
    }

    func evaluate(
        context: FloatingBubbleContextPayload,
        nowMs: UInt64,
        wallClockEpochMs: Int64
    ) -> FloatingBubbleEvalOutcome? {
        guard let pointer,
              let json = DeskCoreFFIJSON.encode(context),
              let raw = json.withCString({ ptr in
                  DeskCoreFFIJSON.takeString(
                      adeck_desk_bubble_engine_evaluate_json(pointer, ptr, nowMs, wallClockEpochMs)
                  )
              }) else {
            return nil
        }
        return DeskCoreFFIJSON.decode(FloatingBubbleEvalOutcome.self, from: raw)
    }

    func canShowImmediateP0(
        bubbleID: String,
        activeSurface: FloatingBubbleActiveSurface,
        nowMs: UInt64
    ) -> Bool {
        guard let pointer else { return false }
        return bubbleID.withCString { idPtr in
            activeSurface.rawValue.withCString { surfacePtr in
                adeck_desk_bubble_engine_can_show_immediate_p0(pointer, idPtr, surfacePtr, nowMs)
            }
        }
    }

    @discardableResult
    func applyAction(
        _ action: FloatingBubbleActionPayload,
        nowMs: UInt64
    ) -> FloatingBubbleActionOutcome? {
        guard let pointer,
              let json = DeskCoreFFIJSON.encode(action),
              let raw = json.withCString({ ptr in
                  DeskCoreFFIJSON.takeString(
                      adeck_desk_bubble_engine_apply_action_json(pointer, ptr, nowMs)
                  )
              }) else {
            return nil
        }
        return DeskCoreFFIJSON.decode(FloatingBubbleActionOutcome.self, from: raw)
    }

    func exportStateJSON() -> String? {
        guard let pointer else { return nil }
        return DeskCoreFFIJSON.takeString(adeck_desk_bubble_engine_export_state_json(pointer))
    }
}
#endif
