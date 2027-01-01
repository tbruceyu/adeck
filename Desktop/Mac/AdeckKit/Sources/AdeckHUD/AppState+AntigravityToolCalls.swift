import Foundation
import AdeckCore

/// A tool call Google Antigravity's `PreToolUse` opened.
struct AntigravityOpenToolCall: Equatable {
    var tool: String?
    var description: String?
}

/// The last store read that landed for a card: the store's file stamp before
/// the read, and the card snapshot it belonged to.
struct AntigravityStoreRead: Equatable {
    var stamp: AntigravityStepReader.Stamp
    var lastActivity: Date
    var openSteps: Set<Int>
}

/// Reconciles Google Antigravity (`agy`) tool calls that hooks never close (#423).
///
/// Antigravity raises its native permission prompt after `PreToolUse` and stays
/// silent while waiting or after a user declines/cancels the call (no
/// `PostToolUse`, no `Stop`). Once an active card with open calls goes quiet
/// for `antigravityToolCallSettleTime`, the cleanup tick reads the conversation
/// store off the main actor:
/// - `.waitingForUser(step)` transitions the card to `.waitingApproval`;
/// - `.running` clears that prompt state once the user approves in `agy`;
/// - `.turnCut` settles the card back to `.idle` with `interrupted = true`
///   and `turnEndedAt = nil` so no false completion notification fires.
extension AppState {
    nonisolated static let antigravityToolCallSettleTime: TimeInterval = 3

    func noteAntigravityToolCall(
        _ event: HookEvent,
        normalizedEventName: String,
        sessionId: String,
        previousStatus: AgentStatus? = nil
    ) {
        switch normalizedEventName {
        case "PreToolUse":
            guard let session = sessions[sessionId],
                  Self.isAntigravityCard(session) else { return }
            antigravityIdleObservedAt.removeValue(forKey: sessionId)
            syncAntigravityTitleWatchers()
            guard let step = Self.antigravityStepIndex(of: event) else { return }
            antigravityOpenToolCalls[sessionId, default: [:]][step] = AntigravityOpenToolCall(
                tool: event.toolName,
                description: event.toolDescription
            )
        case "PreInvocation":
            guard let session = sessions[sessionId],
                  Self.isAntigravityCard(session) else { return }
            antigravityIdleObservedAt.removeValue(forKey: sessionId)
            if previousStatus == nil || previousStatus == .idle {
                antigravityObservedRunningInSummary.remove(sessionId)
            }
            syncAntigravityTitleWatchers()
        case "PostToolUse", "PostToolUseFailure":
            antigravityIdleObservedAt.removeValue(forKey: sessionId)
            guard let step = Self.antigravityStepIndex(of: event),
                  antigravityOpenToolCalls[sessionId]?.removeValue(forKey: step) != nil else { return }
            if antigravityOpenToolCalls[sessionId]?.isEmpty == true {
                antigravityOpenToolCalls.removeValue(forKey: sessionId)
                antigravityStoreReads.removeValue(forKey: sessionId)
            }
            if antigravityPromptSteps[sessionId] == step {
                antigravityPromptSteps.removeValue(forKey: sessionId)
            }
        case "Stop", "SessionStart", "SessionEnd", "UserPromptSubmit":
            forgetAntigravityToolCalls(sessionId)
            if normalizedEventName == "UserPromptSubmit" || normalizedEventName == "SessionStart",
               let session = sessions[sessionId],
               Self.isAntigravityCard(session) {
                syncAntigravityTitleWatchers()
            }
        default:
            break
        }
    }

    /// Returns `true` when `event` is about a sibling parallel tool call rather
    /// than the step currently waiting for Antigravity's native approval prompt.
    func antigravityPromptOutlives(_ event: HookEvent, normalizedEventName: String, sessionId: String) -> Bool {
        guard let prompt = antigravityPromptSteps[sessionId] else { return false }
        switch normalizedEventName {
        case "PreToolUse", "PostToolUse", "PostToolUseFailure":
            guard let step = Self.antigravityStepIndex(of: event) else { return false }
            return step != prompt
        default:
            return false
        }
    }

    /// Periodic cleanup pass: inspect quiet active Antigravity cards (both open
    /// tool calls and thinking turns with no open tool calls) via `adeck-daemon`.
    func checkAntigravityOpenToolCalls(now: Date = Date()) {
        for sessionId in Array(antigravityOpenToolCalls.keys) {
            guard let session = sessions[sessionId],
                  session.status != .idle,
                  antigravityOpenToolCalls[sessionId]?.isEmpty == false else {
                forgetAntigravityToolCalls(sessionId)
                continue
            }
        }
        for (sessionId, session) in sessions {
            guard Self.isAntigravityCard(session),
                  session.status != .idle,
                  !session.isRemote,
                  now.timeIntervalSince(session.lastActivity) >= Self.antigravityToolCallSettleTime else {
                continue
            }
            let openCalls = antigravityOpenToolCalls[sessionId] ?? [:]
            checkAntigravityOpenToolCalls(sessionId: sessionId, session: session, openCalls: openCalls)
        }
    }

    func checkAntigravityOpenToolCalls(
        sessionId: String,
        session: SessionSnapshot,
        openCalls: [Int: AntigravityOpenToolCall]
    ) {
        let conversationId = session.providerSessionId ?? sessionId
        let resolvedTranscript = session.transcriptPath
            ?? Self.antigravityTranscriptPath(sessionId: conversationId)
        guard let databasePath = AntigravityToolCallStore.databasePath(
                transcriptPath: resolvedTranscript,
                conversationId: conversationId
              ),
              antigravityStepReadsInFlight.insert(sessionId).inserted else {
            return
        }

        let stampReader = antigravityStoreStampReader
        let stepsReader = antigravityStepsReader
        let openSteps = Set(openCalls.keys)
        let lastActivity = session.lastActivity
        let turnStartedAt = session.turnStartedAt
        let lastRead = antigravityStoreReads[sessionId]
        let readStamp = (lastRead?.lastActivity == lastActivity && lastRead?.openSteps == openSteps)
            ? lastRead?.stamp
            : nil

        Task.detached(priority: .utility) { [weak self] in
            let stamp = stampReader(databasePath)
            let unchanged = stamp != nil && stamp == readStamp
            let steps = unchanged ? nil : stepsReader(databasePath, openSteps)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.antigravityStepReadsInFlight.remove(sessionId)
                let currentOpenCalls = self.antigravityOpenToolCalls[sessionId] ?? [:]
                guard let steps,
                      self.sessions[sessionId]?.lastActivity == lastActivity,
                      currentOpenCalls == openCalls else {
                    return
                }
                self.antigravityStoreReads[sessionId] = stamp.map {
                    AntigravityStoreRead(stamp: $0, lastActivity: lastActivity, openSteps: openSteps)
                }
                var reconciled = AntigravityToolCallStore.state(openSteps: openSteps, steps: steps)
                // For mid-thinking turns (no open tool calls), reject an older
                // cancelled step from a previous turn if the conversation DB was
                // not modified at or after the current turn started.
                if openSteps.isEmpty,
                   reconciled == .turnCut,
                   let turnStartedAt,
                   let stamp,
                   stamp.latestModifiedDate < turnStartedAt {
                    reconciled = .unknown
                }
                self.applyAntigravityToolCallState(
                    reconciled,
                    sessionId: sessionId
                )
            }
        }
    }

    func applyAntigravityToolCallState(_ state: AntigravityToolCallStore.State, sessionId: String) {
        guard var snapshot = sessions[sessionId], snapshot.status != .idle else { return }
        let wasWaitingStatus = snapshot.status == .waitingApproval || snapshot.status == .waitingQuestion
        let wasWaitingPrompt = wasWaitingStatus
            && (antigravityPromptSteps[sessionId] != nil || HookEvent.isQuestionToolName(snapshot.currentTool))

        switch state {
        case .waitingForUser(let step):
            let showsThisPrompt = wasWaitingPrompt && antigravityPromptSteps[sessionId] == step
            let mayShowIt = snapshot.status == .running || snapshot.status == .processing || wasWaitingStatus
            guard mayShowIt, !showsThisPrompt else { return }
            let call = antigravityOpenToolCalls[sessionId]?[step]
            snapshot.status = HookEvent.isQuestionToolName(call?.tool ?? snapshot.currentTool)
                ? .waitingQuestion
                : .waitingApproval
            if let call {
                snapshot.currentTool = call.tool
                snapshot.toolDescription = call.description
            }
            sessions[sessionId] = snapshot
            antigravityPromptSteps[sessionId] = step
            if !wasWaitingStatus {
                SoundManager.shared.handleEvent("PermissionRequest")
            }
        case .running:
            guard wasWaitingPrompt else { return }
            snapshot.status = .running
            sessions[sessionId] = snapshot
            antigravityPromptSteps.removeValue(forKey: sessionId)
        case .turnCut:
            // Declined or cancelled by the user: settle idle as interrupted
            // without stamping `turnEndedAt` so no false completion fires.
            snapshot.status = .idle
            snapshot.interrupted = true
            snapshot.currentTool = nil
            snapshot.toolDescription = nil
            snapshot.turnStartedAt = nil
            snapshot.turnEndedAt = nil
            sessions[sessionId] = snapshot
            forgetAntigravityToolCalls(sessionId)
        case .unknown:
            return
        }

        scheduleSave()
        refreshDerivedState()
    }

    func forgetAntigravityToolCalls(_ sessionId: String) {
        antigravityOpenToolCalls.removeValue(forKey: sessionId)
        antigravityPromptSteps.removeValue(forKey: sessionId)
        antigravityStoreReads.removeValue(forKey: sessionId)
        antigravityObservedRunningInSummary.remove(sessionId)
        antigravityIdleObservedAt.removeValue(forKey: sessionId)
    }

    nonisolated static func isAntigravityCard(_ session: SessionSnapshot) -> Bool {
        switch SessionSnapshot.normalizedSupportedSource(session.source) {
        case "google-antigravity", "gemini":
            return true
        default:
            return false
        }
    }

    nonisolated static func antigravityStepIndex(of event: HookEvent) -> Int? {
        switch event.rawJSON["stepIdx"] {
        case let value as Int: return value
        case let value as NSNumber: return value.intValue
        case let value as String: return Int(value)
        default: return nil
        }
    }
}
