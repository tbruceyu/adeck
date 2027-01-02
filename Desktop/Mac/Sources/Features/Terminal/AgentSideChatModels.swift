import Foundation
import OSLog

/// Parsed result when a user enters `/btw` or `/side` in the main Agent composer.
struct AgentSideChatSlashCommand: Equatable, Sendable {
    let command: String
    let question: String

    var hasQuestion: Bool {
        !question.isEmpty
    }
}

/// Pure parser recognizing leading `/btw` and `/side` side-chat directives.
enum AgentSideChatSlashCommandParser {
    static func parse(_ rawText: String) -> AgentSideChatSlashCommand? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }

        let lowered = trimmed.lowercased()
        for cmd in ["/btw", "/side"] {
            if lowered == cmd {
                return AgentSideChatSlashCommand(command: cmd, question: "")
            }
            if lowered.hasPrefix(cmd) {
                let nextIndex = trimmed.index(trimmed.startIndex, offsetBy: cmd.count)
                let nextChar = trimmed[nextIndex]
                if nextChar.isWhitespace {
                    let rest = String(trimmed[nextIndex...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return AgentSideChatSlashCommand(command: cmd, question: rest)
                }
            }
        }
        return nil
    }

    /// Returns the matched prefix (`/btw` or `/side`) when the draft is armed
    /// for side-chat routing so the composer can display an inline badge.
    static func armedPrefix(for rawText: String) -> String? {
        parse(rawText)?.command
    }
}

enum AgentSideChatPermissionMode: String, Equatable, Sendable {
    case readOnly = "read_only"
    case workspaceWrite = "workspace_write"

    var isReadOnly: Bool { self == .readOnly }
}

enum AgentSideChatRoute: String, Equatable, Sendable {
    case nativeEphemeralFork = "native_ephemeral_fork"
    case snapshotFallback = "snapshot_fallback"

    init(wireValue: String?) {
        switch wireValue {
        case "native_ephemeral_fork":
            self = .nativeEphemeralFork
        default:
            self = .snapshotFallback
        }
    }
}

struct AgentSideChatToolActivity: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    var detail: String
    var status: String
}

struct AgentSideChatRouteMetadata: Equatable, Sendable {
    let effectiveAgentID: String
    let route: AgentSideChatRoute
    let permissionMode: AgentSideChatPermissionMode
    let hardReadOnly: Bool
    let cacheReuseExpected: Bool
    let usedFallbackAgent: Bool
    let commandPreview: String
    var inputTokens: UInt64 = 0
    var cachedInputTokens: UInt64 = 0
    var outputTokens: UInt64 = 0

    var cacheHitPercent: Int? {
        guard inputTokens > 0, cachedInputTokens > 0 else { return nil }
        let ratio = min(1.0, Double(cachedInputTokens) / Double(inputTokens))
        return Int((ratio * 100.0).rounded())
    }
}

struct AgentSideChatMessage: Identifiable, Equatable, Sendable {
    enum Role: String, Equatable, Sendable {
        case user
        case assistant
        case error
    }

    let id: UUID
    var role: Role
    var text: String
    var quotedSelection: String?
    var tools: [AgentSideChatToolActivity]
    var routeMeta: AgentSideChatRouteMetadata?
    var durationMs: UInt64?
    var isStreaming: Bool
    var retryQuestion: String?
    var retryQuote: String?

    init(
        id: UUID = UUID(),
        role: Role,
        text: String,
        quotedSelection: String? = nil,
        tools: [AgentSideChatToolActivity] = [],
        routeMeta: AgentSideChatRouteMetadata? = nil,
        durationMs: UInt64? = nil,
        isStreaming: Bool = false,
        retryQuestion: String? = nil,
        retryQuote: String? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.quotedSelection = quotedSelection
        self.tools = tools
        self.routeMeta = routeMeta
        self.durationMs = durationMs
        self.isStreaming = isStreaming
        self.retryQuestion = retryQuestion
        self.retryQuote = retryQuote
    }
}

struct AgentSideChatThread: Identifiable, Equatable, Sendable {
    let id: UUID
    var title: String
    var anchorTurnCount: Int
    let createdAt: Date
    var messages: [AgentSideChatMessage]

    init(
        id: UUID = UUID(),
        title: String = String(localized: "New Side Chat"),
        anchorTurnCount: Int,
        createdAt: Date = Date(),
        messages: [AgentSideChatMessage] = []
    ) {
        self.id = id
        self.title = title
        self.anchorTurnCount = anchorTurnCount
        self.createdAt = createdAt
        self.messages = messages
    }
}

/// Parent session context supplied when invoking a side-chat turn.
struct AgentSideChatParentContext: Sendable {
    let sessionKey: String
    let agentID: String
    let parentSessionID: String?
    let parentTranscriptPath: String?
    let workingDirectory: String?
    let model: String?
    let reasoningEffort: String?
    let parentIsBusy: Bool
    let parentHasSettledTurn: Bool
    let parentLiveStatus: String?
    let currentMainTurnCount: Int
}

/// Ephemeral, in-memory store for experimental BTW / Side Chat threads.
///
/// Threads live strictly in memory for the current app run and are never
/// written into the parent Agent's transcript or sidebar session history.
@MainActor
final class AgentSideChatStore: ObservableObject {
    static let shared = AgentSideChatStore()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "AgentSideChatStore"
    )

    struct SessionState: Equatable {
        var isOpen: Bool = false
        var threads: [AgentSideChatThread]
        var activeThreadID: UUID
        var permissionMode: AgentSideChatPermissionMode = .readOnly
        var pendingQuote: String? = nil
        var draft: String = ""
        var isStreaming: Bool = false
        var activeRequestID: String? = nil
        var lastRouteMeta: AgentSideChatRouteMetadata? = nil

        init(anchorTurnCount: Int = 0) {
            let initial = AgentSideChatThread(anchorTurnCount: anchorTurnCount)
            self.threads = [initial]
            self.activeThreadID = initial.id
        }

        var activeThread: AgentSideChatThread {
            threads.first(where: { $0.id == activeThreadID }) ?? threads[0]
        }

        func mainTurnDrift(currentMainTurnCount: Int) -> Int {
            max(0, currentMainTurnCount - activeThread.anchorTurnCount)
        }
    }

    @Published private(set) var sessions: [String: SessionState] = [:]

    private var activeTasks: [String: Task<Void, Never>] = [:]
    private let streamProvider: @Sendable (SideChatAskWireRequest) -> AsyncThrowingStream<SideChatStreamEvent, Error>
    private let cancelProvider: @Sendable (String) async -> Void

    init(
        streamProvider: (@Sendable (SideChatAskWireRequest) -> AsyncThrowingStream<SideChatStreamEvent, Error>)? = nil,
        cancelProvider: (@Sendable (String) async -> Void)? = nil
    ) {
        self.streamProvider = streamProvider ?? { request in
            AdeckDaemonAgentClient.shared.streamSideChatAsk(request)
        }
        self.cancelProvider = cancelProvider ?? { requestID in
            await AdeckDaemonAgentClient.shared.cancelSideChat(requestID: requestID)
        }
    }

    static func sessionKey(agentID: String, sessionID: String) -> String {
        "\(agentID)::\(sessionID)"
    }

    func state(for sessionKey: String, defaultAnchorTurnCount: Int = 0) -> SessionState {
        sessions[sessionKey] ?? SessionState(anchorTurnCount: defaultAnchorTurnCount)
    }

    func isOpen(for sessionKey: String) -> Bool {
        sessions[sessionKey]?.isOpen ?? false
    }

    func isStreaming(for sessionKey: String) -> Bool {
        sessions[sessionKey]?.isStreaming ?? false
    }

    func toggleOpen(sessionKey: String, currentMainTurnCount: Int) {
        var st = ensureSession(sessionKey, anchorTurnCount: currentMainTurnCount)
        st.isOpen.toggle()
        sessions[sessionKey] = st
    }

    func open(
        sessionKey: String,
        currentMainTurnCount: Int,
        quote: String? = nil
    ) {
        var st = ensureSession(sessionKey, anchorTurnCount: currentMainTurnCount)
        st.isOpen = true
        if let quote {
            let trimmed = quote.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                st.pendingQuote = trimmed
            }
        }
        sessions[sessionKey] = st
    }

    func close(sessionKey: String) {
        guard var st = sessions[sessionKey] else { return }
        st.isOpen = false
        sessions[sessionKey] = st
    }

    /// Handles `Escape` scoped to the Side Chat panel: cancels an active side
    /// request first, or collapses the panel when idle, without touching the
    /// parent session.
    @discardableResult
    func handleEscape(sessionKey: String) -> Bool {
        guard let st = sessions[sessionKey], st.isOpen else { return false }
        if st.isStreaming {
            cancelActiveRequest(sessionKey: sessionKey)
        } else {
            close(sessionKey: sessionKey)
        }
        return true
    }

    func setDraft(_ text: String, for sessionKey: String, anchorTurnCount: Int) {
        var st = ensureSession(sessionKey, anchorTurnCount: anchorTurnCount)
        guard st.draft != text else { return }
        st.draft = text
        sessions[sessionKey] = st
    }

    func clearPendingQuote(for sessionKey: String) {
        guard var st = sessions[sessionKey] else { return }
        st.pendingQuote = nil
        sessions[sessionKey] = st
    }

    func setPermissionMode(_ mode: AgentSideChatPermissionMode, for sessionKey: String, anchorTurnCount: Int) {
        var st = ensureSession(sessionKey, anchorTurnCount: anchorTurnCount)
        st.permissionMode = mode
        sessions[sessionKey] = st
    }

    func startNewThread(sessionKey: String, currentMainTurnCount: Int) {
        cancelActiveRequest(sessionKey: sessionKey)
        var st = ensureSession(sessionKey, anchorTurnCount: currentMainTurnCount)
        let thread = AgentSideChatThread(anchorTurnCount: currentMainTurnCount)
        st.threads.append(thread)
        st.activeThreadID = thread.id
        st.pendingQuote = nil
        st.lastRouteMeta = nil
        sessions[sessionKey] = st
    }

    func selectThread(sessionKey: String, threadID: UUID) {
        guard var st = sessions[sessionKey],
              st.threads.contains(where: { $0.id == threadID }) else { return }
        st.activeThreadID = threadID
        sessions[sessionKey] = st
    }

    func clearActiveThread(sessionKey: String, currentMainTurnCount: Int) {
        cancelActiveRequest(sessionKey: sessionKey)
        var st = ensureSession(sessionKey, anchorTurnCount: currentMainTurnCount)
        if let idx = st.threads.firstIndex(where: { $0.id == st.activeThreadID }) {
            st.threads[idx].messages = []
            st.threads[idx].title = String(localized: "New Side Chat")
            st.threads[idx].anchorTurnCount = currentMainTurnCount
        }
        st.pendingQuote = nil
        st.lastRouteMeta = nil
        sessions[sessionKey] = st
    }

    func syncAnchorToMain(sessionKey: String, currentMainTurnCount: Int) {
        guard var st = sessions[sessionKey],
              let idx = st.threads.firstIndex(where: { $0.id == st.activeThreadID }) else { return }
        st.threads[idx].anchorTurnCount = currentMainTurnCount
        sessions[sessionKey] = st
    }

    /// Submits a side-chat question with frame-0 optimistic user rendering and
    /// non-blocking SSE streaming from `AdeckDaemon`.
    func submitQuestion(
        _ rawQuestion: String,
        explicitQuote: String? = nil,
        context: AgentSideChatParentContext
    ) {
        let trimmed = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let key = context.sessionKey
        cancelActiveRequest(sessionKey: key)

        var st = ensureSession(key, anchorTurnCount: context.currentMainTurnCount)
        st.isOpen = true

        let effectiveQuote: String? = {
            if let q = explicitQuote?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                return q
            }
            let pending = st.pendingQuote?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (pending?.isEmpty == false) ? pending : nil
        }()

        // Capture prior settled side-chat turns before appending the optimistic turn.
        let priorHistory: [SideChatHistoryTurnWire] = st.activeThread.messages.compactMap { msg in
            guard !msg.isStreaming, msg.role != .error else { return nil }
            let body = msg.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return nil }
            return SideChatHistoryTurnWire(
                role: msg.role == .user ? "user" : "assistant",
                text: body,
                quotedSelection: msg.quotedSelection
            )
        }

        // Frame-0 optimistic input clear & bubble render.
        st.draft = ""
        st.pendingQuote = nil

        let requestID = "side-\(UUID().uuidString.lowercased())"
        let assistantMessageID = UUID()
        let threadID = st.activeThreadID

        if let idx = st.threads.firstIndex(where: { $0.id == threadID }) {
            if st.threads[idx].messages.isEmpty {
                let compact = trimmed.replacingOccurrences(of: "\n", with: " ")
                st.threads[idx].title = compact.count > 28
                    ? String(compact.prefix(27)) + "…"
                    : compact
                st.threads[idx].anchorTurnCount = context.currentMainTurnCount
            }
            st.threads[idx].messages.append(
                AgentSideChatMessage(
                    role: .user,
                    text: trimmed,
                    quotedSelection: effectiveQuote
                )
            )
            st.threads[idx].messages.append(
                AgentSideChatMessage(
                    id: assistantMessageID,
                    role: .assistant,
                    text: "",
                    isStreaming: true,
                    retryQuestion: trimmed,
                    retryQuote: effectiveQuote
                )
            )
        }

        st.isStreaming = true
        st.activeRequestID = requestID
        sessions[key] = st

        let wireRequest = SideChatAskWireRequest(
            requestID: requestID,
            agentID: context.agentID,
            fallbackAgentID: nil,
            parentSessionID: context.parentSessionID,
            parentTranscriptPath: context.parentTranscriptPath,
            cwd: context.workingDirectory,
            model: context.model,
            reasoningEffort: context.reasoningEffort,
            permissionMode: st.permissionMode.rawValue,
            parentIsBusy: context.parentIsBusy,
            parentHasSettledTurn: context.parentHasSettledTurn,
            parentLiveStatus: context.parentLiveStatus,
            question: trimmed,
            selectedQuote: effectiveQuote,
            sideHistory: priorHistory
        )

        let stream = streamProvider(wireRequest)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var receivedTerminal = false
            do {
                for try await event in stream {
                    if Task.isCancelled { break }
                    self.applyStreamEvent(
                        event,
                        sessionKey: key,
                        threadID: threadID,
                        assistantMessageID: assistantMessageID,
                        requestID: requestID
                    )
                    if event.type == "completed" || event.type == "error" || event.type == "cancelled" {
                        receivedTerminal = true
                    }
                }
                if !Task.isCancelled && !receivedTerminal {
                    self.finalizeInterruptedStream(
                        sessionKey: key,
                        threadID: threadID,
                        assistantMessageID: assistantMessageID,
                        requestID: requestID,
                        errorMessage: nil
                    )
                }
            } catch is CancellationError {
                self.finalizeInterruptedStream(
                    sessionKey: key,
                    threadID: threadID,
                    assistantMessageID: assistantMessageID,
                    requestID: requestID,
                    errorMessage: nil
                )
            } catch {
                Self.logger.error("Side chat stream error: \(error.localizedDescription, privacy: .public)")
                self.finalizeInterruptedStream(
                    sessionKey: key,
                    threadID: threadID,
                    assistantMessageID: assistantMessageID,
                    requestID: requestID,
                    errorMessage: error.localizedDescription
                )
            }
        }
        activeTasks[key] = task
    }

    func retryFailedMessage(
        sessionKey: String,
        messageID: UUID,
        context: AgentSideChatParentContext
    ) {
        guard var st = sessions[sessionKey],
              let tIdx = st.threads.firstIndex(where: { $0.id == st.activeThreadID }),
              let mIdx = st.threads[tIdx].messages.firstIndex(where: { $0.id == messageID }),
              let question = st.threads[tIdx].messages[mIdx].retryQuestion else {
            return
        }
        let quote = st.threads[tIdx].messages[mIdx].retryQuote
        // Remove the failed card (and its immediately preceding duplicate user prompt) before re-submitting.
        st.threads[tIdx].messages.remove(at: mIdx)
        if mIdx > 0, st.threads[tIdx].messages[mIdx - 1].role == .user,
           st.threads[tIdx].messages[mIdx - 1].text == question {
            st.threads[tIdx].messages.remove(at: mIdx - 1)
        }
        sessions[sessionKey] = st
        submitQuestion(question, explicitQuote: quote, context: context)
    }

    func cancelActiveRequest(sessionKey: String) {
        activeTasks[sessionKey]?.cancel()
        activeTasks.removeValue(forKey: sessionKey)
        guard var st = sessions[sessionKey] else { return }
        let reqID = st.activeRequestID
        st.isStreaming = false
        st.activeRequestID = nil
        for tIdx in st.threads.indices {
            for mIdx in st.threads[tIdx].messages.indices where st.threads[tIdx].messages[mIdx].isStreaming {
                st.threads[tIdx].messages[mIdx].isStreaming = false
                if st.threads[tIdx].messages[mIdx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    st.threads[tIdx].messages[mIdx].role = .error
                    st.threads[tIdx].messages[mIdx].text = String(localized: "Side chat request cancelled.")
                }
            }
        }
        sessions[sessionKey] = st
        if let reqID, !reqID.isEmpty {
            let cancel = cancelProvider
            Task { await cancel(reqID) }
        }
    }

    /// Formats the active side-chat thread into a compact handoff prompt when
    /// promoting an ephemeral side chat into a full standalone session.
    func buildPromoteHandoffPrompt(sessionKey: String) -> String? {
        guard let st = sessions[sessionKey] else { return nil }
        let settled = st.activeThread.messages.filter { !$0.isStreaming && $0.role != .error }
        guard !settled.isEmpty else { return nil }
        var lines: [String] = [
            "Continuing from our side-chat discussion:"
        ]
        for msg in settled.suffix(8) {
            let speaker = msg.role == .user ? "User" : "Assistant"
            lines.append("[\(speaker)]\n\(msg.text)")
        }
        lines.append("Please continue helping with this thread.")
        return lines.joined(separator: "\n\n")
    }

    // MARK: - Private Helpers

    private func ensureSession(_ sessionKey: String, anchorTurnCount: Int) -> SessionState {
        if let existing = sessions[sessionKey] {
            return existing
        }
        let created = SessionState(anchorTurnCount: anchorTurnCount)
        sessions[sessionKey] = created
        return created
    }

    private func applyStreamEvent(
        _ event: SideChatStreamEvent,
        sessionKey: String,
        threadID: UUID,
        assistantMessageID: UUID,
        requestID: String
    ) {
        guard var st = sessions[sessionKey],
              st.activeRequestID == requestID,
              let tIdx = st.threads.firstIndex(where: { $0.id == threadID }),
              let mIdx = st.threads[tIdx].messages.firstIndex(where: { $0.id == assistantMessageID }) else {
            return
        }

        switch event.type {
        case "started":
            let meta = AgentSideChatRouteMetadata(
                effectiveAgentID: event.effectiveAgentID ?? "",
                route: AgentSideChatRoute(wireValue: event.route),
                permissionMode: AgentSideChatPermissionMode(rawValue: event.permissionMode ?? "") ?? st.permissionMode,
                hardReadOnly: event.hardReadOnly ?? false,
                cacheReuseExpected: event.cacheReuseExpected ?? false,
                usedFallbackAgent: event.usedFallbackAgent ?? false,
                commandPreview: event.commandPreview ?? ""
            )
            st.lastRouteMeta = meta
            st.threads[tIdx].messages[mIdx].routeMeta = meta

        case "tool_activity":
            let toolID = event.id ?? UUID().uuidString
            let tool = AgentSideChatToolActivity(
                id: toolID,
                name: event.name ?? "tool",
                detail: event.detail ?? "",
                status: event.status ?? "running"
            )
            if let existing = st.threads[tIdx].messages[mIdx].tools.firstIndex(where: { $0.id == toolID }) {
                st.threads[tIdx].messages[mIdx].tools[existing] = tool
            } else {
                st.threads[tIdx].messages[mIdx].tools.append(tool)
            }

        case "text_delta":
            if let full = event.fullText, !full.isEmpty {
                st.threads[tIdx].messages[mIdx].text = full
            } else if let delta = event.text {
                st.threads[tIdx].messages[mIdx].text.append(delta)
            }

        case "usage":
            if var meta = st.threads[tIdx].messages[mIdx].routeMeta ?? st.lastRouteMeta {
                meta.inputTokens = max(meta.inputTokens, event.inputTokens ?? 0)
                meta.cachedInputTokens = max(meta.cachedInputTokens, event.cachedInputTokens ?? 0)
                meta.outputTokens = max(meta.outputTokens, event.outputTokens ?? 0)
                st.threads[tIdx].messages[mIdx].routeMeta = meta
                st.lastRouteMeta = meta
            }

        case "completed":
            if let full = event.fullText, !full.isEmpty {
                st.threads[tIdx].messages[mIdx].text = full
            }
            if var meta = st.threads[tIdx].messages[mIdx].routeMeta ?? st.lastRouteMeta {
                meta.inputTokens = max(meta.inputTokens, event.inputTokens ?? 0)
                meta.cachedInputTokens = max(meta.cachedInputTokens, event.cachedInputTokens ?? 0)
                meta.outputTokens = max(meta.outputTokens, event.outputTokens ?? 0)
                st.threads[tIdx].messages[mIdx].routeMeta = meta
                st.lastRouteMeta = meta
            }
            st.threads[tIdx].messages[mIdx].durationMs = event.durationMs
            st.threads[tIdx].messages[mIdx].isStreaming = false
            for idx in st.threads[tIdx].messages[mIdx].tools.indices {
                if st.threads[tIdx].messages[mIdx].tools[idx].status == "running" {
                    st.threads[tIdx].messages[mIdx].tools[idx].status = "completed"
                }
            }
            st.isStreaming = false
            st.activeRequestID = nil
            activeTasks.removeValue(forKey: sessionKey)

        case "error":
            st.threads[tIdx].messages[mIdx].role = .error
            st.threads[tIdx].messages[mIdx].text = event.message ?? String(localized: "Side chat request failed.")
            st.threads[tIdx].messages[mIdx].isStreaming = false
            st.isStreaming = false
            st.activeRequestID = nil
            activeTasks.removeValue(forKey: sessionKey)

        case "cancelled":
            st.threads[tIdx].messages[mIdx].isStreaming = false
            if st.threads[tIdx].messages[mIdx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                st.threads[tIdx].messages[mIdx].role = .error
                st.threads[tIdx].messages[mIdx].text = String(localized: "Side chat request cancelled.")
            }
            st.isStreaming = false
            st.activeRequestID = nil
            activeTasks.removeValue(forKey: sessionKey)

        default:
            break
        }

        sessions[sessionKey] = st
    }

    private func finalizeInterruptedStream(
        sessionKey: String,
        threadID: UUID,
        assistantMessageID: UUID,
        requestID: String,
        errorMessage: String?
    ) {
        guard var st = sessions[sessionKey],
              st.activeRequestID == requestID else { return }
        if let tIdx = st.threads.firstIndex(where: { $0.id == threadID }),
           let mIdx = st.threads[tIdx].messages.firstIndex(where: { $0.id == assistantMessageID }) {
            st.threads[tIdx].messages[mIdx].isStreaming = false
            if let errorMessage, !errorMessage.isEmpty {
                st.threads[tIdx].messages[mIdx].role = .error
                st.threads[tIdx].messages[mIdx].text = errorMessage
            } else if st.threads[tIdx].messages[mIdx].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                st.threads[tIdx].messages[mIdx].role = .error
                st.threads[tIdx].messages[mIdx].text = String(localized: "Side chat ended without a response.")
            }
        }
        st.isStreaming = false
        st.activeRequestID = nil
        activeTasks.removeValue(forKey: sessionKey)
        sessions[sessionKey] = st
    }
}
