import SwiftUI
import CoreServices
import os.log
import CryptoKit
import AdeckCore

private let log = Logger(subsystem: "dev.adeck.hud", category: "AppState")

struct CodexSubagentMetadata: Equatable, Sendable {
    let parentThreadId: String
    let agentType: String?
    let agentNickname: String?
}

struct ProcessIdentity: Equatable {
    let pid: pid_t
    let startTime: Date?
}

enum AgentStatusAttentionReason: Equatable {
    case completed
    case inputRequired
}

@MainActor
@Observable
final class AppState {
    /// Snapshot of a hook event accepted by HookServer, kept for diagnostics
    /// export (#103). Stored in a fixed-size ring so we can attach the recent
    /// hook stream to bug reports without pulling in full payloads.
    ///
    /// `payloadKeys` lists the top-level JSON field names the hook arrived
    /// with (sorted, no values), and `promptPreview` is a 80-char prefix of
    /// any extracted user prompt. Together those let us tell at a glance
    /// whether a hook fired with an empty / missing prompt vs. fired with a
    /// prompt that the UI then dropped.
    struct DiagnosticHookEvent: Sendable {
        let timestamp: Date
        let source: String?
        let sessionId: String?
        let eventName: String
        let toolName: String?
        let viaPlugin: Bool
        let payloadKeys: [String]
        let promptPreview: String?
    }

    var sessions: [String: SessionSnapshot] = [:]
    @ObservationIgnored
    private(set) var restoredAgentSessions: [String: RestoredAgentSession] = [:]
    /// Monotonic counter incremented whenever a terminal surface explicitly clears
    /// or switches its active conversation in place (e.g. `/clear`, `/new`).
    @ObservationIgnored
    private(set) var conversationResetGenerationBySurface: [String: UInt64] = [:]
    /// Surfaces whose live conversation was explicitly cleared via `/clear` (or
    /// `/new` / `/reset`) and have not yet emitted a hook for the next session.
    @ObservationIgnored
    private(set) var clearedSurfaces: Set<String> = []
    @ObservationIgnored
    var completionPreviewHistory = CompletionPreviewHistory()
    @ObservationIgnored
    var programStatusStates: [String: ProgramStatusSurfaceState] = [:]
    private var viewedTurnEndDates: [String: Date] = [:]
    var activeSessionId: String?
    private(set) var agentStatusAttentionSessionId: String?
    private(set) var agentStatusAttentionReason: AgentStatusAttentionReason?

    func setAgentStatusAttention(sessionId: String, reason: AgentStatusAttentionReason) {
        agentStatusAttentionSessionId = sessionId
        agentStatusAttentionReason = reason
    }

    func clearAgentStatusAttention() {
        agentStatusAttentionSessionId = nil
        agentStatusAttentionReason = nil
    }

    var visibleStatusBarSessions: [String: SessionSnapshot] {
        let hooksAllowed = isLocalMonitoringAllowed()
        return sessions.filter { _, session in
            let isBot = AgentStatusPresentationSettings.isBotSource(session.source)
            if !isBot && !hooksAllowed && !session.isRemote && session.source != AdeckHUDManager.agentTaskSource {
                return false
            }
            return AgentStatusPresentationSettings.isVisibleInStatusBar(source: session.source)
        }
    }

    func orderedSessionIds() -> [String] {
        visibleStatusBarSessions.sorted { lhs, rhs in
            AgentStatusDisplaySortKey(
                sessionId: lhs.key,
                status: lhs.value.status,
                promptSubmittedAt: lhs.value.promptOrderTimestamp,
                turnEndedAt: lhs.value.turnEndedAt,
                lastViewedTurnEndedAt: viewedTurnEndDates[lhs.key]
            ) < AgentStatusDisplaySortKey(
                sessionId: rhs.key,
                status: rhs.value.status,
                promptSubmittedAt: rhs.value.promptOrderTimestamp,
                turnEndedAt: rhs.value.turnEndedAt,
                lastViewedTurnEndedAt: viewedTurnEndDates[rhs.key]
            )
        }.map(\.key)
    }

    func hasUnseenCompletion(sessionId: String) -> Bool {
        guard let session = sessions[sessionId],
              session.status == .idle,
              !session.interrupted,
              let turnEndedAt = session.turnEndedAt else { return false }
        return viewedTurnEndDates[sessionId].map { $0 < turnEndedAt } ?? true
    }

    func hasUnseenCompletion(forSurfaceId surfaceId: String) -> Bool {
        let trimmed = surfaceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        for (sessionId, session) in sessions {
            guard session.adeckSurfaceId == trimmed else { continue }
            guard AgentNotificationAggregationPolicy.presentation(for: session.runContext)
                != .suppressChild else { continue }
            if hasUnseenCompletion(sessionId: sessionId) {
                return true
            }
        }
        return false
    }

    @discardableResult
    func markSessionTurnViewed(sessionId: String) -> String? {
        guard let session = sessions[sessionId],
              session.status == .idle,
              let turnEndedAt = session.turnEndedAt else { return nil }
        let changed = viewedTurnEndDates[sessionId] != turnEndedAt
        viewedTurnEndDates[sessionId] = turnEndedAt
        if agentStatusAttentionSessionId == sessionId,
           agentStatusAttentionReason == .completed {
            clearAgentStatusAttention()
        }
        guard changed,
              let surfaceId = session.adeckSurfaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !surfaceId.isEmpty else { return nil }
        return surfaceId
    }

    @discardableResult
    func markCompletedSessionsViewed(surfaceId: String) -> Set<String> {
        markCompletedSessionsViewed { $0.adeckSurfaceId == surfaceId }
    }

    @discardableResult
    func markCompletedSessionsViewed(surfaceIds: Set<String>) -> Set<String> {
        guard !surfaceIds.isEmpty else { return [] }
        return markCompletedSessionsViewed { session in
            guard let surfaceId = session.adeckSurfaceId else { return false }
            return surfaceIds.contains(surfaceId)
        }
    }

    func markAgentTaskViewed(id: String) {
        let sessionId = "\(AdeckHUDManager.agentTaskSource):\(id)"
        markSessionTurnViewed(sessionId: sessionId)
    }

    func markBotSessionViewed(conversationID: String) {
        let sessionId = "\(AdeckHUDManager.botTaskSource):\(conversationID)"
        markSessionTurnViewed(sessionId: sessionId)
    }

    @discardableResult
    private func markCompletedSessionsViewed(
        where matches: (SessionSnapshot) -> Bool
    ) -> Set<String> {
        var clearedSurfaceIDs: Set<String> = []
        for (sessionId, session) in sessions {
            guard session.status == .idle,
                  let turnEndedAt = session.turnEndedAt,
                  matches(session),
                  viewedTurnEndDates[sessionId] != turnEndedAt else { continue }
            viewedTurnEndDates[sessionId] = turnEndedAt
            if let surfaceId = session.adeckSurfaceId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !surfaceId.isEmpty {
                clearedSurfaceIDs.insert(surfaceId)
            }
            if agentStatusAttentionSessionId == sessionId,
               agentStatusAttentionReason == .completed {
                clearAgentStatusAttention()
            }
        }
        return clearedSurfaceIDs
    }
    var permissionQueue: [PermissionRequest] = []
    var questionQueue: [QuestionRequest] = []
    var terminalPromptQueues: [String: [TerminalPromptSnapshot]] = [:]

    @ObservationIgnored
    private(set) var recentHookEvents: [DiagnosticHookEvent] = []
    @ObservationIgnored
    private let maxRecentHookEvents = 100

    func recordHookEvent(
        source: String?,
        sessionId: String?,
        eventName: String,
        toolName: String?,
        viaPlugin: Bool,
        payloadKeys: [String],
        promptPreview: String?
    ) {
        recentHookEvents.append(DiagnosticHookEvent(
            timestamp: Date(),
            source: source,
            sessionId: sessionId,
            eventName: eventName,
            toolName: toolName,
            viaPlugin: viaPlugin,
            payloadKeys: payloadKeys,
            promptPreview: promptPreview
        ))
        if recentHookEvents.count > maxRecentHookEvents {
            recentHookEvents.removeFirst(recentHookEvents.count - maxRecentHookEvents)
        }
    }

    /// Called when the user sends `Ctrl+C` or `Esc` to a terminal surface.
    /// Schedules a bounded one-shot settle check so CLIs that drop their `Stop`
    /// hook on interactive cancellation (e.g. Gemini CLI, OpenCode, or Claude
    /// interrupted before first token) do not leave spinners stuck forever.
    func noteSurfaceInterruptKey(
        surfaceId: String,
        kind: AgentLifecyclePolicy.InterruptKeyKind,
        isAtIdlePrompt: @escaping @MainActor () -> Bool
    ) {
        let trimmedSurfaceId = surfaceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSurfaceId.isEmpty else { return }
        let candidateIds = sessions.compactMap { id, session -> String? in
            guard session.adeckSurfaceId == trimmedSurfaceId,
                  !session.isRemote,
                  (session.status == .processing || session.status == .running),
                  session.activeSubagentCount == 0 else {
                return nil
            }
            return id
        }
        guard !candidateIds.isEmpty else { return }

        let interruptAt = Date()
        interruptConvergenceTasks.removeValue(forKey: trimmedSurfaceId)?.cancel()
        interruptConvergenceTasks[trimmedSurfaceId] = Task { @MainActor [weak self] in
            defer { self?.interruptConvergenceTasks.removeValue(forKey: trimmedSurfaceId) }

            // First quick check at 1.8s (settles promptly when shell/agent returns to prompt),
            // followed by a final check at 4.6s for CLIs that stay in a TUI without OSC 133.
            let checkpoints: [UInt64] = [1_800_000_000, 2_800_000_000]
            for delayNs in checkpoints {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let self else { return }
                let now = Date()
                let elapsed = now.timeIntervalSince(interruptAt)
                let promptIdle = isAtIdlePrompt()
                var settledAny = false
                var stillHasActiveCandidate = false

                for sid in candidateIds {
                    guard var session = self.sessions[sid],
                          session.adeckSurfaceId == trimmedSurfaceId else { continue }
                    let quietSinceInterrupt = session.lastActivity <= interruptAt
                    if AgentLifecyclePolicy.shouldConvergeAfterInterruptKey(
                        kind: kind,
                        status: session.status,
                        activeSubagentCount: session.activeSubagentCount,
                        isRemote: session.isRemote,
                        lastActivityBeforeInterrupt: quietSinceInterrupt,
                        secondsSinceInterrupt: elapsed,
                        terminalAtIdlePrompt: promptIdle
                    ) {
                        session.status = .idle
                        session.interrupted = true
                        session.currentTool = nil
                        session.toolDescription = nil
                        session.turnStartedAt = nil
                        session.turnEndedAt = now
                        session.completionDeferredForSubagents = false
                        session.completionDeferredForBackgroundTasks = false
                        self.sessions[sid] = session
                        settledAny = true
                    } else if quietSinceInterrupt && (session.status == .processing || session.status == .running) {
                        stillHasActiveCandidate = true
                    }
                }
                if settledAny {
                    self.scheduleSave()
                    self.refreshDerivedState()
                }
                if !stillHasActiveCandidate {
                    return
                }
            }
        }
    }
    /// Cache of in-flight PreToolUse records keyed by tool_use_id. Used to correlate
    /// permission requests back to their originating tool call. See AppState+ToolUseCache.
    @ObservationIgnored
    var pendingToolUses: [String: PreToolUseRecord] = [:]
    /// Records the transcript path currently watched for each session so we only
    /// reattach when the path actually changes. See AppState+TranscriptTailer.
    @ObservationIgnored
    var attachedTranscriptPaths: [String: String] = [:]
    /// Coalesces transcript fallback probes and keeps their disk/JSON work off
    /// the main actor.
    @ObservationIgnored
    var transcriptActivityTask: Task<Void, Never>?
    /// One-shot convergence tasks keyed by Adeck terminal surface ID that settle
    /// stuck `.processing`/`.running` cards if a user sends `Ctrl+C`/`Esc` and
    /// the CLI never emits a `Stop` hook.
    @ObservationIgnored
    private var interruptConvergenceTasks: [String: Task<Void, Never>] = [:]
    /// Watches active session transcripts for appended assistant lines. Lazily
    /// constructed so the delta handler can safely capture `self`.
    @ObservationIgnored
    lazy var transcriptTailer: JSONLTailer = JSONLTailer { [weak self] delta in
        Task { @MainActor in
            self?.applyTranscriptDelta(delta)
        }
    }
    /// Active JSON-RPC client connected to `codex app-server`, or nil when
    /// Codex Desktop isn't running. See AppState+CodexAppServer.
    @ObservationIgnored
    var codexAppServerClient: CodexAppServerClient?
    /// NSWorkspace launch/terminate observers tracking Codex Desktop.
    @ObservationIgnored
    var codexAppServerObservers: [NSObjectProtocol]?
    /// Gate controlling whether remote SSH agent telemetry (hooks + OSC 7501)
    /// is accepted for a given remote host. Wired by `AdeckHUDManager` to
    /// `RemoteManager.shared.hasHooksInstalled`; nil in standalone unit tests.
    @ObservationIgnored
    var isRemoteHostBridgeInjected: ((_ hostId: String?, _ hostName: String?) -> Bool)?
    /// Gate for local Agent Hook / OSC 7501 monitoring. Wired by `AdeckHUDManager`
    /// to `AgentHooksSettings.isEnabled()`. Defaults to `nil` (allowed) so standalone
    /// unit tests instantiating `AppState()` directly remain deterministic.
    var isLocalAgentHooksEnabled: (() -> Bool)?

    func isRemoteMonitoringAllowed(hostId: String?, hostName: String?) -> Bool {
        guard let gate = isRemoteHostBridgeInjected else { return true }
        return gate(hostId, hostName)
    }

    func isLocalMonitoringAllowed() -> Bool {
        guard let gate = isLocalAgentHooksEnabled else { return true }
        return gate()
    }

    /// Computed: first item in permission queue (backward compat for UI reads)
    var pendingPermission: PermissionRequest? { permissionQueue.first }
    /// Computed: first item in question queue
    var pendingQuestion: QuestionRequest? { questionQueue.first }
    func terminalPrompt(for sessionId: String) -> TerminalPromptSnapshot? {
        terminalPromptQueues[sessionId]?.first
    }
    func terminalPromptCount(for sessionId: String) -> Int {
        terminalPromptQueues[sessionId]?.count ?? 0
    }
    /// Preview-only: mock question payload for DebugHarness (no continuation needed)
    var previewQuestionPayload: QuestionPayload?
    var surface: IslandSurface = .collapsed
    /// True when the menu bar icon is being used to reveal the same idle-expanded
    /// affordance as hovering over the top island.
    var statusItemRevealActive = false

    var justCompletedSessionId: String? {
        if case .completionCard(let id) = surface { return id }
        return nil
    }

    private var maxHistory: Int { SettingsManager.shared.maxToolHistory }
    private var cleanupTimer: Timer?
    private var autoCollapseTask: Task<Void, Never>?
    private var completionQueue: [String] = []
    /// Mouse must enter the panel before auto-collapse is allowed (prevents instant dismiss)
    var completionHasBeenEntered = false
    /// Auto-collapse timer fired but mouse is inside panel — defer collapse until mouse leaves
    var deferCollapseOnMouseLeave = false
    private var processMonitors: [String: (source: DispatchSourceProcess, process: ProcessIdentity)] = [:]

    /// Whether a live process exit-monitor is attached for this session.
    /// Used by transcript disk-activity fallback (other files in this module).
    func hasProcessMonitor(for sessionId: String) -> Bool {
        processMonitors[sessionId] != nil
    }
    private var exitingSessions: [String: ProcessIdentity] = [:]
    private var saveTimer: Timer?
    private var fsEventStream: FSEventStreamRef?
    private var lastFSScanTime: Date = .distantPast
    private var delayedFSScanTask: Task<Void, Never>?
    private var discoveryScanTask: Task<Void, Never>?
    /// At most one off-main TraeCLI title lookup per tracked session. This is
    /// event-driven; terminal rendering and input never touch TraeCLI's store.
    private var traeCliTitleTasks: [String: Task<Void, Never>] = [:]
    /// Sessions whose bounded title-generation window has already elapsed. A
    /// new user prompt clears the marker and allows one new lookup cycle.
    private var traeCliTitleLookupsExhausted: Set<String> = []
    private var pendingDiscoveryRescan = false
    private var isShowingCompletion: Bool {
        if case .completionCard = surface { return true }
        return false
    }
    /// True when an interactive card (approval or question) is visible — completions must queue.
    private var isShowingInteractive: Bool {
        switch surface {
        case .approvalCard, .questionCard: return true
        default: return false
        }
    }
    private var modelReadRetryAt: [String: Date] = [:]
    /// Absorbs Claude Code's idle background compaction hooks (#388).
    @ObservationIgnored
    var backgroundCompactions = BackgroundCompactionFilter()
    /// Open Google Antigravity (`agy`) tool calls tracked by step index (#423).
    @ObservationIgnored
    var antigravityOpenToolCalls: [String: [Int: AntigravityOpenToolCall]] = [:]
    @ObservationIgnored
    var antigravityPromptSteps: [String: Int] = [:]
    @ObservationIgnored
    var antigravityStoreReads: [String: AntigravityStoreRead] = [:]
    @ObservationIgnored
    var antigravityStepReadsInFlight: Set<String> = []
    @ObservationIgnored
    var antigravityStepsReader: @Sendable (String, Set<Int>) -> AntigravityToolCallStore.Steps? = {
        AntigravityStepReader.read(databasePath: $0, steps: $1)
    }
    @ObservationIgnored
    var antigravityStoreStampReader: @Sendable (String) -> AntigravityStepReader.Stamp? = {
        AntigravityStepReader.stamp(databasePath: $0)
    }
    /// Resolved Antigravity conversation lineage, keyed by conversation id.
    @ObservationIgnored
    var antigravityLineages: [String: AntigravityConversationLineage] = [:]
    @ObservationIgnored
    var antigravityLineageLookups: [String: AntigravityLineageLookup] = [:]
    @ObservationIgnored
    var antigravityLineageReader: (String, String) -> AntigravityConversationLineage? = {
        AntigravityLineageReader.lineage(conversationId: $0, databasePath: $1)
    }
    /// Watchers and stamp cache for Antigravity `conversation_summaries.db` title sync.
    @ObservationIgnored
    var antigravityTitleWatchers: [String: AntigravitySummariesWatcher] = [:]
    @ObservationIgnored
    var antigravityTitleStamps: [String: AntigravityStepReader.Stamp] = [:]
    @ObservationIgnored
    var antigravityTitleReadsInFlight: Set<String> = []
    /// Tracks active Antigravity turns that have already been observed in a running
    /// summary state (`CASCADE_RUN_STATUS_RUNNING` / `not_fully_idle`) during the
    /// current turn, plus when an idle summary was first observed for settle gating.
    @ObservationIgnored
    var antigravityObservedRunningInSummary: Set<String> = []
    @ObservationIgnored
    var antigravityIdleObservedAt: [String: Date] = [:]
    @ObservationIgnored
    var antigravityIdleRecheckTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored
    var antigravityTitlesReader: (@Sendable ([String], String) -> [String: String])?
    @ObservationIgnored
    var antigravitySummariesReader: @Sendable ([String], String) -> [String: AntigravitySummaryRow] = {
        SessionTitleStore.antigravitySummaries(sessionIds: $0, databasePath: $1)
    }

    private var dismissedPermissionSessionIds: Set<String> = []
    private func nextVisiblePermissionIndex() -> Int? {
        permissionQueue.firstIndex { request in
            let sid = request.event.sessionId ?? "default"
            return !dismissedPermissionSessionIds.contains(sid)
        }
    }

    var rotatingSessionId: String?
    var rotatingSession: SessionSnapshot? {
        guard let rid = rotatingSessionId else { return nil }
        return sessions[rid]
    }
    private var rotationTimer: Timer?

    private func startCleanupTimer() {
        guard cleanupTimer == nil else { return }
        // Hooks and JSONL tailers handle the normal fast path. This timer is a
        // fallback for missed lifecycle events, so it does not need UI cadence.
        cleanupTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.cleanupIdleSessions()
            }
        }
    }

    func cleanupIdleSessions() {
        // 1. Verify monitored PIDs are still alive (DispatchSource can silently miss exits)
        //    Also kill orphaned processes (ppid <= 1, terminal closed but process survived).
        var deadMonitors: [(String, ProcessIdentity)] = []
        var orphaned: [(String, pid_t)] = []
        for (sessionId, monitor) in processMonitors {
            let process = monitor.process
            let pid = process.pid
            // Check if the monitored process is still the same live process.
            if !Self.isLiveProcess(process) {
                deadMonitors.append((sessionId, process))
                continue
            }
            // Check for orphaned processes (ppid <= 1)
            var info = proc_bsdinfo()
            let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
            if ret > 0 && info.pbi_ppid <= 1 && shouldTerminateOrphanedProcess(sessionId: sessionId, pid: pid) {
                orphaned.append((sessionId, pid))
            }
        }
        for (sessionId, process) in deadMonitors {
            // PID gone but monitor didn't fire — treat as process exit so session is removed
            // promptly (after 5s grace) instead of lingering for 10 minutes.
            handleProcessExit(sessionId: sessionId, exitedProcess: process)
        }
        for (sessionId, pid) in orphaned {
            kill(pid, SIGTERM)
            removeSession(sessionId)
        }

        // 1b. Hook-sparse CLIs (Traecli / Codex rollouts) and Cursor's response/tool
        //     stream keep appending the transcript even when tool hooks don't fire.
        //     Refresh lastActivity from transcript mtime / latest tail timestamp before the thinking-timeout
        //     below can false-idle a still-running turn, and revive monitored sessions
        //     that were already flipped idle while the file was still growing.
        syncTranscriptDiskActivity()
        checkAntigravityOpenToolCalls()
        if pruneAntigravitySubagentSessions() {
            scheduleSave()
        }
        syncAntigravityTitleWatchers()
        refreshAntigravitySessionTitles()

        // 2. Reset likely-stuck sessions only when we have neither a process monitor
        //    nor a reliable completion hook. Reliable hook-driven sources (notably
        //    Cline, whose bridge intentionally has no PID) must remain active until
        //    Stop/TaskComplete instead of false-idling during a long task.
        //    - No tool + no monitor: 300s (agents can think for several minutes)
        //    - Has tool + no monitor: 180s (long build / deep thinking with missed exit)
        //    - waitingApproval/Question + no monitor: 300s (connection likely dropped)
        //
        //    Skip remote sessions: they NEVER have a local process monitor (the CLI runs
        //    on the remote host), and a long-running remote task that doesn't fire hook
        //    events for >180s shouldn't be force-flipped to idle here — it'll then be
        //    swept by Section 4. Remote session lifecycle is driven by remote-end hooks
        //    and SSH connection state in RemoteManager, not by local timeouts. (#121)
        for (key, session) in sessions
            where processMonitors[key] == nil
            && session.status != .idle
            && !session.isRemote
            && session.source != AdeckHUDManager.agentTaskSource {
            let elapsed = -session.lastActivity.timeIntervalSinceNow
            if AgentLifecyclePolicy.shouldIdleUnmonitoredSession(
                source: session.source,
                status: session.status,
                hasCurrentTool: session.currentTool != nil,
                elapsed: elapsed
            ) {
                sessions[key]?.status = .idle
                sessions[key]?.currentTool = nil
                sessions[key]?.toolDescription = nil
                sessions[key]?.turnStartedAt = nil
            }
        }

        // 2a. Reconcile subagents that have finished on disk (Claude `.meta.json`)
        //     or gone silent past the stale timeout (e.g. a dropped SubagentStop).
        //     Without this, a single leaked subagent keeps `activeSubagentCount > 0`
        //     forever, deferring every subsequent Stop and blocking step 2b.
        //     Remote sessions skip local disk checks but still apply timeout pruning.
        let now = Date()
        let sessionKeysWithSubagents = sessions.compactMap { key, session in
            !session.subagents.isEmpty ? key : nil
        }
        for key in sessionKeysWithSubagents {
            guard let session = sessions[key] else { continue }
            let normalizedSource = SessionSnapshot.normalizedSupportedSource(session.source) ?? session.source
            let checkClaudeDiskState = !session.isRemote
                && AgentLifecyclePolicy.policy(for: normalizedSource).turnCompleteFromTranscript
                && normalizedSource != "codex"
                && normalizedSource != "traecli"
                && normalizedSource != "cursor"
                && normalizedSource != "cursor-cli"
            var diskStates: [String: SubagentDiskState] = [:]
            if checkClaudeDiskState {
                for agentId in session.subagents.keys {
                    diskStates[agentId] = TurnCompletion.claudeSubagentDiskState(
                        transcriptPath: session.transcriptPath,
                        agentId: agentId
                    )
                }
            }
            let effects = reconcileStaleSubagents(
                in: &sessions,
                sessionId: key,
                diskStates: diskStates,
                now: now
            )
            for effect in effects {
                executeEffect(effect, sessionId: key)
            }
            if effects.contains(where: { if case .enqueueCompletion = $0 { return true } else { return false } }),
               let completedSession = sessions[key],
               !completedSession.interrupted,
               shouldAutoOpenPendingSurface(for: key) {
                AgentCompletionNotifier.notify(sessionId: key, session: completedSession)
            }
        }

        // 2b. Live transcript completion is event-driven via `JSONLTailer`
        //     (DispatchSource on a background queue) and reconciled off-main in
        //     `syncTranscriptDiskActivity()` above, avoiding synchronous disk
        //     I/O on the main thread during periodic cleanup.

        // 2c. Reliable-stop CLIs never idle from silence when unmonitored
        //     (`shouldIdleUnmonitoredSession` is false). If Stop was missed and
        //     no PID was captured, re-scan for a live Adeck-hosted process;
        //     if none exists after a short grace, idle so a finished CLI cannot
        //     linger for hours. Skip Cline and desktop IDE hosts — they have no
        //     local CLI PID by design.
        for (key, session) in sessions
            where processMonitors[key] == nil
            && session.status != .idle
            && !session.isRemote
            && !session.isNativeAppMode
            && AgentLifecyclePolicy.expectsLocalProcess(source: session.source) {
            if SessionOwnershipPolicy.allowsHeuristicBinding(source: session.source),
               let cwd = session.cwd,
               let pid = Self.findPidForCwd(cwd, source: session.source),
               let process = Self.liveProcessIdentity(for: pid) {
                setSessionProcessIdentity(process, for: key)
                monitorProcess(sessionId: key, process: process)
                continue
            }
            let live = resolvedSessionProcessIdentity(for: key).map { Self.isLiveProcess($0) } ?? false
            let elapsed = -session.lastActivity.timeIntervalSinceNow
            if AgentLifecyclePolicy.shouldIdleMissingLocalProcess(
                source: session.source,
                status: session.status,
                isRemote: session.isRemote,
                isNativeAppMode: session.isNativeAppMode,
                hasLiveProcess: live,
                elapsed: elapsed
            ) {
                sessions[key]?.status = .idle
                sessions[key]?.currentTool = nil
                sessions[key]?.toolDescription = nil
                sessions[key]?.turnStartedAt = nil
                sessions[key]?.turnEndedAt = Date()
            }
        }

        // 3. Verify PID liveness for sessions without monitors but with a known PID.
        //    If the process died: idle sessions are removed directly (no grace needed),
        //    non-idle sessions go through handleProcessExit for the 5s grace period.
        //    Skip remote sessions — their processes run on the remote host, not locally.
        for (key, session) in sessions where processMonitors[key] == nil && !session.isRemote {
            guard let process = resolvedSessionProcessIdentity(for: key) else { continue }
            if !Self.isLiveProcess(process) {
                if exitingSessions[key] == process { continue }
                if session.status == .idle {
                    removeSession(key)
                } else {
                    handleProcessExit(sessionId: key, exitedProcess: process)
                }
            }
        }

        // 3b. Native app sessions (OpenCode desktop, Codex app, etc.) whose app is no longer
        //     running should be cleaned up — these apps can't send SessionEnd when force-quit.
        //     Don't check PID liveness here: the dedup in integrateDiscovered may have
        //     reattached a CLI PID to the old native app session, keeping it alive incorrectly.
        //     `runningApplications` builds an object per running process (often 1,000+),
        //     so only pay for it when a native-app session actually exists.
        if sessions.values.contains(where: { $0.isNativeAppMode && $0.termBundleId != nil }) {
            let runningBundleIds = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
            for (key, session) in sessions {
                guard session.isNativeAppMode,
                      let bundleId = session.termBundleId,
                      !runningBundleIds.contains(bundleId) else { continue }
                removeSession(key)
            }
        }

        // 4. Remove stale idle sessions only when no live CLI process is being
        //    monitored. Idle means the current turn finished; it does not mean
        //    the interactive agent exited. Monitored sessions are removed by
        //    the process-exit path instead.
        let userTimeout = SettingsManager.shared.sessionTimeout
        let defaultStaleMinutes = 10  // for sessions without process monitor
        for (key, session) in sessions where session.status == .idle {
            let idleMinutes = Int(-session.lastActivity.timeIntervalSinceNow / 60)
            let hasMonitor = processMonitors[key] != nil
            if AgentLifecyclePolicy.shouldRemoveIdleSession(
                status: session.status,
                hasProcessMonitor: hasMonitor,
                idleMinutes: idleMinutes,
                userTimeout: userTimeout,
                defaultStaleMinutes: defaultStaleMinutes
            ) {
                removeSession(key)
            }
        }

        // 5. Reclaim memory for abandoned tool_use_id cache entries.
        prunePendingToolUses()

        refreshDerivedState()
    }

    private nonisolated static func currentPluginSessionMode() -> String {
        UserDefaults.standard.string(forKey: SettingsKey.pluginSessionMode)
            ?? SettingsDefaults.pluginSessionMode
    }

    // MARK: - Process Monitoring (DispatchSource)

    private func currentSessionProcessIdentity(for sessionId: String) -> ProcessIdentity? {
        guard sessions[sessionId]?.isRemote != true,
              let pid = sessions[sessionId]?.cliPid, pid > 0 else { return nil }
        return ProcessIdentity(pid: pid, startTime: sessions[sessionId]?.cliStartTime)
    }

    private func resolvedSessionProcessIdentity(for sessionId: String) -> ProcessIdentity? {
        guard let process = currentSessionProcessIdentity(for: sessionId) else { return nil }
        if let resolved = Self.trackedProcessIdentity(for: process.pid, source: sessions[sessionId]?.source) {
            if resolved != process {
                setSessionProcessIdentity(resolved, for: sessionId)
            }
            return resolved
        }
        if process.startTime != nil { return process }
        guard let refreshed = Self.liveProcessIdentity(for: process.pid) else { return process }
        setSessionProcessIdentity(refreshed, for: sessionId)
        return refreshed
    }

    private func setSessionProcessIdentity(_ process: ProcessIdentity, for sessionId: String) {
        sessions[sessionId]?.cliPid = process.pid
        sessions[sessionId]?.cliStartTime = process.startTime
    }

    private func shouldTerminateOrphanedProcess(sessionId: String, pid: pid_t) -> Bool {
        Self.shouldTerminateOrphanedProcess(
            session: sessions[sessionId],
            pid: pid
        )
    }

    nonisolated static func shouldTerminateOrphanedProcess(
        session: SessionSnapshot?,
        pid: pid_t,
        executablePath: (pid_t) -> String? = { AppState.executablePath(for: $0) },
        arguments: (pid_t) -> [String]? = { AppState.getProcessArgs($0) }
    ) -> Bool {
        // Shared background app-server daemons serve multiple terminals and
        // outlive the TUI that started them; never terminate them as orphans.
        if isTraeCliAppServer(pid, executablePath: executablePath, arguments: arguments) {
            return false
        }
        if isCodexAppServerDaemon(pid, executablePath: executablePath, arguments: arguments) {
            return false
        }
        guard let session else { return true }
        if session.isNativeAppMode || session.isRemote { return false }
        guard let source = SessionSnapshot.normalizedSupportedSource(session.source) else { return true }
        return !isNativeAppProcess(pid, source: source, executablePath: executablePath)
    }

    nonisolated static func isTraeCliAppServer(
        _ pid: pid_t,
        executablePath: (pid_t) -> String? = { AppState.executablePath(for: $0) },
        arguments: (pid_t) -> [String]? = { AppState.getProcessArgs($0) }
    ) -> Bool {
        guard let path = executablePath(pid),
              CLIProcessResolver.sourceMatchesExecutablePath(path, source: "traecli") else {
            return false
        }
        guard let args = arguments(pid) else { return true }
        return CLIProcessResolver.isTraeCliAppServer(arguments: args)
    }

    nonisolated static func isCodexAppServerDaemon(
        _ pid: pid_t,
        executablePath: (pid_t) -> String? = { AppState.executablePath(for: $0) },
        arguments: (pid_t) -> [String]? = { AppState.getProcessArgs($0) }
    ) -> Bool {
        guard let path = executablePath(pid),
              CLIProcessResolver.sourceMatchesExecutablePath(path, source: "codex") else {
            return false
        }
        guard let args = arguments(pid) else { return true }
        return CLIProcessResolver.isCodexAppServerDaemon(arguments: args)
    }

    nonisolated static func liveProcessIdentity(for pid: pid_t) -> ProcessIdentity? {
        guard pid > 0, kill(pid, 0) == 0 else { return nil }
        return ProcessIdentity(pid: pid, startTime: getProcessStartTime(pid))
    }

    private nonisolated static func isLiveProcess(_ process: ProcessIdentity) -> Bool {
        guard process.pid > 0, kill(process.pid, 0) == 0 else { return false }
        guard let expectedStart = process.startTime else { return true }
        return getProcessStartTime(process.pid) == expectedStart
    }

    private nonisolated static func trackedProcessIdentity(for pid: pid_t, source: String?) -> ProcessIdentity? {
        guard pid > 0 else { return nil }

        var currentPid: pid_t? = pid
        var visited = Set<pid_t>()
        var firstLiveProcess: ProcessIdentity?

        for _ in 0..<6 {
            guard let candidatePid = currentPid,
                  candidatePid > 0,
                  !visited.contains(candidatePid),
                  let process = liveProcessIdentity(for: candidatePid) else {
                break
            }

            visited.insert(candidatePid)
            if firstLiveProcess == nil {
                firstLiveProcess = process
            }
            if let path = executablePath(for: candidatePid),
               CLIProcessResolver.sourceMatchesExecutablePath(path, source: source) {
                return process
            }
            currentPid = parentPID(for: candidatePid)
        }

        return firstLiveProcess
    }

    private nonisolated static func parentPID(for pid: pid_t) -> pid_t? {
        ProcessTreeLookup.parentPID(of: pid)
    }

    /// Whether a process genuinely runs inside one of THIS app's terminal
    /// surfaces, used to reject external terminals that merely inherited a
    /// leaked `ADECK_SURFACE_ID` env var.
    typealias HostOwnership = ProcessHostOwnership

    /// Walk the process tree upward from `pid` to decide ownership.
    ///
    /// AdeckHUD runs in-process inside the Adeck app, so any agent CLI
    /// started in an Adeck surface has this app's pid (`getpid()`) somewhere
    /// in its ancestry (including across Ghostty's setuid-root `/usr/bin/login`
    /// intermediary, which `sysctl(KERN_PROC_PID)` can traverse while
    /// `proc_pidinfo(PROC_PIDTBSDINFO)` cannot).
    nonisolated static func ownership(ofProcess pid: pid_t) -> HostOwnership {
        ProcessTreeLookup.ownership(ofProcess: pid)
    }

    private nonisolated static func isNativeAppProcess(
        _ pid: pid_t,
        source: String,
        executablePath: (pid_t) -> String? = { AppState.executablePath(for: $0) }
    ) -> Bool {
        guard let path = executablePath(pid)?.lowercased() else { return false }
        switch source {
        case "cursor":     return path.contains("/cursor.app/contents/")
        case "trae":       return path.contains("/trae.app/contents/")
        case "traecn":     return path.contains("/trae.app/contents/") || path.contains("/traecn.app/contents/")
        case "qoder":      return path.contains("/qoder.app/contents/")
        case "droid":      return path.contains("/factory.app/contents/")
        case "codebuddy":  return path.contains("/codebuddy.app/contents/")
        case "codybuddycn": return path.contains("/codebuddycn.app/contents/") || path.contains("/codebuddy.app/contents/")
        case "stepfun":    return path.contains("/stepfun.app/contents/")
        case "codex":      return path.contains("/codex.app/contents/")
        case "opencode":   return path.contains("/opencode.app/contents/")
        case "antigravity": return path.contains("/antigravity.app/contents/")
        // Google Antigravity IDE — host app is Antigravity.app. Same .app path as
        // the fork, but the check is per-source so a "google-antigravity" session
        // (whose host genuinely IS Antigravity.app) never collides with the fork's
        // "antigravity" CLI sessions (#215).
        case "google-antigravity": return path.contains("/antigravity.app/contents/")
        case "workbuddy":   return path.contains("/workbuddy.app/contents/")
        case "hermes":      return path.contains("/hermes.app/contents/")
        default:           return false
        }
    }

    /// Watch a Claude process for exit — waits a grace period before removing, in case the
    /// process restarts (e.g. auto-update) or a new hook event re-activates the session.
    private func monitorProcess(sessionId: String, pid: pid_t) {
        guard let process = Self.liveProcessIdentity(for: pid) else {
            handleProcessExit(sessionId: sessionId, exitedProcess: ProcessIdentity(pid: pid, startTime: nil))
            return
        }
        monitorProcess(sessionId: sessionId, process: process)
    }

    private func monitorProcess(sessionId: String, process: ProcessIdentity) {
        guard sessions[sessionId]?.isRemote != true,
              processMonitors[sessionId] == nil else { return }
        let source = DispatchSource.makeProcessSource(identifier: process.pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self = self, self.sessions[sessionId] != nil else { return }
                self.handleProcessExit(sessionId: sessionId, exitedProcess: process)
            }
        }
        source.resume()
        processMonitors[sessionId] = (source: source, process: process)
        exitingSessions.removeValue(forKey: sessionId)

        // Keep cliPid aligned with the monitored process unless we already have a different
        // live PID from a stronger source (hooks beat heuristic discovery).
        if let currentProcess = resolvedSessionProcessIdentity(for: sessionId) {
            if !Self.isLiveProcess(currentProcess) || currentProcess.pid == process.pid {
                setSessionProcessIdentity(process, for: sessionId)
            }
        } else {
            setSessionProcessIdentity(process, for: sessionId)
        }

        // Safety: if process already exited before monitor started
        if !Self.isLiveProcess(process) {
            handleProcessExit(sessionId: sessionId, exitedProcess: process)
        }
    }

    /// Grace period after process exit — gives 5s for a replacement process or fresh hook event
    /// to claim the session before removal. Prevents flicker during agent restarts.
    private func handleProcessExit(sessionId: String, exitedProcess: ProcessIdentity) {
        // Tear down the dead monitor immediately
        stopMonitor(sessionId)

        // If the session already moved to a replacement live PID, reattach immediately and
        // avoid flashing idle because a stale/wrong monitor exited.
        if let currentProcess = resolvedSessionProcessIdentity(for: sessionId),
           currentProcess != exitedProcess, Self.isLiveProcess(currentProcess) {
            monitorProcess(sessionId: sessionId, process: currentProcess)
            return
        }

        if exitingSessions[sessionId] == exitedProcess {
            return
        }
        exitingSessions[sessionId] = exitedProcess

        // If session was actively doing something, reset state right away so the UI
        // doesn't show a stale "running Edit" while we wait through the grace period.
        if let status = sessions[sessionId]?.status, status != .idle {
            sessions[sessionId]?.status = .idle
            sessions[sessionId]?.currentTool = nil
            sessions[sessionId]?.toolDescription = nil
            // Drain any pending permissions/questions — the process is gone
            drainPermissions(forSession: sessionId, reason: "process-exited")
            drainQuestions(forSession: sessionId, reason: "process-exited")
            refreshDerivedState()
        }

        let exitTime = Date()
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self = self, self.sessions[sessionId] != nil else { return }
            guard self.exitingSessions[sessionId] == exitedProcess else { return }

            // A new monitor was attached during the grace period (new process took over)
            if self.processMonitors[sessionId] != nil { return }

            // Session was taken over by a different process (e.g. auto-update/restart):
            // cliPid changed to a new PID that's still alive → attach monitor, don't remove.
            if let currentProcess = self.resolvedSessionProcessIdentity(for: sessionId),
               currentProcess != exitedProcess, Self.isLiveProcess(currentProcess) {
                self.monitorProcess(sessionId: sessionId, process: currentProcess)
                return
            }

            // Original process confirmed dead — remove regardless of lastActivity.
            // This prevents a race where an in-flight hook event (e.g. "Stop") updates
            // lastActivity after exitTime, causing the session to linger for 10+ minutes.
            if !Self.isLiveProcess(exitedProcess) {
                self.removeSession(sessionId)
                return
            }

            // Session received fresh activity during the grace period and the original PID is
            // still alive — the exit signal was stale/spurious, so restore monitoring.
            if let lastActivity = self.sessions[sessionId]?.lastActivity,
               lastActivity > exitTime {
                self.monitorProcess(sessionId: sessionId, process: exitedProcess)
                return
            }

            self.removeSession(sessionId)
        }
    }

    private func stopMonitor(_ sessionId: String) {
        processMonitors[sessionId]?.source.cancel()
        processMonitors.removeValue(forKey: sessionId)
    }

    /// Remove a session, clean up its monitor, and resume any pending continuations.
    /// Every removal path (cleanup timer, process exit, reducer effect) goes through here
    /// so leaked continuations / connections are impossible.
    func removeSession(_ sessionId: String) {
        // Resume ALL pending continuations for this session
        drainPermissions(forSession: sessionId, reason: "removeSession")
        drainQuestions(forSession: sessionId, reason: "removeSession")

        if surface.sessionId == sessionId {
            autoCollapseTask?.cancel()
            if case .completionCard = surface {
                if !showNextPending() {
                    showNextCompletionOrCollapse()
                }
            } else {
                _ = showNextPending()
            }
        }
        let removedSurfaceId = sessions[sessionId]?.adeckSurfaceId
        traeCliTitleTasks.removeValue(forKey: sessionId)?.cancel()
        traeCliTitleLookupsExhausted.remove(sessionId)
        terminalPromptQueues.removeValue(forKey: sessionId)
        sessions.removeValue(forKey: sessionId)
        if let surfaceId = removedSurfaceId,
           !surfaceId.isEmpty,
           !sessions.values.contains(where: { $0.adeckSurfaceId == surfaceId }) {
            programStatusStates.removeValue(forKey: surfaceId)
        }
        viewedTurnEndDates.removeValue(forKey: sessionId)
        stopMonitor(sessionId)
        detachTranscriptTailer(sessionId: sessionId)
        exitingSessions.removeValue(forKey: sessionId)
        modelReadRetryAt.removeValue(forKey: sessionId)
        forgetAntigravityToolCalls(sessionId)
        syncAntigravityTitleWatchers()
        completionQueue.removeAll { $0 == sessionId }
        if activeSessionId == sessionId {
            activeSessionId = mostActiveSessionId()
        }
        startRotationIfNeeded()
        refreshDerivedState()
        scheduleSave()
    }

    // MARK: - Compact bar mascot rotation

    /// Cached sorted active session IDs — refreshed by refreshActiveIds()
    private var cachedActiveIds: [String] = []

    private func refreshActiveIds() {
        cachedActiveIds = sessions
            .filter { $0.value.status != .idle }
            .sorted { a, b in
                let pa = statusPriority(a.value.status)
                let pb = statusPriority(b.value.status)
                if pa != pb { return pa > pb }
                // Same priority — most recently active first
                return a.value.lastActivity > b.value.lastActivity
            }
            .map(\.key)
    }

    /// Higher = more urgent, shown first in rotation
    private func statusPriority(_ status: AgentStatus) -> Int {
        switch status {
        case .waitingApproval: return 5
        case .waitingQuestion: return 4
        case .running:         return 3
        case .processing:      return 2
        case .errored:         return 1
        case .idle:            return 0
        }
    }

    /// Currently non-idle agent sessions, ordered by urgency then recency.
    /// Reading `sessions` here means SwiftUI views that access this property are
    /// re-evaluated whenever a session's status changes — used by the titlebar
    /// `RunningAgentBadge` to surface live agent activity.
    var runningAgents: [RunningAgentInfo] {
        visibleStatusBarSessions
            .filter { $0.value.status.isActive }
            .sorted { a, b in
                let pa = statusPriority(a.value.status)
                let pb = statusPriority(b.value.status)
                if pa != pb { return pa > pb }
                return a.value.lastActivity > b.value.lastActivity
            }
            .map { RunningAgentInfo(id: $0.key, source: $0.value.source, status: $0.value.status) }
    }

    private func startRotationIfNeeded() {
        refreshActiveIds()
        if cachedActiveIds.count > 1 {
            // If the most urgent session changed, snap to it immediately
            if let top = cachedActiveIds.first, top != rotatingSessionId {
                let topStatus = sessions[top]?.status ?? .idle
                let currentStatus = rotatingSessionId.flatMap { sessions[$0]?.status } ?? .idle
                if statusPriority(topStatus) > statusPriority(currentStatus) {
                    rotatingSessionId = top
                }
            }
            if rotatingSessionId == nil || !cachedActiveIds.contains(rotatingSessionId!) {
                rotatingSessionId = cachedActiveIds.first
            }
            if rotationTimer == nil {
                let interval = TimeInterval(max(1, SettingsManager.shared.rotationInterval))
                rotationTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        self?.rotateToNextSession()
                    }
                }
            }
        } else {
            rotationTimer?.invalidate()
            rotationTimer = nil
            rotatingSessionId = nil
            // When rotation stops, ensure activeSessionId points to the remaining
            // active session (if any) so the collapsed bar doesn't stick on an idle one.
            if let active = cachedActiveIds.first,
               activeSessionId != active {
                activeSessionId = active
            }
        }
    }

    private func rotateToNextSession() {
        guard cachedActiveIds.count > 1 else {
            rotatingSessionId = nil
            return
        }
        if let current = rotatingSessionId, let idx = cachedActiveIds.firstIndex(of: current) {
            rotatingSessionId = cachedActiveIds[(idx + 1) % cachedActiveIds.count]
        } else {
            rotatingSessionId = cachedActiveIds.first
        }
    }

    /// Start monitoring the CLI process for a session.
    /// Prefers the PID resolved by HookServer (_ppid), then falls back to
    /// source-aware process scans by CWD.
    func tryMonitorSession(_ sessionId: String) {
        guard sessions[sessionId]?.isRemote != true else { return }
        let currentMonitor = processMonitors[sessionId]?.process

        // Primary: use PID from bridge (works for any CLI)
        if let sessionProcess = resolvedSessionProcessIdentity(for: sessionId),
           Self.isLiveProcess(sessionProcess) {
            if currentMonitor == sessionProcess { return }
            if currentMonitor != nil {
                stopMonitor(sessionId)
            }
            monitorProcess(sessionId: sessionId, process: sessionProcess)
            return
        }

        if let currentMonitor, Self.isLiveProcess(currentMonitor) {
            setSessionProcessIdentity(currentMonitor, for: sessionId)
            return
        }

        // Fallback: scan for matching processes by CWD only for providers that do
        // not supply exact hook identity. Claude sessions must fail closed.
        let source = sessions[sessionId]?.source
        guard SessionOwnershipPolicy.allowsHeuristicBinding(source: source),
              let cwd = sessions[sessionId]?.cwd else { return }
        Task.detached {
            let pid = Self.findPidForCwd(cwd, source: source)
            await MainActor.run { [weak self] in
                guard let self = self, let pid = pid,
                      self.sessions[sessionId] != nil else { return }
                guard let discoveredProcess = Self.liveProcessIdentity(for: pid) else { return }

                let preferredProcess: ProcessIdentity
                if let currentProcess = self.resolvedSessionProcessIdentity(for: sessionId),
                   Self.isLiveProcess(currentProcess) {
                    preferredProcess = currentProcess
                } else {
                    preferredProcess = discoveredProcess
                    self.setSessionProcessIdentity(discoveredProcess, for: sessionId)
                }

                if let monitorProcess = self.processMonitors[sessionId]?.process,
                   monitorProcess == preferredProcess, Self.isLiveProcess(monitorProcess) {
                    return
                }

                if self.processMonitors[sessionId] != nil {
                    self.stopMonitor(sessionId)
                }
                self.monitorProcess(sessionId: sessionId, process: preferredProcess)
            }
        }
    }

    /// Find a CLI process PID by matching CWD, scoped to the correct source.
    /// Never guesses across sources: a missing/unknown source returns no PID instead of
    /// accidentally binding a session to the wrong process family.
    private nonisolated static func findPidForCwd(_ cwd: String, source: String? = nil) -> pid_t? {
        guard let normalizedSource = SessionSnapshot.normalizedSupportedSource(source) else { return nil }
        let pids = findPids(forSource: normalizedSource)
        for pid in pids {
            guard let hosted = hostedProcessContext(for: pid) else { continue }
            if hosted.sessionCwd == cwd || hosted.processCwd == cwd { return pid }
        }
        return nil
    }

    private nonisolated static func findPids(forSource source: String, candidatePids: [pid_t]? = nil) -> [pid_t] {
        switch source {
        case "claude":     return findClaudePids(candidatePids: candidatePids)
        case "codex":      return findCodexPids(candidatePids: candidatePids)
        case "gemini":     return findGeminiPids(candidatePids: candidatePids)
        case "cursor":     return findCursorPids(candidatePids: candidatePids)
        // CLI-only: never match Cursor.app / Helper. Those stay alive after
        // `cursor-agent` exits and would pin the island on `$ thinking`.
        case "cursor-cli": return findCursorAgentPids(candidatePids: candidatePids)
        case "trae":       return findTraePids(candidatePids: candidatePids)
        case "traecn":     return findTraeCNPids(candidatePids: candidatePids)
        case "traecli":   return findTraeCliPids(candidatePids: candidatePids)
        case "copilot":    return findCopilotPids(candidatePids: candidatePids)
        case "qoder":      return findQoderPids(candidatePids: candidatePids)
        case "qoder-cli":  return findQoderCliPids(candidatePids: candidatePids)
        case "droid":      return findFactoryPids(candidatePids: candidatePids)
        case "codebuddy":  return findCodeBuddyPids(candidatePids: candidatePids)
        case "codybuddycn": return findCodyBuddyCNPids(candidatePids: candidatePids)
        case "stepfun":    return findStepFunPids(candidatePids: candidatePids)
        case "opencode":   return findOpenCodePids(candidatePids: candidatePids)
        case "antigravity": return findAntiGravityPids(candidatePids: candidatePids)
        case "google-antigravity": return findGoogleAntigravityPids(candidatePids: candidatePids)
        case "workbuddy":  return findWorkBuddyPids(candidatePids: candidatePids)
        case "hermes":     return findHermesPids(candidatePids: candidatePids)
        case "qwen":       return findQwenPids(candidatePids: candidatePids)
        case "kimi":       return findKimiPids(candidatePids: candidatePids)
        case "pi":         return findPiPids(candidatePids: candidatePids)
        case "cline":      return findClinePids(candidatePids: candidatePids)
        default:           return []
        }
    }

    func enqueueCompletion(_ sessionId: String) {
        // Behavior setting (#146): respect "Auto-expand on agent completion".
        // When disabled the panel stays compact — status indicators still
        // update, but no completion card pops down.
        guard UserDefaults.standard.bool(forKey: SettingsKey.autoExpandOnCompletion) else { return }

        // Don't queue duplicates
        if completionQueue.contains(sessionId) || justCompletedSessionId == sessionId { return }

        if isShowingCompletion || isShowingInteractive {
            // Already showing one — queue this for later
            completionQueue.append(sessionId)
        } else {
            // Show immediately
            showCompletion(sessionId)
        }
    }

    private func cancelCompletion(_ sessionId: String) {
        completionQueue.removeAll { $0 == sessionId }
        if agentStatusAttentionSessionId == sessionId,
           agentStatusAttentionReason == .completed {
            clearAgentStatusAttention()
        }
        guard justCompletedSessionId == sessionId else { return }

        autoCollapseTask?.cancel()
        completionHasBeenEntered = false
        deferCollapseOnMouseLeave = false
        surface = .collapsed
        _ = showNextPending()
    }

    /// Fast app-level suppress check (main-thread safe, no blocking).
    private func shouldSuppressAppLevel(for sessionId: String) -> Bool {
        !shouldAutoOpenPendingSurface(for: sessionId)
    }

    func shouldAutoOpenPendingSurface(
        for sessionId: String,
        isTerminalFrontmost: (SessionSnapshot) -> Bool = TerminalVisibilityDetector.isTerminalFrontmostForSession
    ) -> Bool {
        guard AgentStatusPresentationSettings.isSmartSuppressEnabled() else { return true }
        guard let session = sessions[sessionId] else { return true }
        if session.adeckSurfaceId != nil
            || session.source == AdeckHUDManager.agentTaskSource
            || session.source == AdeckHUDManager.botTaskSource {
            return !AdeckHUDManager.shared.isSessionFocusedByUser(
                sessionId: sessionId,
                session: session
            )
        }
        guard session.termApp != nil || session.termBundleId != nil else { return true }
        return !isTerminalFrontmost(session)
    }

    private func showCompletion(_ sessionId: String) {
        // Fast path: terminal not even frontmost — show immediately
        guard shouldSuppressAppLevel(for: sessionId) else {
            doShowCompletion(sessionId)
            return
        }

        // Terminal IS frontmost — check tab-level on background thread
        guard let session = sessions[sessionId] else { return }
        let sessionCopy = session
        Task.detached {
            let tabVisible = TerminalVisibilityDetector.isSessionTabVisible(sessionCopy)
            await MainActor.run { [weak self] in
                guard let self else { return }
                // Verify state hasn't changed while we were checking
                // (e.g. approval/question card popped up, session was removed)
                guard self.sessions[sessionId] != nil else { return }
                switch self.surface {
                case .approvalCard, .questionCard: return  // don't overwrite higher-priority surfaces
                default: break
                }
                if !tabVisible {
                    withAnimation(NotchAnimation.pop) {
                        self.doShowCompletion(sessionId)
                    }
                }
            }
        }
    }

    private func doShowCompletion(_ sessionId: String) {
        activeSessionId = sessionId
        surface = .completionCard(sessionId: sessionId)
        completionHasBeenEntered = false
        deferCollapseOnMouseLeave = false

        autoCollapseTask?.cancel()
        autoCollapseTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            showNextCompletionOrCollapse()
        }
    }

    func cancelCompletionQueue() {
        autoCollapseTask?.cancel()
        completionQueue.removeAll()
        deferCollapseOnMouseLeave = false
    }

    private func showNextCompletionOrCollapse() {
        // Once the mouse has entered the completion card, defer collapse until it leaves
        if completionHasBeenEntered {
            deferCollapseOnMouseLeave = true
            return
        }
        // showNextPending handles: interactive items first, then completionQueue, then collapse
        if showNextPending() { return }
        withAnimation(NotchAnimation.close) {
            surface = .collapsed
        }
    }

    // Cached derived state (refreshed by refreshDerivedState after session mutations)
    private(set) var status: AgentStatus = .idle
    private(set) var primarySource: String = "claude"
    private(set) var activeSessionCount: Int = 0
    private(set) var totalSessionCount: Int = 0

    var currentTool: String? {
        // When approvals/questions are pending, always reflect the *front of the queue*.
        // Otherwise a second incoming request can overwrite session.currentTool and make
        // the first pending item appear to “disappear” in compact UI.
        if let pending = pendingPermission {
            return pending.event.toolName
        }
        if pendingQuestion != nil {
            // AskUserQuestion arrives via PermissionRequest tool.
            return "AskUserQuestion"
        }
        guard let id = activeSessionId, let s = sessions[id] else { return nil }
        return s.currentTool
    }

    var toolDescription: String? {
        if let pending = pendingPermission {
            let sessionId = pending.event.sessionId ?? activeSessionId ?? "default"
            return pending.event.toolDescription ?? sessions[sessionId]?.toolDescription
        }
        if let q = pendingQuestion {
            return q.question.question
        }
        guard let id = activeSessionId, let s = sessions[id] else { return nil }
        return s.toolDescription
    }

    var activeDisplayName: String? {
        guard let id = activeSessionId, let s = sessions[id] else { return nil }
        let displaySessionId = s.displaySessionId(sessionId: id)
        return s.displayTitle(sessionId: displaySessionId)
    }

    var activeModel: String? {
        guard let id = activeSessionId, let s = sessions[id] else { return nil }
        return s.model
    }

    /// Recompute cached status/source/counts from sessions in a single O(n) pass.
    /// Call after any mutation to `sessions` or session status.
    func refreshDerivedState() {
        let summary = deriveSessionSummary(from: visibleStatusBarSessions)
        // Whenever no session is actively working, honor the user-configured
        // default mascot. Covers both "no sessions at all" (#102) and "all
        // sessions idle" (#149) — without this, a user who sets the default
        // to Codex still sees Claude every time their last session goes idle
        // because deriveSessionSummary echoes the most recently active source.
        // Active work always wins (running / processing / waiting* status).
        let effectiveSource: String
        if summary.status == .idle {
            effectiveSource = SettingsManager.shared.defaultSource
        } else {
            effectiveSource = summary.primarySource
        }
        // Only assign when changed (avoids unnecessary @Observable notifications)
        if status != summary.status { status = summary.status }
        if primarySource != effectiveSource { primarySource = effectiveSource }
        if activeSessionCount != summary.activeSessionCount { activeSessionCount = summary.activeSessionCount }
        if totalSessionCount != summary.totalSessionCount { totalSessionCount = summary.totalSessionCount }
    }

    private func refreshProviderTitle(for trackedSessionId: String, providerSessionId: String? = nil) {
        guard let session = sessions[trackedSessionId] else { return }
        guard !session.isRemote else { return }

        let lookupSessionId = providerSessionId ?? session.providerSessionId ?? trackedSessionId
        if let providerSessionId {
            sessions[trackedSessionId]?.providerSessionId = providerSessionId
        } else if SessionTitleStore.supports(provider: session.source) {
            sessions[trackedSessionId]?.providerSessionId = lookupSessionId
        }

        guard SessionTitleStore.supports(provider: session.source) else { return }
        let normalizedSource = SessionSnapshot.normalizedSupportedSource(session.source) ?? session.source
        if normalizedSource == "traecli" {
            guard session.sessionTitleSource != .traeCliThreadName else { return }
            guard !traeCliTitleLookupsExhausted.contains(trackedSessionId) else { return }
            scheduleTraeCliTitleLookup(
                trackedSessionId: trackedSessionId,
                providerSessionId: lookupSessionId
            )
            return
        }
        if normalizedSource == "google-antigravity" {
            let dbPath = AntigravityLineageReader.summariesDatabasePath(transcriptPath: session.transcriptPath)
            let summaries = readAntigravitySummaries(conversationIds: [lookupSessionId], databasePath: dbPath)
            _ = applyAntigravitySummaries(
                summaries,
                for: [(sessionId: trackedSessionId, conversationId: lookupSessionId)],
                databasePath: dbPath
            )
            syncAntigravityTitleWatchers()
            return
        }

        if let resolved = SessionTitleStore.title(
            for: lookupSessionId,
            provider: session.source,
            cwd: session.cwd,
            transcriptPath: session.transcriptPath
        ) {
            let previousTitle = sessions[trackedSessionId]?.sessionTitle
            let previousSource = sessions[trackedSessionId]?.sessionTitleSource
            sessions[trackedSessionId]?.sessionTitle = resolved.title
            sessions[trackedSessionId]?.sessionTitleSource = resolved.source
            if (resolved.source == .claudeCustomTitle || resolved.source == .codexThreadName),
               previousTitle != resolved.title || previousSource != resolved.source {
                sessions[trackedSessionId]?.customTitleSupersedesPrompt = true
            }
        } else {
            sessions[trackedSessionId]?.sessionTitle = nil
            sessions[trackedSessionId]?.sessionTitleSource = nil
            sessions[trackedSessionId]?.customTitleSupersedesPrompt = false
        }
    }

    /// TraeCLI writes its generated title shortly after the first user turn.
    /// Retry for a bounded period on a utility task, then retain the result in
    /// the observable in-memory session consumed by the tab rail.
    private func scheduleTraeCliTitleLookup(
        trackedSessionId: String,
        providerSessionId: String
    ) {
        guard traeCliTitleTasks[trackedSessionId] == nil else { return }
        sessions[trackedSessionId]?.providerSessionId = providerSessionId

        traeCliTitleTasks[trackedSessionId] = Task { [weak self] in
            let retryDelays: [UInt64] = [0, 1, 2, 3, 5, 8]
            for seconds in retryDelays {
                if seconds > 0 {
                    try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                }
                guard !Task.isCancelled else { return }

                let resolved = await Task.detached(priority: .utility) {
                    SessionTitleStore.title(
                        for: providerSessionId,
                        provider: "traecli"
                    )
                }.value
                guard !Task.isCancelled, let self else { return }
                guard let session = self.sessions[trackedSessionId],
                      SessionSnapshot.normalizedSupportedSource(session.source) == "traecli",
                      (session.providerSessionId ?? trackedSessionId) == providerSessionId else {
                    self.traeCliTitleTasks[trackedSessionId] = nil
                    return
                }

                if let resolved,
                   session.sessionTitle != resolved.title
                    || session.sessionTitleSource != resolved.source {
                    self.sessions[trackedSessionId]?.sessionTitle = resolved.title
                    self.sessions[trackedSessionId]?.sessionTitleSource = resolved.source
                    self.scheduleSave()
                }
                // Keep the bounded lookup window open even after the first
                // title appears: TraeCLI commonly writes an immediate prompt-
                // based title, then replaces it with a better generated
                // summary a few seconds later.
            }
            guard let self else { return }
            self.traeCliTitleTasks[trackedSessionId] = nil
            if self.sessions[trackedSessionId]?.sessionTitleSource != .traeCliThreadName {
                self.traeCliTitleLookupsExhausted.insert(trackedSessionId)
            }
        }
    }

    func handleEvent(_ event: HookEvent) {
        // Skip events from subagent worktrees — tracked via parent's SubagentStart/Stop.
        // Check the agent process cwd too: the hook path may have replaced `cwd`
        // with the Adeck pane's live directory.
        if let cwd = event.rawJSON["cwd"] as? String, Self.isSubagentWorktree(cwd) {
            return
        }
        if let processCwd = event.rawJSON["_process_cwd"] as? String, Self.isSubagentWorktree(processCwd) {
            return
        }
        // Antigravity subagents run as separate conversations; the parent's Agent
        // detail view lists them, so they never get a card of their own.
        if isAntigravitySubagentEvent(event) {
            if let childId = event.sessionId, sessions[childId] != nil {
                removeSession(childId)
                scheduleSave()
                refreshDerivedState()
            }
            return
        }

        let sessionId = event.sessionId ?? "default"

        // Reject remote hook events unless the remote bridge has been explicitly
        // injected for that host in Adeck.
        let remoteHostId = (event.rawJSON["_remote_host_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteHostName = (event.rawJSON["_remote_host_name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if (remoteHostId?.isEmpty == false) || (remoteHostName?.isEmpty == false) {
            guard isRemoteMonitoringAllowed(hostId: remoteHostId, hostName: remoteHostName) else {
                if sessions[sessionId] != nil {
                    removeSession(sessionId)
                    refreshDerivedState()
                }
                return
            }
        }

        // Skip Codex APP internal sessions (title generation, etc.) — they have no transcript
        if (event.rawJSON["_source"] as? String) == "codex"
            && sessions[sessionId] == nil
            && event.rawJSON["transcript_path"] is NSNull {
            return
        }

        // Ignore Claude Code's idle background compaction hooks so a finished
        // or removed card is never woken back into `.processing` (#388).
        if backgroundCompactions.absorbs(event, session: sessions[sessionId], now: Date()) {
            return
        }

        if sessions[sessionId] == nil {
            sessions[sessionId] = SessionSnapshot()
        }
        // Hook telemetry supersedes any synthetic OSC 7501 card on the same surface.
        if let surfaceId = (event.rawJSON["_adeck_surface_id"] as? String)
            ?? (event.rawJSON["_env"] as? [String: String])?["ADECK_SURFACE_ID"],
           !surfaceId.isEmpty {
            interruptConvergenceTasks.removeValue(forKey: surfaceId)?.cancel()
            let syntheticKey = Self.osc7501SessionKey(forSurfaceId: surfaceId)
            if syntheticKey != sessionId, sessions[syntheticKey] != nil {
                removeSession(syntheticKey)
            }
        } else if let boundSurfaceId = sessions[sessionId]?.adeckSurfaceId, !boundSurfaceId.isEmpty {
            interruptConvergenceTasks.removeValue(forKey: boundSurfaceId)?.cancel()
        }

        let normalizedEventName = EventNormalizer.normalize(event.eventName)
        let hadTerminalPrompt = terminalPrompt(for: sessionId) != nil
        clearTerminalPromptsResolved(by: event, normalizedEventName: normalizedEventName)
        if hadTerminalPrompt {
            if let remainingPrompt = terminalPrompt(for: sessionId) {
                sessions[sessionId]?.status = remainingPrompt.kind == .question
                    ? .waitingQuestion : .waitingApproval
                sessions[sessionId]?.currentTool = remainingPrompt.event.toolName
                sessions[sessionId]?.toolDescription = remainingPrompt.displayDescription
            } else if sessions[sessionId]?.status == .waitingApproval
                        || sessions[sessionId]?.status == .waitingQuestion {
                sessions[sessionId]?.status = .processing
            }
        }
        if normalizedEventName == "UserPromptSubmit",
           SessionSnapshot.normalizedSupportedSource(sessions[sessionId]?.source) == "traecli" {
            traeCliTitleLookupsExhausted.remove(sessionId)
        }
        let prevStatus = sessions[sessionId]?.status
        let wasWaiting = prevStatus == .waitingApproval || prevStatus == .waitingQuestion

        // Cache PreToolUse payloads so downstream events sharing tool_use_id can be
        // correlated, and drain queue entries whose agent already moved on.
        cachePreToolUseIfApplicable(event)
        resolveToolUseIfCompleted(event)
        // #216: permission requests with no correlatable tool_use_id can't be drained by
        // resolveToolUseIfCompleted. A follow-up activity event means the user already
        // approved in the terminal — resume those (and only those) as approved.
        resolveOrphanPermissionsOnActivity(event)

        let effects = reduceEvent(sessions: &sessions, event: event, maxHistory: maxHistory)
        noteAntigravityToolCall(
            event,
            normalizedEventName: normalizedEventName,
            sessionId: sessionId,
            previousStatus: prevStatus
        )
        applyTerminalWorkingDirectory(to: sessionId)

        // Backfill model after metadata extraction. Hooks are inconsistent across providers,
        // so retry with a cooldown instead of giving up permanently on the first miss.
        if sessions[sessionId]?.isRemote != true {
            maybeBackfillModel(for: sessionId)
        }

        // Session was waiting and got an activity event. Historically we'd
        // blanket-drain the whole queue here, assuming the user answered in the
        // terminal. That heuristic misfires for parallel MCP / plugin tool calls:
        // an unrelated PostToolUse / Stop / etc. would deny pending permissions
        // for *other* in-flight tools (#147).
        //
        // The right signal that a specific permission is moot is its tool_use_id
        // showing up in PostToolUse / PostToolUseFailure / PermissionDenied —
        // resolveToolUseIfCompleted already does that surgically above. We keep
        // the question-queue drain (questions don't carry tool_use_id reliably
        // and are rare enough that a blanket sweep is acceptable) and refresh
        // session status, but never drain unrelated permission requests.
        if wasWaiting {
            let keepWaiting: Set<String> = ["Notification", "SessionStart", "SessionEnd", "PreCompact"]
            if !keepWaiting.contains(normalizedEventName),
               !antigravityPromptOutlives(event, normalizedEventName: normalizedEventName, sessionId: sessionId) {
                // Only main-thread activity proves the user answered a parent
                // question; background subagent steps share session_id and must
                // not dismiss a live parent AskUserQuestion (#340/#345).
                if event.agentId == nil {
                    drainQuestions(forSession: sessionId, reason: "wasWaiting-blanket-drain-event=\(normalizedEventName)")
                }
                let stillHasPermission = permissionQueue.contains { $0.event.sessionId == sessionId }
                    || terminalPromptQueues[sessionId]?.contains(where: { $0.kind == .permission }) == true
                let stillHasQuestion = questionQueue.contains { $0.event.sessionId == sessionId }
                    || terminalPromptQueues[sessionId]?.contains(where: { $0.kind == .question }) == true
                if !stillHasPermission && !stillHasQuestion,
                   sessions[sessionId]?.status == .waitingApproval
                    || sessions[sessionId]?.status == .waitingQuestion {
                    // Only the session's own Stop ends its turn; a subagent's
                    // StopFailure ends only the subagent so the parent keeps running.
                    let endedOwnTurn = normalizedEventName == "Stop" && event.agentId == nil
                    sessions[sessionId]?.status = endedOwnTurn ? .idle : .processing
                    sessions[sessionId]?.currentTool = nil
                    sessions[sessionId]?.toolDescription = nil
                }
                if let terminalPrompt = terminalPrompt(for: sessionId) {
                    sessions[sessionId]?.status = terminalPrompt.kind == .question
                        ? .waitingQuestion : .waitingApproval
                    sessions[sessionId]?.currentTool = terminalPrompt.event.toolName
                    sessions[sessionId]?.toolDescription = terminalPrompt.displayDescription
                }
                showNextPending()
            }
        }

        // Detect Cursor YOLO mode once per session (nil = unchecked)
        if event.rawJSON["_source"] as? String == "cursor",
           sessions[sessionId]?.isYoloMode == nil {
            sessions[sessionId]?.isYoloMode = Self.detectCursorYoloMode()
        }

        for effect in effects {
            executeEffect(effect, sessionId: sessionId)
        }

        if let surfaceId = sessions[sessionId]?.adeckSurfaceId,
           !surfaceId.isEmpty,
           (normalizedEventName == "SessionStart" || normalizedEventName == "UserPromptSubmit") {
            clearedSurfaces.remove(surfaceId)
        }

        reconcileSupersededSameProcessSessions(
            for: sessionId,
            event: event,
            normalizedEventName: normalizedEventName
        )

        // A real turn-completion (Stop / TaskRoundComplete) surfaces as an
        // enqueueCompletion effect. Post a status-bar banner so the user is
        // pinged even when Adeck is in the background — but only when the
        // session's terminal isn't the frontmost surface (same smart-suppress
        // gate the in-app completion card uses), so we don't nag about a
        // session the user is already watching.
        if effects.contains(where: { if case .enqueueCompletion = $0 { return true } else { return false } }),
           let completedSession = sessions[sessionId],
           !completedSession.interrupted,
           shouldAutoOpenPendingSurface(for: sessionId) {
            AgentCompletionNotifier.notify(sessionId: sessionId, session: completedSession)
        }

        if let provider = sessions[sessionId]?.source,
           sessions[sessionId]?.isRemote != true,
           SessionTitleStore.supports(provider: provider) {
            refreshProviderTitle(for: sessionId)
        }

        // If a hook just supplied (or changed) this session's transcript path, attach
        // the tailer so the next assistant append shows up in the panel immediately.
        if sessions[sessionId]?.isRemote != true {
            attachTranscriptTailerIfNeeded(sessionId: sessionId)
        }

        // Handle the "else if activeSessionId == sessionId → mostActive" edge case
        // (reducer can't check activeSessionId since it's AppState-local)
        if sessions[sessionId]?.status == .idle && activeSessionId == sessionId {
            if normalizedEventName != "Stop" {
                activeSessionId = mostActiveSessionId()
            }
        }

        scheduleSave()
        startRotationIfNeeded()
        refreshDerivedState()
    }

    private func clearTerminalPromptsResolved(
        by event: HookEvent,
        normalizedEventName: String
    ) {
        let sessionId = event.sessionId ?? "default"
        guard var prompts = terminalPromptQueues[sessionId], !prompts.isEmpty else { return }

        // If the CLI emits an explicit idle_prompt Notification and no blocking hook
        // request is active for this session, any remaining passive terminal prompt
        // was cancelled or dismissed in the terminal (e.g. via ESC).
        if normalizedEventName == "Notification",
           event.agentId == nil,
           isIdlePromptNotification(event: event) {
            let hasBlockingRequest = permissionQueue.contains { $0.event.sessionId == sessionId }
                || questionQueue.contains { $0.event.sessionId == sessionId }
            if !hasBlockingRequest {
                terminalPromptQueues.removeValue(forKey: sessionId)
            }
            return
        }

        let terminalResolutionEvents: Set<String> = [
            "PostToolUse", "PostToolUseFailure", "PermissionDenied",
            "PreToolUse", "Stop", "SessionEnd", "UserPromptSubmit",
        ]
        guard terminalResolutionEvents.contains(normalizedEventName) else { return }

        if event.agentId == nil,
           normalizedEventName == "Stop" || normalizedEventName == "SessionEnd"
               || normalizedEventName == "UserPromptSubmit" {
            terminalPromptQueues.removeValue(forKey: sessionId)
            return
        }

        // Terminal questions and ID-less permission requests (e.g. Claude Code's
        // PermissionRequest omits `tool_use_id` while follow-up tool hooks carry
        // one) cannot be correlated by tool ID. Any subsequent tool activity on
        // the same agent proves the CLI moved past the prompt and resumed.
        prompts.removeAll { prompt in
            guard prompt.event.agentId == event.agentId else {
                return false
            }
            if normalizedEventName == "Stop" || normalizedEventName == "SessionEnd"
                || normalizedEventName == "UserPromptSubmit" {
                return true
            }
            if prompt.kind == .question {
                return true
            }
            guard let promptId = prompt.toolUseId, !promptId.isEmpty else {
                return true
            }
            guard let eventId = event.toolUseId, !eventId.isEmpty else {
                return false
            }
            return promptId == eventId
        }
        if prompts.isEmpty {
            terminalPromptQueues.removeValue(forKey: sessionId)
        } else {
            terminalPromptQueues[sessionId] = prompts
        }
    }

    func removeRemoteSessions(hostId: String) {
        let ids = sessions.compactMap { key, session in
            session.remoteHostId == hostId ? key : nil
        }
        for id in ids {
            removeSession(id)
        }
        refreshDerivedState()
    }

    func removeRemoteSessions(matchingIdentifiers identifiers: [String]) {
        let needles = Set(
            identifiers
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        guard !needles.isEmpty else { return }
        let ids = sessions.compactMap { key, session -> String? in
            guard session.isRemote else { return nil }
            let candidates = [session.remoteHostId, session.remoteHostName, session.remoteDisplayName]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            return candidates.contains(where: { needles.contains($0) }) ? key : nil
        }
        guard !ids.isEmpty else { return }
        for id in ids {
            if let sid = sessions[id]?.adeckSurfaceId {
                programStatusStates.removeValue(forKey: sid)
            }
            removeSession(id)
        }
        refreshDerivedState()
    }

    /// Returns the monotonic conversation reset/switch generation for `surfaceId`.
    func conversationResetGeneration(forSurfaceId surfaceId: String) -> UInt64 {
        guard !surfaceId.isEmpty else { return 0 }
        return conversationResetGenerationBySurface[surfaceId] ?? 0
    }

    /// Returns `true` while `surfaceId` has been explicitly cleared (e.g. via
    /// `/clear`) and has not yet emitted a hook for a fresh conversation.
    func isSurfaceConversationCleared(_ surfaceId: String) -> Bool {
        guard !surfaceId.isEmpty else { return false }
        return clearedSurfaces.contains(surfaceId)
    }

    /// Clears the live conversation bound to `surfaceId` immediately after a
    /// bare `/clear`, `/new`, or `/reset` command is delivered to its PTY.
    ///
    /// Local sessions are detached so the previous conversation drops cleanly
    /// into History while the foreground CLI stays live for the next prompt.
    /// Remote SSH sessions retain their surface registration (so remote discovery
    /// stays connected) with all conversation history/preview fields wiped.
    func resetConversationOnSurface(_ surfaceId: String) {
        let trimmed = surfaceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        conversationResetGenerationBySurface[trimmed, default: 0] &+= 1
        clearedSurfaces.insert(trimmed)
        restoredAgentSessions.removeValue(forKey: trimmed)
        programStatusStates.removeValue(forKey: trimmed)

        let matchedIds = sessions.compactMap { key, session -> String? in
            guard session.adeckSurfaceId?.caseInsensitiveCompare(trimmed) == .orderedSame else {
                return nil
            }
            return key
        }

        for key in matchedIds {
            guard var session = sessions[key] else { continue }
            if session.isRemote {
                drainPermissions(forSession: key, reason: "conversationReset")
                drainQuestions(forSession: key, reason: "conversationReset")
                terminalPromptQueues.removeValue(forKey: key)
                detachTranscriptTailer(sessionId: key)
                session.status = .idle
                session.currentTool = nil
                session.toolDescription = nil
                session.currentToolUseId = nil
                session.lastUserPrompt = nil
                session.lastAssistantMessage = nil
                session.recentMessages = []
                session.transcriptPath = nil
                session.providerSessionId = nil
                session.sessionTitle = nil
                session.sessionTitleSource = nil
                session.customTitleSupersedesPrompt = false
                session.totalToolCallCount = 0
                session.subagents = [:]
                session.stoppedSubagentIds = [:]
                session.turnStartedAt = nil
                session.turnEndedAt = nil
                session.lastUserPromptAt = nil
                session.interrupted = false
                session.lastErrorMessage = nil
                session.lastActivity = Date()
                sessions[key] = session
            } else {
                removeSession(key)
            }
        }

        scheduleSave()
        refreshDerivedState()
    }

    /// Remove any sessions bound to the given Adeck terminal surface. Called
    /// when that surface (split / tab / window) is torn down, so a finished
    /// agent's card leaves the Agent Status panel right away instead of
    /// lingering until the idle-timeout sweep (10–30 min). Matching is exact on
    /// the `ADECK_SURFACE_ID` injected into each pane — never a cwd/tty guess.
    func removeSessions(forSurfaceId surfaceId: String) {
        guard !surfaceId.isEmpty else { return }
        programStatusStates.removeValue(forKey: surfaceId)
        clearedSurfaces.remove(surfaceId)
        conversationResetGenerationBySurface.removeValue(forKey: surfaceId)
        restoredAgentSessions.removeValue(forKey: surfaceId)
        let ids = sessions.compactMap { key, session in
            session.adeckSurfaceId == surfaceId ? key : nil
        }
        guard !ids.isEmpty else { return }
        for id in ids {
            removeSession(id)
        }
        refreshDerivedState()
    }

    /// Clear all live sessions, pending interactive prompts, and program-status
    /// state when the user disables Agent Hooks.
    func clearAllSessionsForHooksDisabled() {
        deferPendingPromptsToTerminal()
        programStatusStates.removeAll()
        let ids = Array(sessions.keys)
        for id in ids {
            if sessions[id]?.source == AdeckHUDManager.botTaskSource {
                continue
            }
            removeSession(id)
        }
        if let attentionId = agentStatusAttentionSessionId, sessions[attentionId] == nil {
            clearAgentStatusAttention()
        }
        refreshDerivedState()
    }

    private func executeEffect(_ effect: SideEffect, sessionId: String) {
        switch effect {
        case .playSound(let eventName):
            guard AgentNotificationAggregationPolicy.presentation(
                for: sessions[sessionId]?.runContext
            ) != .suppressChild else { return }
            SoundManager.shared.handleEvent(eventName)
        case .tryMonitorSession(let sid):
            tryMonitorSession(sid)
        case .stopMonitor(let sid):
            stopMonitor(sid)
        case .removeSession(let sid):
            removeSession(sid)
        case .enqueueCompletion(let sid):
            enqueueCompletion(sid)
        case .cancelCompletion(let sid):
            cancelCompletion(sid)
            AgentCompletionNotifier.cancel(sessionId: sid)
        case .setActiveSession(let sid):
            activeSessionId = sid
        }
    }

    private func maybeBackfillModel(for sessionId: String) {
        guard let session = sessions[sessionId], session.model == nil else { return }
        let now = Date()
        if let retryAt = modelReadRetryAt[sessionId], retryAt > now {
            return
        }

        if let model = Self.readModelForSession(sessionId: sessionId, session: session) {
            sessions[sessionId]?.model = model
            modelReadRetryAt.removeValue(forKey: sessionId)
        } else {
            modelReadRetryAt[sessionId] = now.addingTimeInterval(5)
        }
    }

    func handlePermissionRequest(_ event: HookEvent, continuation: CheckedContinuation<Data, Never>) {
        let sessionId = event.sessionId ?? "default"
        if sessions[sessionId] == nil {
            sessions[sessionId] = SessionSnapshot()
        }
        // Extract metadata so blocking-first parent sessions have cwd/source/PID.
        // Subagent events are routed through the parent session ID; their metadata
        // can describe the child session and should not overwrite the parent.
        if event.agentId == nil {
            extractMetadata(into: &sessions, sessionId: sessionId, event: event)
        }
        applyTerminalWorkingDirectory(to: sessionId)
        tryMonitorSession(sessionId)

        // New incoming permission request means session needs user decision again.
        dismissedPermissionSessionIds.remove(sessionId)

        // Clear any pending questions for THIS session (mutually exclusive within a session)
        drainQuestions(forSession: sessionId, reason: "newPermissionRequest")

        sessions[sessionId]?.status = .waitingApproval
        sessions[sessionId]?.currentTool = event.toolName
        sessions[sessionId]?.toolDescription = event.toolDescription
        sessions[sessionId]?.lastActivity = Date()
        // Backfill tool name/description from cached PreToolUse when the payload is thin.
        enrichPermissionRequestFromCache(sessionId: sessionId, event: event)
        // Track which tool_use_id put up currentTool so late PostToolUse events
        // from earlier tools leave it intact.
        sessions[sessionId]?.currentToolUseId = event.toolUseId

        let request = PermissionRequest(event: event, continuation: continuation)

        // Replay deduplication: if the same tool_use_id is already queued, swap the
        // continuation in place and deny the previous waiter. Preserves card order.
        if mergeDuplicatePermissionRequest(request) {
            refreshDerivedState()
            return
        }

        permissionQueue.append(request)

        // Show UI only if this is the first (or only) queued item
        if permissionQueue.count == 1 {
            activeSessionId = sessionId
            // If user is already browsing the session list, keep them there and
            // let inline controls handle approval without stealing focus.
            if surface != .sessionList, shouldAutoOpenPendingSurface(for: sessionId) {
                surface = .approvalCard(sessionId: sessionId)
            }
            SoundManager.shared.handleEvent("PermissionRequest")
        }
        refreshDerivedState()
    }

    /// Mirror a provider-owned terminal prompt without holding the hook open.
    /// Agent Status remains useful as a read-only alert, while the provider's
    /// native terminal UI keeps exclusive ownership of the decision.
    func observeTerminalPrompt(
        _ event: HookEvent,
        kind: TerminalPromptKind
    ) {
        let sessionId = event.sessionId ?? "default"
        if sessions[sessionId] == nil {
            sessions[sessionId] = SessionSnapshot()
        }
        if event.agentId == nil {
            extractMetadata(into: &sessions, sessionId: sessionId, event: event)
        }
        applyTerminalWorkingDirectory(to: sessionId)
        tryMonitorSession(sessionId)

        var prompts = terminalPromptQueues[sessionId] ?? []
        let prompt = TerminalPromptSnapshot(event: event, kind: kind)
        if let duplicateIndex = prompts.firstIndex(where: { prompt in
            if let toolUseId = event.toolUseId, !toolUseId.isEmpty {
                return prompt.toolUseId == toolUseId
            }
            return prompt.event.toolName == event.toolName
                && NSDictionary(dictionary: prompt.event.toolInput ?? [:])
                    .isEqual(to: NSDictionary(dictionary: event.toolInput ?? [:]))
        }) {
            prompts[duplicateIndex] = prompt
        } else {
            prompts.append(prompt)
        }
        terminalPromptQueues[sessionId] = prompts
        let visiblePrompt = prompts[0]
        sessions[sessionId]?.status = visiblePrompt.kind == .question ? .waitingQuestion : .waitingApproval
        sessions[sessionId]?.currentTool = visiblePrompt.event.toolName
        sessions[sessionId]?.toolDescription = visiblePrompt.displayDescription
        sessions[sessionId]?.lastActivity = Date()
        enrichPermissionRequestFromCache(sessionId: sessionId, event: event)
        activeSessionId = sessionId
        SoundManager.shared.handleEvent("PermissionRequest")
        refreshDerivedState()
    }

    /// Stop intercepting already queued hook requests as soon as the user turns
    /// the setting off. Empty responses hand control back to each provider's
    /// native terminal prompt while preserving the same read-only card content.
    func deferPendingPromptsToTerminal() {
        let pendingPermissions = permissionQueue
        let pendingQuestions = questionQueue.filter { !$0.isCodexAppServer }
        permissionQueue.removeAll()
        questionQueue.removeAll { !$0.isCodexAppServer }
        dismissedPermissionSessionIds.removeAll()

        var sessionsToRestore: Set<String> = []
        for pending in pendingPermissions {
            let sessionId = pending.event.sessionId ?? "default"
            sessionsToRestore.insert(sessionId)
            terminalPromptQueues[sessionId, default: []].append(
                TerminalPromptSnapshot(event: pending.event, kind: .permission)
            )
            pending.continuation.resume(returning: Data("{}".utf8))
        }
        for pending in pendingQuestions {
            let sessionId = pending.event.sessionId ?? "default"
            sessionsToRestore.insert(sessionId)
            terminalPromptQueues[sessionId, default: []].append(
                TerminalPromptSnapshot(event: pending.event, kind: .question)
            )
            pending.resolution.resumeHook(returning: Data("{}".utf8))
        }
        for sessionId in sessionsToRestore {
            guard let prompt = terminalPrompt(for: sessionId) else { continue }
            sessions[sessionId]?.status = prompt.kind == .question ? .waitingQuestion : .waitingApproval
            sessions[sessionId]?.currentTool = prompt.event.toolName
            sessions[sessionId]?.toolDescription = prompt.displayDescription
        }

        if case .approvalCard = surface {
            surface = .sessionList
        } else if case .questionCard = surface {
            surface = .sessionList
        }
        refreshDerivedState()
    }

    @discardableResult
    func approvePermission(id: UUID? = nil, always: Bool = false) -> Bool {
        guard let index = id.flatMap({ target in permissionQueue.firstIndex { $0.id == target } })
                ?? permissionQueue.indices.first else { return false }
        let pending = permissionQueue.remove(at: index)
        let sessionId = pending.event.sessionId ?? "default"
        dismissedPermissionSessionIds.remove(sessionId)
        let responseData: Data
        if always, CodexPermissionRules.isCodexEvent(pending.event) {
            _ = CodexPermissionRules().persistAlwaysAllowRule(for: pending.event)
            let response = #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#
            responseData = Data(response.utf8)
        } else if always {
            let toolName = pending.event.toolName ?? ""
            // MCP tools (`mcp__server__tool`) don't accept a rule specifier — the
            // rule must be the bare tool name. Sending `ruleContent: "*"` makes
            // Claude Code assemble `mcp__server__tool(*)`, which never matches an
            // actual MCP call, so the "always allow" rule silently fails to
            // persist and the same approval keeps re-prompting. Non-MCP tools
            // (Bash/Read/Edit/…) keep the `*` specifier. (#224)
            var rule: [String: Any] = ["toolName": toolName]
            if !toolName.hasPrefix("mcp__") {
                rule["ruleContent"] = "*"
            }
            let obj: [String: Any] = [
                "hookSpecificOutput": [
                    "hookEventName": "PermissionRequest",
                    "decision": [
                        "behavior": "allow",
                        "updatedPermissions": [[
                            "type": "addRules",
                            "rules": [rule],
                            "behavior": "allow",
                            "destination": "session"
                        ]]
                    ] as [String: Any]
                ] as [String: Any]
            ]
            responseData = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        } else {
            let response = #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#
            responseData = Data(response.utf8)
        }
        pending.continuation.resume(returning: responseData)
        sessions[sessionId]?.status = .running

        showNextPending()
        refreshDerivedState()
        return true
    }

    /// Find an existing session whose source matches and whose CLI PID equals
    /// the supplied ppid. Used by HookServer to merge plugin-proxied events
    /// (e.g. omo) into their main session when pluginSessionMode == "merge". (#123)
    ///
    /// We additionally require the candidate session to have been active in
    /// the last 5 minutes. This guards against macOS PID reuse — a stale
    /// session whose CLI long since exited could otherwise still match the
    /// plugin event's `_ppid` if the OS recycled that PID for an unrelated
    /// process. Live sessions update `lastActivity` on every event so the
    /// window is generous; stale ones get skipped. (#123 review)
    func findSessionId(
        forSource source: String,
        ppid: Int,
        excluding excludedSessionId: String? = nil,
        requireActive: Bool = false
    ) -> String? {
        let normalized = SessionSnapshot.normalizedSupportedSource(source)
        let cutoff = Date().addingTimeInterval(-300)
        return sessions
            .filter { sessionId, snap in
                let snapSource = SessionSnapshot.normalizedSupportedSource(snap.source)
                return snapSource == normalized
                    && snap.cliPid == pid_t(ppid)
                    && snap.lastActivity >= cutoff
                    && sessionId != excludedSessionId
                    && (!requireActive || snap.status != .idle)
            }
            .sorted { lhs, rhs in
                let lhsActive = lhs.value.status != .idle
                let rhsActive = rhs.value.status != .idle
                if lhsActive != rhsActive { return lhsActive }
                return lhs.value.startTime < rhs.value.startTime
            }
            .first?.key
    }

    func findSessionId(providerSessionId: String) -> String? {
        if sessions[providerSessionId] != nil {
            return providerSessionId
        }
        let codexAppId = AppState.codexAppSessionPrefix + providerSessionId
        if sessions[codexAppId] != nil {
            return codexAppId
        }
        return sessions.first(where: { _, snap in
            snap.providerSessionId == providerSessionId
        })?.key
    }

    func reconcileTraeCliSession(
        incomingSessionId: String?,
        cliPid: Int?,
        surfaceId: String?
    ) -> String? {
        let canonicalId = InternalSessionRouting.traeCliCanonicalSessionId(
            source: "traecli",
            incomingSessionId: incomingSessionId,
            cliPid: cliPid.map(pid_t.init),
            surfaceId: surfaceId,
            sessions: sessions
        )
        let duplicateIds = InternalSessionRouting.traeCliDuplicateSessionIds(
            source: "traecli",
            incomingSessionId: incomingSessionId,
            cliPid: cliPid.map(pid_t.init),
            surfaceId: surfaceId,
            sessions: sessions
        )
        for id in duplicateIds {
            removeSession(id)
        }
        guard canonicalId != incomingSessionId else { return nil }
        return canonicalId
    }

    /// Fold a Cursor Task / explore child into the parent chat on the same
    /// Adeck surface. Returns the parent session id when the incoming event
    /// should be rewritten; nil means keep the incoming session as top-level.
    func reconcileCursorChildSession(
        incomingSessionId: String?,
        source: String?,
        surfaceId: String?,
        incomingStartTime: Date? = nil,
        eventName: String? = nil,
        explicitParentConversationId: String? = nil,
        hasExplicitSubagentMarker: Bool = false,
        isLiveHook: Bool = false
    ) -> String? {
        let parentId = InternalSessionRouting.cursorChildParentSessionId(
            source: source,
            incomingSessionId: incomingSessionId,
            surfaceId: surfaceId,
            incomingStartTime: incomingStartTime ?? Date(),
            eventName: eventName,
            explicitParentConversationId: explicitParentConversationId,
            hasExplicitSubagentMarker: hasExplicitSubagentMarker,
            isLiveHook: isLiveHook,
            sessions: sessions
        )
        guard let parentId, parentId != incomingSessionId else { return nil }
        if let incomingSessionId, sessions[incomingSessionId] != nil {
            removeSession(incomingSessionId)
        }
        return parentId
    }

    func applyTerminalWorkingDirectory(to sessionId: String) {
        guard let surfaceId = sessions[sessionId]?.adeckSurfaceId,
              let cwd = TerminalWorkingDirectoryStore.directory(forSurfaceId: surfaceId),
              !cwd.isEmpty else {
            return
        }
        if sessions[sessionId]?.cwd != cwd {
            sessions[sessionId]?.cwd = cwd
        }
    }

    func applyTerminalWorkingDirectory(forSurfaceId surfaceId: String) {
        guard let cwd = TerminalWorkingDirectoryStore.directory(forSurfaceId: surfaceId),
              !cwd.isEmpty else {
            return
        }
        var mutated = false
        for (id, session) in sessions where session.adeckSurfaceId == surfaceId {
            if session.cwd != cwd {
                sessions[id]?.cwd = cwd
                mutated = true
            }
        }
        if mutated {
            refreshDerivedState()
        }
    }

    /// Fold leftover Cursor Task / explore cards into the parent chat on the
    /// same Adeck surface (restore + discovery). Live children are rewritten
    /// by the hook path; this only removes extra top-level cards.
    @discardableResult
    func reconcileCursorChildSessions() -> Bool {
        var didMutate = false
        let children = sessions
            .filter { InternalSessionRouting.isCursorFamily($0.value.source) }
            .sorted { $0.value.startTime > $1.value.startTime }
        for (id, session) in children {
            guard sessions[id] != nil else { continue }
            guard InternalSessionRouting.cursorChildParentSessionId(
                source: session.source,
                incomingSessionId: id,
                surfaceId: session.adeckSurfaceId,
                incomingStartTime: session.startTime,
                sessions: sessions
            ) != nil else { continue }
            removeSession(id)
            didMutate = true
        }
        return didMutate
    }

    /// Removes superseded sibling hook sessions bound to the exact same local CLI
    /// process and Adeck surface when that process starts or activates a new
    /// root conversation in place (e.g. `/new`, `/resume`, or `/clear`).
    private func reconcileSupersededSameProcessSessions(
        for sessionId: String,
        event: HookEvent,
        normalizedEventName: String
    ) {
        guard event.agentId == nil,
              let incoming = sessions[sessionId] else {
            return
        }
        let switchedFromCursorSession = (event.rawJSON["_cursor_switched_from_session_id"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let isTopLevelSwitchEvent = normalizedEventName == "UserPromptSubmit"
            || normalizedEventName == "SessionStart"
        guard isTopLevelSwitchEvent || (switchedFromCursorSession?.isEmpty == false) else {
            return
        }
        let supersededIds = InternalSessionRouting.supersededSameProcessSessionIds(
            incomingSessionId: sessionId,
            source: incoming.source,
            cliPid: incoming.cliPid,
            cliStartTime: incoming.cliStartTime,
            surfaceId: incoming.adeckSurfaceId,
            isRemote: incoming.isRemote,
            isNativeAppMode: incoming.isNativeAppMode,
            allowSupersedingActiveSameProcessCursor: isTopLevelSwitchEvent
                || (switchedFromCursorSession?.isEmpty == false),
            sessions: sessions
        )
        var removedAny = false
        for staleId in supersededIds {
            if !isTopLevelSwitchEvent, staleId != switchedFromCursorSession {
                continue
            }
            removeSession(staleId)
            removedAny = true
        }
        if removedAny, let surfaceId = incoming.adeckSurfaceId, !surfaceId.isEmpty {
            conversationResetGenerationBySurface[surfaceId, default: 0] &+= 1
            clearedSurfaces.remove(surfaceId)
            restoredAgentSessions.removeValue(forKey: surfaceId)
        }
    }

    @discardableResult
    func reconcileDuplicateRestoredSameProcessSessions() -> Bool {
        let duplicateIds = InternalSessionRouting.duplicateRestoredSameProcessSessionIds(
            sessions: sessions
        )
        guard !duplicateIds.isEmpty else { return false }
        for id in duplicateIds {
            removeSession(id)
        }
        return true
    }

    @discardableResult
    func denyPermission(id: UUID? = nil) -> Bool {
        guard let index = id.flatMap({ target in permissionQueue.firstIndex { $0.id == target } })
                ?? permissionQueue.indices.first else { return false }
        let pending = permissionQueue.remove(at: index)
        let sessionId = pending.event.sessionId ?? "default"
        dismissedPermissionSessionIds.remove(sessionId)
        let response = #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny"}}}"#
        pending.continuation.resume(returning: Data(response.utf8))
        sessions[sessionId]?.status = .idle
        sessions[sessionId]?.currentTool = nil
        sessions[sessionId]?.toolDescription = nil

        if activeSessionId == sessionId {
            activeSessionId = mostActiveSessionId()
        }

        showNextPending()
        refreshDerivedState()
        return true
    }

    func dismissPermissionPrompt() {
        guard let pending = permissionQueue.first else { return }

        let sessionId = pending.event.sessionId ?? "default"
        dismissedPermissionSessionIds.insert(sessionId)

        if nextVisiblePermissionIndex() != nil {
            showNextPending()
        } else {
            if case .approvalCard = surface {
                withAnimation(NotchAnimation.close) {
                    surface = .collapsed
                }
            }
        }
        refreshDerivedState()
    }

    func handleQuestion(_ event: HookEvent, continuation: CheckedContinuation<Data, Never>) {
        let sessionId = event.sessionId ?? "default"
        if sessions[sessionId] == nil {
            sessions[sessionId] = SessionSnapshot()
        }
        if event.agentId == nil {
            extractMetadata(into: &sessions, sessionId: sessionId, event: event)
        }
        applyTerminalWorkingDirectory(to: sessionId)
        tryMonitorSession(sessionId)

        guard let question = QuestionPayload.from(event: event) else {
            continuation.resume(returning: Data("{}".utf8))
            return
        }
        drainPermissions(forSession: sessionId, reason: "handleQuestion(Notification)")

        sessions[sessionId]?.status = .waitingQuestion
        sessions[sessionId]?.lastActivity = Date()

        let request = QuestionRequest(event: event, question: question, continuation: continuation)
        questionQueue.append(request)

        if questionQueue.count == 1 {
            activeSessionId = sessionId
            if shouldAutoOpenPendingSurface(for: sessionId) {
                withAnimation(NotchAnimation.open) {
                    surface = .questionCard(sessionId: sessionId)
                }
            }
            SoundManager.shared.handleEvent("PermissionRequest")
        }
        refreshDerivedState()
    }

    func handleAskUserQuestion(_ event: HookEvent, continuation: CheckedContinuation<Data, Never>) {
        let sessionId = event.sessionId ?? "default"
        if sessions[sessionId] == nil {
            sessions[sessionId] = SessionSnapshot()
        }
        if event.agentId == nil {
            extractMetadata(into: &sessions, sessionId: sessionId, event: event)
        }
        applyTerminalWorkingDirectory(to: sessionId)
        tryMonitorSession(sessionId)

        let originalQuestions = event.toolInput?["questions"] as? [[String: Any]]
        var askItems: [AskUserQuestionItem] = []
        if let questions = originalQuestions {
            var usedAnswerKeys = Set<String>()
            askItems = questions.enumerated().compactMap { index, item in
                let questionText = item["question"] as? String ?? "Question"
                let header = item["header"] as? String
                let multiSelect = item["multiSelect"] as? Bool ?? false
                var optionLabels: [String]?
                var optionDescs: [String]?
                if let opts = item["options"] as? [[String: Any]] {
                    optionLabels = opts.compactMap { $0["label"] as? String }
                    optionDescs = opts.compactMap { $0["description"] as? String }
                }
                if optionLabels?.isEmpty == true { optionLabels = nil }
                if optionDescs?.isEmpty == true { optionDescs = nil }
                let payload = QuestionPayload(
                    question: questionText,
                    options: optionLabels,
                    descriptions: optionDescs,
                    header: header
                )
                // Claude Code's mapToolResultToToolResultBlockParam looks up answers by
                // question text: `answers[question.question]`. Using header as the key
                // causes a mismatch and all answers arrive as empty strings.
                let baseKey = questionText
                var answerKey = baseKey
                if usedAnswerKeys.contains(answerKey) {
                    var suffix = 2
                    while usedAnswerKeys.contains("\(baseKey)_\(suffix)") {
                        suffix += 1
                    }
                    answerKey = "\(baseKey)_\(suffix)"
                }
                usedAnswerKeys.insert(answerKey)
                return AskUserQuestionItem(payload: payload, answerKey: answerKey, multiSelect: multiSelect)
            }
        }

        if askItems.isEmpty {
            let questionText = event.toolInput?["question"] as? String ?? "Question"
            var options: [String]?
            if let stringOpts = event.toolInput?["options"] as? [String] {
                options = stringOpts
            } else if let dictOpts = event.toolInput?["options"] as? [[String: Any]] {
                options = dictOpts.compactMap { $0["label"] as? String }
            }
            if !questionText.isEmpty {
                let payload = QuestionPayload(question: questionText, options: options)
                askItems = [AskUserQuestionItem(payload: payload, answerKey: "answer", multiSelect: false)]
            }
        }

        guard !askItems.isEmpty else {
            let updatedInput = askUserQuestionUpdatedInput(
                event: event,
                answers: [:],
                answer: nil,
                originalQuestions: originalQuestions
            )
            let obj: [String: Any] = [
                "hookSpecificOutput": [
                    "hookEventName": "PermissionRequest",
                    "decision": [
                        "behavior": "allow",
                        "updatedInput": updatedInput
                    ] as [String: Any]
                ] as [String: Any]
            ]
            let responseData = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
            continuation.resume(returning: responseData)
            sessions[sessionId]?.status = .processing
            refreshDerivedState()
            return
        }

        drainPermissions(forSession: sessionId, reason: "handleAskUserQuestion")
        drainQuestions(forSession: sessionId, reason: "handleAskUserQuestion")

        sessions[sessionId]?.status = .waitingQuestion
        sessions[sessionId]?.lastActivity = Date()

        let askState = AskUserQuestionState(items: askItems, answers: [:])
        let request = QuestionRequest(
            event: event,
            question: askItems[0].payload,
            continuation: continuation,
            isFromPermission: true,
            askUserQuestionState: askState
        )
        questionQueue.append(request)

        if questionQueue.count == 1 {
            activeSessionId = sessionId
            if shouldAutoOpenPendingSurface(for: sessionId) {
                withAnimation(NotchAnimation.open) {
                    surface = .questionCard(sessionId: sessionId)
                }
            }
            SoundManager.shared.handleEvent("PermissionRequest")
        }
        refreshDerivedState()
    }

    @discardableResult
    func answerQuestion(id: UUID? = nil, _ answer: String) -> Bool {
        guard let index = id.flatMap({ target in questionQueue.firstIndex { $0.id == target } })
                ?? questionQueue.indices.first else { return false }
        // Multi-question wizards (AskUserQuestion, Codex app-server) use the batch
        // path — direct single answers are not processed.
        if questionQueue[index].askUserQuestionState != nil,
           (questionQueue[index].isFromPermission || questionQueue[index].isCodexAppServer) {
            return false
        }
        // Codex app-server questions reply over the JSON-RPC client, not a hook.
        if questionQueue[index].isCodexAppServer {
            let pending = questionQueue.remove(at: index)
            let answerKey = pending.askUserQuestionState?.items.first?.answerKey
                ?? pending.question.header ?? "answer"
            pending.resolveCodexAppServer([answerKey: [answer]])
            let sessionId = pending.event.sessionId ?? "default"
            sessions[sessionId]?.status = .processing
            showNextPending()
            refreshDerivedState()
            return true
        }
        let pending = questionQueue.remove(at: index)
        let responseData: Data
        if pending.isFromPermission {
            let answerKey = pending.question.header ?? "answer"
            let updatedInput = askUserQuestionUpdatedInput(
                event: pending.event,
                answers: [answerKey: answer],
                answer: answer,
                originalQuestions: pending.event.toolInput?["questions"] as? [[String: Any]]
            )
            let obj: [String: Any] = [
                "hookSpecificOutput": [
                    "hookEventName": "PermissionRequest",
                    "decision": [
                        "behavior": "allow",
                        "updatedInput": updatedInput
                    ] as [String: Any]
                ] as [String: Any]
            ]
            responseData = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        } else {
            let obj: [String: Any] = [
                "hookSpecificOutput": [
                    "hookEventName": "Notification",
                    "answer": answer
                ] as [String: Any]
            ]
            responseData = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        }
        pending.resolution.resumeHook(returning: responseData)
        let sessionId = pending.event.sessionId ?? "default"
        sessions[sessionId]?.status = .processing

        showNextPending()
        refreshDerivedState()
        return true
    }

    @discardableResult
    func answerQuestionMulti(
        id: UUID? = nil,
        _ answers: [(question: String, answer: String)],
        answerLists: [[String]]? = nil
    ) -> Bool {
        guard let index = id.flatMap({ target in questionQueue.firstIndex { $0.id == target } })
                ?? questionQueue.indices.first else { return false }
        // Codex app-server questions reply over the JSON-RPC client, not a hook.
        if questionQueue[index].isCodexAppServer {
            let pending = questionQueue.remove(at: index)
            var answersByKey: [String: [String]] = [:]
            if let askState = pending.askUserQuestionState {
                // Match by position — the wizard collects answers in item order.
                for (itemIdx, item) in askState.items.enumerated() where itemIdx < answers.count {
                    if let list = answerLists, itemIdx < list.count, !list[itemIdx].isEmpty {
                        answersByKey[item.answerKey] = list[itemIdx]
                    } else {
                        answersByKey[item.answerKey] = [answers[itemIdx].answer]
                    }
                }
            } else {
                let answerKey = pending.question.header ?? "answer"
                let firstList = answerLists?.first.flatMap { $0.isEmpty ? nil : $0 }
                answersByKey[answerKey] = firstList ?? [answers.first?.answer ?? ""]
            }
            pending.resolveCodexAppServer(answersByKey)
            let sessionId = pending.event.sessionId ?? "default"
            sessions[sessionId]?.status = .processing
            showNextPending()
            refreshDerivedState()
            return true
        }
        let pending = questionQueue.remove(at: index)
        let responseData: Data
        if pending.isFromPermission {
            var answersDict: [String: String] = [:]
            if let askState = pending.askUserQuestionState {
                // Match by position — wizard collects answers in the same order as items
                for (itemIdx, item) in askState.items.enumerated() {
                    if itemIdx < answers.count {
                        answersDict[item.answerKey] = answers[itemIdx].answer
                    }
                }
            } else {
                let answerKey = pending.question.header ?? "answer"
                answersDict[answerKey] = answers.first?.answer ?? ""
            }
            var updatedInput = askUserQuestionUpdatedInput(
                event: pending.event,
                answers: answersDict,
                answer: answers.first?.answer,
                originalQuestions: pending.event.toolInput?["questions"] as? [[String: Any]]
            )
            if let answerLists, !answerLists.isEmpty {
                updatedInput["answerLists"] = answerLists
            }
            let obj: [String: Any] = [
                "hookSpecificOutput": [
                    "hookEventName": "PermissionRequest",
                    "decision": [
                        "behavior": "allow",
                        "updatedInput": updatedInput
                    ] as [String: Any]
                ] as [String: Any]
            ]
            responseData = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        } else {
            let obj: [String: Any] = [
                "hookSpecificOutput": [
                    "hookEventName": "Notification",
                    "answer": answers.first?.answer ?? ""
                ] as [String: Any]
            ]
            responseData = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        }
        pending.resolution.resumeHook(returning: responseData)
        let sessionId = pending.event.sessionId ?? "default"
        sessions[sessionId]?.status = .processing

        showNextPending()
        refreshDerivedState()
        return true
    }

    /// Resolves a queued native `QuestionRequest` (OpenCode HTTP plugin, Codex
    /// app-server JSON-RPC, or Claude Code blocking hook) matching any of
    /// `candidateSessionIDs` using structured remote answers, avoiding fragile
    /// PTY keystroke replay whenever a native channel is already open.
    @discardableResult
    public func answerPendingQuestionForSession(
        candidateSessionIDs: [String],
        answers: [ChannelTerminalQuestionAnswer]
    ) -> Bool {
        guard !answers.isEmpty, !candidateSessionIDs.isEmpty else { return false }
        let normalizedCandidates = Set(candidateSessionIDs.flatMap { Self.normalizedQuestionSessionTokens($0) })
        guard !normalizedCandidates.isEmpty else { return false }

        guard let request = questionQueue.first(where: { req in
            var requestTokens = Set<String>()
            if let sid = req.event.sessionId {
                requestTokens.formUnion(Self.normalizedQuestionSessionTokens(sid))
                if let providerID = sessions[sid]?.providerSessionId {
                    requestTokens.formUnion(Self.normalizedQuestionSessionTokens(providerID))
                }
            }
            return !requestTokens.isDisjoint(with: normalizedCandidates)
        }) else {
            return false
        }

        let items = request.askUserQuestionState?.items
        var pairs: [(question: String, answer: String)] = []
        var lists: [[String]] = []
        pairs.reserveCapacity(answers.count)
        lists.reserveCapacity(answers.count)

        for (idx, answer) in answers.enumerated() {
            let item = (items != nil && idx < items!.count) ? items![idx] : nil
            let questionText = item?.payload.question ?? request.question.question
            var chosen: [String] = []
            if !answer.selectedLabels.isEmpty {
                chosen.append(contentsOf: answer.selectedLabels)
            } else if let options = item?.payload.options ?? (idx == 0 ? request.question.options : nil) {
                for optIdx in answer.optionIndices where optIdx >= 0 && optIdx < options.count {
                    chosen.append(options[optIdx])
                }
            }
            if let custom = answer.customText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !custom.isEmpty {
                chosen.append(custom)
            }
            guard !chosen.isEmpty else { return false }
            lists.append(chosen)
            pairs.append((question: questionText, answer: chosen.joined(separator: ", ")))
        }

        return answerQuestionMulti(id: request.id, pairs, answerLists: lists)
    }

    private static func normalizedQuestionSessionTokens(_ raw: String) -> [String] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var tokens = [trimmed]
        for prefix in ["opencode-", AppState.codexAppSessionPrefix] {
            if trimmed.hasPrefix(prefix) {
                let stripped = String(trimmed.dropFirst(prefix.count))
                if !stripped.isEmpty { tokens.append(stripped) }
            }
        }
        return tokens
    }

    private func askUserQuestionUpdatedInput(
        event: HookEvent,
        answers: [String: String],
        answer: String?,
        originalQuestions: [[String: Any]]?
    ) -> [String: Any] {
        var updatedInput = event.toolInput ?? [:]
        // `questions` must always be present in updatedInput. Claude Code's
        // mapToolResultToToolResultBlockParam calls H.map() on it directly;
        // if the key is absent H is undefined and the call crashes with
        // "undefined is not an object (evaluating 'H.map')".
        // Fall back to the raw toolInput value when the [[String:Any]] cast fails.
        updatedInput["questions"] = originalQuestions ?? (event.toolInput?["questions"] ?? [] as [[String: Any]])
        updatedInput["answers"] = answers
        if let answer {
            updatedInput["answer"] = answer
        }
        return updatedInput
    }

    func skipQuestion() {
        guard !questionQueue.isEmpty else { return }
        let pending = questionQueue.removeFirst()
        if pending.isCodexAppServer {
            // No "skip" verb in the Codex protocol — abandon the request so the
            // server stops waiting (it will re-prompt or fall back to its TUI).
            pending.resolveCodexAppServer(nil)
        } else {
            let responseData: Data
            if pending.isFromPermission {
                responseData = Data(#"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny"}}}"#.utf8)
            } else {
                responseData = Data(#"{"hookSpecificOutput":{"hookEventName":"Notification"}}"#.utf8)
            }
            pending.resolution.resumeHook(returning: responseData)
        }
        let sessionId = pending.event.sessionId ?? "default"
        sessions[sessionId]?.status = .processing

        showNextPending()
        refreshDerivedState()
    }

    /// Drain all queued permissions for a specific session, answering each with
    /// no decision (`{}`) so the agent falls back to its own prompt instead of
    /// receiving a fabricated deny.
    private func drainPermissions(forSession sessionId: String, reason: String = "unknown") {
        dismissedPermissionSessionIds.remove(sessionId)
        permissionQueue.removeAll { item in
            guard item.event.sessionId == sessionId else { return false }
            log.notice("⚠️ permission dropped, no decision reason=drainPermissions(\(reason, privacy: .public)) session=\(sessionId, privacy: .public) toolUseId=\(item.toolUseId ?? "nil", privacy: .public) tool=\(item.event.toolName ?? "nil", privacy: .public)")
            item.continuation.resume(returning: Self.noDecisionAnswer)
            return true
        }
    }

    /// Called when the bridge socket disconnects — the question/permission was answered externally (e.g. user replied in terminal)
    func handlePeerDisconnect(sessionId: String) {
        let hadPending = questionQueue.contains(where: { $0.event.sessionId == sessionId })
            || permissionQueue.contains(where: { $0.event.sessionId == sessionId })
        guard hadPending else { return }

        drainQuestions(forSession: sessionId, reason: "peer-disconnect")
        drainPermissions(forSession: sessionId, reason: "peer-disconnect")
        let currentStatus = sessions[sessionId]?.status
        if currentStatus == .waitingApproval || currentStatus == .waitingQuestion {
            sessions[sessionId]?.status = .processing
            sessions[sessionId]?.currentTool = nil
            sessions[sessionId]?.toolDescription = nil
        }
        showNextPending()
        refreshDerivedState()
    }

    /// Drain all queued questions for a specific session without deciding them:
    /// AskUserQuestion-derived requests get `noDecisionAnswer` so the agent falls
    /// back to its own prompt, notification questions return empty, and Codex
    /// app-server requests are abandoned.
    private func drainQuestions(forSession sessionId: String, reason: String = "unknown") {
        questionQueue.removeAll { item in
            guard item.event.sessionId == sessionId else { return false }
            if item.isCodexAppServer {
                // Abandon the Codex app-server request so the server stops waiting.
                item.resolveCodexAppServer(nil)
            } else if item.isFromPermission {
                log.notice("⚠️ permission dropped, no decision reason=drainQuestions(\(reason, privacy: .public)) session=\(sessionId, privacy: .public) tool=AskUserQuestion")
                item.resolution.resumeHook(returning: Self.noDecisionAnswer)
            } else {
                item.resolution.resumeHook(returning: Data("{}".utf8))
            }
            return true
        }
    }

    /// After dequeuing, show next pending item or collapse
    @discardableResult
    func showNextPending() -> Bool {
        if let idx = nextVisiblePermissionIndex() {
            let next = permissionQueue.remove(at: idx)
            permissionQueue.insert(next, at: 0)
            let sid = next.event.sessionId ?? "default"
            activeSessionId = sid
            // When the session list is open, keep it open; approvals can be handled inline.
            if surface != .sessionList, shouldAutoOpenPendingSurface(for: sid) {
                surface = .approvalCard(sessionId: sid)
            }
            return true
        } else if let next = questionQueue.first {
            let sid = next.event.sessionId ?? "default"
            activeSessionId = sid
            if shouldAutoOpenPendingSurface(for: sid) {
                surface = .questionCard(sessionId: sid)
            }
            return true
        } else if !completionQueue.isEmpty {
            while let next = completionQueue.first {
                completionQueue.removeFirst()
                if sessions[next] != nil {
                    withAnimation(NotchAnimation.pop) { doShowCompletion(next) }
                    return true
                }
            }
            return false
        } else if case .approvalCard = surface {
            surface = .collapsed
        } else if case .questionCard = surface {
            surface = .collapsed
        }
        return false
    }

    /// Find the most recently active non-idle session
    private func mostActiveSessionId() -> String? {
        // Pick the most urgent session: highest status priority, then most recent activity
        sessions.max { a, b in
            let pa = statusPriority(a.value.status)
            let pb = statusPriority(b.value.status)
            if pa != pb { return pa < pb }
            return a.value.lastActivity < b.value.lastActivity
        }?.key
    }

    /// Check if Cursor is in YOLO mode by reading its settings
    private static func detectCursorYoloMode() -> Bool {
        let settingsPath = NSHomeDirectory() + "/Library/Application Support/Cursor/User/settings.json"
        let fm = FileManager.default
        guard fm.fileExists(atPath: settingsPath),
              let data = fm.contents(atPath: settingsPath),
              let str = String(data: data, encoding: .utf8) else { return false }
        let stripped = ConfigInstaller.stripJSONComments(str)
        guard let strippedData = stripped.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: strippedData) as? [String: Any] else { return false }
        if json["cursor.general.yoloMode"] as? Bool == true { return true }
        if json["cursor.agent.enableYoloMode"] as? Bool == true { return true }
        return false
    }

    /// Read Claude model from a session transcript file located via AdeckDaemon.
    private nonisolated static func readModelFromTranscript(sessionId: String, cwd: String?) -> String? {
        guard let cwd = cwd,
              let path = AdeckDaemonStoreClient.locateTranscript(
                  executorId: "claude",
                  sessionId: sessionId,
                  workspacePath: cwd
              ) else { return nil }
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { handle.closeFile() }
        let chunk = handle.readData(ofLength: 32768)
        guard let text = String(data: chunk, encoding: .utf8) else { return nil }
        for line in text.components(separatedBy: "\n") {
            guard !line.isEmpty,
                  let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let message = json["message"] as? [String: Any],
                  let model = message["model"] as? String, !model.isEmpty
            else { continue }
            return model
        }
        return nil
    }

    private nonisolated static func readModelForSession(sessionId: String, session: SessionSnapshot) -> String? {
        guard let source = SessionSnapshot.normalizedSupportedSource(session.source) else { return nil }
        let processStart = session.cliStartTime ?? session.cliPid.flatMap { liveProcessIdentity(for: $0)?.startTime }

        switch source {
        case "claude":
            return readModelFromTranscript(sessionId: sessionId, cwd: session.cwd)
        case "qoder":
            return readModelFromProjectTranscript(
                sessionId: sessionId,
                cwd: session.cwd,
                basePath: FileManager.default.homeDirectoryForCurrentUser.path + "/.qoder/projects",
                projectEncoder: { $0.claudeProjectDirEncoded() },
                reader: readRecentFromTranscript(path:)
            )
        case "droid":
            return readModelFromProjectTranscript(
                sessionId: sessionId,
                cwd: session.cwd,
                basePath: FileManager.default.homeDirectoryForCurrentUser.path + "/.factory/sessions",
                projectEncoder: { $0.claudeProjectDirEncoded() },
                reader: readRecentFromFactoryTranscript(path:)
            )
        case "codebuddy":
            return readModelFromProjectTranscript(
                sessionId: sessionId,
                cwd: session.cwd,
                basePath: FileManager.default.homeDirectoryForCurrentUser.path + "/.codebuddy/projects",
                projectEncoder: { $0.appProjectDirEncoded() },
                reader: readRecentFromCodeBuddyTranscript(path:)
            )
        case "codex":
            return readModelFromCodexStore(cwd: session.cwd, processStart: processStart)
        case "gemini":
            return readModelFromGeminiStore(cwd: session.cwd, processStart: processStart)
        case "cursor", "cursor-cli":
            return readModelFromCursorStore(
                sessionId: sessionId,
                cwd: session.cwd,
                transcriptPath: session.transcriptPath
            )
        case "copilot":
            return readModelFromCopilotStore(cwd: session.cwd, processStart: processStart)
        case "opencode":
            return readModelFromOpenCodeStore(cwd: session.cwd, processStart: processStart)
        case "google-antigravity":
            return readModelFromAntigravityTranscript(sessionId: sessionId, transcriptPath: session.transcriptPath)
        default:
            return nil
        }
    }

    private nonisolated static func readModelFromAntigravityTranscript(
        sessionId: String,
        transcriptPath: String?
    ) -> String? {
        let resolvedPath: String
        if let transcriptPath, !transcriptPath.isEmpty,
           FileManager.default.fileExists(atPath: transcriptPath) {
            resolvedPath = transcriptPath
        } else if let located = AdeckDaemonStoreClient.locateTranscript(
            executorId: "agy",
            sessionId: sessionId
        ), FileManager.default.fileExists(atPath: located) {
            resolvedPath = located
        } else {
            return nil
        }
        return readRecentFromTranscript(path: resolvedPath).0
    }

    private nonisolated static func readModelFromProjectTranscript(
        sessionId: String,
        cwd: String?,
        basePath: String,
        projectEncoder: (String) -> String,
        reader: (String) -> (String?, [ChatMessage])
    ) -> String? {
        guard let cwd else { return nil }
        let path = "\(basePath)/\(projectEncoder(cwd))/\(sessionId).jsonl"
        return reader(path).0
    }

    private nonisolated static func readModelFromCodexStore(cwd: String?, processStart: Date?) -> String? {
        guard let cwd else { return nil }
        let base = "\(ConfigInstaller.codexHome())/sessions"
        let fm = FileManager.default
        guard let path = findRecentCodexSession(base: base, cwds: [cwd], after: processStart, fm: fm) else {
            return nil
        }
        return readRecentFromCodexTranscript(path: path).0
    }

    private nonisolated static func codexLatestFinishedTurnTimestamp(
        sessionId: String,
        session: SessionSnapshot
    ) -> Date? {
        let effectiveSessionId: String
        if let providerSessionId = session.providerSessionId?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !providerSessionId.isEmpty {
            effectiveSessionId = providerSessionId
        } else {
            effectiveSessionId = sessionId
        }
        let processStart = session.cliStartTime ?? session.cliPid.flatMap { liveProcessIdentity(for: $0)?.startTime }

        guard let transcriptPath = codexTranscriptPath(
            sessionId: effectiveSessionId,
            cwd: session.cwd,
            processStart: processStart
        ) else {
            return nil
        }

        return TurnCompletion.finishedAt(
            source: "codex",
            sessionId: effectiveSessionId,
            transcriptPath: transcriptPath
        )
    }

    private nonisolated static func qoderLatestFinishedTurnTimestamp(
        sessionId: String,
        session: SessionSnapshot
    ) -> Date? {
        guard let transcriptPath = qoderTranscriptPath(sessionId: sessionId, cwd: session.cwd) else {
            return nil
        }
        return TurnCompletion.finishedAt(
            source: "qoder",
            sessionId: sessionId,
            transcriptPath: transcriptPath
        )
    }

    private nonisolated static func codeBuddyLatestFinishedTurnTimestamp(
        sessionId: String,
        session: SessionSnapshot
    ) -> Date? {
        guard let transcriptPath = codeBuddyTranscriptPath(sessionId: sessionId, cwd: session.cwd) else {
            return nil
        }
        return TurnCompletion.finishedAt(
            source: "codebuddy",
            sessionId: sessionId,
            transcriptPath: transcriptPath
        )
    }

    nonisolated static func nativeAppFinishedTurnTimestamp(
        sessionId: String,
        session: SessionSnapshot
    ) -> Date? {
        switch session.source {
        case "cursor", "cursor-cli":
            let transcriptPath = resolveTranscriptPathOnDisk(
                sessionId: sessionId,
                session: session
            )
            return TurnCompletion.finishedAt(
                source: session.source,
                sessionId: sessionId,
                transcriptPath: transcriptPath
            )
        case "codex":
            return codexLatestFinishedTurnTimestamp(sessionId: sessionId, session: session)
        case "qoder":
            return qoderLatestFinishedTurnTimestamp(sessionId: sessionId, session: session)
        case "codebuddy":
            return codeBuddyLatestFinishedTurnTimestamp(sessionId: sessionId, session: session)
        default:
            return nil
        }
    }

    private nonisolated static func codexTranscriptPath(
        sessionId: String,
        cwd: String?,
        processStart: Date?
    ) -> String? {
        if let path = AdeckDaemonStoreClient.codexRolloutPath(sessionId: sessionId),
           FileManager.default.fileExists(atPath: path) {
            return path
        }

        guard let cwd else { return nil }
        let base = "\(ConfigInstaller.codexHome())/sessions"
        return findRecentCodexSession(base: base, cwds: [cwd], after: processStart, fm: .default)
    }

    private nonisolated static func qoderTranscriptPath(sessionId: String, cwd: String?) -> String? {
        guard let cwd else { return nil }
        let projectPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".qoder/projects/\(cwd.claudeProjectDirEncoded())")
        let candidates = [
            projectPath.appendingPathComponent("\(sessionId).jsonl").path,
            projectPath.appendingPathComponent("transcript/\(sessionId).jsonl").path
        ]

        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    private nonisolated static func codeBuddyTranscriptPath(sessionId: String, cwd: String?) -> String? {
        guard let cwd else { return nil }
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codebuddy/projects/\(cwd.appProjectDirEncoded())/\(sessionId).jsonl").path
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    private nonisolated static func readModelFromGeminiStore(cwd: String?, processStart: Date?) -> String? {
        guard let cwd else { return nil }
        let afterSecs = processStart.map { $0.timeIntervalSince1970 - 10 }
        guard let best = AdeckDaemonStoreClient.sessionsCatalog(
            provider: "gemini",
            cwd: cwd,
            limit: 1,
            afterEpochSecs: afterSecs
        )?.first else {
            return nil
        }
        return readRecentFromGeminiTranscript(path: best.transcriptPath).1
    }

    private nonisolated static func readModelFromCursorStore(
        sessionId: String,
        cwd: String?,
        transcriptPath: String?
    ) -> String? {
        let resolvedPath: String
        if let transcriptPath, !transcriptPath.isEmpty,
           FileManager.default.fileExists(atPath: transcriptPath) {
            resolvedPath = transcriptPath
        } else if let candidate = cursorTranscriptPath(sessionId: sessionId, cwd: cwd) {
            resolvedPath = candidate
        } else {
            return nil
        }
        return readRecentFromCursorTranscript(path: resolvedPath).0
    }

    private nonisolated static func readModelFromCopilotStore(cwd: String?, processStart: Date?) -> String? {
        guard let cwd else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fm = FileManager.default
        let sessionsBase = "\(home)/.copilot/session-state"
        guard let best = findRecentCopilotSession(base: sessionsBase, cwd: cwd, after: processStart, fm: fm) else {
            return nil
        }
        return readRecentFromCopilotTranscript(path: best.path).0
    }

    private nonisolated static func readModelFromOpenCodeStore(cwd: String?, processStart: Date?) -> String? {
        guard let cwd else { return nil }
        let afterMs = processStart.map { Int64($0.timeIntervalSince1970 * 1000) }
        return AdeckDaemonStoreClient.openCodeActiveLookup(
            cwd: cwd,
            afterEpochMs: afterMs,
            messageLimit: 1
        )?.model
    }

    // MARK: - Session Discovery (FSEventStream + process scan)
    // MARK: - Session Persistence

    func scheduleSave() {
        saveTimer?.invalidate()
        saveTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.saveSessions()
            }
        }
    }

    func saveSessions() {
        SessionPersistence.save(sessions)
    }

    private func restoreSessions() {
        let persisted = SessionPersistence.load()
        // Preserve resume metadata before live-process filtering or clearing the startup cache.
        restoredAgentSessions = RestoredAgentSession.latestBySurface(persisted.compactMap { item in
            let savedPermissionMode: String? = {
                if let mode = item.permissionMode?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !mode.isEmpty {
                    return mode
                }
                if item.isYoloMode == true {
                    return "fullAccess"
                }
                return nil
            }()
            return RestoredAgentSession(
                surfaceId: item.adeckSurfaceId,
                sessionId: item.sessionId,
                providerSessionId: item.providerSessionId,
                source: item.source,
                lastActivity: item.lastActivity,
                permissionMode: savedPermissionMode)
        })
        let cutoff = Date().addingTimeInterval(-30 * 60) // 30 minutes
        for p in persisted where p.lastActivity > cutoff {
            guard sessions[p.sessionId] == nil else { continue }
            guard let source = SessionSnapshot.normalizedSupportedSource(p.source) else { continue }
            var snapshot = SessionSnapshot(startTime: p.startTime)
            snapshot.cwd = p.cwd
            snapshot.source = source
            snapshot.model = p.model
            snapshot.permissionMode = p.permissionMode
            snapshot.isYoloMode = p.isYoloMode
            snapshot.sessionTitle = p.sessionTitle
            snapshot.sessionTitleSource = p.sessionTitleSource
            if SessionOwnershipPolicy.shouldRestorePersistedMessages(source: source)
                || p.providerSessionId == p.sessionId {
                snapshot.providerSessionId = p.providerSessionId
            }
            if SessionOwnershipPolicy.shouldRestorePersistedMessages(source: source) {
                let cleanedPrompt = p.lastUserPrompt
                    .map(JSONLTailer.stripPromptWrappers)
                    .flatMap { $0.isEmpty ? nil : $0 }
                snapshot.lastUserPrompt = cleanedPrompt
                snapshot.lastUserPromptAt = p.lastUserPromptAt
                snapshot.lastAssistantMessage = p.lastAssistantMessage
                if let prompt = cleanedPrompt {
                    snapshot.addRecentMessage(ChatMessage(isUser: true, text: prompt))
                }
                if let reply = p.lastAssistantMessage {
                    snapshot.addRecentMessage(ChatMessage(isUser: false, text: reply))
                }
            }
            snapshot.termApp = p.termApp
            snapshot.itermSessionId = p.itermSessionId
            snapshot.ttyPath = p.ttyPath
            snapshot.kittyWindowId = p.kittyWindowId
            snapshot.tmuxPane = p.tmuxPane
            snapshot.tmuxClientTty = p.tmuxClientTty
            snapshot.tmuxEnv = p.tmuxEnv
            snapshot.termBundleId = p.termBundleId
            snapshot.adeckSurfaceId = p.adeckSurfaceId
            snapshot.cmuxSurfaceId = p.cmuxSurfaceId
            snapshot.cmuxWorkspaceId = p.cmuxWorkspaceId
            snapshot.zellijPaneId = p.zellijPaneId
            snapshot.zellijSessionName = p.zellijSessionName
            snapshot.weztermPaneId = p.weztermPaneId
            snapshot.lastActivity = p.lastActivity
            // Restore persisted cliPid only if the process is still alive — avoids
            // stale sessions reappearing briefly after the app or IDE restarts (#46).
            if let pid = p.cliPid, pid > 0 {
                let identity = ProcessIdentity(pid: pid, startTime: p.cliStartTime)
                if Self.isLiveProcess(identity) {
                    snapshot.cliPid = pid
                    snapshot.cliStartTime = p.cliStartTime
                }
            }
            // A restored terminal reuses its surface UUID, so an old persisted
            // session would otherwise bind to the new shell and flash its mascot
            // until discovery/cleanup notices that the old CLI is gone. Only
            // publish persisted terminal state after its process survives the
            // PID + start-time check above. Live sessions missed here are added
            // by the discovery scan immediately after restore.
            guard AgentLifecyclePolicy.shouldRestorePersistedTerminalSession(
                hasVerifiedLiveProcess: snapshot.cliPid != nil
            ) else {
                continue
            }
            // Skip sessions that were not launched from one of Adeck's terminal surfaces.
            // TERM_PROGRAM / bundle IDs are not enough here because forks or other terminals
            // can report Adeck-compatible values; ADECK_SURFACE_ID is injected per Adeck pane.
            if !snapshot.isRemote,
               snapshot.adeckSurfaceId == nil {
                continue
            }
            sessions[p.sessionId] = snapshot
            refreshProviderTitle(for: p.sessionId)
            // Reattach exit monitoring without changing the restored idle/running snapshot.
            tryMonitorSession(p.sessionId)
        }
        SessionPersistence.clear()
        _ = applyCodexSubsessionModeToKnownSessions()
        _ = reconcileDuplicateRestoredSameProcessSessions()
        _ = reconcileCursorChildSessions()
        _ = pruneAntigravitySubagentSessions()
        syncAntigravityTitleWatchers()
        if activeSessionId == nil {
            activeSessionId = sessions.first(where: { $0.value.status != .idle })?.key
                ?? sessions.keys.sorted().first
        }
        refreshDerivedState()
    }

    /// Per-scan process metadata cache shared across all agent detectors during
    /// a single `findDiscoveredSessions()` pass so `proc_pidpath` and
    /// `sysctl(KERN_PROCARGS2)` run at most once per PID instead of once per agent.
    final class DiscoveryProcessCache: @unchecked Sendable {
        @TaskLocal static var current: DiscoveryProcessCache?

        private let lock = NSLock()
        private var paths: [pid_t: String?] = [:]
        private var args: [pid_t: [String]?] = [:]

        func executablePath(for pid: pid_t, compute: () -> String?) -> String? {
            if let cached = lock.withLock({ paths[pid] }) {
                return cached
            }
            let value = compute()
            lock.withLock { paths[pid] = value }
            return value
        }

        func processArgs(for pid: pid_t, compute: () -> [String]?) -> [String]? {
            if let cached = lock.withLock({ args[pid] }) {
                return cached
            }
            let value = compute()
            lock.withLock { args[pid] = value }
            return value
        }
    }

    private nonisolated static func findDiscoveredSessions() -> [DiscoveredSession] {
        DiscoveryProcessCache.$current.withValue(DiscoveryProcessCache()) {
            let candidatePids = allProcessIds()
            var discovered: [DiscoveredSession] = []
            if ConfigInstaller.isEnabled(source: "claude") {
                discovered.append(contentsOf: findActiveClaudeSessions(candidatePids: candidatePids))
            }
            if ConfigInstaller.isEnabled(source: "codex") {
                discovered.append(contentsOf: findActiveCodexSessions(candidatePids: candidatePids))
            }
            if ConfigInstaller.isEnabled(source: "gemini") {
                discovered.append(contentsOf: findActiveGeminiSessions(candidatePids: candidatePids))
            }
            if ConfigInstaller.isEnabled(source: "qoder") {
                discovered.append(contentsOf: findActiveQoderSessions(candidatePids: candidatePids))
            }
            if ConfigInstaller.isEnabled(source: "codebuddy") {
                discovered.append(contentsOf: findActiveCodeBuddySessions(candidatePids: candidatePids))
            }
            if ConfigInstaller.isEnabled(source: "droid") {
                discovered.append(contentsOf: findActiveFactorySessions(candidatePids: candidatePids))
            }
            if ConfigInstaller.isEnabled(source: "cursor") {
                discovered.append(contentsOf: findActiveCursorSessions(candidatePids: candidatePids))
            }
            if ConfigInstaller.isEnabled(source: "copilot") {
                discovered.append(contentsOf: findActiveCopilotSessions(candidatePids: candidatePids))
            }
            if ConfigInstaller.isEnabled(source: "opencode") {
                discovered.append(contentsOf: findActiveOpenCodeSessions(candidatePids: candidatePids))
            }
            if ConfigInstaller.isEnabled(source: "kimi") {
                discovered.append(contentsOf: findActiveKimiSessions(candidatePids: candidatePids))
            }
            if ConfigInstaller.isEnabled(source: "cline") {
                discovered.append(contentsOf: findActiveClineSessions(candidatePids: candidatePids))
            }
            return discovered
        }
    }

    private nonisolated static func discoveryWatchRoots() -> [String] {
        guard let canonicalRoots = AdeckDaemonStoreClient.watchRoots() else {
            return []
        }
        let fm = FileManager.default
        var seen: Set<String> = []
        return canonicalRoots.compactMap { entry -> String? in
            guard ConfigInstaller.isEnabled(source: entry.source),
                  fm.fileExists(atPath: entry.path),
                  seen.insert(entry.path).inserted else {
                return nil
            }
            return entry.path
        }
    }

    private func requestDiscoveryScan() {
        if discoveryScanTask != nil {
            pendingDiscoveryRescan = true
            return
        }

        pendingDiscoveryRescan = false
        discoveryScanTask = Task.detached { [weak self] in
            let discovered = Self.findDiscoveredSessions()
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard !Task.isCancelled else {
                    self.discoveryScanTask = nil
                    return
                }
                self.integrateDiscovered(discovered)
                self.discoveryScanTask = nil
                if self.pendingDiscoveryRescan {
                    self.pendingDiscoveryRescan = false
                    self.requestDiscoveryScan()
                }
            }
        }
    }

    func startSessionDiscovery() {
        startCleanupTimer()
        // Restore persisted sessions before process scan (deduped by scan)
        restoreSessions()

        // Initial scan for already-running sessions, respecting per-source toggles.
        requestDiscoveryScan()
        // Watch all known session-store roots so discovery keeps working when hooks are missed.
        startProjectsWatcher()
    }

    /// FSEventStream on known session-store roots — fires when transcript/event files change.
    private func startProjectsWatcher() {
        guard fsEventStream == nil else { return }
        let watchRoots = Self.discoveryWatchRoots()
        guard !watchRoots.isEmpty else { return }

        var context = FSEventStreamContext()
        // passUnretained is safe here: the stream is dispatched on .main (same as
        // @MainActor), so callbacks cannot interleave with deinit. Both
        // stopSessionDiscovery() and deinit stop/invalidate the stream synchronously
        // on the main thread before self is deallocated.
        context.info = Unmanaged.passUnretained(self).toOpaque()

        let stream = FSEventStreamCreate(
            nil,
            { (_, info, _, _, _, _) in
                guard let info = info else { return }
                let appState = Unmanaged<AppState>.fromOpaque(info).takeUnretainedValue()
                appState.handleProjectsDirChange()
            },
            &context,
            watchRoots as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.5,
            FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes
            )
        )

        guard let stream = stream else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.fsEventStream = stream
        log.info("Discovery watcher started on \(watchRoots.joined(separator: ", "))")
    }

    /// Trigger a throttled process/transcript discovery scan on demand (e.g. when
    /// a terminal surface shows a foreground agent with no bound hook session yet).
    func requestDiscoveryScanIfNeeded() {
        scheduleThrottledDiscoveryScan(cooldown: 3)
    }

    private func scheduleThrottledDiscoveryScan(cooldown: TimeInterval) {
        let elapsed = Date().timeIntervalSince(lastFSScanTime)
        if elapsed >= cooldown {
            delayedFSScanTask?.cancel()
            delayedFSScanTask = nil
            lastFSScanTime = Date()
            requestDiscoveryScan()
            return
        }
        guard delayedFSScanTask == nil else { return }
        let delay = max(0.5, cooldown - elapsed)
        delayedFSScanTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.delayedFSScanTask = nil
            self.lastFSScanTime = Date()
            self.requestDiscoveryScan()
        }
    }

    /// Called by FSEventStream when a known session-store directory changes.
    nonisolated private func handleProjectsDirChange() {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            // Publish cheap transcript-store activity at the stream's low latency.
            // Discovery remains a separately gated, heavyweight fallback.
            NotificationCenter.default.post(
                name: .agentTranscriptStoreDidChange,
                object: self
            )
            self.scheduleThrottledDiscoveryScan(cooldown: 5)
        }
    }

    /// Update existing session's messages from discovered transcript data.
    private func backfillSessionMessages(sessionId: String, from info: DiscoveredSession) -> Bool {
        guard var session = sessions[sessionId], !info.recentMessages.isEmpty else { return false }
        var mutated = false
        let messagesChanged = session.recentMessages.count != info.recentMessages.count ||
            zip(session.recentMessages, info.recentMessages).contains { $0.isUser != $1.isUser || $0.text != $1.text }
        if messagesChanged {
            session.recentMessages = info.recentMessages
            mutated = true
        }
        if let lastUser = info.recentMessages.last(where: { $0.isUser }),
           session.lastUserPrompt != lastUser.text {
            session.lastUserPrompt = lastUser.text
            if session.lastUserPromptAt == nil {
                session.lastUserPromptAt = session.startTime
            } else {
                session.lastUserPromptAt = Date()
            }
            mutated = true
        }
        if let lastAssistant = info.recentMessages.last(where: { !$0.isUser }),
           session.lastAssistantMessage != lastAssistant.text {
            session.lastAssistantMessage = lastAssistant.text
            mutated = true
        }
        if mutated {
            sessions[sessionId] = session
        }
        return mutated
    }

    /// Merge discovered sessions into current state (skip already-known ones)
    func integrateDiscovered(_ discovered: [DiscoveredSession]) {
        var didMutate = false
        for info in discovered {
            guard SessionOwnershipPolicy.allowsHeuristicBinding(source: info.source) else { continue }
            if routeDiscoveredSubsessionIfNeeded(info) {
                didMutate = true
                continue
            }
            if routeDiscoveredCursorChildIfNeeded(info) {
                didMutate = true
                continue
            }

            // Session already known — try to update PID and attach monitor.
            // Discovery PIDs are heuristic (matched by CWD), so when the session already
            // has a known-good alive PID that differs from discovery, we trust the existing
            // one for cliPid, surface binding, and monitor to avoid cross-session contamination.
            if sessions[info.sessionId] != nil {
                let existingPid = sessions[info.sessionId]?.cliPid ?? 0
                let existingProcess = resolvedSessionProcessIdentity(for: info.sessionId)
                let existingAlive = existingProcess.map(Self.isLiveProcess) ?? false
                let discoveryPidConflicts = existingAlive
                    && (info.pid.map { $0 > 0 && existingPid != $0 } ?? false)
                if !discoveryPidConflicts {
                    if let pid = info.pid, pid > 0, !existingAlive,
                       let process = Self.liveProcessIdentity(for: pid) {
                        setSessionProcessIdentity(process, for: info.sessionId)
                        didMutate = true
                    }
                    if applyDiscoveredHostMetadata(
                        sessionId: info.sessionId,
                        info: info,
                        allowSurfaceOverwrite: !existingAlive
                    ) {
                        didMutate = true
                    }
                }
                if backfillSessionMessages(sessionId: info.sessionId, from: info) {
                    didMutate = true
                }
                if let path = info.transcriptPath, sessions[info.sessionId]?.transcriptPath != path {
                    sessions[info.sessionId]?.transcriptPath = path
                    didMutate = true
                }
                attachTranscriptTailerIfNeeded(sessionId: info.sessionId)
                tryMonitorSession(info.sessionId)
                refreshProviderTitle(for: info.sessionId, providerSessionId: info.sessionId)
                continue
            }

            // Dedup: if a hook-created session already exists with same source + cwd + pid,
            // skip the discovered one to avoid duplicate entries (e.g. Codex hooks vs
            // file-based discovery produce different session IDs for the same process).
            // Only dedup when PID matches (or discovered has no PID), so concurrent
            // sessions in the same repo aren't incorrectly merged.
            // Never merge a discovery (CLI) session with an existing native app session —
            // they're fundamentally different even if they share source + cwd.
            let duplicateKey = sessions.first(where: { (_, existing) in
                guard existing.source == info.source,
                      existing.cwd != nil, existing.cwd == info.cwd else { return false }
                // Don't merge CLI discovery into a stale native app session whose app has quit —
                // the PID was likely reattached incorrectly. If the native app IS running, allow merge.
                if existing.isNativeAppMode,
                   let bid = existing.termBundleId,
                   !NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == bid }) {
                    return false
                }
                // If we have PIDs for both and the existing one is still alive, they must match.
                // Dead persisted PIDs should not block dedup / reattachment.
                if let discoveredPid = info.pid, let existingPid = existing.cliPid,
                   discoveredPid != existingPid,
                   Self.isLiveProcess(ProcessIdentity(pid: existingPid, startTime: existing.cliStartTime)) { return false }
                return true
            })?.key

            if let existingKey = duplicateKey {
                // Same guard as above: don't let unreliable discovery PID contaminate
                // an existing session that has a known-good alive PID or distinct transcript.
                let existingSession = sessions[existingKey]
                let existingPid = existingSession?.cliPid ?? 0
                let existingProcess = resolvedSessionProcessIdentity(for: existingKey)
                let existingAlive = existingProcess.map(Self.isLiveProcess) ?? false
                let discoveryPidConflicts = existingAlive
                    && (info.pid.map { $0 > 0 && existingPid != $0 } ?? false)
                if !discoveryPidConflicts {
                    if let pid = info.pid, pid > 0, !existingAlive,
                       let process = Self.liveProcessIdentity(for: pid) {
                        setSessionProcessIdentity(process, for: existingKey)
                        didMutate = true
                    }
                    if applyDiscoveredHostMetadata(
                        sessionId: existingKey,
                        info: info,
                        allowSurfaceOverwrite: !existingAlive
                    ) {
                        didMutate = true
                    }
                }
                let hasDistinctTranscript = existingSession?.transcriptPath.map {
                    !$0.isEmpty && $0 != info.transcriptPath
                } ?? false
                let hasDistinctProviderId = existingSession?.providerSessionId.map {
                    !$0.isEmpty && $0 != info.sessionId
                } ?? false
                let shouldMergeTranscriptData = !discoveryPidConflicts
                    && !hasDistinctTranscript
                    && !hasDistinctProviderId
                if shouldMergeTranscriptData {
                    if backfillSessionMessages(sessionId: existingKey, from: info) {
                        didMutate = true
                    }
                    if let path = info.transcriptPath, sessions[existingKey]?.transcriptPath != path {
                        sessions[existingKey]?.transcriptPath = path
                        didMutate = true
                    }
                    refreshProviderTitle(for: existingKey, providerSessionId: info.sessionId)
                }
                attachTranscriptTailerIfNeeded(sessionId: existingKey)
                tryMonitorSession(existingKey)
                continue
            }

            var session = SessionSnapshot(startTime: info.modifiedAt)
            session.cwd = info.cwd
            session.model = info.model
            session.ttyPath = info.tty
            session.recentMessages = info.recentMessages
            session.source = info.source
            if let pid = info.pid, let process = Self.liveProcessIdentity(for: pid) {
                session.cliPid = process.pid
                session.cliStartTime = process.startTime
            } else {
                session.cliPid = info.pid
            }
            session.providerSessionId = SessionTitleStore.supports(provider: info.source) ? info.sessionId : nil
            if let last = info.recentMessages.last(where: { $0.isUser }) {
                session.lastUserPrompt = last.text
            }
            if let last = info.recentMessages.last(where: { !$0.isUser }) {
                session.lastAssistantMessage = last.text
            }
            session.transcriptPath = info.transcriptPath
            session.adeckSurfaceId = info.adeckSurfaceId
            sessions[info.sessionId] = session
            applyTerminalWorkingDirectory(to: info.sessionId)
            refreshProviderTitle(for: info.sessionId, providerSessionId: info.sessionId)
            tryMonitorSession(info.sessionId)
            attachTranscriptTailerIfNeeded(sessionId: info.sessionId)
            didMutate = true
        }
        if applyCodexSubsessionModeToKnownSessions() {
            didMutate = true
        }
        if reconcileCursorChildSessions() {
            didMutate = true
        }
        if didMutate && activeSessionId == nil {
            activeSessionId = sessions.keys.sorted().first
        }
        if didMutate {
            scheduleSave()
        }
        refreshDerivedState()
    }

    @discardableResult
    func applyCodexSubsessionModeToKnownSessions() -> Bool {
        let mode = Self.currentPluginSessionMode()
        guard mode == "hide" || mode == "merge" else {
            return false
        }

        let candidates = sessions.map { (sessionId: $0.key, session: $0.value) }
        var didMutate = false

        for candidate in candidates where candidate.session.source == "codex" {
            let providerSessionId = candidate.session.providerSessionId ?? candidate.sessionId
            guard let metadata = Self.codexSubagentMetadata(
                threadId: providerSessionId,
                transcriptPath: candidate.session.transcriptPath
            ),
                  metadata.parentThreadId != providerSessionId else {
                continue
            }

            if mode == "hide" {
                if sessions[candidate.sessionId] != nil {
                    removeSession(candidate.sessionId)
                    didMutate = true
                }
                continue
            }

            guard let parentKey = findSessionId(providerSessionId: metadata.parentThreadId),
                  parentKey != candidate.sessionId else {
                continue
            }

            if sessions[candidate.sessionId] != nil {
                removeSession(candidate.sessionId)
                didMutate = true
            }

            if Self.codexThreadSpawnStatus(childThreadId: providerSessionId)?.lowercased() == "closed" {
                if var removed = sessions[parentKey]?.subagents.removeValue(forKey: providerSessionId) {
                    removed.status = .idle
                    removed.currentTool = nil
                    removed.endedAt = removed.endedAt ?? Date()
                    if removed.transcriptPath == nil {
                        removed.transcriptPath = candidate.session.transcriptPath
                    }
                    sessions[parentKey]?.completedSubagents[providerSessionId] = removed
                    settleParentIfSubagentsEmptied(parentKey)
                    didMutate = true
                }
                continue
            }

            let agentType = metadata.agentType ?? metadata.agentNickname ?? "Agent"
            var subagent = sessions[parentKey]?.subagents[providerSessionId]
                ?? SubagentState(
                    agentId: providerSessionId,
                    agentType: agentType,
                    taskDescription: metadata.agentNickname,
                    transcriptPath: candidate.session.transcriptPath
                )
            subagent.status = candidate.session.status == .idle ? .running : candidate.session.status
            subagent.currentTool = candidate.session.currentTool
            subagent.toolDescription = candidate.session.toolDescription ?? metadata.agentNickname
            if subagent.transcriptPath == nil {
                subagent.transcriptPath = candidate.session.transcriptPath
            }
            if candidate.session.lastActivity > subagent.lastActivity {
                subagent.lastActivity = candidate.session.lastActivity
            }
            sessions[parentKey]?.subagents[providerSessionId] = subagent

            if sessions[parentKey]?.status != .waitingApproval && sessions[parentKey]?.status != .waitingQuestion {
                sessions[parentKey]?.status = .running
                sessions[parentKey]?.currentTool = "Agent"
                sessions[parentKey]?.toolDescription = metadata.agentNickname ?? agentType
            }
            if candidate.session.lastActivity > (sessions[parentKey]?.lastActivity ?? .distantPast) {
                sessions[parentKey]?.lastActivity = candidate.session.lastActivity
            }
            activeSessionId = parentKey
            didMutate = true
        }

        return didMutate
    }

    func applyCurrentPluginSessionMode(persist: Bool = true) {
        let mode = Self.currentPluginSessionMode()
        var didMutate = false

        switch mode {
        case "separate":
            didMutate = separateMergedCodexSubagents()
        case "merge":
            didMutate = applyCodexSubsessionModeToKnownSessions()
        case "hide":
            didMutate = applyCodexSubsessionModeToKnownSessions()
            didMutate = hideMergedCodexSubagents() || didMutate
        default:
            return
        }

        if didMutate {
            if persist {
                scheduleSave()
                startRotationIfNeeded()
            }
            refreshDerivedState()
        }
    }

    @discardableResult
    private func separateMergedCodexSubagents() -> Bool {
        let parentCandidates = sessions.map { (sessionId: $0.key, session: $0.value) }
        var didMutate = false

        for parent in parentCandidates where parent.session.source == "codex" && !parent.session.subagents.isEmpty {
            for (agentId, subagent) in parent.session.subagents {
                let childKey = findSessionId(providerSessionId: agentId) ?? agentId
                guard childKey != parent.sessionId else { continue }

                var child = sessions[childKey] ?? SessionSnapshot(startTime: subagent.startTime)
                child.source = "codex"
                child.providerSessionId = agentId
                child.cwd = child.cwd ?? parent.session.cwd
                child.model = child.model ?? parent.session.model
                child.permissionMode = child.permissionMode ?? parent.session.permissionMode
                child.termApp = child.termApp ?? parent.session.termApp
                child.itermSessionId = child.itermSessionId ?? parent.session.itermSessionId
                child.ttyPath = child.ttyPath ?? parent.session.ttyPath
                child.kittyWindowId = child.kittyWindowId ?? parent.session.kittyWindowId
                child.tmuxPane = child.tmuxPane ?? parent.session.tmuxPane
                child.tmuxClientTty = child.tmuxClientTty ?? parent.session.tmuxClientTty
                child.tmuxEnv = child.tmuxEnv ?? parent.session.tmuxEnv
                child.termBundleId = child.termBundleId ?? parent.session.termBundleId
                child.remoteHostId = child.remoteHostId ?? parent.session.remoteHostId
                child.remoteHostName = child.remoteHostName ?? parent.session.remoteHostName
                child.cliPid = child.cliPid ?? parent.session.cliPid
                child.cliStartTime = child.cliStartTime ?? parent.session.cliStartTime
                child.status = subagent.status
                child.currentTool = subagent.currentTool
                child.toolDescription = subagent.toolDescription ?? subagent.agentType
                child.lastActivity = subagent.lastActivity

                let metadata = Self.codexSubagentMetadata(threadId: agentId, transcriptPath: child.transcriptPath)
                if child.sessionTitle == nil {
                    child.sessionTitle = metadata?.agentNickname ?? subagent.toolDescription ?? subagent.agentType
                }
                if child.transcriptPath == nil {
                    child.transcriptPath = Self.codexTranscriptPath(
                        sessionId: agentId,
                        cwd: parent.session.cwd,
                        processStart: parent.session.cliStartTime
                    )
                }
                if let transcriptPath = child.transcriptPath {
                    let (model, messages) = Self.readRecentFromCodexTranscript(path: transcriptPath)
                    child.model = child.model ?? model
                    if !messages.isEmpty {
                        child.recentMessages = messages
                        child.lastUserPrompt = messages.last(where: \.isUser)?.text
                        child.lastAssistantMessage = messages.last(where: { !$0.isUser })?.text
                    }
                }

                sessions[childKey] = child
                refreshProviderTitle(for: childKey, providerSessionId: agentId)
                attachTranscriptTailerIfNeeded(sessionId: childKey)
                tryMonitorSession(childKey)
                sessions[parent.sessionId]?.subagents.removeValue(forKey: agentId)
                if subagent.status != .idle {
                    activeSessionId = childKey
                }
                didMutate = true
            }
            if sessions[parent.sessionId]?.subagents.isEmpty == true {
                clearSubagentProjection(fromParentSession: parent.sessionId)
            }
        }

        return didMutate
    }

    @discardableResult
    private func hideMergedCodexSubagents() -> Bool {
        var didMutate = false
        for (sessionId, session) in sessions where session.source == "codex" && !session.subagents.isEmpty {
            sessions[sessionId]?.subagents.removeAll()
            clearSubagentProjection(fromParentSession: sessionId)
            didMutate = true
        }
        return didMutate
    }

    private func clearSubagentProjection(fromParentSession sessionId: String) {
        guard sessions[sessionId]?.currentTool == "Agent" else { return }
        sessions[sessionId]?.currentTool = nil
        sessions[sessionId]?.toolDescription = nil
        if sessions[sessionId]?.status == .running {
            sessions[sessionId]?.status = .processing
        }
    }

    private func settleParentIfSubagentsEmptied(_ sessionId: String) {
        guard sessions[sessionId]?.subagents.isEmpty == true else { return }
        if sessions[sessionId]?.completionDeferredForSubagents == true {
            sessions[sessionId]?.completionDeferredForSubagents = false
            sessions[sessionId]?.status = .idle
            sessions[sessionId]?.currentTool = nil
            sessions[sessionId]?.toolDescription = nil
            sessions[sessionId]?.turnStartedAt = nil
            sessions[sessionId]?.turnEndedAt = Date()
            enqueueCompletion(sessionId)
        } else {
            clearSubagentProjection(fromParentSession: sessionId)
        }
    }

    private func routeDiscoveredSubsessionIfNeeded(_ info: DiscoveredSession) -> Bool {
        guard info.source == "codex",
              let parentSessionId = info.parentSessionId,
              !parentSessionId.isEmpty else {
            return false
        }

        let mode = Self.currentPluginSessionMode()
        guard mode == "hide" || mode == "merge" else {
            return false
        }

        if mode == "hide" {
            if sessions[info.sessionId] != nil {
                removeSession(info.sessionId)
            }
            return true
        }

        guard let parentKey = findSessionId(providerSessionId: parentSessionId) else {
            return false
        }

        if sessions[info.sessionId] != nil {
            removeSession(info.sessionId)
        }

        if info.subagentStatus?.lowercased() == "closed" {
            if var removed = sessions[parentKey]?.subagents.removeValue(forKey: info.sessionId) {
                removed.status = .idle
                removed.currentTool = nil
                removed.endedAt = removed.endedAt ?? Date()
                if removed.transcriptPath == nil {
                    removed.transcriptPath = info.transcriptPath
                }
                sessions[parentKey]?.completedSubagents[info.sessionId] = removed
                settleParentIfSubagentsEmptied(parentKey)
            }
            return true
        }

        let agentType = info.agentType ?? info.agentNickname ?? "Agent"
        var subagent = sessions[parentKey]?.subagents[info.sessionId]
            ?? SubagentState(
                agentId: info.sessionId,
                agentType: agentType,
                taskDescription: info.agentNickname,
                transcriptPath: info.transcriptPath
            )
        subagent.status = .running
        subagent.toolDescription = info.agentNickname
        if subagent.transcriptPath == nil {
            subagent.transcriptPath = info.transcriptPath
        }
        subagent.lastActivity = Date()
        sessions[parentKey]?.subagents[info.sessionId] = subagent

        if sessions[parentKey]?.status != .waitingApproval && sessions[parentKey]?.status != .waitingQuestion {
            sessions[parentKey]?.status = .running
            sessions[parentKey]?.currentTool = "Agent"
            sessions[parentKey]?.toolDescription = info.agentNickname ?? agentType
        }
        sessions[parentKey]?.lastActivity = Date()
        activeSessionId = parentKey
        return true
    }

    private func routeDiscoveredCursorChildIfNeeded(_ info: DiscoveredSession) -> Bool {
        guard InternalSessionRouting.isCursorFamily(info.source) else { return false }
        if let existing = sessions[info.sessionId] {
            // Never let heuristic discovery delete a hook-owned session or a session
            // bound to a different live process or Adeck surface.
            if existing.telemetryOrigin == .hook {
                return false
            }
            if let existingPid = existing.cliPid, existingPid > 0,
               let infoPid = info.pid, infoPid > 0,
               existingPid != infoPid,
               resolvedSessionProcessIdentity(for: info.sessionId).map(Self.isLiveProcess) ?? false {
                return false
            }
            if let existingSurface = existing.adeckSurfaceId, !existingSurface.isEmpty,
               let infoSurface = info.adeckSurfaceId, !infoSurface.isEmpty,
               existingSurface != infoSurface {
                return false
            }
        }
        let existing = sessions[info.sessionId]
        let surfaceId = existing?.adeckSurfaceId ?? info.adeckSurfaceId
        let incomingStartTime = existing?.startTime ?? info.modifiedAt
        guard InternalSessionRouting.cursorChildParentSessionId(
            source: info.source,
            incomingSessionId: info.sessionId,
            surfaceId: surfaceId,
            incomingStartTime: incomingStartTime,
            sessions: sessions
        ) != nil else {
            return false
        }
        if sessions[info.sessionId] != nil {
            removeSession(info.sessionId)
        }
        return true
    }

    @discardableResult
    private func applyDiscoveredHostMetadata(
        sessionId: String,
        info: DiscoveredSession,
        allowSurfaceOverwrite: Bool = false
    ) -> Bool {
        var mutated = false
        if let surfaceId = info.adeckSurfaceId, !surfaceId.isEmpty {
            let existingSurfaceId = sessions[sessionId]?.adeckSurfaceId
            let canSetSurface = (existingSurfaceId?.isEmpty ?? true) || allowSurfaceOverwrite
            if canSetSurface, existingSurfaceId != surfaceId {
                sessions[sessionId]?.adeckSurfaceId = surfaceId
                mutated = true
            }
        }
        let before = sessions[sessionId]?.cwd
        applyTerminalWorkingDirectory(to: sessionId)
        return mutated || sessions[sessionId]?.cwd != before
    }

    func stopSessionDiscovery() {
        if let stream = fsEventStream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            fsEventStream = nil
        }
        cleanupTimer?.invalidate()
        cleanupTimer = nil
        saveTimer?.invalidate()
        saveTimer = nil
        discoveryScanTask?.cancel()
        discoveryScanTask = nil
        delayedFSScanTask?.cancel()
        delayedFSScanTask = nil
        traeCliTitleTasks.values.forEach { $0.cancel() }
        traeCliTitleTasks.removeAll()
        traeCliTitleLookupsExhausted.removeAll()
        transcriptActivityTask?.cancel()
        transcriptActivityTask = nil
        stopAntigravityTitleWatchers()
        pendingDiscoveryRescan = false
        for key in Array(processMonitors.keys) { stopMonitor(key) }
    }

    deinit {
        MainActor.assumeIsolated {
            rotationTimer?.invalidate()
            cleanupTimer?.invalidate()
            saveTimer?.invalidate()
            if let stream = fsEventStream {
                FSEventStreamStop(stream)
                FSEventStreamInvalidate(stream)
                FSEventStreamRelease(stream)
            }
            discoveryScanTask?.cancel()
            delayedFSScanTask?.cancel()
            traeCliTitleTasks.values.forEach { $0.cancel() }
            transcriptActivityTask?.cancel()
            for watcher in antigravityTitleWatchers.values {
                watcher.stop()
            }
            for (_, monitor) in processMonitors {
                monitor.source.cancel()
            }
        }
    }

    struct DiscoveredSession {
        let sessionId: String
        let cwd: String
        let tty: String?
        let model: String?
        let pid: pid_t?
        let modifiedAt: Date
        let recentMessages: [ChatMessage]
        var source: String = "claude"
        /// Absolute path to the JSONL transcript this session was discovered from.
        /// When non-nil and the session is still live, AppState registers a JSONLTailer
        /// so incremental assistant appends reach the UI without another full scan.
        var transcriptPath: String? = nil
        var parentSessionId: String? = nil
        var subagentStatus: String? = nil
        var agentType: String? = nil
        var agentNickname: String? = nil
        var adeckSurfaceId: String? = nil
    }

    /// Claude hooks provide exact session and transcript ownership. A process CWD can
    /// host multiple concurrent Claude sessions, so guessing the newest JSONL would
    /// expose another terminal's conversation. Fail closed until an exact hook arrives.
    private nonisolated static func findActiveClaudeSessions(candidatePids: [pid_t]? = nil) -> [DiscoveredSession] {
        _ = candidatePids
        return []
    }

    private nonisolated static func allProcessIds() -> [pid_t] {
        var bufferSize = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard bufferSize > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(bufferSize) / MemoryLayout<pid_t>.size + 10)
        bufferSize = proc_listpids(UInt32(PROC_ALL_PIDS), 0, &pids, bufferSize)
        let count = Int(bufferSize) / MemoryLayout<pid_t>.size
        return Array(pids.prefix(count)).filter { $0 > 0 }
    }

    private nonisolated static func executablePath(for pid: pid_t) -> String? {
        let compute: () -> String? = {
            var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            let len = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
            guard len > 0 else { return nil }
            return String(cString: pathBuffer)
        }
        if let cache = DiscoveryProcessCache.current {
            return cache.executablePath(for: pid, compute: compute)
        }
        return compute()
    }

    private nonisolated static func findPids(
        matchingPathSubstrings pathSubstrings: [String],
        argSubstrings: [String] = [],
        candidatePids: [pid_t]? = nil
    ) -> [pid_t] {
        let loweredPaths = pathSubstrings.map { $0.lowercased() }
        let loweredArgs = argSubstrings.map { $0.lowercased() }
        guard !loweredPaths.isEmpty || !loweredArgs.isEmpty else { return [] }

        var matched: [pid_t] = []
        for pid in candidatePids ?? allProcessIds() {
            guard let path = executablePath(for: pid)?.lowercased() else { continue }
            if loweredPaths.contains(where: { path.contains($0) }) {
                matched.append(pid)
                continue
            }
            guard !loweredArgs.isEmpty,
                  let args = getProcessArgs(pid)?.map({ $0.lowercased() }) else { continue }
            if args.contains(where: { arg in loweredArgs.contains(where: { arg.contains($0) }) }) {
                matched.append(pid)
            }
        }
        return matched
    }

    /// Get PIDs of running Claude Code processes
    /// Claude's binary is named by version (e.g. "2.1.91") under ~/.local/share/claude/versions/
    private nonisolated static func findClaudePids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        let claudeVersionsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/claude/versions").path

        var claudePids: [pid_t] = []

        for pid in candidatePids ?? allProcessIds() {
            guard let path = executablePath(for: pid) else { continue }
            // Match processes whose executable is under claude's versions directory
            if path.hasPrefix(claudeVersionsDir) {
                claudePids.append(pid)
            }
        }
        return claudePids
    }

    private nonisolated static func findGeminiPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [],
            argSubstrings: [
                "/gemini-cli/bundle/gemini.js",
                "/opt/homebrew/bin/gemini",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findCursorPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/cursor.app/contents/macos/cursor",
                "/cursor.app/contents/frameworks/cursor helper",
                "/.local/share/cursor-agent/versions/",
            ],
            argSubstrings: ["/cursor-agent/index.js"],
            candidatePids: candidatePids
        )
    }

    /// `cursor-agent` only — the desktop IDE host must not keep a CLI session alive.
    private nonisolated static func findCursorAgentPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/.local/share/cursor-agent/versions/",
                "/cursor-agent",
            ],
            argSubstrings: ["/cursor-agent/index.js"],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findQoderPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/qoder.app/contents/macos/electron",
                "/qoder.app/contents/frameworks/qoder helper",
                "/.qoder/bin/qodercli/",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findQoderCliPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/.qoder/bin/qodercli/",
                "/@qoder-ai/qodercli",
                "/qodercli",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findFactoryPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/factory.app/contents/macos/electron",
                "/factory.app/contents/frameworks/factory helper",
                "/.local/bin/droid",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findCodeBuddyPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/codebuddy.app/contents/macos/electron",
                "/codebuddy.app/contents/frameworks/codebuddy helper",
            ],
            argSubstrings: [
                "/@tencent-ai/codebuddy-code/bin/codebuddy",
                "/opt/homebrew/bin/codebuddy",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findCodyBuddyCNPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/codebuddycn.app/contents/macos/electron",
                "/codebuddycn.app/contents/frameworks/codebuddycn helper",
                "/.codybuddycn/",
                "/.codebuddycn/",
            ],
            argSubstrings: [
                "/.codybuddycn/",
                "/.codebuddycn/",
                "/opt/homebrew/bin/codybuddycn",
                "/opt/homebrew/bin/codebuddycn",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findStepFunPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/stepfun.app/contents/macos/stepfun",
                "/.stepfun/",
            ],
            argSubstrings: [
                "/opt/homebrew/bin/stepfun",
                "/.stepfun/",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findTraePids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/trae.app/contents/macos/trae",
                "/trae.app/contents/frameworks/trae helper",
                "/.trae/",
            ],
            argSubstrings: [
                "/opt/homebrew/bin/trae",
                "/.trae/",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findTraeCNPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/traecn.app/contents/macos/trae",
                "/trae-cn.app/contents/macos/trae",
                "/.traecn/",
                "/.trae-cn/",
            ],
            argSubstrings: [
                "/opt/homebrew/bin/traecn",
                "/opt/homebrew/bin/trae-cn",
                "/.traecn/",
                "/.trae-cn/",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findTraeCliPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        // `traecli` often symlinks to `traex`; proc_pidpath resolves the real
        // binary, so match both `traecli` and `traex` paths.
        return findPids(
            matchingPathSubstrings: [
                "/opt/homebrew/bin/traecli",
                "/opt/homebrew/bin/traex",
                "/usr/local/bin/traecli",
                "/usr/local/bin/traex",
                "/.local/bin/traecli",
                "/.local/bin/traex",
                "/.trae/tmp/arg0/traecli",
            ],
            argSubstrings: [
                "/opt/homebrew/bin/traecli",
                "/opt/homebrew/bin/traex",
                "/usr/local/bin/traecli",
                "/usr/local/bin/traex",
                "/.local/bin/traecli",
                "/.local/bin/traex",
                "/.trae/tmp/arg0/traecli",
            ],
            candidatePids: candidatePids
        ).filter { pid in
            !isTraeCliAppServer(pid)
        }
    }

    private nonisolated static func findAntiGravityPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/.antigravity/antigravity/bin/antigravity",
                "/antigravity.app/contents/macos/antigravity",
            ],
            argSubstrings: [
                "/.antigravity/antigravity/bin/antigravity",
            ],
            candidatePids: candidatePids
        )
    }

    /// Google Antigravity (Gemini-based IDE/CLI, #215). The actionable agent is the
    /// `agy` CLI (pypi google-antigravity) launched from the IDE's integrated
    /// terminal; the IDE itself is Antigravity.app (com.google.antigravity).
    /// We match the IDE app *only* via the Google-specific .app path component to
    /// avoid colliding with the existing "antigravity" Claude-fork CLI (which lives
    /// under ~/.antigravity, never in an .app named exactly "antigravity").
    private nonisolated static func findGoogleAntigravityPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/antigravity.app/contents/macos/",
                "/bin/agy",
            ],
            argSubstrings: [
                "/google-antigravity/",
                "/antigravity-cli/",
                "/bin/agy",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findWorkBuddyPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/workbuddy.app/contents/macos/workbuddy",
                "/.workbuddy/",
            ],
            argSubstrings: [
                "/opt/homebrew/bin/workbuddy",
                "/.workbuddy/",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findHermesPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/.local/bin/hermes",
                "/hermes.app/contents/macos/hermes",
                "/.hermes/hermes-agent/",
            ],
            argSubstrings: [
                "/.local/bin/hermes",
                "/.hermes/",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findQwenPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/.local/bin/qwen",
                "/.bun/bin/qwen",
            ],
            argSubstrings: [
                "/@qwen-code/qwen-code/",
                "/.qwen/",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findKimiPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/.local/bin/kimi",
                "/.local/share/uv/tools/kimi-cli/",
            ],
            argSubstrings: [
                "/kimi-cli/",
                "kimi_cli",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findPiPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/pi-coding-agent/",
                "/.local/bin/pi",
                "/.local/bin/omp",
                "/bin/pi",
                "/bin/omp",
            ],
            argSubstrings: [
                "pi-coding-agent",
                "/.local/bin/omp",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func md5Hash(of string: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(string.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func findActiveKimiSessions(candidatePids: [pid_t]? = nil) -> [DiscoveredSession] {
        let kimiPids = findKimiPids(candidatePids: candidatePids)
        guard !kimiPids.isEmpty else { return [] }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fm = FileManager.default
        let sessionsBase = "\(home)/.kimi/sessions"
        guard fm.fileExists(atPath: sessionsBase) else { return [] }

        var results: [DiscoveredSession] = []
        var seenSessionIds: Set<String> = []

        for pid in kimiPids {
            guard let hosted = hostedProcessContext(for: pid),
                  !isSubagentWorktree(hosted.processCwd) else { continue }
            let cwd = hosted.sessionCwd
            let processStart = getProcessStartTime(pid)
            let workdirHash = md5Hash(of: cwd)
            let workdirPath = "\(sessionsBase)/\(workdirHash)"
            guard fm.fileExists(atPath: workdirPath),
                  let sessionDirs = try? fm.contentsOfDirectory(atPath: workdirPath) else { continue }

            var bestPath: String?
            var bestDate = Date.distantPast
            var bestSessionId: String?

            for sessionId in sessionDirs {
                let wirePath = "\(workdirPath)/\(sessionId)/wire.jsonl"
                guard fm.fileExists(atPath: wirePath),
                      let attrs = try? fm.attributesOfItem(atPath: wirePath),
                      let modified = attrs[.modificationDate] as? Date,
                      modified > bestDate else { continue }
                if let start = processStart, modified < start.addingTimeInterval(-10) {
                    continue
                }
                bestPath = wirePath
                bestDate = modified
                bestSessionId = sessionId
            }

            guard let path = bestPath, let sessionId = bestSessionId else { continue }
            let freshnessLimit: TimeInterval = processStart != nil ? -300 : -30
            if bestDate.timeIntervalSinceNow < freshnessLimit { continue }

            let (_, messages) = readRecentFromKimiTranscript(path: path)
            guard !seenSessionIds.contains(sessionId) else { continue }
            seenSessionIds.insert(sessionId)

            results.append(DiscoveredSession(
                sessionId: sessionId,
                cwd: cwd,
                tty: nil,
                model: nil,
                pid: pid,
                modifiedAt: bestDate,
                recentMessages: messages,
                source: "kimi",
                adeckSurfaceId: hosted.surfaceId
            ))
        }

        return results
    }

    private nonisolated static func readRecentFromKimiTranscript(path: String) -> (String?, [ChatMessage]) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return (nil, []) }
        defer { handle.closeFile() }

        let fileSize = handle.seekToEndOfFile()
        let readSize: UInt64 = min(fileSize, 262_144)
        handle.seek(toFileOffset: fileSize - readSize)
        let data = handle.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return (nil, []) }

        var messages: [ChatMessage] = []
        var previousUserText: String?
        var previousAssistantText: String = ""

        for line in text.components(separatedBy: "\n") where !line.isEmpty {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let message = json["message"] as? [String: Any],
                  let type = message["type"] as? String
            else { continue }

            switch type {
            case "TurnBegin":
                if let userText = previousUserText, !userText.isEmpty {
                    messages.append(ChatMessage(isUser: true, text: userText))
                    if !previousAssistantText.isEmpty {
                        messages.append(ChatMessage(isUser: false, text: previousAssistantText))
                    }
                }
                previousUserText = nil
                previousAssistantText = ""
                if let payload = message["payload"] as? [String: Any],
                   let userInput = payload["user_input"] as? [[String: Any]] {
                    let texts = userInput.compactMap { part -> String? in
                        guard part["type"] as? String == "text" else { return nil }
                        return part["text"] as? String
                    }
                    previousUserText = texts.joined()
                }
            case "ContentPart":
                if let payload = message["payload"] as? [String: Any],
                   payload["type"] as? String == "text",
                   let textContent = payload["text"] as? String {
                    previousAssistantText += textContent
                }
            case "TurnEnd":
                if let userText = previousUserText, !userText.isEmpty {
                    messages.append(ChatMessage(isUser: true, text: userText))
                    if !previousAssistantText.isEmpty {
                        messages.append(ChatMessage(isUser: false, text: previousAssistantText))
                    }
                }
                previousUserText = nil
                previousAssistantText = ""
            default:
                break
            }
        }

        // flush final turn
        if let userText = previousUserText, !userText.isEmpty {
            messages.append(ChatMessage(isUser: true, text: userText))
            if !previousAssistantText.isEmpty {
                messages.append(ChatMessage(isUser: false, text: previousAssistantText))
            }
        }

        return (nil, Array(messages.suffix(SessionSnapshot.conversationMessageLimit)))
    }

    private nonisolated static func findCopilotPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [],
            argSubstrings: [
                "/@github/copilot/npm-loader.js",
                "/opt/homebrew/bin/copilot",
            ],
            candidatePids: candidatePids
        )
    }

    private nonisolated static func findClinePids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        // Cline is a VSCode extension — it has no standalone CLI process.
        // Do NOT monitor VSCode main process as that causes crashes.
        // Session discovery still works via file-based scanning (taskHistory.json).
        return []
    }

    private nonisolated static func findOpenCodePids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        findPids(
            matchingPathSubstrings: [
                "/opencode.app/contents/macos/opencode",
                "/opencode.app/contents/macos/opencode-cli",
                "/.opencode/bin/opencode",
            ],
            candidatePids: candidatePids
        )
    }

    private struct ProcessWorkingDirectory {
        let processCwd: String
        let sessionCwd: String
        let surfaceId: String?
    }

    /// Process cwd plus the Adeck pane's live directory when the process
    /// carries `ADECK_SURFACE_ID`. Discovery uses `sessionCwd` for project
    /// lookup and cards; worktree skips must use `processCwd`.
    private nonisolated static func processWorkingDirectory(for pid: pid_t) -> ProcessWorkingDirectory? {
        guard let processCwd = getCwd(for: pid), !processCwd.isEmpty else { return nil }
        let surfaceId = adeckSurfaceId(for: pid)
        let terminalCwd = surfaceId.flatMap { TerminalWorkingDirectoryStore.directory(forSurfaceId: $0) }
        let sessionCwd = (terminalCwd?.isEmpty == false) ? terminalCwd! : processCwd
        return ProcessWorkingDirectory(processCwd: processCwd, sessionCwd: sessionCwd, surfaceId: surfaceId)
    }

    private nonisolated static func hostedProcessContext(for pid: pid_t) -> ProcessWorkingDirectory? {
        guard ownership(ofProcess: pid) == .hostedByThisApp else { return nil }
        let hosted = processWorkingDirectory(for: pid)
        guard hosted?.surfaceId != nil else { return nil }
        return hosted
    }

    private nonisolated static func adeckSurfaceId(for pid: pid_t) -> String? {
        guard let env = getProcessEnvironment(pid) else { return nil }
        let prefix = "ADECK_SURFACE_ID="
        guard let entry = env.first(where: { $0.hasPrefix(prefix) && $0.count > prefix.count }) else {
            return nil
        }
        let value = String(entry.dropFirst(prefix.count))
        return value.isEmpty ? nil : value
    }

    /// Get the current working directory of a process using proc_pidinfo
    private nonisolated static func getCwd(for pid: pid_t) -> String? {
        var pathInfo = proc_vnodepathinfo()
        let size = MemoryLayout<proc_vnodepathinfo>.size
        let ret = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &pathInfo, Int32(size))
        guard ret > 0 else { return nil }
        return withUnsafePointer(to: pathInfo.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
    }

    /// Get the start time of a process using proc_pidinfo
    private nonisolated static func getProcessStartTime(_ pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let ret = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard ret > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec))
    }

    private nonisolated static func isSubagentWorktree(_ cwd: String) -> Bool {
        cwd.contains("/.claude/worktrees/agent-") || cwd.contains("/.git/worktrees/agent-")
    }

    private nonisolated static func findMostRecentJSONLFile(
        in directory: String,
        after processStart: Date?,
        fm: FileManager
    ) -> (path: String, modified: Date)? {
        guard let files = try? fm.contentsOfDirectory(atPath: directory) else { return nil }

        var bestPath: String?
        var bestDate = Date.distantPast
        for file in files where file.hasSuffix(".jsonl") {
            let fullPath = "\(directory)/\(file)"
            guard let attrs = try? fm.attributesOfItem(atPath: fullPath),
                  let modified = attrs[.modificationDate] as? Date,
                  modified > bestDate else { continue }
            if let start = processStart, modified < start.addingTimeInterval(-10) {
                continue
            }
            bestPath = fullPath
            bestDate = modified
        }

        guard let bestPath else { return nil }
        return (bestPath, bestDate)
    }

    private nonisolated static func findFlatStoreSessions(
        pids: [pid_t],
        basePath: String,
        source: String,
        projectEncoder: (String) -> String,
        transcriptReader: (String) -> (String?, [ChatMessage])
    ) -> [DiscoveredSession] {
        guard !pids.isEmpty else { return [] }

        let fm = FileManager.default
        guard fm.fileExists(atPath: basePath) else { return [] }

        var results: [DiscoveredSession] = []
        var seenSessionIds: Set<String> = []

        for pid in pids {
            guard let hosted = hostedProcessContext(for: pid),
                  !isSubagentWorktree(hosted.processCwd) else { continue }
            let cwd = hosted.sessionCwd
            let processStart = getProcessStartTime(pid)
            let projectPath = "\(basePath)/\(projectEncoder(cwd))"
            guard let best = findMostRecentJSONLFile(in: projectPath, after: processStart, fm: fm) else { continue }
            if best.modified.timeIntervalSinceNow < -300 { continue }

            let sessionId = ((best.path as NSString).lastPathComponent as NSString).deletingPathExtension
            guard !sessionId.isEmpty, !seenSessionIds.contains(sessionId) else { continue }
            seenSessionIds.insert(sessionId)

            let (model, messages) = transcriptReader(best.path)
            results.append(DiscoveredSession(
                sessionId: sessionId,
                cwd: cwd,
                tty: nil,
                model: model,
                pid: pid,
                modifiedAt: best.modified,
                recentMessages: messages,
                source: source,
                adeckSurfaceId: hosted.surfaceId
            ))
        }

        return results
    }

    private nonisolated static func findActiveGeminiSessions(candidatePids: [pid_t]? = nil) -> [DiscoveredSession] {
        let geminiPids = findGeminiPids(candidatePids: candidatePids)
        guard !geminiPids.isEmpty else { return [] }

        var results: [DiscoveredSession] = []
        var seenSessionIds: Set<String> = []

        for pid in geminiPids {
            guard let hosted = hostedProcessContext(for: pid),
                  !isSubagentWorktree(hosted.processCwd) else { continue }
            let cwd = hosted.sessionCwd
            let processStart = getProcessStartTime(pid)
            let afterSecs = processStart.map { $0.timeIntervalSince1970 - 10 }
            guard let best = AdeckDaemonStoreClient.sessionsCatalog(
                provider: "gemini",
                cwd: cwd,
                limit: 1,
                afterEpochSecs: afterSecs
            )?.first else { continue }

            let modified = Date(timeIntervalSince1970: best.lastModifiedSecs)
            let geminiFreshnessLimit: TimeInterval = processStart != nil ? -300 : -30
            if modified.timeIntervalSinceNow < geminiFreshnessLimit { continue }

            let (sessionId, model, messages) = readRecentFromGeminiTranscript(path: best.transcriptPath)
            guard !sessionId.isEmpty, !seenSessionIds.contains(sessionId) else { continue }
            seenSessionIds.insert(sessionId)

            results.append(DiscoveredSession(
                sessionId: sessionId,
                cwd: cwd,
                tty: nil,
                model: model,
                pid: pid,
                modifiedAt: modified,
                recentMessages: messages,
                source: "gemini",
                adeckSurfaceId: hosted.surfaceId
            ))
        }

        return results
    }

    private nonisolated static func readGeminiProjectsMap(path: String) -> [String: String] {
        guard let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let projects = json["projects"] as? [String: String] else {
            return [:]
        }
        return projects
    }

    private nonisolated static func findGeminiProjectDirectory(
        for cwd: String,
        tmpBase: String,
        projects: [String: String],
        fm: FileManager
    ) -> String? {
        if let mapped = projects[cwd], fm.fileExists(atPath: "\(tmpBase)/\(mapped)") {
            return mapped
        }

        guard let dirs = try? fm.contentsOfDirectory(atPath: tmpBase) else { return nil }
        for dir in dirs {
            let projectRootPath = "\(tmpBase)/\(dir)/.project_root"
            guard let data = fm.contents(atPath: projectRootPath),
                  let root = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  root == cwd else { continue }
            return dir
        }
        return nil
    }

    private nonisolated static func findMostRecentGeminiSession(
        in directory: String,
        after processStart: Date?,
        fm: FileManager
    ) -> (path: String, modified: Date)? {
        guard let files = try? fm.contentsOfDirectory(atPath: directory) else { return nil }

        var bestPath: String?
        var bestDate = Date.distantPast
        for file in files where file.hasPrefix("session-") && file.hasSuffix(".json") {
            let fullPath = "\(directory)/\(file)"
            guard let attrs = try? fm.attributesOfItem(atPath: fullPath),
                  let modified = attrs[.modificationDate] as? Date,
                  modified > bestDate else { continue }
            if let start = processStart, modified < start.addingTimeInterval(-10) {
                continue
            }
            bestPath = fullPath
            bestDate = modified
        }

        guard let bestPath else { return nil }
        return (bestPath, bestDate)
    }

    private nonisolated static func readRecentFromGeminiTranscript(path: String) -> (String, String?, [ChatMessage]) {
        guard let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (((path as NSString).lastPathComponent as NSString).deletingPathExtension, nil, [])
        }

        let sessionId = (json["sessionId"] as? String)
            ?? (((path as NSString).lastPathComponent as NSString).deletingPathExtension)
        let model = json["model"] as? String
        let messages = (json["messages"] as? [[String: Any]]) ?? []

        var combined: [(Int, ChatMessage)] = []
        for (index, message) in messages.enumerated() {
            let type = (message["type"] as? String)?.lowercased() ?? ""
            let text = extractTextContent(from: message["content"])
                ?? (message["content"] as? String)
            guard let text, !text.isEmpty else { continue }

            if type == "user" {
                combined.append((index, ChatMessage(isUser: true, text: text)))
            } else {
                combined.append((index, ChatMessage(isUser: false, text: text)))
            }
        }

        combined.sort { $0.0 < $1.0 }
        return (sessionId, model, Array(combined.suffix(SessionSnapshot.conversationMessageLimit).map { $0.1 }))
    }

    private nonisolated static func findActiveQoderSessions(candidatePids: [pid_t]? = nil) -> [DiscoveredSession] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return findFlatStoreSessions(
            pids: findQoderPids(candidatePids: candidatePids),
            basePath: "\(home)/.qoder/projects",
            source: "qoder",
            projectEncoder: { $0.claudeProjectDirEncoded() },
            transcriptReader: { readRecentFromTranscript(path: $0) }
        )
    }

    private nonisolated static func findActiveCodeBuddySessions(candidatePids: [pid_t]? = nil) -> [DiscoveredSession] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return findFlatStoreSessions(
            pids: findCodeBuddyPids(candidatePids: candidatePids),
            basePath: "\(home)/.codebuddy/projects",
            source: "codebuddy",
            projectEncoder: { $0.appProjectDirEncoded() },
            transcriptReader: { readRecentFromCodeBuddyTranscript(path: $0) }
        )
    }

    private nonisolated static func findActiveFactorySessions(candidatePids: [pid_t]? = nil) -> [DiscoveredSession] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return findFlatStoreSessions(
            pids: findFactoryPids(candidatePids: candidatePids),
            basePath: "\(home)/.factory/sessions",
            source: "droid",
            projectEncoder: { $0.claudeProjectDirEncoded() },
            transcriptReader: { readRecentFromFactoryTranscript(path: $0) }
        )
    }

    /// Cursor hooks provide exact session, transcript, process, and surface ownership.
    /// A process CWD can host multiple concurrent Cursor sessions, so guessing the
    /// newest transcript per PID can misbind another terminal's session onto a sibling
    /// tab and trigger child-folding deletion/recreation loops. Fail closed until an
    /// exact hook arrives.
    private nonisolated static func findActiveCursorSessions(candidatePids: [pid_t]? = nil) -> [DiscoveredSession] {
        _ = candidatePids
        return []
    }

    private nonisolated static func findActiveCopilotSessions(candidatePids: [pid_t]? = nil) -> [DiscoveredSession] {
        let copilotPids = findCopilotPids(candidatePids: candidatePids)
        guard !copilotPids.isEmpty else { return [] }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fm = FileManager.default
        let sessionsBase = "\(home)/.copilot/session-state"
        guard fm.fileExists(atPath: sessionsBase) else { return [] }

        var results: [DiscoveredSession] = []
        var seenSessionIds: Set<String> = []

        for pid in copilotPids {
            guard let hosted = hostedProcessContext(for: pid),
                  !isSubagentWorktree(hosted.processCwd) else { continue }
            let cwd = hosted.sessionCwd
            let processStart = getProcessStartTime(pid)
            guard let best = findRecentCopilotSession(base: sessionsBase, cwd: cwd, after: processStart, fm: fm) else {
                continue
            }
            if best.modified.timeIntervalSinceNow < -300 { continue }

            let sessionDir = (best.path as NSString).deletingLastPathComponent
            let sessionId = (sessionDir as NSString).lastPathComponent
            guard !sessionId.isEmpty, !seenSessionIds.contains(sessionId) else { continue }
            seenSessionIds.insert(sessionId)

            let (model, messages) = readRecentFromCopilotTranscript(path: best.path)
            results.append(DiscoveredSession(
                sessionId: sessionId,
                cwd: cwd,
                tty: nil,
                model: model,
                pid: pid,
                modifiedAt: best.modified,
                recentMessages: messages,
                source: "copilot",
                adeckSurfaceId: hosted.surfaceId
            ))
        }

        return results
    }

    // MARK: - Cline (VSCode extension saoudrizwan.claude-dev)

    private nonisolated static func clineStorageRoot() -> String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.path ?? ""
        return "\(appSupport)/Code/User/globalStorage/saoudrizwan.claude-dev"
    }

    private nonisolated static func findActiveClineSessions(candidatePids: [pid_t]? = nil) -> [DiscoveredSession] {
        let clineRoot = clineStorageRoot()
        let fm = FileManager.default
        let historyPath = "\(clineRoot)/state/taskHistory.json"
        guard fm.fileExists(atPath: historyPath),
              let data = try? Data(contentsOf: URL(fileURLWithPath: historyPath)),
              let history = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              !history.isEmpty
        else { return [] }

        // Sort by ts descending, take the most recent task
        let sorted = history.sorted {
            ($0["ts"] as? Double ?? 0) > ($1["ts"] as? Double ?? 0)
        }
        guard let latest = sorted.first,
              let taskId = latest["id"] as? String
        else { return [] }

        // Use the conversation file's mtime for freshness — more accurate than taskHistory ts.
        let conversationPath = "\(clineRoot)/tasks/\(taskId)/api_conversation_history.json"
        let fileDate: Date
        if let attrs = try? fm.attributesOfItem(atPath: conversationPath),
           let mtime = attrs[.modificationDate] as? Date {
            fileDate = mtime
        } else if let taskTs = latest["ts"] as? Double {
            fileDate = Date(timeIntervalSince1970: taskTs / 1000.0)
        } else {
            return []
        }

        // Cline has no process monitor — allow 10 min staleness
        let freshnessLimit: TimeInterval = -600
        guard fileDate.timeIntervalSinceNow > freshnessLimit else { return [] }

        let (model, messages) = readRecentFromClineHistory(
            path: conversationPath,
            modelFromHistory: latest["modelId"] as? String
        )

        let cwd = latest["cwdOnTaskInitialization"] as? String ?? ""
        // No PID for Cline — it's a VSCode extension, not a CLI process
        let pid: pid_t? = nil

        return [DiscoveredSession(
            sessionId: taskId,
            cwd: cwd,
            tty: nil,
            model: model,
            pid: pid,
            modifiedAt: fileDate,
            recentMessages: messages,
            source: "cline"
        )]
    }

    private nonisolated static func readRecentFromClineHistory(
        path: String,
        modelFromHistory: String?
    ) -> (String?, [ChatMessage]) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return (modelFromHistory, []) }

        var messages: [ChatMessage] = []

        for entry in entries {
            guard let role = entry["role"] as? String,
                  let textContent = extractTextContent(from: entry["content"])
            else { continue }

            if role == "user" {
                messages.append(ChatMessage(isUser: true, text: textContent))
            } else if role == "assistant" {
                messages.append(ChatMessage(isUser: false, text: textContent))
            }
        }

        return (modelFromHistory, Array(messages.suffix(SessionSnapshot.conversationMessageLimit)))
    }

    private nonisolated static func findRecentCopilotSession(
        base: String,
        cwd: String,
        after processStart: Date?,
        fm: FileManager
    ) -> (path: String, modified: Date)? {
        guard let dirs = try? fm.contentsOfDirectory(atPath: base) else { return nil }

        let candidates = dirs.compactMap { dir -> (path: String, modified: Date)? in
            let fullPath = "\(base)/\(dir)/events.jsonl"
            guard let attrs = try? fm.attributesOfItem(atPath: fullPath),
                  let modified = attrs[.modificationDate] as? Date else { return nil }
            return (fullPath, modified)
        }.sorted { $0.modified > $1.modified }

        for candidate in candidates.prefix(50) {
            if let start = processStart, candidate.modified < start.addingTimeInterval(-10) {
                continue
            }
            if copilotSessionMatchesCwd(path: candidate.path, cwd: cwd) {
                return candidate
            }
        }
        return nil
    }

    private nonisolated static func copilotSessionMatchesCwd(path: String, cwd: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { handle.closeFile() }

        let data = handle.readData(ofLength: 32768)
        guard let text = String(data: data, encoding: .utf8) else { return false }

        for line in text.components(separatedBy: "\n") where !line.isEmpty {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = json["type"] as? String,
                  let payload = json["data"] as? [String: Any] else { continue }

            if type == "session.start",
               let context = payload["context"] as? [String: Any],
               let sessionCwd = context["cwd"] as? String, sessionCwd == cwd {
                return true
            }

            if type == "hook.start",
               let input = payload["input"] as? [String: Any],
               let sessionCwd = input["cwd"] as? String, sessionCwd == cwd {
                return true
            }
        }
        return false
    }

    private nonisolated static func findActiveOpenCodeSessions(candidatePids: [pid_t]? = nil) -> [DiscoveredSession] {
        let openCodePids = findOpenCodePids(candidatePids: candidatePids)
        guard !openCodePids.isEmpty else { return [] }

        var results: [DiscoveredSession] = []
        var seenSessionIds: Set<String> = []

        for pid in openCodePids {
            guard let hosted = hostedProcessContext(for: pid),
                  !isSubagentWorktree(hosted.processCwd) else { continue }
            let cwd = hosted.sessionCwd
            let processStart = getProcessStartTime(pid)
            let afterMs = processStart.map { Int64($0.timeIntervalSince1970 * 1000) }
            guard let lookup = AdeckDaemonStoreClient.openCodeActiveLookup(
                cwd: cwd,
                afterEpochMs: afterMs,
                messageLimit: SessionSnapshot.conversationMessageLimit
            ) else { continue }
            guard !seenSessionIds.contains(lookup.sessionId) else { continue }
            seenSessionIds.insert(lookup.sessionId)

            let messages = lookup.recentMessages.map { ChatMessage(isUser: $0.isUser, text: $0.text) }
            results.append(DiscoveredSession(
                sessionId: lookup.sessionId,
                cwd: cwd,
                tty: nil,
                model: lookup.model,
                pid: pid,
                modifiedAt: Date(timeIntervalSince1970: lookup.modifiedAtSecs),
                recentMessages: messages,
                source: "opencode",
                adeckSurfaceId: hosted.surfaceId
            ))
        }

        return results
    }

    // MARK: - Codex Session Discovery

    /// Find running interactive Codex CLI/app processes.
    /// Matches standalone/Homebrew/Codex.app native binaries as well as node
    /// wrappers while excluding background `codex app-server` daemon processes.
    private nonisolated static func findCodexPids(candidatePids: [pid_t]? = nil) -> [pid_t] {
        var codexPids: [pid_t] = []

        for pid in candidatePids ?? allProcessIds() {
            guard let path = executablePath(for: pid) else { continue }
            let pathLower = path.lowercased()
            guard pathLower.hasSuffix("/codex") || pathLower.hasSuffix("/node") else { continue }
            let args = getProcessArgs(pid)
            if CLIProcessResolver.isCodexCLIProcess(executablePath: path, arguments: args) {
                codexPids.append(pid)
            }
        }
        return codexPids
    }

    nonisolated static func processArguments(for pid: pid_t) -> [String]? {
        getProcessArgs(pid)
    }

    /// Get command-line arguments for a process via sysctl KERN_PROCARGS2.
    private nonisolated static func getProcessArgs(_ pid: pid_t) -> [String]? {
        let compute: () -> [String]? = {
            var mib = [CTL_KERN, KERN_PROCARGS2, pid]
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
            var buffer = [UInt8](repeating: 0, count: size)
            guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }

            // First 4 bytes = argc (as int32)
            guard size > MemoryLayout<Int32>.size else { return nil }
            let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
            guard argc > 0, argc < 256 else { return nil }

            // Skip past argc + executable path + padding nulls to reach argv
            var offset = MemoryLayout<Int32>.size
            // Skip executable path
            while offset < size && buffer[offset] != 0 { offset += 1 }
            // Skip null padding
            while offset < size && buffer[offset] == 0 { offset += 1 }

            // Parse null-terminated argv strings
            var args: [String] = []
            var argStart = offset
            for _ in 0..<argc {
                while offset < size && buffer[offset] != 0 { offset += 1 }
                if offset > argStart {
                    args.append(String(bytes: buffer[argStart..<offset], encoding: .utf8) ?? "")
                }
                offset += 1
                argStart = offset
            }
            return args
        }
        if let cache = DiscoveryProcessCache.current {
            return cache.processArgs(for: pid, compute: compute)
        }
        return compute()
    }

    /// Returns true only for processes launched from this Adeck instance's
    /// terminal surfaces. A TERM_PROGRAM value of "adeck" is intentionally
    /// ignored, and process ancestry must pass through this app so concurrent
    /// Debug and Release instances cannot adopt each other's CLI processes.
    private nonisolated static func isAdeckHostedProcess(_ pid: pid_t) -> Bool {
        ownership(ofProcess: pid) == .hostedByThisApp && adeckSurfaceId(for: pid) != nil
    }

    private nonisolated static func getProcessEnvironment(_ pid: pid_t) -> [String]? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }

        guard size > MemoryLayout<Int32>.size else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        guard argc >= 0, argc < 256 else { return nil }

        var offset = MemoryLayout<Int32>.size
        while offset < size && buffer[offset] != 0 { offset += 1 }
        while offset < size && buffer[offset] == 0 { offset += 1 }

        for _ in 0..<argc {
            while offset < size && buffer[offset] != 0 { offset += 1 }
            offset += 1
        }
        while offset < size && buffer[offset] == 0 { offset += 1 }

        var env: [String] = []
        var start = offset
        while offset < size {
            if buffer[offset] == 0 {
                if offset > start,
                   let value = String(bytes: buffer[start..<offset], encoding: .utf8),
                   !value.isEmpty {
                    env.append(value)
                }
                start = offset + 1
            }
            offset += 1
        }
        return env
    }

    /// Find active Codex sessions by matching running processes to session files
    private nonisolated static func findActiveCodexSessions(candidatePids: [pid_t]? = nil) -> [DiscoveredSession] {
        let codexPids = findCodexPids(candidatePids: candidatePids)
        guard !codexPids.isEmpty else { return [] }

        let fm = FileManager.default
        let sessionsBase = "\(ConfigInstaller.codexHome())/sessions"
        guard fm.fileExists(atPath: sessionsBase) else { return [] }

        var results: [DiscoveredSession] = []
        var seenSessionIds: Set<String> = []

        for pid in codexPids {
            guard let hosted = hostedProcessContext(for: pid),
                  !isSubagentWorktree(hosted.processCwd) else {
                continue
            }
            let cwd = hosted.sessionCwd
            let candidateCwds = hosted.processCwd == cwd ? [cwd] : [cwd, hosted.processCwd]
            let processStart = getProcessStartTime(pid)

            // Codex stores sessions in date-based dirs: ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl
            // Scan recent directories for matching session files.
            guard let bestFile = findRecentCodexSession(
                base: sessionsBase,
                cwds: candidateCwds,
                after: processStart,
                excludingSessionIds: seenSessionIds,
                skipSubagents: true,
                fm: fm
            ) else {
                continue
            }

            // Extract session ID from filename: rollout-{date}-{uuid}.jsonl
            let fileName = (bestFile as NSString).lastPathComponent
            let sessionId = extractCodexSessionId(from: fileName)
            guard !sessionId.isEmpty, !seenSessionIds.contains(sessionId) else { continue }
            seenSessionIds.insert(sessionId)

            let modifiedAt = (try? fm.attributesOfItem(atPath: bestFile))?[.modificationDate] as? Date ?? Date()

            // When processStart is unknown, require very recent writes to avoid
            // adopting an unrelated historical rollout. When processStart is
            // known, findRecentCodexSession already verified modified >= start - 10s
            // for this live Adeck-hosted process.
            if processStart == nil && modifiedAt.timeIntervalSinceNow < -30 { continue }

            let (model, messages) = readRecentFromCodexTranscript(path: bestFile)
            let subagentMetadata = codexSubagentMetadata(inTranscriptPath: bestFile)

            results.append(DiscoveredSession(
                sessionId: sessionId,
                cwd: cwd,
                tty: nil,
                model: model,
                pid: pid,
                modifiedAt: modifiedAt,
                recentMessages: messages,
                source: "codex",
                transcriptPath: bestFile,
                parentSessionId: subagentMetadata?.parentThreadId,
                subagentStatus: codexThreadSpawnStatus(childThreadId: sessionId),
                agentType: subagentMetadata?.agentType,
                agentNickname: subagentMetadata?.agentNickname,
                adeckSurfaceId: hosted.surfaceId
            ))
        }
        return results
    }

    nonisolated static func codexSubagentMetadata(inTranscriptPath path: String) -> CodexSubagentMetadata? {
        guard let firstLine = readFirstLine(path: path),
              let data = firstLine.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = json["payload"] as? [String: Any],
              let source = payload["source"] as? [String: Any],
              let subagent = source["subagent"] as? [String: Any],
              !subagent.isEmpty else {
            return nil
        }

        let parent = firstStringRecursively(in: subagent, key: "parent_thread_id")
        guard let parent, !parent.isEmpty else { return nil }

        let agentType = firstStringRecursively(in: subagent, key: "agent_role")
            ?? subagent.keys.sorted().first
        let nickname = firstStringRecursively(in: subagent, key: "agent_nickname")
        return CodexSubagentMetadata(
            parentThreadId: parent,
            agentType: agentType,
            agentNickname: nickname
        )
    }

    nonisolated static func codexSubagentMetadata(
        threadId: String,
        transcriptPath: String?,
        statePath overrideStatePath: String? = nil
    ) -> CodexSubagentMetadata? {
        if let transcriptPath,
           let metadata = codexSubagentMetadata(inTranscriptPath: transcriptPath) {
            return metadata
        }

        guard let meta = AdeckDaemonStoreClient.codexSubagentMetadata(
            threadId: threadId,
            statePath: overrideStatePath
        ) else {
            return nil
        }
        return CodexSubagentMetadata(
            parentThreadId: meta.parentThreadId,
            agentType: meta.agentRole,
            agentNickname: meta.agentNickname
        )
    }

    private nonisolated static func readFirstLine(path: String, maxBytes: Int = 2_000_000) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { handle.closeFile() }

        var data = Data()
        while data.count < maxBytes {
            let chunk = handle.readData(ofLength: 64 * 1024)
            if chunk.isEmpty { break }
            if let newline = chunk.firstIndex(of: UInt8(ascii: "\n")) {
                data.append(chunk[..<newline])
                break
            }
            data.append(chunk)
        }
        guard !data.isEmpty else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private nonisolated static func firstStringRecursively(in value: Any, key: String) -> String? {
        if let dict = value as? [String: Any] {
            if let string = dict[key] as? String,
               !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return string
            }
            for child in dict.values {
                if let found = firstStringRecursively(in: child, key: key) {
                    return found
                }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let found = firstStringRecursively(in: child, key: key) {
                    return found
                }
            }
        }
        return nil
    }

    private nonisolated static func codexThreadSpawnStatus(childThreadId: String) -> String? {
        AdeckDaemonStoreClient.codexThreadSpawnStatus(childThreadId: childThreadId)
    }

    /// Find the most recently modified Codex session file matching any candidate CWD.
    /// Scans back up to 7 days to cover long-running and resumed sessions across day boundaries.
    private nonisolated static func findRecentCodexSession(
        base: String,
        cwds: [String],
        after: Date?,
        excludingSessionIds: Set<String> = [],
        skipSubagents: Bool = false,
        fm: FileManager
    ) -> String? {
        let cal = Calendar.current
        let now = Date()
        var dirs: [String] = []
        for daysBack in 0..<7 {
            guard let date = cal.date(byAdding: .day, value: -daysBack, to: now) else { continue }
            let y = String(format: "%04d", cal.component(.year, from: date))
            let m = String(format: "%02d", cal.component(.month, from: date))
            let d = String(format: "%02d", cal.component(.day, from: date))
            let dir = "\(base)/\(y)/\(m)/\(d)"
            if fm.fileExists(atPath: dir) {
                dirs.append(dir)
            }
        }
        guard !dirs.isEmpty else { return nil }
        return scanCodexDir(
            dirs: dirs,
            cwds: cwds,
            after: after,
            excludingSessionIds: excludingSessionIds,
            skipSubagents: skipSubagents,
            fm: fm
        )
    }

    private nonisolated static func scanCodexDir(
        dirs: [String],
        cwds: [String],
        after: Date?,
        excludingSessionIds: Set<String> = [],
        skipSubagents: Bool = false,
        fm: FileManager
    ) -> String? {
        let normalizedTargets = Set(cwds.flatMap { normalizedPathVariants($0) })
        guard !normalizedTargets.isEmpty else { return nil }

        let cutoff = after?.addingTimeInterval(-10)
        var candidates: [(path: String, modified: Date)] = []

        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for file in files where file.hasSuffix(".jsonl") {
                if !excludingSessionIds.isEmpty {
                    let sessionId = extractCodexSessionId(from: file)
                    if excludingSessionIds.contains(sessionId) { continue }
                }
                let fullPath = "\(dir)/\(file)"
                guard let attrs = try? fm.attributesOfItem(atPath: fullPath),
                      let modified = attrs[.modificationDate] as? Date else { continue }
                if let cutoff, modified < cutoff { continue }
                candidates.append((path: fullPath, modified: modified))
            }
        }

        // Prefer the most recently modified rollout so resumed sessions win over
        // newer-named but older-modified files.
        candidates.sort { $0.modified > $1.modified }

        for candidate in candidates.prefix(40) {
            if codexSessionMatchesCwd(path: candidate.path, normalizedTargets: normalizedTargets) {
                if skipSubagents && codexSubagentMetadata(inTranscriptPath: candidate.path) != nil {
                    continue
                }
                return candidate.path
            }
        }
        return nil
    }

    /// Check if a Codex session file's CWD matches any normalized target CWD.
    /// Uses `readFirstLine` because Codex v0.174+ `session_meta` lines regularly
    /// exceed 20 KB due to embedded instructions and metadata.
    private nonisolated static func codexSessionMatchesCwd(
        path: String,
        normalizedTargets: Set<String>
    ) -> Bool {
        guard let firstLine = readFirstLine(path: path),
              let lineData = firstLine.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            return false
        }
        let payload = json["payload"] as? [String: Any]
        guard let sessionCwd = (payload?["cwd"] as? String) ?? (json["cwd"] as? String),
              !sessionCwd.isEmpty else {
            return false
        }
        return !normalizedTargets.isDisjoint(with: normalizedPathVariants(sessionCwd))
    }

    private nonisolated static func normalizedPathVariants(_ path: String) -> [String] {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let standardized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        let resolved = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL.path
        return resolved == standardized ? [standardized] : [standardized, resolved]
    }

    /// Extract session ID from Codex filename: rollout-2026-04-04T20-54-48-{uuid}.jsonl
    private nonisolated static func extractCodexSessionId(from filename: String) -> String {
        // Format: rollout-YYYY-MM-DDThh-mm-ss-{uuid}.jsonl
        let name = filename.replacingOccurrences(of: ".jsonl", with: "")
        // The UUID is the last 36 chars (8-4-4-4-12)
        // Pattern: after the datetime portion, everything from the 4th dash group onwards is the UUID
        let parts = name.split(separator: "-")
        // rollout-YYYY-MM-DDThh-mm-ss-{8}-{4}-{4}-{4}-{12}
        // That's: [rollout, YYYY, MM, DDThh, mm, ss, uuid1, uuid2, uuid3, uuid4, uuid5]
        if parts.count >= 11 {
            return parts.suffix(5).joined(separator: "-")
        }
        return name
    }

    nonisolated static func extractTextContent(from rawContent: Any?) -> String? {
        if let text = rawContent as? String, !text.isEmpty {
            return text
        }
        if let items = rawContent as? [[String: Any]] {
            for item in items {
                // Skip internal reasoning/thinking blocks so they never leak into
                // visible assistant message previews or remote snapshots.
                if let itemType = (item["type"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased(),
                   itemType == "thinking" || itemType == "reasoning" || itemType == "thought" {
                    continue
                }
                if let text = item["text"] as? String, !text.isEmpty {
                    return text
                }
                if let output = item["output"] as? [String: Any],
                   let text = output["text"] as? String, !text.isEmpty {
                    return text
                }
            }
        }
        return nil
    }

    private nonisolated static func readRecentFromCursorTranscript(path: String) -> (String?, [ChatMessage]) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return (nil, []) }
        defer { handle.closeFile() }

        let fileSize = handle.seekToEndOfFile()
        let readSize: UInt64 = min(fileSize, 65536)
        handle.seek(toFileOffset: fileSize - readSize)
        let data = handle.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return (nil, []) }

        var messages: [ChatMessage] = []

        for line in text.components(separatedBy: "\n") where !line.isEmpty {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let role = json["role"] as? String,
                  let message = json["message"] as? [String: Any],
                  let textContent = extractTextContent(from: message["content"])
            else { continue }

            if role == "user" {
                guard !JSONLTailer.isInternalUserText(textContent) else { continue }
                let cleaned = JSONLTailer.stripPromptWrappers(textContent)
                guard !cleaned.isEmpty, !JSONLTailer.isInternalUserText(cleaned) else { continue }
                messages.append(ChatMessage(isUser: true, text: cleaned))
            } else if role == "assistant" {
                messages.append(ChatMessage(isUser: false, text: textContent))
            }
        }

        return (nil, Array(messages.suffix(SessionSnapshot.conversationMessageLimit)))
    }

    private nonisolated static func readRecentFromCodeBuddyTranscript(path: String) -> (String?, [ChatMessage]) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return (nil, []) }
        defer { handle.closeFile() }

        let fileSize = handle.seekToEndOfFile()
        let readSize: UInt64 = min(fileSize, 65536)
        handle.seek(toFileOffset: fileSize - readSize)
        let data = handle.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return (nil, []) }

        var model: String?
        var messages: [ChatMessage] = []

        for line in text.components(separatedBy: "\n") where !line.isEmpty {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  json["type"] as? String == "message",
                  let role = json["role"] as? String,
                  let textContent = extractTextContent(from: json["content"])
            else { continue }

            if model == nil,
               let providerData = json["providerData"] as? [String: Any],
               let messageModel = providerData["model"] as? String, !messageModel.isEmpty {
                model = messageModel
            }

            if role == "user" {
                messages.append(ChatMessage(isUser: true, text: textContent))
            } else if role == "assistant" {
                messages.append(ChatMessage(isUser: false, text: textContent))
            }
        }

        return (model, Array(messages.suffix(SessionSnapshot.conversationMessageLimit)))
    }

    private nonisolated static func readRecentFromFactoryTranscript(path: String) -> (String?, [ChatMessage]) {
        let sidecarPath = path.replacingOccurrences(of: ".jsonl", with: ".settings.json")
        var model: String?
        if let data = FileManager.default.contents(atPath: sidecarPath),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let foundModel = json["model"] as? String, !foundModel.isEmpty {
            model = foundModel
        }
        let (_, messages) = readRecentFromTranscript(path: path)
        return (model, messages)
    }

    private nonisolated static func readRecentFromCopilotTranscript(path: String) -> (String?, [ChatMessage]) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return (nil, []) }
        defer { handle.closeFile() }

        let fileSize = handle.seekToEndOfFile()
        let readSize: UInt64 = min(fileSize, 65536)
        handle.seek(toFileOffset: fileSize - readSize)
        let data = handle.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return (nil, []) }

        var model: String?
        var messages: [ChatMessage] = []

        for line in text.components(separatedBy: "\n") where !line.isEmpty {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = json["type"] as? String,
                  let payload = json["data"] as? [String: Any]
            else { continue }

            if model == nil {
                if let currentModel = payload["currentModel"] as? String, !currentModel.isEmpty {
                    model = currentModel
                } else if let eventModel = payload["model"] as? String, !eventModel.isEmpty {
                    model = eventModel
                } else if let metrics = payload["modelMetrics"] as? [String: Any],
                          let metricModel = metrics.keys.sorted().last, !metricModel.isEmpty {
                    model = metricModel
                }
            }

            if type == "user.message",
               let textContent = payload["content"] as? String, !textContent.isEmpty {
                messages.append(ChatMessage(isUser: true, text: textContent))
            } else if type == "assistant.message",
                      let textContent = payload["content"] as? String, !textContent.isEmpty {
                messages.append(ChatMessage(isUser: false, text: textContent))
            }
        }

        return (model, Array(messages.suffix(SessionSnapshot.conversationMessageLimit)))
    }

    nonisolated static func readTranscriptTail(path: String, maxBytes: UInt64 = 65536) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { handle.closeFile() }

        let fileSize = handle.seekToEndOfFile()
        let readSize: UInt64 = min(fileSize, maxBytes)
        handle.seek(toFileOffset: fileSize - readSize)
        let data = handle.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }

    nonisolated static func parseISO8601Timestamp(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) {
            return date
        }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    nonisolated static func codexLatestTerminalTurnTimestamp(in transcriptTail: String) -> Date? {
        TurnCompletion.finishedAt(
            source: "codex",
            sessionId: "",
            transcriptPath: nil,
            tail: transcriptTail
        )
    }

    nonisolated static func qoderLatestTerminalTurnTimestamp(in transcriptTail: String) -> Date? {
        TurnCompletion.finishedAt(
            source: "qoder",
            sessionId: "",
            transcriptPath: nil,
            tail: transcriptTail
        )
    }

    nonisolated static func codeBuddyLatestTerminalTurnTimestamp(in transcriptTail: String) -> Date? {
        TurnCompletion.finishedAt(
            source: "codebuddy",
            sessionId: "",
            transcriptPath: nil,
            tail: transcriptTail
        )
    }

    /// Read model and recent messages from a Codex transcript file
    nonisolated static func readRecentFromCodexTranscript(path: String) -> (String?, [ChatMessage]) {
        guard let text = readTranscriptTail(path: path) else { return (nil, []) }

        var turnContextModel: String?
        var metaModel: String?
        var messages: [ChatMessage] = []

        for line in text.components(separatedBy: "\n") {
            guard !line.isEmpty,
                  let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }

            let type = json["type"] as? String ?? ""

            // Prefer the explicit model in turn_context (Codex v0.174+ puts the
            // active model there while session_meta only carries model_provider).
            if type == "turn_context",
               let payload = json["payload"] as? [String: Any],
               let m = payload["model"] as? String, !m.isEmpty {
                turnContextModel = m
            } else if type == "session_meta", metaModel == nil,
                      let payload = json["payload"] as? [String: Any] {
                metaModel = (payload["model"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? (payload["model_provider"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            }

            // Prefer event_msg (handles user_message, agent_message, item_completed
            // UserMessage/AgentMessage, and task_complete.last_agent_message).
            if type == "event_msg",
               let visible = JSONLTailer.codexEventMessage(from: json) {
                let isUser = visible.role == .user
                if messages.last?.matches(isUser: isUser, text: visible.text) != true {
                    messages.append(ChatMessage(isUser: isUser, text: visible.text))
                }
            }

            // Fallback: extract from response_item while skipping injected Codex
            // context (AGENTS.md instructions, environment tags, developer rows).
            if type == "response_item",
               let payload = json["payload"] as? [String: Any],
               (payload["type"] as? String) == "message",
               let role = payload["role"] as? String,
               role == "user" || role == "assistant",
               let content = payload["content"] as? [[String: Any]] {
                let metadata = payload["internal_chat_message_metadata_passthrough"] as? [String: Any]
                for item in content {
                    let itemType = item["type"] as? String ?? ""
                    guard let raw = item["text"] as? String else { continue }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    if role == "user" && itemType == "input_text" {
                        if let kinds = metadata?["content_item_kinds"] as? [String] {
                            guard kinds.contains("user.text") else { break }
                        } else if trimmed.hasPrefix("<") || trimmed.hasPrefix("# AGENTS.md instructions") {
                            break
                        }
                        if messages.last?.matches(isUser: true, text: trimmed) != true {
                            messages.append(ChatMessage(isUser: true, text: trimmed))
                        }
                    } else if role == "assistant" && itemType == "output_text" {
                        if messages.last?.matches(isUser: false, text: trimmed) != true {
                            messages.append(ChatMessage(isUser: false, text: trimmed))
                        }
                    }
                    break
                }
            }
        }

        let recent = Array(messages.suffix(SessionSnapshot.conversationMessageLimit))

        return (turnContextModel ?? metaModel, recent)
    }

    /// Read a bounded user/assistant conversation from a transcript file's tail
    nonisolated static func readRecentFromTranscript(path: String) -> (String?, [ChatMessage]) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return (nil, []) }
        defer { handle.closeFile() }

        // Read last 64KB
        let fileSize = handle.seekToEndOfFile()
        let readSize: UInt64 = min(fileSize, 65536)
        handle.seek(toFileOffset: fileSize - readSize)
        let data = handle.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8) else { return (nil, []) }

        var model: String?
        var messages: [ChatMessage] = []

        for line in text.components(separatedBy: "\n") {
            guard !line.isEmpty,
                  let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            else { continue }

            let message = (json["message"] as? [String: Any]) ?? json
            if model == nil, let m = message["model"] as? String, !m.isEmpty {
                model = m
            }

            guard let visible = JSONLTailer.visibleMessage(from: json) else { continue }
            messages.append(ChatMessage(isUser: visible.role == .user, text: visible.text))
        }

        let recent = Array(messages.suffix(SessionSnapshot.conversationMessageLimit))

        return (model, recent)
    }
}

/// Encode a path the same way Claude Code does for project directory names:
/// every non-ASCII-alphanumeric character → "-". Trailing slashes are stripped
/// first so `/proj/` does not become a non-existent `…-proj-` folder name.
///
/// Claude applies `[^a-zA-Z0-9]`, so punctuation such as "." and "_" must map
/// to "-" too. Otherwise a username such as `jane.doe` never matches the real
/// `-Users-yao-tong-…` directory.
extension String {
    func claudeProjectDirEncoded() -> String {
        AgentProjectPathEncoding.claudeProjectDirectory(self)
    }

    func appProjectDirEncoded() -> String {
        let encoded = claudeProjectDirEncoded()
        if encoded.hasPrefix("-") {
            return String(encoded.dropFirst())
        }
        return encoded
    }
}
