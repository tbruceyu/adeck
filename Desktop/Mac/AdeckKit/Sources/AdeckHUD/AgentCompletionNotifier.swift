import AppKit
import AdeckCore
import UserNotifications
import os.log

/// Posts a macOS status-bar (Notification Center) banner when a tracked agent
/// session finishes a turn, so the user gets pinged even when Adeck is in the
/// background. Clicking the banner routes back through the host `AppDelegate`
/// to focus that session's terminal (surface / tab / window).
///
/// This runs in-process inside Adeck, reusing the app's existing notification
/// authorization (the terminal already asks for it for its own agent alerts).
/// It intentionally mirrors the visual layout of the in-app completion card:
/// "<project> · <agent> finished", the session title as the subtitle, and the
/// latest assistant reply as the body.
@MainActor
enum AgentCompletionNotifier {
    private static let log = Logger(subsystem: "dev.adeck.hud", category: "CompletionNotifier")

    private static func identifier(for sessionId: String) -> String {
        "agent-complete-\(sessionId)"
    }

    /// Post a completion banner for the given session. Caller decides *when*
    /// (i.e. only on a real turn-completion event and only when the terminal is
    /// not already frontmost); this method just renders and delivers.
    static func notify(sessionId: String, session: SessionSnapshot) {
        let isBot = AgentStatusPresentationSettings.isBotSource(session.source)
        if !isBot {
            guard AgentHooksSettings.shared.isEnabled else { return }
        }
        guard AgentNotificationAggregationPolicy.presentation(for: session.runContext)
            != .suppressChild else { return }

        // The passive Agent Status reveal replaces the duplicate native banner.
        // Keep this notifier as the fallback when passive reveal is disabled.
        guard !AgentStatusPresentationSettings.isNotificationEnabled(source: session.source) else { return }

        // Never post a system banner if the user is already focused on this
        // agent's terminal surface or launcher conversation.
        guard !AdeckHUDManager.shared.isSessionFocusedByUser(
            sessionId: sessionId,
            session: session
        ) else { return }

        // Background "Ask AI" launcher tasks manage their own UI; remote sessions
        // can't be focused from here. Skip both.
        guard session.source != AdeckHUDManager.agentTaskSource else { return }
        guard !session.isRemote else { return }

        let l10n = L10n.shared
        let project = session.projectDisplayName
        let agentName = session.sourceLabel

        // Title mirrors the completion card heading. When we have a project
        // folder, show "<project> · <agent> finished"; otherwise just the agent.
        let title: String
        if project.isEmpty || project == "Session" {
            title = String(format: l10n["agent_complete_title"], agentName)
        } else {
            title = String(format: l10n["agent_complete_title_named"], project, agentName)
        }

        let content = UNMutableNotificationContent()
        content.title = title
        if let label = session.sessionLabel, !label.isEmpty, label != project {
            content.subtitle = label
        }
        let body = (session.lastAssistantMessage ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        content.body = body.isEmpty ? l10n["agent_complete_body_fallback"] : body
        content.sound = nil // SoundManager already plays the completion sound.
        // Collapse repeated completions from the same session into one thread.
        content.threadIdentifier = sessionId
        content.categoryIdentifier = AdeckHUDManager.completionNotificationCategory
        content.userInfo = [
            AdeckHUDManager.completionNotificationSessionKey: sessionId,
        ]

        let notificationId = identifier(for: sessionId)
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized
                    || settings.authorizationStatus == .provisional else { return }
            let request = UNNotificationRequest(
                identifier: notificationId,
                content: content,
                trigger: nil
            )
            center.add(request) { error in
                if let error {
                    log.error("failed to post completion notification: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    static func cancel(sessionId: String) {
        let notificationId = identifier(for: sessionId)
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [notificationId])
        center.removeDeliveredNotifications(withIdentifiers: [notificationId])
    }
}
