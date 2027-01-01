import Foundation
import AdeckCore

public struct ResolvedSessionTitle: Sendable, Equatable {
    public let title: String
    public let source: SessionTitleSource
}

struct AntigravitySummaryRow: Sendable, Equatable {
    let title: String?
    let preview: String?
    let status: String?
    let notFullyIdle: Bool?
    let hasWaitingSteps: Bool
    let killed: Bool

    init(
        title: String?,
        preview: String? = nil,
        status: String?,
        notFullyIdle: Bool?,
        hasWaitingSteps: Bool = false,
        killed: Bool
    ) {
        self.title = title
        self.preview = preview
        self.status = status
        self.notFullyIdle = notFullyIdle
        self.hasWaitingSteps = hasWaitingSteps
        self.killed = killed
    }

    /// True when Antigravity's `conversation_summaries` row explicitly reports
    /// idle execution status, zero pending background tasks, and zero waiting steps.
    var isFullyIdle: Bool {
        guard !hasWaitingSteps, let status, let notFullyIdle else { return false }
        return !notFullyIdle && status.uppercased() == "CASCADE_RUN_STATUS_IDLE"
    }

    /// True when Antigravity's `conversation_summaries` row explicitly reports
    /// an active cascade execution or pending waiting step.
    var isActivelyRunning: Bool {
        if hasWaitingSteps || notFullyIdle == true { return true }
        guard let upper = status?.uppercased() else { return false }
        return upper == "CASCADE_RUN_STATUS_RUNNING"
            || upper == "CASCADE_RUN_STATUS_BUSY"
            || upper == "CASCADE_RUN_STATUS_CANCELING"
    }
}

/// Thin facade delegating all Agent session title & summary queries to the
/// unified AdeckDaemon `AgentSessionStore` over loopback TCP/IP
/// (`/v1/agent-core/store/*`). Contains zero local SQLite or index parsers.
public enum SessionTitleStore {
    public static func supports(provider: String) -> Bool {
        let normalized = SessionSnapshot.normalizedSupportedSource(provider) ?? provider
        switch normalized {
        case "codex", "claude", "traecli", "google-antigravity":
            return true
        default:
            return false
        }
    }

    public static func title(
        for sessionId: String,
        provider: String,
        cwd: String? = nil,
        transcriptPath: String? = nil
    ) -> ResolvedSessionTitle? {
        let normalized = SessionSnapshot.normalizedSupportedSource(provider) ?? provider
        guard supports(provider: normalized) else { return nil }
        guard let resolved = AdeckDaemonStoreClient.resolveTitle(
            provider: normalized,
            sessionId: sessionId,
            cwd: cwd,
            transcriptPath: transcriptPath
        ), let source = SessionTitleSource(rawValue: resolved.source) else {
            return nil
        }
        return ResolvedSessionTitle(title: resolved.title, source: source)
    }

    /// Google Antigravity (`agy`) stores its generated/renamed conversation
    /// title (plus `preview` fallback) in `conversation_summaries.db`, served
    /// through the unified AdeckDaemon store.
    static func antigravityTitle(
        sessionId: String,
        transcriptPath: String? = nil,
        databasePath: String? = nil
    ) -> ResolvedSessionTitle? {
        let path = databasePath ?? AntigravityLineageReader.summariesDatabasePath(transcriptPath: transcriptPath)
        guard let resolved = AdeckDaemonStoreClient.resolveTitle(
            provider: "google-antigravity",
            sessionId: sessionId,
            transcriptPath: transcriptPath,
            databasePath: path
        ), let source = SessionTitleSource(rawValue: resolved.source) else {
            return nil
        }
        return ResolvedSessionTitle(title: resolved.title, source: source)
    }

    /// Batch-read titles for active Antigravity conversations from the unified
    /// AdeckDaemon store.
    static func antigravityTitles(
        sessionIds: [String],
        databasePath: String
    ) -> [String: String] {
        var results: [String: String] = [:]
        for (id, row) in antigravitySummaries(sessionIds: sessionIds, databasePath: databasePath) {
            if let title = row.title ?? row.preview {
                results[id] = title
            }
        }
        return results
    }

    /// Batch-read titles, fallback previews, and background-task execution
    /// state (`status`, `not_fully_idle`, `killed`) from the unified
    /// AdeckDaemon store.
    static func antigravitySummaries(
        sessionIds: [String],
        databasePath: String
    ) -> [String: AntigravitySummaryRow] {
        let raw = AdeckDaemonStoreClient.antigravitySummaries(
            sessionIds: sessionIds,
            databasePath: databasePath
        )
        var results: [String: AntigravitySummaryRow] = [:]
        results.reserveCapacity(raw.count)
        for (id, row) in raw {
            results[id] = AntigravitySummaryRow(
                title: row.title,
                preview: row.preview,
                status: row.status,
                notFullyIdle: row.notFullyIdle,
                hasWaitingSteps: row.hasWaitingSteps,
                killed: row.killed
            )
        }
        return results
    }

    /// TraeCLI thread title / first-prompt lookup routed through the unified
    /// AdeckDaemon store.
    static func traeCliTitle(
        sessionId: String,
        databasePath: String? = nil
    ) -> ResolvedSessionTitle? {
        guard let resolved = AdeckDaemonStoreClient.resolveTitle(
            provider: "traecli",
            sessionId: sessionId,
            databasePath: databasePath
        ), let source = SessionTitleSource(rawValue: resolved.source) else {
            return nil
        }
        return ResolvedSessionTitle(title: resolved.title, source: source)
    }

    static func codexThreadName(sessionId: String) -> String? {
        AdeckDaemonStoreClient.resolveTitle(
            provider: "codex",
            sessionId: sessionId
        )?.title
    }

    /// Every thread name in Codex's session index, keyed by session id, served
    /// from AdeckDaemon's fingerprint-cached unified store.
    public static func codexThreadNames() -> [String: String] {
        AdeckDaemonStoreClient.codexThreadNames()
    }

    /// Canonical thread titles for Codex or TraeCli (merging
    /// `session_index.jsonl` and `state_5.sqlite`) served from AdeckDaemon's
    /// unified store. Returns `ok == false` when AdeckDaemon is transiently
    /// unreachable.
    public static func threadTitles(
        provider: String,
        indexPath: String? = nil,
        stateDBPath: String? = nil
    ) -> (ok: Bool, titles: [String: ResolvedSessionTitle]) {
        let fetched = AdeckDaemonStoreClient.threadTitles(
            provider: provider,
            indexPath: indexPath,
            stateDBPath: stateDBPath
        )
        var mapped: [String: ResolvedSessionTitle] = [:]
        mapped.reserveCapacity(fetched.titles.count)
        for (id, item) in fetched.titles {
            if let source = SessionTitleSource(rawValue: item.source) {
                mapped[id] = ResolvedSessionTitle(title: item.title, source: source)
            }
        }
        return (fetched.ok, mapped)
    }

    static func claudeTitle(sessionId: String, cwd: String?) -> ResolvedSessionTitle? {
        guard let cwd else { return nil }
        guard let resolved = AdeckDaemonStoreClient.resolveTitle(
            provider: "claude",
            sessionId: sessionId,
            cwd: cwd
        ), let source = SessionTitleSource(rawValue: resolved.source) else {
            return nil
        }
        return ResolvedSessionTitle(title: resolved.title, source: source)
    }

    /// Claude's own title for a transcript (`custom-title` > `ai-title`),
    /// resolved through the unified AdeckDaemon store.
    public static func claudeTitle(transcriptPath path: String) -> ResolvedSessionTitle? {
        guard let resolved = AdeckDaemonStoreClient.resolveTitle(
            provider: "claude",
            sessionId: (path as NSString).lastPathComponent,
            transcriptPath: path
        ), let source = SessionTitleSource(rawValue: resolved.source) else {
            return nil
        }
        return ResolvedSessionTitle(title: resolved.title, source: source)
    }
}
