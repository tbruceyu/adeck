import Foundation

/// Per-agent rules for turn lifecycle: whether Stop hooks are trustworthy,
/// whether transcript mtime may revive an idle session, and how long to wait
/// before checking a structured transcript for a completion marker.
public struct AgentLifecyclePolicy: Sendable, Equatable {
    public let reliableStopHook: Bool
    public let allowDiskRevive: Bool
    /// When true, heartbeat may idle an active session once the transcript
    /// shows a finished turn (see `TurnCompletion`).
    public let turnCompleteFromTranscript: Bool
    public let transcriptCompletionSettleTime: TimeInterval

    public init(
        reliableStopHook: Bool,
        allowDiskRevive: Bool,
        turnCompleteFromTranscript: Bool,
        transcriptCompletionSettleTime: TimeInterval
    ) {
        self.reliableStopHook = reliableStopHook
        self.allowDiskRevive = allowDiskRevive
        self.turnCompleteFromTranscript = turnCompleteFromTranscript
        self.transcriptCompletionSettleTime = transcriptCompletionSettleTime
    }

    /// Hook-sparse CLIs that keep writing rollouts without reliable Stop.
    private static let diskReviveSources: Set<String> = [
        "traecli",
        "codex",
    ]

    /// CLIs with an explicit Stop/completion hook. Most should never be revived
    /// from mtime alone; Cursor is handled separately because its transcript is
    /// structured enough to distinguish an in-flight tool call from completion.
    private static let reliableStopSources: Set<String> = [
        "claude",
        "cursor",
        "cursor-cli",
        "gemini",
        "opencode",
        "antigravity",
        "google-antigravity",
        "copilot",
        "qwen",
        "kimi",
        "pi",
        "omp",
        "kiro",
        "hermes",
        "workbuddy",
        "droid",
        "qoder",
        "qoder-cli",
        "codebuddy",
        "codybuddycn",
        "stepfun",
        "cline",
        "windsurf",
        "amp",
        "auggie",
        "goose",
        "crush",
    ]

    /// Sources whose JSONL uses Claude-style `assistant.stop_reason` / `turn_duration`.
    private static let claudeTranscriptSources: Set<String> = [
        "claude",
        "antigravity",
        "qwen",
        "kimi",
        "pi",
        "kiro",
        "hermes",
        "workbuddy",
        "droid",
        "google-antigravity",
    ]

    public static func policy(for source: String) -> AgentLifecyclePolicy {
        let normalized = SessionSnapshot.normalizedSupportedSource(source)
            ?? source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if diskReviveSources.contains(normalized) {
            return AgentLifecyclePolicy(
                reliableStopHook: false,
                allowDiskRevive: true,
                turnCompleteFromTranscript: true,
                transcriptCompletionSettleTime: 3
            )
        }

        switch normalized {
        case "cursor", "cursor-cli":
            return AgentLifecyclePolicy(
                reliableStopHook: true,
                allowDiskRevive: true,
                turnCompleteFromTranscript: true,
                transcriptCompletionSettleTime: 3
            )
        case "trae", "traecn":
            return AgentLifecyclePolicy(
                reliableStopHook: true,
                allowDiskRevive: false,
                turnCompleteFromTranscript: false,
                transcriptCompletionSettleTime: 3
            )
        case "gemini", "opencode":
            return AgentLifecyclePolicy(
                reliableStopHook: true,
                allowDiskRevive: false,
                turnCompleteFromTranscript: false,
                transcriptCompletionSettleTime: 3
            )
        case "cline":
            return AgentLifecyclePolicy(
                reliableStopHook: true,
                allowDiskRevive: false,
                turnCompleteFromTranscript: false,
                transcriptCompletionSettleTime: 3
            )
        default:
            let reliable = reliableStopSources.contains(normalized) || normalized == "claude"
            let claudeTail = claudeTranscriptSources.contains(normalized) || normalized == "claude"
            return AgentLifecyclePolicy(
                reliableStopHook: reliable,
                allowDiskRevive: false,
                turnCompleteFromTranscript: claudeTail,
                transcriptCompletionSettleTime: 3
            )
        }
    }

    /// Whether `syncTranscriptDiskActivity` may bump `lastActivity` from mtime/tail.
    public static func shouldRefreshLastActivityFromDisk(
        source: String,
        turnEnded: Bool
    ) -> Bool {
        guard !turnEnded else { return false }
        return policy(for: source).allowDiskRevive
    }

    /// Whether a session without a process monitor may be considered stale from
    /// silence alone. Reliable completion hooks win over elapsed time.
    public static func shouldIdleUnmonitoredSession(
        source: String,
        status: AgentStatus,
        hasCurrentTool: Bool,
        elapsed: TimeInterval
    ) -> Bool {
        guard status.isActive, !policy(for: source).reliableStopHook else {
            return false
        }
        let threshold: TimeInterval
        switch status {
        case .waitingApproval, .waitingQuestion:
            threshold = 300
        default:
            threshold = hasCurrentTool ? 180 : 300
        }
        return elapsed > threshold
    }

    /// Sources that never expose a local Adeck-hosted CLI PID. Cline is a
    /// VS Code extension (hook-only). Desktop IDE hosts (`cursor`, `trae`, …)
    /// run inside their own app and must not be idled just because no
    /// Adeck-hosted process exists.
    private static let processlessSources: Set<String> = ["cline"]

    /// Whether AdeckHUD should expect a local CLI process it can monitor.
    public static func expectsLocalProcess(source: String) -> Bool {
        let normalized = SessionSnapshot.normalizedSupportedSource(source)
            ?? source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if processlessSources.contains(normalized) { return false }
        if SessionSnapshot.ideHostSources.contains(normalized) { return false }
        return true
    }

    /// Persisted terminal sessions are only a bridge across a short-lived app
    /// restart. Historical prompt text is not proof that an agent is still
    /// attached to the restored pane; publishing it before discovery creates a
    /// stale terminal mascot until the next cleanup pass.
    public static func shouldRestorePersistedTerminalSession(
        hasVerifiedLiveProcess: Bool
    ) -> Bool {
        hasVerifiedLiveProcess
    }

    /// Idle a local CLI session whose process is gone and whose Stop hook never
    /// arrived. Without this, reliable-stop sources stay `.processing` forever
    /// when unmonitored (`shouldIdleUnmonitoredSession` is false).
    public static func shouldIdleMissingLocalProcess(
        source: String,
        status: AgentStatus,
        isRemote: Bool,
        isNativeAppMode: Bool,
        hasLiveProcess: Bool,
        elapsed: TimeInterval,
        grace: TimeInterval = 30
    ) -> Bool {
        guard status.isActive,
              !isRemote,
              !isNativeAppMode,
              !hasLiveProcess,
              expectsLocalProcess(source: source),
              elapsed > grace else { return false }
        return true
    }

    /// Transcript shows a finished turn — idle even without a process monitor.
    /// Rejects stale completions from an earlier turn when `transcriptFinishedAt`
    /// predates the current turn's `turnStartedAt` (e.g. a new prompt was submitted
    /// before the agent flushed its first checkpoint to the transcript on disk).
    public static func shouldIdleFinishedTranscript(
        source: String,
        status: AgentStatus,
        elapsed: TimeInterval,
        transcriptSaysTurnFinished: Bool,
        turnStartedAt: Date? = nil,
        transcriptFinishedAt: Date? = nil
    ) -> Bool {
        guard status.isActive,
              transcriptSaysTurnFinished else { return false }
        if let turnStartedAt, let transcriptFinishedAt,
           transcriptFinishedAt < turnStartedAt {
            return false
        }
        let policy = policy(for: source)
        return policy.turnCompleteFromTranscript
            && elapsed >= policy.transcriptCompletionSettleTime
    }

    /// Whether an idle monitored session should be flipped back to `.processing`
    /// because its transcript/rollout was written recently.
    public static func shouldReviveFromDiskActivity(
        source: String,
        status: AgentStatus,
        turnEnded: Bool,
        hasProcessMonitor: Bool,
        diskActivityAge: TimeInterval,
        reviveWindow: TimeInterval = 90,
        transcriptSaysTurnFinished: Bool = false
    ) -> Bool {
        guard (status == .idle || status == .errored),
              !turnEnded,
              hasProcessMonitor,
              diskActivityAge <= reviveWindow,
              !transcriptSaysTurnFinished else { return false }
        return policy(for: source).allowDiskRevive
    }

    /// A new `task_started` marker is stronger than an older Stop latch. TraeCLI
    /// can start a follow-up turn without delivering another UserPromptSubmit
    /// hook, so the append-only rollout is the only reliable signal that the
    /// still-running process has resumed work.
    public static func shouldStartTurnFromTranscript(
        source: String,
        status: AgentStatus,
        turnEndedAt: Date?,
        hasProcessMonitor: Bool,
        latestTurnEvent: TranscriptTurnEvent
    ) -> Bool {
        guard (status == .idle || status == .errored),
              hasProcessMonitor,
              policy(for: source).allowDiskRevive,
              latestTurnEvent.kind == .started else { return false }
        guard let turnEndedAt else { return true }
        return latestTurnEvent.timestamp > turnEndedAt
    }

    /// Event-driven turn completion observed directly from `JSONLTailer`
    /// (backed by `adeck-daemon`'s `/v1/agent-core/transcript/tail-stream`, e.g.
    /// Cursor's `turn_ended`, Codex/TraeCLI's `task_complete`/`turn_aborted`, or
    /// Antigravity's canceled `PLANNER_RESPONSE`/`GENERIC` steps). Settles active
    /// sessions immediately while rejecting stale markers from an earlier turn.
    public static func shouldCompleteTurnFromTranscript(
        source: String,
        status: AgentStatus,
        activeSubagentCount: Int,
        isRemote: Bool,
        turnStartedAt: Date?,
        latestTurnEvent: TranscriptTurnEvent
    ) -> Bool {
        let normalized = SessionSnapshot.normalizedSupportedSource(source)
            ?? source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let allowedStatus = (status == .processing || status == .running)
            || ((status == .waitingApproval || status == .waitingQuestion)
                && latestTurnEvent.interrupted
                && normalized == "google-antigravity")
        guard allowedStatus,
              activeSubagentCount == 0,
              !isRemote,
              latestTurnEvent.kind == .completed,
              policy(for: source).turnCompleteFromTranscript else {
            return false
        }
        if let turnStartedAt, latestTurnEvent.timestamp < turnStartedAt {
            return false
        }
        return true
    }

    /// Grace window when an `idle_prompt` notification arrives: subagents with no
    /// hook activity for at least this long are treated as leaked/stale rather than
    /// live background work. Claude Code fires `idle_prompt` after ~60s at the
    /// interactive prompt, so 45s clears missed-SubagentStop zombies while keeping
    /// any live background subagent making tool calls.
    public static let idlePromptSubagentGrace: TimeInterval = 45

    /// How long a subagent may remain silent (no hook events and no on-disk
    /// transcript writes) after the parent turn already emitted `Stop`
    /// (`completionDeferredForSubagents == true`) before cleanup prunes it.
    public static let deferredSubagentStaleTimeout: TimeInterval = 120

    /// How long any subagent may remain silent (no hook events and no on-disk
    /// transcript writes) while the parent turn is still open before cleanup
    /// prunes it as leaked.
    public static let activeSubagentStaleTimeout: TimeInterval = 300

    /// Whether a tracked subagent should be pruned during periodic cleanup.
    public static func shouldPruneSubagent(
        diskState: SubagentDiskState,
        completionDeferredForSubagents: Bool,
        subagentInactivity: TimeInterval
    ) -> Bool {
        if diskState == .finished {
            return true
        }
        let threshold = completionDeferredForSubagents
            ? deferredSubagentStaleTimeout
            : activeSubagentStaleTimeout
        return subagentInactivity >= threshold
    }

    /// Idle is a turn state, not a process-lifecycle state. A monitored CLI
    /// stays attached to its terminal until the process-exit monitor removes
    /// the session, regardless of how long it waits for the next prompt.
    public static func shouldRemoveIdleSession(
        status: AgentStatus,
        hasProcessMonitor: Bool,
        idleMinutes: Int,
        userTimeout: Int,
        defaultStaleMinutes: Int = 10
    ) -> Bool {
        guard (status == .idle || status == .errored), !hasProcessMonitor else { return false }
        if userTimeout > 0, idleMinutes >= userTimeout { return true }
        return idleMinutes >= defaultStaleMinutes
    }

    /// Interactive terminal interrupt keys that may abort an active agent turn
    /// without the CLI emitting a Stop hook (e.g. Gemini CLI, OpenCode, or
    /// Claude Code interrupted before first token).
    public enum InterruptKeyKind: Sendable, Equatable {
        case ctrlC
        case escape
    }

    /// Whether a busy local session on a surface that received `Ctrl+C` or `Esc`
    /// and emitted zero hook events during the settle window should converge
    /// cleanly to `.idle (interrupted: true)` instead of spinning forever.
    public static func shouldConvergeAfterInterruptKey(
        kind: InterruptKeyKind,
        status: AgentStatus,
        activeSubagentCount: Int,
        isRemote: Bool,
        lastActivityBeforeInterrupt: Bool,
        secondsSinceInterrupt: TimeInterval,
        terminalAtIdlePrompt: Bool
    ) -> Bool {
        guard (status == .processing || status == .running),
              activeSubagentCount == 0,
              !isRemote,
              lastActivityBeforeInterrupt else {
            return false
        }
        if terminalAtIdlePrompt {
            return secondsSinceInterrupt >= 1.5
        }
        switch kind {
        case .ctrlC:
            return secondsSinceInterrupt >= 4.0
        case .escape:
            return secondsSinceInterrupt >= 4.5
        }
    }
}
