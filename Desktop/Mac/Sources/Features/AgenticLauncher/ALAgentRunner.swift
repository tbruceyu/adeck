import AppKit
import AdeckHUD
import Combine
import Foundation

/// One message in an "Ask AI" conversation.
struct ALChatMessage: Identifiable, Sendable, Codable {
    enum Role: String, Sendable, Equatable, Codable { case user, assistant }
    var id = UUID()
    let role: Role
    var text: String
    var date = Date()
}

/// A multi-turn "Ask AI" conversation run by a system-installed CLI agent.
///
/// `cwd` is the working directory pinned when the conversation started; the agent
/// is spawned there, so its own session history lands with the right project.
struct ALConversation: Identifiable, Sendable, Codable {
    enum State: String, Sendable, Equatable, Codable { case running, idle, failed, terminal }

    let id: UUID
    var title: String
    var messages: [ALChatMessage]
    var state: State
    let createdAt: Date
    var lastActivity: Date
    /// Directory the agent runs in. Optional so older persisted conversations
    /// still decode; new turns fall back to the focused terminal cwd / home.
    var cwd: String?
    /// Agent/model pinned when this conversation starts. Optional for backward
    /// compatibility with conversations persisted by older builds.
    var agentID: String?
    var modelID: String?
    /// The CLI's resumable session identifier. Persisting it allows a completed
    /// Ask AI conversation to continue interactively after an app restart.
    var agentSessionID: String?

    /// The most recent assistant reply, if any (used for the list snippet).
    var latestReply: String? {
        messages.last(where: { $0.role == .assistant })?.text
    }

    var displayTitle: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "(prompt)" : t.replacingOccurrences(of: "\n", with: " ")
    }
}

/// Observable store of "Ask AI" conversations. Rendered in the AgenticLauncher
/// panel (list + chat detail) and mirrored into the AdeckHUD notch.
///
/// Conversations persist to disk so the panel restores the user's recent tasks
/// after an app restart (an interrupted turn is coerced back to `.idle` on load
/// because its child process did not survive).
@MainActor
final class ALConversationStore: ObservableObject {
    static let shared = ALConversationStore()

    @Published private(set) var conversations: [ALConversation] = []
    private let maxConversations = 20
    private var saveTask: Task<Void, Never>?

    private init() {
        conversations = Self.load()
    }

    /// Create a conversation seeded with the first user message. Returns its id.
    @discardableResult
    func start(
        prompt: String,
        cwd: String? = nil,
        agentID: String? = nil,
        modelID: String? = nil
    ) -> UUID {
        let id = UUID()
        let convo = ALConversation(
            id: id,
            title: prompt,
            messages: [ALChatMessage(role: .user, text: prompt)],
            state: .running,
            createdAt: Date(),
            lastActivity: Date(),
            cwd: cwd,
            agentID: agentID,
            modelID: modelID,
            agentSessionID: nil
        )
        conversations.insert(convo, at: 0)
        if conversations.count > maxConversations {
            conversations.removeLast(conversations.count - maxConversations)
        }
        scheduleSave()
        return id
    }

    func conversation(_ id: UUID) -> ALConversation? { conversations.first { $0.id == id } }

    var runningCount: Int { conversations.lazy.filter { $0.state == .running }.count }

    func appendUser(_ id: UUID, text: String) {
        mutate(id) {
            $0.messages.append(ALChatMessage(role: .user, text: text))
            $0.lastActivity = Date()
        }
    }

    func appendAssistant(_ id: UUID, text: String) {
        mutate(id) {
            $0.messages.append(ALChatMessage(role: .assistant, text: text))
            $0.lastActivity = Date()
        }
    }

    /// Begin (or continue) a streaming assistant reply. Ensures the last message
    /// is an assistant bubble that subsequent chunks append into.
    func beginAssistantStreaming(_ id: UUID) {
        mutate(id) {
            if $0.messages.last?.role != .assistant {
                $0.messages.append(ALChatMessage(role: .assistant, text: ""))
            }
            $0.lastActivity = Date()
        }
    }

    /// Append a streamed chunk to the trailing assistant bubble.
    func appendAssistantChunk(_ id: UUID, _ chunk: String) {
        guard !chunk.isEmpty else { return }
        mutate(id) {
            if $0.messages.last?.role == .assistant {
                $0.messages[$0.messages.count - 1].text += chunk
            } else {
                $0.messages.append(ALChatMessage(role: .assistant, text: chunk))
            }
            $0.lastActivity = Date()
        }
    }

    /// Replace the trailing assistant bubble's text outright.
    ///
    /// CLI agents re-send a whole message when they retry a turn, so the runner
    /// tracks the authoritative transcript itself and hands it over complete
    /// rather than appending deltas that could duplicate.
    func setAssistantStreamingText(_ id: UUID, _ text: String) {
        guard !text.isEmpty else { return }
        mutate(id) {
            if $0.messages.last?.role == .assistant {
                guard $0.messages[$0.messages.count - 1].text != text else { return }
                $0.messages[$0.messages.count - 1].text = text
            } else {
                $0.messages.append(ALChatMessage(role: .assistant, text: text))
            }
            $0.lastActivity = Date()
        }
    }

    /// The current accumulated assistant text for the trailing bubble, if any.
    func streamingText(_ id: UUID) -> String {
        guard let convo = conversation(id), convo.messages.last?.role == .assistant else {
            return ""
        }
        return convo.messages.last?.text ?? ""
    }

    func setState(_ id: UUID, _ state: ALConversation.State) {
        mutate(id) { $0.state = state }
    }

    func setCwd(_ id: UUID, _ cwd: String) {
        mutate(id) { $0.cwd = cwd }
    }

    func setAgentSessionID(_ id: UUID, _ sessionID: String) {
        mutate(id) { $0.agentSessionID = sessionID }
        // Session IDs are the only durable bridge to terminal continuation.
        // Flush immediately so a quit during streaming cannot lose the handoff.
        saveTask?.cancel()
        saveTask = nil
        Self.persist(conversations)
    }

    func remove(_ id: UUID) {
        conversations.removeAll { $0.id == id }
        scheduleSave()
    }

    private func mutate(_ id: UUID, _ body: (inout ALConversation) -> Void) {
        guard let idx = conversations.firstIndex(where: { $0.id == id }) else { return }
        body(&conversations[idx])
        scheduleSave()
    }

    // MARK: - Persistence

    private static var fileURL: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.adeck.mac", isDirectory: true)
            .appendingPathComponent("agentic-launcher", isDirectory: true)
            .appendingPathComponent("conversations.json")
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let snapshot = conversations
        saveTask = Task { [snapshot] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled { return }
            Self.persist(snapshot)
        }
    }

    private static func persist(_ conversations: [ALConversation]) {
        let url = fileURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(conversations)
            try data.write(to: url, options: .atomic)
        } catch {}
    }

    private static func load() -> [ALConversation] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var loaded = try? decoder.decode([ALConversation].self, from: data) else { return [] }
        // Neither a headless turn nor a handed-off terminal process survives an
        // app restart. Make the durable session available to resume again.
        for i in loaded.indices where [.running, .terminal].contains(loaded[i].state) {
            loaded[i].state = .idle
        }
        return loaded
    }
}

struct ALAgentTerminalContinuation {
    let command: String
    let cwd: String
    let environment: [String: String]
    let previousState: ALConversation.State
}

/// Runs "Ask AI" conversations by spawning the CLI agent the user selected,
/// headlessly, in the conversation's working directory.
///
/// Follow-up turns resume the agent's own session (captured from its output on
/// the first turn) so the agent keeps its context and its own history. For agents
/// that can't resume, the prior turns are replayed into the prompt instead.
@MainActor
enum ALAgentRunner {
    /// Tasks running a turn, keyed by conversation id (for cancel).
    private static var tasks: [UUID: Task<Void, Never>] = [:]
    /// Identifies which task owns each slot so an older canceled turn cannot
    /// clear a replacement turn while unwinding.
    private static var taskRuns: [UUID: UUID] = [:]

    /// Whether a conversation currently has a cancelable in-flight turn.
    static func isRunning(_ id: UUID) -> Bool { tasks[id] != nil }

    static func terminalContinuation(for id: UUID) -> ALAgentTerminalContinuation? {
        guard tasks[id] == nil,
              let conversation = ALConversationStore.shared.conversation(id),
              [.idle, .failed].contains(conversation.state) else { return nil }

        let agent: ALAgent?
        if let agentID = conversation.agentID {
            agent = ALAgentCatalog.agent(id: agentID)
        } else {
            // Legacy conversations did not persist their agent identity.
            agent = ALAgentSelection.shared.agent
        }
        guard let agent, agent.supportsResume,
              let binary = ALAgentCatalog.resolveBinary(agent),
              let sessionID = conversation.agentSessionID,
              !sessionID.isEmpty,
              let cwd = conversation.cwd,
              directoryExists(cwd) else { return nil }

        let selection = ALAgentSelection.shared
        let model = conversation.modelID ?? selection.model(for: agent)
        let executionMode: ChannelAgentExecutionMode? =
            agent.kind == .claude && selection.claudePermissionMode == .fullAccess
                ? .autonomous
                : nil
        let arguments = agent.interactiveArguments(
            model: model,
            resumeSessionID: sessionID,
            executionMode: executionMode
        )
        let command = ([binary] + arguments).map(Ghostty.Shell.quote).joined(separator: " ")
        let environment = [
            "PATH": ALAgentCatalog.searchDirectories.joined(separator: ":"),
        ]
        return ALAgentTerminalContinuation(
            command: command,
            cwd: cwd,
            environment: environment,
            previousState: conversation.state
        )
    }

    static func claimTerminalContinuation(for id: UUID) -> ALAgentTerminalContinuation? {
        guard let continuation = terminalContinuation(for: id) else { return nil }
        ALConversationStore.shared.setState(id, .terminal)
        return continuation
    }

    static func rollbackTerminalContinuation(
        for id: UUID,
        to previousState: ALConversation.State
    ) {
        guard ALConversationStore.shared.conversation(id)?.state == .terminal else { return }
        ALConversationStore.shared.setState(id, previousState)
    }

    static func finishTerminalContinuation(for id: UUID) {
        guard ALConversationStore.shared.conversation(id)?.state == .terminal else { return }
        ALConversationStore.shared.setState(id, .idle)
    }

    static func runBridge(agentID: String, modelID: String, prompt: String) async -> String? {
        guard let agent = ALAgentCatalog.agent(id: agentID),
              let binary = ALAgentCatalog.resolveBinary(agent) else { return nil }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-channel-bridge", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let process = ALAgentProcess(
            agent: agent, binary: binary, prompt: prompt,
            model: modelID, resumeSessionID: nil, cwd: directory.path, bridgeMode: true)
        var transcript = ""
        do {
            try await withThrowingTaskGroup(of: String?.self) { group in
                group.addTask {
                    var result = ""
                    for try await event in process.events() {
                        switch event {
                        case .transcript(let text): result = text
                        case .failed: return nil
                        case .finished(let code, _): if code != 0 { return nil }
                        case .sessionID, .availableTools: break
                        }
                    }
                    return result
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(30))
                    return nil
                }
                transcript = try await group.next()??.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                group.cancelAll()
            }
        } catch { return nil }
        return transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Start a new conversation for `prompt` and run the first turn. Returns the
    /// conversation id, or nil (a no-op) when no supported agent is installed so
    /// the caller can fall back to running one in the terminal. `cwd` pins the
    /// directory the agent is spawned in.
    @discardableResult
    static func start(prompt: String, cwd: String? = nil) -> UUID? {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let agent = ALAgentSelection.shared.agent else { return nil }

        let resolvedCwd = resolveWorkspaceDir(preferred: cwd)
        let model = ALAgentSelection.shared.model(for: agent)
        let id = ALConversationStore.shared.start(
            prompt: trimmed,
            cwd: resolvedCwd,
            agentID: agent.id,
            modelID: model
        )
        runTurn(conversationID: id, prompt: trimmed, isFirstTurn: true)
        return id
    }

    /// Send a follow-up message in an existing conversation and run a turn.
    static func send(conversationID id: UUID, message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let convo = ALConversationStore.shared.conversation(id),
              [.idle, .failed].contains(convo.state)
        else { return }

        ALConversationStore.shared.appendUser(id, text: trimmed)
        ALConversationStore.shared.setState(id, .running)
        runTurn(conversationID: id, prompt: trimmed, isFirstTurn: false)
    }

    /// Stop an in-flight turn. The partial reply (if any) is kept.
    static func cancel(conversationID id: UUID) {
        let task = tasks.removeValue(forKey: id)
        taskRuns.removeValue(forKey: id)
        task?.cancel()
        if ALConversationStore.shared.streamingText(id).isEmpty {
            ALConversationStore.shared.appendAssistant(id, text: String(localized: "[Stopped]"))
        }
        ALConversationStore.shared.setState(id, .idle)
        AdeckHUDManager.shared.finishAgentTask(
            id: id.uuidString,
            success: false,
            interrupted: true,
            message: String(localized: "Stopped")
        )
    }

    // MARK: - Turn execution

    private static func runTurn(conversationID id: UUID, prompt: String, isFirstTurn: Bool) {
        guard let convo = ALConversationStore.shared.conversation(id) else { return }
        let agent: ALAgent?
        if let agentID = convo.agentID {
            agent = ALAgentCatalog.agent(id: agentID)
        } else {
            agent = ALAgentSelection.shared.agent
        }
        guard let agent, let binary = ALAgentCatalog.resolveBinary(agent) else {
            fail(id, message: String(localized: "No supported AI agent is installed. Install one (for example Claude Code, Codex, or Cursor) and try again."))
            return
        }

        let workspace: String
        if let pinnedCwd = convo.cwd {
            guard directoryExists(pinnedCwd) else {
                fail(id, message: String(localized: "The conversation's working directory no longer exists."))
                return
            }
            workspace = pinnedCwd
        } else {
            workspace = resolveWorkspaceDir(preferred: nil)
            ALConversationStore.shared.setCwd(id, workspace)
        }

        let model = convo.modelID ?? ALAgentSelection.shared.model(for: agent)
        let modelSummary = model.isEmpty ? agent.displayName : "\(agent.displayName) · \(model)"
        AdeckHUDManager.shared.startAgentTask(
            id: id.uuidString,
            prompt: prompt,
            model: modelSummary)

        // Resume keeps the agent's own context. When it can't resume, replay the
        // conversation so a follow-up still reads as a conversation.
        let resume = agent.supportsResume ? convo.agentSessionID : nil
        let promptText = (isFirstTurn || resume != nil)
            ? prompt
            : buildBootstrapPrompt(from: convo.messages)

        let process = ALAgentProcess(
            agent: agent,
            binary: binary,
            prompt: promptText,
            model: model,
            resumeSessionID: resume,
            cwd: workspace,
            claudePermissionMode: agent.kind == .claude
                ? ALAgentSelection.shared.claudePermissionMode
                : .standard
        )

        let runID = UUID()
        let task = Task { @MainActor in
            defer {
                if taskRuns[id] == runID {
                    tasks[id] = nil
                    taskRuns[id] = nil
                }
            }

            var failure: String?
            do {
                for try await event in process.events() {
                    switch event {
                    case .sessionID(let sessionID):
                        ALConversationStore.shared.setAgentSessionID(id, sessionID)
                    case .transcript(let text):
                        ALConversationStore.shared.beginAssistantStreaming(id)
                        ALConversationStore.shared.setAssistantStreamingText(id, text)
                        AdeckHUDManager.shared.updateAgentTask(id: id.uuidString, chunk: text)
                    case .availableTools:
                        break
                    case .failed(let message):
                        failure = message
                    case .finished(let exitCode, let stderr):
                        if exitCode != 0, failure == nil {
                            failure = describeExit(exitCode: exitCode, stderr: stderr, agent: agent)
                        }
                    }
                }
            } catch is CancellationError {
                return  // cancel() already settled the UI
            } catch {
                failure = error.localizedDescription
            }

            if Task.isCancelled { return }
            finish(id, failure: failure)
        }
        taskRuns[id] = runID
        tasks[id] = task
    }

    /// Settle a finished turn: keep whatever the agent said, and make a failure
    /// visible in the transcript rather than leaving an empty bubble.
    private static func finish(_ id: UUID, failure: String?) {
        let reply = ALConversationStore.shared.streamingText(id)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let failure {
            if reply.isEmpty {
                ALConversationStore.shared.appendAssistant(id, text: failure)
            }
            ALConversationStore.shared.setState(id, .failed)
            AdeckHUDManager.shared.finishAgentTask(
                id: id.uuidString, success: false, message: reply.isEmpty ? failure : reply)
            return
        }

        if reply.isEmpty {
            ALConversationStore.shared.appendAssistant(
                id, text: String(localized: "The agent finished without a reply."))
        }
        ALConversationStore.shared.setState(id, .idle)
        AdeckHUDManager.shared.finishAgentTask(
            id: id.uuidString,
            success: true,
            message: reply.isEmpty ? String(localized: "Done") : reply)
    }

    /// Report a problem that stopped the turn before the agent ever ran.
    private static func fail(_ id: UUID, message: String) {
        ALConversationStore.shared.appendAssistant(id, text: message)
        ALConversationStore.shared.setState(id, .failed)
        AdeckHUDManager.shared.finishAgentTask(
            id: id.uuidString, success: false, message: message)
    }

    /// A non-zero exit on its own tells the user nothing, so lead with the tail
    /// of stderr, which is where these CLIs report auth and quota problems.
    private static func describeExit(exitCode: Int32, stderr: String, agent: ALAgent) -> String {
        let detail = stderr
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n")
            .suffix(6)
            .joined(separator: "\n")
        if detail.isEmpty {
            return String(
                localized: "\(agent.displayName) exited with code \(exitCode).",
                comment: "Agent CLI failed with no diagnostic output")
        }
        return detail
    }

    private static func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) &&
            isDirectory.boolValue
    }

    /// Prefer the conversation's pinned cwd, then the focused terminal, then home.
    private static func resolveWorkspaceDir(preferred: String?) -> String {
        if let preferred, directoryExists(preferred) {
            return preferred
        }
        if let pwd = ALWorkspace.current(), directoryExists(pwd) {
            return pwd
        }
        return NSHomeDirectory()
    }

    /// Replays a conversation into a single prompt, for agents that can't resume
    /// their own session.
    private static func buildBootstrapPrompt(from messages: [ALChatMessage]) -> String {
        if messages.count <= 1 {
            return messages.first?.text ?? ""
        }
        let budget = 6000
        var lines: [String] = []
        var total = 0
        for m in messages.reversed() {
            let role = m.role == .user ? "User" : "Assistant"
            let line = "\(role): \(m.text)"
            lines.append(line)
            total += line.count
            if total > budget { break }
        }
        let transcript = lines.reversed().joined(separator: "\n\n")
        return """
        This is an ongoing conversation. Reply only to the final User message, \
        using the earlier turns as context.

        \(transcript)
        """
    }
}
