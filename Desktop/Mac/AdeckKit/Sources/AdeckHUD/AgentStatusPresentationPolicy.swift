import Foundation
import AdeckCore

enum AgentStatusPresentationPolicy {
    /// Only genuine turn completions present passive Agent Status notifications.
    /// Non-completion states (running, processing, waiting approval/question) and
    /// stale or backward turn-end timestamps never trigger notifications.
    static func reason(
        previous: AgentStatus?,
        current: AgentStatus,
        previousTurnEndedAt: Date? = nil,
        currentTurnEndedAt: Date? = nil,
        interrupted: Bool = false
    ) -> AgentStatusAttentionReason? {
        guard previous != nil, current == .idle, !interrupted else { return nil }
        guard let currentTurnEndedAt else { return nil }
        if let previousTurnEndedAt, currentTurnEndedAt <= previousTurnEndedAt {
            return nil
        }
        return .completed
    }

    /// Returns true when the user's attention is already inside this Adeck
    /// session's terminal pane, launcher conversation, or Bot workspace tab.
    static func isFocusedInAdeck(
        sessionId: String,
        session: SessionSnapshot,
        isAppActive: Bool,
        focusedTerminalSurfaceId: String?,
        visibleTerminalSurfaceIds: Set<String> = [],
        visibleAgentConversationId: String?,
        visibleBotConversationId: String? = nil,
        agentTaskSource: String = AdeckHUDManager.agentTaskSource,
        botTaskSource: String = AdeckHUDManager.botTaskSource
    ) -> Bool {
        guard isAppActive else { return false }
        if let surfaceId = session.adeckSurfaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !surfaceId.isEmpty {
            if focusedTerminalSurfaceId == surfaceId || visibleTerminalSurfaceIds.contains(surfaceId) {
                return true
            }
        }
        if session.source == agentTaskSource,
           let conversationId = visibleAgentConversationId,
           !conversationId.isEmpty,
           sessionId == "\(agentTaskSource):\(conversationId)" {
            return true
        }
        if session.source == botTaskSource,
           let botConversationId = visibleBotConversationId,
           !botConversationId.isEmpty,
           sessionId == "\(botTaskSource):\(botConversationId)" {
            return true
        }
        return false
    }
}

/// Decides whether Ghostty's terminal desktop notification path (OSC 9/777/99
/// or command-finished alerts) should be suppressed.
///
/// Terminal-originated notifications are preserved so CLI alerts and per-tab
/// attention indicators always surface normally; only hidden child subagent
/// sessions explicitly suppressed by `AgentNotificationAggregationPolicy` are
/// filtered out.
enum TerminalAgentNotificationPolicy {
    static func shouldSuppress(
        isSuppressedChild: Bool,
        isAgentEvent: Bool,
        isAgentIdentified: Bool,
        isCompletionEvent: Bool,
        isFromTerminalOSC: Bool,
        hasTrackedSessionOnSurface: Bool,
        isSurfaceFocused: Bool,
        agentStatusPresentationEnabled: Bool,
        agentHooksEnabled: Bool = true
    ) -> Bool {
        _ = isAgentEvent
        _ = isAgentIdentified
        _ = isCompletionEvent
        _ = isFromTerminalOSC
        _ = hasTrackedSessionOnSurface
        _ = isSurfaceFocused
        _ = agentStatusPresentationEnabled
        _ = agentHooksEnabled
        return isSuppressedChild
    }
}

/// Pure default and override expansion policy for Agent Status session cards.
enum SessionCardExpansionPolicy {
    static func defaultExpanded(
        isPassiveSpotlight: Bool,
        attentionReason: AgentStatusAttentionReason?,
        hasUnseenCompletion: Bool
    ) -> Bool {
        isPassiveSpotlight || attentionReason == .completed || hasUnseenCompletion
    }

    static func isExpanded(
        manualOverride: Bool?,
        defaultExpanded: Bool
    ) -> Bool {
        manualOverride ?? defaultExpanded
    }
}
