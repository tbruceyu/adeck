import Foundation

/// A lifecycle marker observed in a transcript or rollout. The latest marker
/// tells consumers whether the transcript is currently inside a turn or has
/// reached a terminal state (normal completion or user/error interruption).
public struct TranscriptTurnEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case started
        case completed
    }

    public let kind: Kind
    public let timestamp: Date
    public let interrupted: Bool

    public init(kind: Kind, timestamp: Date, interrupted: Bool = false) {
        self.kind = kind
        self.timestamp = timestamp
        self.interrupted = interrupted
    }
}

/// On-disk lifecycle state observed for a tracked subagent (e.g. Claude Code's
/// `subagents/agent-<id>.meta.json` and `agent-<id>.jsonl`).
public enum SubagentDiskState: Equatable, Sendable {
    /// Subagent metadata explicitly recorded termination (`finished` or `stoppedByUser`).
    case finished
    /// Subagent transcript exists without a terminal metadata flag.
    case active(lastModified: Date?)
    /// No subagent files found on disk.
    case unknown
}

/// Thin facade delegating all Agent turn-completion, interruption, and subagent
/// disk-state parsing to the canonical Rust `adeck-daemon` engine
/// (`/v1/agent-core/turn/*`). Contains zero local transcript JSONL parsers.
public enum TurnCompletion {
    /// Best-effort finished-at timestamp for the latest completed turn in `tail`,
    /// or by reading `transcriptPath` when `tail` is nil.
    public static func finishedAt(
        source: String,
        sessionId: String,
        transcriptPath: String?,
        tail: String? = nil
    ) -> Date? {
        latestCompletion(
            source: source,
            sessionId: sessionId,
            transcriptPath: transcriptPath,
            tail: tail
        )?.timestamp
    }

    /// Best-effort terminal turn event (including interruption semantics) for
    /// the latest finished turn in `tail`, or by reading `transcriptPath`.
    public static func latestCompletion(
        source: String,
        sessionId: String,
        transcriptPath: String?,
        tail: String? = nil
    ) -> TranscriptTurnEvent? {
        AdeckDaemonStoreClient.turnCompletion(
            source: source,
            sessionId: sessionId,
            transcriptPath: transcriptPath,
            tail: tail,
            includeActivity: false
        )?.completion?.asTranscriptTurnEvent()
    }

    /// Combined on-disk terminal turn completion and activity timestamp from a
    /// single hot-cached `adeck-daemon` query.
    public static func completionAndActivity(
        source: String,
        sessionId: String,
        transcriptPath: String
    ) -> (completion: TranscriptTurnEvent?, activity: Date?) {
        guard let result = AdeckDaemonStoreClient.turnCompletion(
            source: source,
            sessionId: sessionId,
            transcriptPath: transcriptPath,
            tail: nil,
            includeActivity: true
        ) else {
            return (nil, nil)
        }
        return (
            result.completion?.asTranscriptTurnEvent(),
            result.activitySecs.map { Date(timeIntervalSince1970: $0) }
        )
    }

    /// Claude Code JSONL completion timestamp (delegated to `adeck-daemon`).
    public static func claudeFinishedTurnTimestamp(in transcriptTail: String) -> Date? {
        latestCompletion(
            source: "claude",
            sessionId: "",
            transcriptPath: nil,
            tail: transcriptTail
        )?.timestamp
    }

    /// Antigravity (`agy`) JSONL completion/interruption timestamp (delegated to `adeck-daemon`).
    public static func antigravityFinishedTurnTimestamp(in transcriptTail: String) -> Date? {
        latestCompletion(
            source: "google-antigravity",
            sessionId: "",
            transcriptPath: nil,
            tail: transcriptTail
        )?.timestamp
    }

    /// Antigravity (`agy`) JSONL latest completion/interruption event (delegated to `adeck-daemon`).
    public static func antigravityLatestCompletion(in transcriptTail: String) -> TranscriptTurnEvent? {
        latestCompletion(
            source: "google-antigravity",
            sessionId: "",
            transcriptPath: nil,
            tail: transcriptTail
        )
    }

    /// Inspect Claude Code's on-disk subagent metadata and transcript via `adeck-daemon`.
    public static func claudeSubagentDiskState(
        transcriptPath: String?,
        agentId: String
    ) -> SubagentDiskState {
        guard let transcriptPath, !transcriptPath.isEmpty, !agentId.isEmpty,
              let resolved = AdeckDaemonStoreClient.claudeSubagentDiskState(
                  transcriptPath: transcriptPath,
                  agentId: agentId
              ) else {
            return .unknown
        }
        switch resolved.state {
        case "finished":
            return .finished
        case "active":
            return .active(lastModified: resolved.lastModifiedSecs.map { Date(timeIntervalSince1970: $0) })
        default:
            return .unknown
        }
    }

    /// Codex / TraeCLI rollout finished-turn timestamp (delegated to `adeck-daemon`).
    public static func codexRolloutFinishedTurnTimestamp(in transcriptTail: String) -> Date? {
        latestCompletion(
            source: "codex",
            sessionId: "",
            transcriptPath: nil,
            tail: transcriptTail
        )?.timestamp
    }

    /// Latest explicit turn lifecycle marker in a Codex / TraeCLI rollout string
    /// (delegated to `adeck-daemon`).
    public static func codexRolloutLatestTurnEvent(in transcriptTail: String) -> TranscriptTurnEvent? {
        guard !transcriptTail.isEmpty else { return nil }
        let payload = transcriptTail.hasSuffix("\n") ? transcriptTail : transcriptTail + "\n"
        return AdeckDaemonStoreClient.scanTranscriptTail(data: Data(payload.utf8))?
            .delta.latestTurnEvent?.asTranscriptTurnEvent()
    }

    /// Read backwards from EOF on disk via `adeck-daemon` until the latest
    /// Codex / TraeCLI lifecycle marker is found.
    public static func codexRolloutLatestTurnEvent(
        atPath path: String,
        maxLineBytes: Int = 1024 * 1024
    ) -> TranscriptTurnEvent? {
        AdeckDaemonStoreClient.codexLatestTurnEvent(
            path: path,
            maxLineBytes: maxLineBytes
        )?.asTranscriptTurnEvent()
    }

    /// Cursor agent transcript completion timestamp (delegated to `adeck-daemon`).
    public static func cursorFinishedTurnTimestamp(
        in transcriptTail: String,
        fallbackTimestamp: Date? = Date()
    ) -> Date? {
        guard let event = latestCompletion(
            source: "cursor",
            sessionId: "",
            transcriptPath: nil,
            tail: transcriptTail
        ) else {
            return nil
        }
        // Preserve explicit caller-provided fallbackTimestamp when the inline
        // tail has a timestamp-less `turn_ended` line.
        if !transcriptTail.contains("\"timestamp\""), let fallbackTimestamp {
            return fallbackTimestamp
        }
        return event.timestamp
    }

    /// True when the transcript indicates the latest turn has finished.
    public static func isLatestTurnFinished(
        source: String,
        sessionId: String,
        transcriptPath: String?,
        tail: String? = nil
    ) -> Bool {
        latestCompletion(
            source: source,
            sessionId: sessionId,
            transcriptPath: transcriptPath,
            tail: tail
        ) != nil
    }
}
