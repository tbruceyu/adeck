import Foundation
import AdeckCore

/// Keeps Google Antigravity (`agy`) subagent conversations out of the session
/// list. Each `invoke_subagent` call runs as its own conversation and fires its
/// own hooks, which would otherwise surface as a separate top-level card. The
/// parent's Agent detail view already lists these subagents, so their hook
/// events are dropped and any card they created is removed.
extension AppState {
    /// Minimum spacing between lookups for a conversation whose summary row
    /// has not been written yet.
    nonisolated static let antigravityLineageRetryInterval: TimeInterval = 1
    /// Antigravity writes the summary row within a second of starting a
    /// conversation; past this window an unresolved id is treated as a root
    /// (for example a Gemini CLI session that never appears in the index).
    nonisolated static let antigravityLineageGiveUpInterval: TimeInterval = 30

    /// Returns `true` when `event` belongs to a local Antigravity subagent
    /// conversation that must not own a status card.
    func isAntigravitySubagentEvent(_ event: HookEvent, now: Date = Date()) -> Bool {
        guard let sessionId = event.sessionId, !sessionId.isEmpty,
              !Self.isRemoteHookEvent(event) else { return false }
        let eventSource = SessionSnapshot.normalizedSupportedSource(event.rawJSON["_source"] as? String)
        let cardSource = sessions[sessionId].flatMap { SessionSnapshot.normalizedSupportedSource($0.source) }
        guard Self.isAntigravityLineageSource(eventSource ?? cardSource) else { return false }
        let transcriptPath = (event.rawJSON["transcript_path"] as? String)
            ?? (event.rawJSON["transcriptPath"] as? String)
            ?? sessions[sessionId]?.transcriptPath
        return resolveAntigravityLineage(
            conversationId: sessionId,
            transcriptPath: transcriptPath,
            now: now
        )?.isChild == true
    }

    /// Remove cards that turned out to be Antigravity subagents, including ones
    /// restored from a previous launch or created before the summary row existed.
    @discardableResult
    func pruneAntigravitySubagentSessions(now: Date = Date()) -> Bool {
        let candidates = sessions.compactMap { key, session -> (String, String?)? in
            guard !session.isRemote,
                  Self.isAntigravityLineageSource(SessionSnapshot.normalizedSupportedSource(session.source)) else {
                return nil
            }
            return (key, session.transcriptPath)
        }
        var removed = false
        for (sessionId, transcriptPath) in candidates {
            let lineage = resolveAntigravityLineage(
                conversationId: sessionId,
                transcriptPath: transcriptPath,
                now: now
            )
            guard lineage?.isChild == true else { continue }
            removeSession(sessionId)
            removed = true
        }
        return removed
    }

    func resolveAntigravityLineage(
        conversationId: String,
        transcriptPath: String?,
        now: Date
    ) -> AntigravityConversationLineage? {
        if let cached = antigravityLineages[conversationId] {
            return cached
        }
        if let pending = antigravityLineageLookups[conversationId] {
            if now.timeIntervalSince(pending.firstAttempt) >= Self.antigravityLineageGiveUpInterval {
                antigravityLineageLookups.removeValue(forKey: conversationId)
                antigravityLineages[conversationId] = .root
                return .root
            }
            if now.timeIntervalSince(pending.lastAttempt) < Self.antigravityLineageRetryInterval {
                return nil
            }
        }

        let databasePath = AntigravityLineageReader.summariesDatabasePath(transcriptPath: transcriptPath)
        guard let lineage = antigravityLineageReader(conversationId, databasePath) else {
            let firstAttempt = antigravityLineageLookups[conversationId]?.firstAttempt ?? now
            antigravityLineageLookups[conversationId] = AntigravityLineageLookup(
                firstAttempt: firstAttempt,
                lastAttempt: now
            )
            return nil
        }
        antigravityLineageLookups.removeValue(forKey: conversationId)
        antigravityLineages[conversationId] = lineage
        return lineage
    }

    nonisolated static func isAntigravityLineageSource(_ source: String?) -> Bool {
        switch source {
        case "google-antigravity", "gemini":
            return true
        default:
            return false
        }
    }

    private nonisolated static func isRemoteHookEvent(_ event: HookEvent) -> Bool {
        for key in ["_remote_host_id", "_remote_host_name"] {
            if let value = (event.rawJSON[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return true
            }
        }
        return false
    }
}

/// Retry bookkeeping for a conversation whose lineage is not known yet.
struct AntigravityLineageLookup: Equatable {
    var firstAttempt: Date
    var lastAttempt: Date
}
