import AppKit
import Combine
import AdeckCore
import CoreImage.CIFilterBuiltins
import Foundation
import os.log
import Observation

/// Top-level public snapshot of a pending AdeckDaemon/remote launch task so
/// host-app handover code can inspect queued tasks across package boundaries.
public struct ChannelPendingLaunchSnapshot: Equatable, Sendable {
    public let surfaceID: String
    public let task: String
    public let agentID: String
    public let remoteSessionID: String

    public init(surfaceID: String, task: String, agentID: String, remoteSessionID: String) {
        self.surfaceID = surfaceID
        self.task = task
        self.agentID = agentID
        self.remoteSessionID = remoteSessionID
    }
}

@MainActor
final class ChannelCoordinator: ObservableObject {
    static let shared = ChannelCoordinator()

    enum ConnectionState: Equatable {
        case disabled
        case unbound
        case waitingForScan
        case connected
        case reconnecting
        case failed(String)
    }

    struct PendingRemoteLaunch {
        let task: String
        let createdAt: Date
        let agentID: String
        let remoteSessionID: String
        /// When `false` (used by update-handover recovery), recognizable prompts
        /// are surfaced as blocked prompts instead of auto-answered affirmatively.
        var allowPermissionAutoApproval: Bool = true
        /// Legacy fallback used only when screen perception is unavailable:
        /// deliver this long after the agent first reports idle.
        var readyAt: Date?
        /// Screen-perception gate state (see TerminalScreenClassifier).
        var stability = TerminalStabilityTracker()
        var promptAnswers: [String: Int] = [:]
        var lastPromptAnswerAt: Date?
        var lastAssessment: TerminalScreenAssessment?
        var lastScreenTail: String = ""
        var reportedBlockedRuleID: String?
        /// First time a known composer was seen, for the churn fallback.
        var firstReadyAt: Date?
    }

    /// How long a screen-gated launch may take (slow first-run, trust prompt,
    /// model warm-up) before we give up instead of typing into the unknown.
    static let screenGatedLaunchTimeout: TimeInterval = 45
    /// Legacy timeout when no screen can be read.
    static let legacyLaunchTimeout: TimeInterval = 15
    /// The screen must be unchanged this long before the task is delivered.
    static let launchScreenStableInterval: TimeInterval = 0.75

    private static let log = Logger(subsystem: "dev.adeck.mac", category: "channels")
    private static let enabledKey = "Channel.wechat.enabled"

    @Published private(set) var state: ConnectionState = .disabled
    @Published private(set) var qrImage: NSImage?
    @Published private(set) var boundAccountID: String?
    @Published private(set) var lastSyncAt: Date?
    @Published private(set) var agents: [ChannelAgentSnapshot] = []
    @Published private(set) var prompts: [ChannelPromptSnapshot] = []
    @Published private(set) var statusMessage: String?
    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: Self.enabledKey)
            enabled ? start() : stop()
        }
    }

    let integration = ChannelIntegration()

    private let defaults: UserDefaults
    private weak var appState: AppState?
    private var account: WeChatAccount?
    private var api: WeChatAPI?
    private var monitorTask: Task<Void, Never>?
    private var loginTask: Task<Void, Never>?
    private var snapshotRefreshTask: Task<Void, Never>?
    private var remoteLaunchRefreshTask: Task<Void, Never>?
    private var hostQueueDrainTask: Task<Void, Never>?
    private var observingAppState = false
    var remoteSnapshotHandler: ((Int, [[String: Any]], [[String: Any]], [String: Any]) -> Void)?
    var pendingRemoteLaunchTasks: [String: PendingRemoteLaunch] = [:]
    /// AdeckDaemon-owned surface IDs whose `mobileSessionIDsBySurface` binding
    /// must survive transient absence during CLI startup, empty-task launch,
    /// or process re-exec until the surface itself is closed.
    private var pinnedRemoteSurfaceIDs: Set<String> = []
    private var mobileSessionIDsBySurface: [String: String] = [:]
    /// Last observed real provider/hook conversation ID per terminal surface so
    /// in-place switches (`/clear`, `/new`, `/resume` typed directly in Terminal)
    /// monotonically bump `conversationGenerationBySurface` for remote clients.
    private var lastRealConversationIDBySurface: [String: String] = [:]
    private var conversationGenerationBySurface: [String: UInt64] = [:]
    private var remoteRevision = 0
    private var lastRemoteSnapshot = Data()
    private var contextToken = ""
    private var recentMessageIDs = Set<Int64>()
    private var agentNumbers: [String: Int] = [:]
    private var nextAgentNumber = 1
    private var promptNumbers: [UUID: Int] = [:]
    private var nextPromptNumber = 1
    var remoteSubmissionDeadlines: [String: Date] = [:]
    private var typingTask: Task<Void, Never>?
    private var loginGeneration = UUID()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.enabled = defaults.bool(forKey: Self.enabledKey)
        self.account = WeChatChannelStore.loadAccount()
        self.recentMessageIDs = Set(WeChatChannelStore.loadMessageIDs())
        self.boundAccountID = account?.accountID
        defaults.set(false, forKey: SettingsKey.weChatChannelOnline)
        defaults.set(false, forKey: SettingsKey.channelInteractiveOnline)
        defaults.set([], forKey: SettingsKey.channelRoutedHookSessions)
        state = enabled ? (account == nil ? .unbound : .reconnecting) : .disabled
    }

    func attach(appState: AppState) {
        self.appState = appState
        refreshSnapshots()
        observeAppStateChanges()
        if enabled { start() }
    }

    func start() {
        guard enabled else { state = .disabled; return }
        account = WeChatChannelStore.loadAccount()
        boundAccountID = account?.accountID
        guard let account else { state = .unbound; return }
        guard monitorTask == nil else { return }
        let api = WeChatAPI(account: account)
        self.api = api
        state = .reconnecting
        monitorTask = Task { [weak self] in await self?.monitor(api: api, account: account) }
    }

    func pendingRemoteLaunchSnapshots() -> [String: ChannelPendingLaunchSnapshot] {
        var result: [String: ChannelPendingLaunchSnapshot] = [:]
        for (surfaceID, pending) in pendingRemoteLaunchTasks {
            result[surfaceID] = ChannelPendingLaunchSnapshot(
                surfaceID: surfaceID,
                task: pending.task,
                agentID: pending.agentID,
                remoteSessionID: pending.remoteSessionID
            )
        }
        return result
    }

    func mobileSessionBindingsSnapshot() -> [String: String] {
        mobileSessionIDsBySurface
    }

    /// Cancels any queued initial task delivery for a launched child agent so
    /// stopping a run mid-launch never submits the task seconds later.
    @discardableResult
    func cancelPendingRemoteLaunch(remoteSessionID: String, surfaceID: String? = nil) -> Bool {
        let matchingKeys = pendingRemoteLaunchTasks.compactMap { key, pending -> String? in
            if pending.remoteSessionID == remoteSessionID {
                return key
            }
            if let surfaceID, !surfaceID.isEmpty, key == surfaceID {
                return key
            }
            return nil
        }
        guard !matchingKeys.isEmpty else { return false }
        for key in matchingKeys {
            pendingRemoteLaunchTasks.removeValue(forKey: key)
        }
        if pendingRemoteLaunchTasks.isEmpty {
            remoteLaunchRefreshTask?.cancel()
            remoteLaunchRefreshTask = nil
        }
        publishRemoteSnapshot()
        return true
    }

    /// Re-pin a restored AdeckDaemon child surface so remote bindings survive CLI
    /// startup, and optionally enqueue a continuation/initial task with explicit
    /// permission-approval policy (never auto-approving permissions on handover).
    func restorePinnedAdeckDaemonSurface(
        surfaceID: String,
        remoteSessionID: String,
        agentID: String,
        pendingTask: String?,
        allowPermissionAutoApproval: Bool = false
    ) {
        pinnedRemoteSurfaceIDs.insert(surfaceID)
        mobileSessionIDsBySurface[surfaceID] = remoteSessionID
        if let pendingTask, !pendingTask.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pendingRemoteLaunchTasks[surfaceID] = PendingRemoteLaunch(
                task: pendingTask,
                createdAt: Date(),
                agentID: agentID,
                remoteSessionID: remoteSessionID,
                allowPermissionAutoApproval: allowPermissionAutoApproval,
                readyAt: nil
            )
            scheduleRemoteLaunchRefresh()
        } else {
            scheduleSnapshotRefresh()
        }
    }

    func stop() {
        monitorTask?.cancel()
        monitorTask = nil
        loginTask?.cancel()
        loginTask = nil
        api = nil
        typingTask?.cancel()
        typingTask = nil
        qrImage = nil
        contextToken = ""
        defaults.set(false, forKey: SettingsKey.weChatChannelOnline)
        updateInteractiveOnlineState()
        state = enabled ? .unbound : .disabled
    }

    func shutdown() {
        hostQueueDrainTask?.cancel()
        hostQueueDrainTask = nil
        stop()
        defaults.set([], forKey: SettingsKey.channelRoutedHookSessions)
    }

    func beginBinding() {
        guard loginTask == nil else { return }
        loginGeneration = UUID()
        let generation = loginGeneration
        state = .waitingForScan
        statusMessage = nil
        loginTask = Task { [weak self] in
            guard let self else { return }
            let loginAPI = WeChatAPI()
            do {
                while !Task.isCancelled {
                    let qr = try await loginAPI.requestQRCode()
                    guard self.loginGeneration == generation else { return }
                    self.qrImage = Self.qrImage(content: qr.content)
                    do {
                        let account = try await loginAPI.waitForQRCode(qr.id)
                        guard self.loginGeneration == generation else { return }
                        try WeChatChannelStore.saveAccount(account)
                        self.account = account
                        self.boundAccountID = account.accountID
                        self.qrImage = nil
                        self.loginTask = nil
                        self.state = .reconnecting
                        self.start()
                        return
                    } catch WeChatAPIError.qrExpired { continue }
                }
            } catch is CancellationError {
                if self.loginGeneration == generation { self.loginTask = nil }
            } catch {
                guard self.loginGeneration == generation else { return }
                self.loginTask = nil
                let message = L10n.shared["channel_connection_failed"]
                Self.log.error("WeChat binding failed: \(error.localizedDescription, privacy: .public)")
                self.state = .failed(message)
                self.statusMessage = message
            }
        }
    }

    func refreshBinding() {
        loginGeneration = UUID()
        loginTask?.cancel()
        loginTask = nil
        qrImage = nil
        beginBinding()
    }

    func unbind() {
        stop()
        WeChatChannelStore.clearAll()
        account = nil
        boundAccountID = nil
        contextToken = ""
        recentMessageIDs.removeAll()
        state = enabled ? .unbound : .disabled
    }

    private func updateInteractiveOnlineState() {
        // WeChat now routes exclusively to AdeckDaemon rather than intercepting terminal prompts.
        defaults.set(false, forKey: SettingsKey.channelInteractiveOnline)
        defaults.set([], forKey: SettingsKey.channelRoutedHookSessions)
    }

    private func monitor(api: WeChatAPI, account: WeChatAccount) async {
        var failures = 0
        await processInbox()
        while !Task.isCancelled {
            do {
                let update = try await api.updates(syncBuffer: WeChatChannelStore.loadSyncBuffer())
                failures = 0
                state = .connected
                lastSyncAt = Date()
                let fresh = update.messages.filter { message in
                    guard let id = message.id else { return true }
                    return !recentMessageIDs.contains(id)
                }
                if !fresh.isEmpty {
                    var inbox = WeChatChannelStore.loadInbox()
                    inbox.append(contentsOf: fresh)
                    WeChatChannelStore.saveInbox(inbox)
                    await processInbox()
                }
                if let sync = update.syncBuffer { WeChatChannelStore.saveSyncBuffer(sync) }
            } catch is CancellationError { break }
            catch WeChatAPIError.sessionExpired {
                state = .failed(L10n.shared["channel_wechat_session_expired"])
                markChannelOfflineAndDeferPrompts()
                break
            } catch {
                failures += 1
                state = .reconnecting
                markChannelOfflineAndDeferPrompts()
                try? await Task.sleep(for: .seconds(failures >= 3 ? 30 : 3))
            }
        }
        monitorTask = nil
    }

    private func processInbox() async {
        var inbox = WeChatChannelStore.loadInbox()
        while !inbox.isEmpty, !Task.isCancelled {
            let message = inbox[0]
            if let id = message.id, recentMessageIDs.contains(id) {
                inbox.removeFirst()
                WeChatChannelStore.saveInbox(inbox)
                continue
            }
            contextToken = message.contextToken
            let replyTarget = account.map {
                ChannelReplyTarget(
                    conversation: ChannelConversationID(
                        provider: .weChat,
                        chatID: $0.userID,
                        threadID: nil
                    ),
                    messageID: nil,
                    threadRootMessageID: nil
                )
            }
            defaults.set(
                state == .connected && !contextToken.isEmpty,
                forKey: SettingsKey.weChatChannelOnline
            )
            updateInteractiveOnlineState()
            if let account, let api { await flushOutbox(api: api, account: account) }
            if let id = message.id {
                recentMessageIDs.insert(id)
                WeChatChannelStore.saveMessageIDs(Array(recentMessageIDs))
            }
            await ChannelTaskContext.$replyTarget.withValue(replyTarget) {
                await handle(message)
            }
            inbox.removeFirst()
            WeChatChannelStore.saveInbox(inbox)
        }
    }

    private func observeAppStateChanges() {
        guard !observingAppState, let appState else { return }
        observingAppState = true
        withObservationTracking {
            _ = appState.sessions
            _ = appState.permissionQueue
            _ = appState.questionQueue
            _ = appState.terminalPromptQueues
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observingAppState = false
                self.scheduleSnapshotRefresh()
                self.observeAppStateChanges()
            }
        }
    }

    private func scheduleSnapshotRefresh() {
        guard snapshotRefreshTask == nil else { return }
        snapshotRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            self.snapshotRefreshTask = nil
            self.refreshSnapshots()
        }
    }

    private func scheduleRemoteLaunchRefresh() {
        guard remoteLaunchRefreshTask == nil else { return }
        remoteLaunchRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer { self.remoteLaunchRefreshTask = nil }
            while !Task.isCancelled, !self.pendingRemoteLaunchTasks.isEmpty {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                self.refreshSnapshots()
            }
        }
    }

    private func markChannelOfflineAndDeferPrompts() {
        contextToken = ""
        defaults.set(false, forKey: SettingsKey.weChatChannelOnline)
        updateInteractiveOnlineState()
    }

    func ensureHostQueueDrainLoopRunning() {
        guard hostQueueDrainTask == nil else { return }
        hostQueueDrainTask = Task { [weak self] in
            guard let self else { return }
            defer { self.hostQueueDrainTask = nil }
            while !Task.isCancelled, !HostAgentInputQueueStore.shared.nonEmptySurfaceIDs.isEmpty {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                self.drainHostInputQueues()
            }
        }
    }

    func stopHostQueueDrainLoopIfEmpty() {
        guard HostAgentInputQueueStore.shared.nonEmptySurfaceIDs.isEmpty else { return }
        hostQueueDrainTask?.cancel()
        hostQueueDrainTask = nil
    }

    func refreshSnapshots() {
        guard let appState else { agents = []; prompts = []; return }
        let terminals = integration.terminalIdentities?() ?? []
        let liveTerminalSurfaceIDs = Set(terminals.map(\.surfaceID))
        // Prune pinned surfaces only once their Ghostty SurfaceView itself is gone
        // and no launch task is pending for them.
        pinnedRemoteSurfaceIDs = pinnedRemoteSurfaceIDs.filter { surfaceID in
            liveTerminalSurfaceIDs.contains(surfaceID) || pendingRemoteLaunchTasks[surfaceID] != nil
        }
        let snapshots = Self.discoverLocalAgents(
            terminals: terminals,
            sessions: appState.sessions)
        let activeOrPinnedSurfaces = Set(snapshots.map(\.surfaceID))
            .union(liveTerminalSurfaceIDs)
            .union(pendingRemoteLaunchTasks.keys)
            .union(pinnedRemoteSurfaceIDs)
        lastRealConversationIDBySurface = lastRealConversationIDBySurface.filter {
            activeOrPinnedSurfaces.contains($0.key)
        }
        conversationGenerationBySurface = conversationGenerationBySurface.filter {
            activeOrPinnedSurfaces.contains($0.key)
        }
        for snapshot in snapshots {
            let hookSession = snapshot.hookSessionID.flatMap { appState.sessions[$0] }
            let realID: String? = {
                if let hookID = snapshot.hookSessionID, let hookSession {
                    return hookSession.realProviderSessionId(sessionId: hookID)
                }
                return nil
            }()
            if let realID, !realID.isEmpty {
                if let previous = lastRealConversationIDBySurface[snapshot.surfaceID],
                   previous != realID {
                    conversationGenerationBySurface[snapshot.surfaceID, default: 0] &+= 1
                }
                lastRealConversationIDBySurface[snapshot.surfaceID] = realID
            }
        }
        mobileSessionIDsBySurface = Self.remoteSessionBindings(
            for: snapshots,
            existing: mobileSessionIDsBySurface,
            preserving: Set(pendingRemoteLaunchTasks.keys).union(pinnedRemoteSurfaceIDs)
        )
        for snapshot in snapshots where agentNumbers[snapshot.sessionID] == nil {
            agentNumbers[snapshot.sessionID] = nextAgentNumber
            nextAgentNumber += 1
        }
        agents = snapshots.map { snapshot in
            return ChannelAgentSnapshot(
                id: snapshot.id, shortID: "A\(agentNumbers[snapshot.sessionID] ?? 0)",
                sessionID: snapshot.sessionID, hookSessionID: snapshot.hookSessionID,
                source: snapshot.source, displayName: snapshot.displayName, title: snapshot.title,
                cwd: snapshot.cwd, status: snapshot.status, surfaceID: snapshot.surfaceID,
                coreSurfaceID: snapshot.coreSurfaceID, foregroundPID: snapshot.foregroundPID,
                agentPID: snapshot.agentPID,
                executablePath: snapshot.executablePath, lastActivity: snapshot.lastActivity,
                lastAssistantMessage: snapshot.lastAssistantMessage, interrupted: snapshot.interrupted,
                isRemote: snapshot.isRemote, remoteHostId: snapshot.remoteHostId, remoteHostName: snapshot.remoteHostName)
        }
        for agent in agents where agent.status != .idle {
            remoteSubmissionDeadlines.removeValue(forKey: agent.sessionID)
        }
        drainRemoteLaunchTasks()
        prompts = makePromptSnapshots(appState: appState)
        drainHostInputQueues()
        publishRemoteSnapshot()
        guard state == .connected else { return }
        defaults.set(
            state == .connected && !contextToken.isEmpty,
            forKey: SettingsKey.weChatChannelOnline
        )
        updateInteractiveOnlineState()
    }

    static func remoteSessionBindings(
        for agents: [ChannelAgentSnapshot],
        existing: [String: String],
        preserving surfaceIDs: Set<String> = []
    ) -> [String: String] {
        let activeSurfaceIDs = Set(agents.map(\.surfaceID)).union(surfaceIDs)
        var bindings = existing.filter { activeSurfaceIDs.contains($0.key) }
        for agent in agents where bindings[agent.surfaceID] == nil {
            bindings[agent.surfaceID] = UUID().uuidString
        }
        return bindings
    }

    static func remoteAgents(
        _ agents: [ChannelAgentSnapshot],
        sessionIDsBySurface: [String: String]
    ) -> [(agent: ChannelAgentSnapshot, sessionID: String)] {
        agents.compactMap { agent in
            sessionIDsBySurface[agent.surfaceID].map { (agent, $0) }
        }
    }

    static func remoteConversation(_ messages: [ChatMessage]) -> [[String: Any]] {
        messages
            .filter { !$0.isUser || !JSONLTailer.isInternalUserText($0.text) }
            .suffix(SessionSnapshot.conversationMessageLimit)
            .map { message in
                ["is_user": message.isUser, "text": message.text]
            }
    }

    func publishRemoteSnapshot() {
        let formatter = ISO8601DateFormatter()
        let remoteAgents = Self.remoteAgents(
            agents,
            sessionIDsBySurface: mobileSessionIDsBySurface
        )
        let agentItems: [[String: Any]] = remoteAgents.map { binding in
            let agent = binding.agent
            let session = agent.hookSessionID.flatMap { appState?.sessions[$0] }
            var item: [String: Any] = [
                "id": binding.sessionID,
                "session_id": binding.sessionID,
                "source": agent.source,
                "display_name": agent.displayName,
                "title": agent.title,
                "status": Self.remoteStatus(agent.status),
                "foreground_pid": agent.foregroundPID,
                "agent_pid": agent.agentPID,
                "last_activity": formatter.string(from: agent.lastActivity),
                "interrupted": agent.interrupted,
                "is_remote": agent.isRemote,
                "pending_launch": pendingRemoteLaunchTasks[agent.surfaceID] != nil,
                "turn_ended": session?.turnEndedAt != nil,
                "active_subagents": session?.activeSubagentCount ?? 0,
                "messages": Self.remoteConversation(session?.recentMessages ?? []),
            ]
            if let session {
                item["prompt_submitted_at"] = formatter.string(from: session.promptOrderTimestamp)
            }
            if !agent.coreSurfaceID.isEmpty {
                item["terminal_id"] = agent.surfaceID
            }
            if let remoteHostId = agent.remoteHostId { item["remote_host_id"] = remoteHostId }
            if let remoteHostName = agent.remoteHostName { item["remote_host_name"] = remoteHostName }
            if let cwd = agent.cwd { item["cwd"] = cwd }
            if let hookSessionID = agent.hookSessionID, !hookSessionID.isEmpty {
                item["hook_session_id"] = hookSessionID
            }
            if let providerSessionID = session?.providerSessionId, !providerSessionID.isEmpty {
                item["provider_session_id"] = providerSessionID
            }
            if let transcriptPath = session?.transcriptPath, !transcriptPath.isEmpty {
                item["transcript_path"] = transcriptPath
            }
            if let model = session?.model, !model.isEmpty { item["model"] = model }
            if let permissionMode = session?.permissionMode, !permissionMode.isEmpty {
                item["permission_mode"] = permissionMode
            }
            if let tool = session?.currentTool { item["current_tool"] = tool }
            if let detail = session?.toolDescription { item["tool_description"] = detail }
            if let prompt = session?.lastUserPrompt,
               !JSONLTailer.isInternalUserText(prompt) {
                item["last_user_prompt"] = prompt
            }
            if let response = session?.lastAssistantMessage { item["last_assistant_message"] = response }
            let resetGeneration = max(
                conversationGenerationBySurface[agent.surfaceID] ?? 0,
                appState?.conversationResetGeneration(forSurfaceId: agent.surfaceID) ?? 0
            )
            if resetGeneration > 0 {
                item["conversation_generation"] = Int(resetGeneration)
            }
            let hasFreshHookConversation = session != nil && (
                (session?.transcriptPath?.isEmpty == false)
                    || (session?.lastUserPrompt?.isEmpty == false)
                    || (session?.lastAssistantMessage?.isEmpty == false)
                    || !(session?.recentMessages.isEmpty ?? true)
            )
            if appState?.isSurfaceConversationCleared(agent.surfaceID) == true,
               !hasFreshHookConversation {
                item["conversation_cleared"] = true
            }
            for (k, v) in hostQueueSnapshotFields(for: agent) {
                item[k] = v
            }
            return item
        }
        let promptItems: [[String: Any]] = prompts.map { prompt in
            var item: [String: Any] = [
                "id": prompt.id.uuidString,
                "kind": prompt.kind.rawValue,
                "session_id": prompt.sessionID,
                "title": prompt.title,
                "detail": prompt.isSecret ? "" : prompt.detail,
                "options": prompt.isSecret ? [] : prompt.options,
                "is_secret": prompt.isSecret,
            ]
            guard let binding = remoteAgents.first(where: {
                $0.agent.hookSessionID == prompt.sessionID
            }) else { return nil }
            item["session_id"] = binding.sessionID
            item["agent_id"] = binding.sessionID
            // Agent Control (`agent list/read` + `resolve-prompt`) addresses
            // prompts by `prompt_id` and displays `tool_name` / `summary`.
            item["prompt_id"] = prompt.id.uuidString
            item["tool_name"] = prompt.title
            item["summary"] = prompt.detail
            return item
        }.compactMap { $0 }
        let catalog: [String: Any] = [
            "agents": (integration.availableAgents?() ?? []).map { option -> [String: Any] in
                var entry: [String: Any] = [
                    "id": option.id,
                    "display_name": option.displayName,
                    "models": option.models.map { ["id": $0.id, "display_name": $0.displayName] },
                ]
                if !option.slashCommands.isEmpty {
                    entry["slash_commands"] = option.slashCommands.map { cmd in
                        [
                            "name": cmd.name,
                            "description": cmd.description,
                            "inserts_space": cmd.insertsSpace,
                        ]
                    }
                }
                return entry
            },
            "workspaces": availableDirectories(),
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: ["agents": agentItems, "prompts": promptItems, "catalog": catalog],
            options: [.sortedKeys]
        ), data != lastRemoteSnapshot else { return }
        lastRemoteSnapshot = data
        remoteRevision += 1
        remoteSnapshotHandler?(remoteRevision, agentItems, promptItems, catalog)
    }

    func replayRemoteSnapshot() {
        lastRemoteSnapshot = Data()
        publishRemoteSnapshot()
    }

    /// Records an explicit in-place conversation reset (e.g. `/clear`, `/new`,
    /// `/reset`) for `surfaceID` so remote clients and the local desktop host
    /// drop stale conversation state immediately.
    func noteConversationReset(
        forSurfaceID surfaceID: String,
        resetAppState: Bool = false,
        refreshImmediately: Bool = true
    ) {
        guard !surfaceID.isEmpty else { return }
        if resetAppState {
            appState?.resetConversationOnSurface(surfaceID)
        }
        conversationGenerationBySurface[surfaceID, default: 0] &+= 1
        lastRealConversationIDBySurface.removeValue(forKey: surfaceID)
        integration.onConversationReset?(surfaceID)
        if refreshImmediately {
            refreshSnapshots()
        } else {
            scheduleSnapshotRefresh()
        }
    }

    func performRemoteAction(
        _ action: String,
        payload: [String: Any]
    ) -> ChannelRemoteActionOutcome {
        switch action {
        case "send_message", "interrupt", "close_session", "switch_permission_mode",
             "dismiss_overlay_and_flush", "cancel_host_queued", "promote_terminal_queue":
            guard let sessionID = payload["session_id"] as? String,
                  let expectedForegroundPID = payload["expected_foreground_pid"] as? Int,
                  let expectedAgentPID = payload["expected_agent_pid"] as? Int,
                  let agent = agents.first(where: {
                      mobileSessionIDsBySurface[$0.surfaceID] == sessionID
                          && $0.foregroundPID == expectedForegroundPID
                          && $0.agentPID == expectedAgentPID
                  }) else { return .rejected(code: "agent_target_changed") }
            if action == "dismiss_overlay_and_flush" {
                return dismissOverlayAndFlushHostQueue(for: agent)
            }
            if action == "cancel_host_queued" {
                let rawID = payload["item_id"] as? String
                let itemID = rawID.flatMap(UUID.init(uuidString:))
                return removeHostQueuedItem(surfaceID: agent.surfaceID, id: itemID)
            }
            if action == "promote_terminal_queue" {
                return promoteTerminalQueue(for: agent)
            }
            if action == "switch_permission_mode" {
                guard let rawMode = payload["mode"] as? String,
                      ["defaultMode", "acceptEdits", "plan", "fullAccess", "readOnly", "cycle"].contains(rawMode) else {
                    return .rejected(code: "invalid_permission_mode")
                }
                let switched = integration.switchPermissionMode?(
                    agent.coreSurfaceID,
                    agent.foregroundPID,
                    agent.agentPID,
                    agent.source,
                    agent.sessionID,
                    rawMode
                ) == true
                return switched
                    ? .accepted(delivery: "permission_mode_switched")
                    : .rejected(code: "unsupported_permission_mode")
            }
            if action == "interrupt" || action == "close_session" {
                remoteSubmissionDeadlines.removeValue(forKey: agent.sessionID)
                pendingRemoteLaunchTasks.removeValue(forKey: agent.surfaceID)
                if action == "close_session" {
                    HostAgentInputQueueStore.shared.clear(surfaceID: agent.surfaceID)
                    stopHostQueueDrainLoopIfEmpty()
                    let closed = integration.closeAgent?(
                        agent.coreSurfaceID, agent.foregroundPID, agent.agentPID
                    ) == true
                    return closed
                        ? .accepted(delivery: "closed")
                        : .rejected(code: "agent_close_failed")
                }
                let interrupted = integration.interruptAgent?(
                    agent.coreSurfaceID, agent.foregroundPID, agent.agentPID
                ) == true
                return interrupted
                    ? .accepted(delivery: "interrupted")
                    : .rejected(code: "agent_input_rejected")
            }
            guard let text = payload["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.utf8.count <= 8192 else {
                return .rejected(code: "invalid_agent_message")
            }
            let force = (payload["force"] as? Bool) == true
            let rawMode = (payload["delivery_mode"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let deliveryMode: AgentDeliveryMode
            if let rawMode, let parsed = AgentDeliveryMode(rawValue: rawMode) {
                deliveryMode = parsed
            } else if force {
                deliveryMode = .steer
            } else {
                deliveryMode = .normal
            }
            return submitRemoteMessage(text, to: agent, mode: deliveryMode, force: force)
        case "resolve_prompt":
            guard let rawID = payload["prompt_id"] as? String,
                  let id = UUID(uuidString: rawID),
                  let decision = payload["decision"] as? String,
                  let appState else { return .rejected(code: "agent_prompt_changed") }
            let resolved: Bool
            switch decision {
            case "allow": resolved = appState.approvePermission(id: id, always: false)
            case "always": resolved = appState.approvePermission(id: id, always: true)
            case "deny": resolved = appState.denyPermission(id: id)
            case "answer":
                guard let answer = payload["answer"] as? String,
                      answer.utf8.count <= 8192 else {
                    return .rejected(code: "invalid_agent_answer")
                }
                resolved = appState.answerQuestion(id: id, answer)
            default: return .rejected(code: "invalid_prompt_decision")
            }
            return resolved
                ? .accepted(delivery: "resolved")
                : .rejected(code: "agent_prompt_changed")
        case "answer_terminal_question":
            guard let sessionID = payload["session_id"] as? String,
                  let expectedForegroundPID = payload["expected_foreground_pid"] as? Int,
                  let expectedAgentPID = payload["expected_agent_pid"] as? Int,
                  let agent = agents.first(where: {
                      mobileSessionIDsBySurface[$0.surfaceID] == sessionID
                          && $0.foregroundPID == expectedForegroundPID
                          && $0.agentPID == expectedAgentPID
                  }) else {
                return .rejected(code: "agent_target_changed")
            }
            guard let rawAnswers = payload["answers"] as? [[String: Any]],
                  !rawAnswers.isEmpty,
                  rawAnswers.count <= 16 else {
                return .rejected(code: "invalid_agent_answer")
            }
            var parsedAnswers: [ChannelTerminalQuestionAnswer] = []
            parsedAnswers.reserveCapacity(rawAnswers.count)
            for item in rawAnswers {
                let rawIndices: [Int]
                if let ints = item["option_indices"] as? [Int] {
                    rawIndices = ints
                } else if let nums = item["option_indices"] as? [NSNumber] {
                    rawIndices = nums.map(\.intValue)
                } else {
                    rawIndices = []
                }
                let sanitizedIndices = rawIndices.filter { $0 >= 0 && $0 < 64 }
                let customText = (item["custom_text"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let customText, customText.utf8.count > 4096 {
                    return .rejected(code: "invalid_agent_answer")
                }
                let selectedLabels: [String]
                if let rawLabels = item["selected_labels"] as? [String] {
                    selectedLabels = rawLabels
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty && $0.utf8.count <= 1024 }
                } else {
                    selectedLabels = []
                }
                let isMulti = (item["is_multi_select"] as? Bool) == true
                let optionCount = (item["option_count"] as? Int)
                    ?? (item["option_count"] as? NSNumber)?.intValue
                    ?? max(0, (sanitizedIndices.max() ?? -1) + 1)
                guard !sanitizedIndices.isEmpty || !selectedLabels.isEmpty || (customText?.isEmpty == false) else {
                    return .rejected(code: "invalid_agent_answer")
                }
                parsedAnswers.append(ChannelTerminalQuestionAnswer(
                    optionIndices: sanitizedIndices,
                    selectedLabels: selectedLabels,
                    customText: (customText?.isEmpty == false) ? customText : nil,
                    isMultiSelect: isMulti,
                    optionCount: max(0, optionCount)
                ))
            }
            // Prefer native protocol resolution (OpenCode HTTP plugin, Codex
            // app-server JSON-RPC, or blocking Claude hook) whenever AdeckHUD
            // already holds a live QuestionRequest for this session.
            let candidateIDs = [agent.hookSessionID, agent.id, sessionID]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if appState?.answerPendingQuestionForSession(
                candidateSessionIDs: candidateIDs,
                answers: parsedAnswers
            ) == true {
                return .accepted(delivery: "native_question_resolved")
            }
            if let detailedHandler = integration.answerTerminalQuestionDetailed {
                switch detailedHandler(
                    agent.coreSurfaceID,
                    agent.foregroundPID,
                    agent.agentPID,
                    agent.source,
                    agent.hookSessionID ?? agent.id,
                    parsedAnswers
                ) {
                case .submitted:
                    return .accepted(delivery: "terminal_question_submitted")
                case .rejected(let code):
                    return .rejected(code: code)
                }
            }
            let submitted = integration.answerTerminalQuestion?(
                agent.coreSurfaceID,
                agent.foregroundPID,
                agent.agentPID,
                agent.source,
                agent.hookSessionID ?? agent.id,
                parsedAnswers
            ) == true
            return submitted
                ? .accepted(delivery: "terminal_question_submitted")
                : .rejected(code: "agent_input_rejected")
        case "launch":
            let allowEmptyTask = payload["allow_empty_task"] as? Bool == true
            guard let agentID = payload["agent_id"] as? String,
                  let modelID = payload["model_id"] as? String,
                  let cwd = payload["cwd"] as? String,
                  let task = payload["task"] as? String,
                  let rawMode = payload["mode"] as? String,
                  let executionMode = ChannelAgentExecutionMode(rawValue: rawMode),
                  let remoteSessionID = payload["remote_session_id"] as? String,
                  UUID(uuidString: remoteSessionID) != nil,
                  allowEmptyTask || !task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  task.utf8.count <= 8192,
                  let option = (integration.availableAgents?() ?? []).first(where: { $0.id == agentID }),
                  modelID.isEmpty || option.models.contains(where: { $0.id == modelID }) else {
                return .rejected(code: "invalid_agent_launch")
            }
            let resumeSessionID = payload["resume_session_id"] as? String
            guard resumeSessionID == nil
                    || (resumeSessionID?.isEmpty == false && (resumeSessionID?.utf8.count ?? 0) <= 512)
            else { return .rejected(code: "invalid_resume_session_id") }
            let reasoningEffort = payload["reasoning_effort"] as? String
            if let reasoningEffort,
               !["low", "medium", "high", "xhigh", "max"].contains(reasoningEffort) {
                return .rejected(code: "invalid_reasoning_effort")
            }
            let rawRunContext = payload["run_context"] as? [String: Any]
            let runContext = rawRunContext.flatMap(AgentRunContext.decode(from:))
            guard rawRunContext == nil || runContext != nil else {
                return .rejected(code: "invalid_agent_run_context")
            }
            let extraArguments: [String]
            if let rawExtra = payload["extra_arguments"] {
                guard let parsed = rawExtra as? [String],
                      parsed.count <= 64,
                      parsed.allSatisfy({ !$0.contains("\0") && $0.utf8.count <= 1_024 }) else {
                    return .rejected(code: "invalid_extra_arguments")
                }
                extraArguments = parsed
            } else {
                extraArguments = []
            }
            let environmentVariables: [String: String]
            if let rawEnv = payload["environment_variables"] {
                guard let parsed = rawEnv as? [String: String],
                      parsed.count <= 16,
                      parsed.allSatisfy({ key, value in
                          key.hasPrefix("ADECK_")
                              && key.utf8.count <= 64
                              && !key.contains("\0")
                              && value.utf8.count <= 2_048
                              && !value.contains("\0")
                      }) else {
                    return .rejected(code: "invalid_environment_variables")
                }
                environmentVariables = parsed
            } else {
                environmentVariables = [:]
            }
            let hostInAdeckDaemon = (payload["host_in_adeck-daemon"] as? Bool == true)
                || (runContext?.role == .worker)
            let conversationID = payload["conversation_id"] as? String
            let runID = payload["run_id"] as? String
            let ticketID = payload["ticket_id"] as? String
            let dispatchID = payload["dispatch_id"] as? String
            let taskTitle = payload["task_title"] as? String
            let remoteHost = (payload["remote_host"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveRemoteHost = (remoteHost?.isEmpty == false) ? remoteHost : nil
            if effectiveRemoteHost == nil {
                var isDirectory: ObjCBool = false
                guard cwd.hasPrefix("/"),
                      FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory),
                      isDirectory.boolValue else {
                    return .rejected(code: "invalid_workspace")
                }
            } else {
                guard cwd.hasPrefix("/") || cwd == "~" || cwd.hasPrefix("~/") else {
                    return .rejected(code: "invalid_workspace")
                }
            }
            let launchRequest = ChannelAgentLaunchRequest(
                agentID: agentID,
                modelID: modelID,
                cwd: cwd,
                executionMode: executionMode,
                reasoningEffort: reasoningEffort,
                resumeSessionID: resumeSessionID,
                runContext: runContext,
                extraArguments: extraArguments,
                environmentVariables: environmentVariables,
                hostInAdeckDaemon: hostInAdeckDaemon,
                conversationID: conversationID,
                runID: runID,
                ticketID: ticketID,
                dispatchID: dispatchID,
                taskTitle: taskTitle,
                remoteHost: effectiveRemoteHost
            )
            let surfaceID: String
            if let detailedLauncher = integration.launchAgentDetailed {
                switch detailedLauncher(launchRequest) {
                case .success(let createdSurfaceID):
                    surfaceID = createdSurfaceID
                case .failure(let error):
                    return .rejected(code: error.code)
                }
            } else if let createdSurfaceID = integration.launchAgent?(launchRequest) {
                surfaceID = createdSurfaceID
            } else {
                return .rejected(code: "agent_launch_failed")
            }
            mobileSessionIDsBySurface[surfaceID] = remoteSessionID
            if hostInAdeckDaemon {
                pinnedRemoteSurfaceIDs.insert(surfaceID)
            }
            // Launch consent note: launching an agent here (phone,
            // AdeckDaemon, or channels) is the user's standing authorization
            // to run it unattended. Until the task below is delivered, the
            // launch gate (drainRemoteLaunchTasks) auto-answers EVERY
            // terminal prompt affirmatively — workspace trust, hook review,
            // folder access, tool permissions — without waiting for a human.
            // The only exception is credential entry (login/API key), which
            // no keystroke can supply. Keep this note in sync with
            // TerminalScreenClassifier's launch policy.
            let trimmedTask = task.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTask.isEmpty {
                Self.log.info(
                    "Remote launch accepted for agent \(agentID, privacy: .public); terminal prompts will be auto-answered until the initial task is delivered"
                )
                pendingRemoteLaunchTasks[surfaceID] = PendingRemoteLaunch(
                    task: task,
                    createdAt: Date(),
                    agentID: agentID,
                    remoteSessionID: remoteSessionID,
                    readyAt: nil
                )
                scheduleRemoteLaunchRefresh()
            } else {
                Self.log.info(
                    "Remote interactive launch accepted for agent \(agentID, privacy: .public) with no initial task"
                )
                scheduleSnapshotRefresh()
            }
            return .accepted(delivery: "launched")
        default:
            return .rejected(code: "invalid_agent_action")
        }
    }

    static func remoteSubmissionIsReady(
        status: AgentStatus,
        deadline: Date?,
        now: Date,
        hasPendingLaunchTask: Bool = false,
        force: Bool = false
    ) -> Bool {
        guard !hasPendingLaunchTask else { return false }
        if force { return true }
        return status == .idle && (deadline.map { $0 <= now } ?? true)
    }

    private func submitRemoteMessage(
        _ text: String,
        to agent: ChannelAgentSnapshot,
        now: Date = Date(),
        mode: AgentDeliveryMode = .normal,
        force: Bool = false
    ) -> ChannelRemoteActionOutcome {
        // Explicit steer or normal/queue submission routes through the unified
        // 4-layer guarded Host delivery & staging pipeline so iOS/remote prompts
        // go straight into supporting CLI queues or stage safely on Mac Host.
        let effectiveMode: AgentDeliveryMode = force && mode == .normal ? .steer : mode
        switch deliverOrStageMessage(
            text,
            to: agent,
            mode: effectiveMode,
            allowHostStaging: true,
            now: now
        ) {
        case .delivered(let delivery):
            return .accepted(delivery: delivery)
        case .staged(let reason, _, _):
            return .accepted(delivery: "host_queued:\(reason.rawValue)")
        case .rejected(let code):
            return .rejected(code: code)
        }
    }

    /// Deliver each pending launch task only once the agent is *provably* in
    /// its input state: hook status idle, no launch blocker on screen, and
    /// the visible screen settled. Per the launch consent note at the launch
    /// site, every recognizable prompt is auto-answered affirmatively along
    /// the way (trust, hook review, folder access, permissions — see
    /// TerminalScreenClassifier); only credential entry stalls, since no
    /// keystroke can supply a secret. The task is never typed into a menu.
    private func drainRemoteLaunchTasks() {
        let now = Date()
        let expiredSurfaceIDs = pendingRemoteLaunchTasks.compactMap { surfaceID, pending in
            let timeout = integration.readAgentScreen == nil
                ? Self.legacyLaunchTimeout
                : Self.screenGatedLaunchTimeout
            return now.timeIntervalSince(pending.createdAt) >= timeout ? surfaceID : nil
        }
        for surfaceID in expiredSurfaceIDs {
            if let pending = pendingRemoteLaunchTasks.removeValue(forKey: surfaceID) {
                let stage: String
                switch pending.lastAssessment {
                case .blockedPrompt(let ruleID): stage = "blocked:\(ruleID)"
                case .autoAnswerablePrompt(let ruleID, _): stage = "prompt:\(ruleID)"
                case .working: stage = "startup_working"
                case .empty: stage = "empty_screen"
                case .readyInput, .unknown: stage = "screen_settle"
                case nil: stage = "agent_discovery"
                }
                Self.log.warning(
                    "Remote launch task dropped after timeout (agent=\(pending.agentID, privacy: .public) stage=\(stage, privacy: .public))"
                )
                integration.onRemoteLaunchEvent?(.timedOut(
                    surfaceID: surfaceID,
                    remoteSessionID: pending.remoteSessionID,
                    agentID: pending.agentID,
                    stage: stage,
                    screenTail: pending.lastScreenTail
                ))
            }
        }
        for agent in agents {
            guard var pending = pendingRemoteLaunchTasks[agent.surfaceID] else { continue }
            guard agent.status == .idle else {
                pending.stability.reset()
                pending.firstReadyAt = nil
                pending.readyAt = nil
                pendingRemoteLaunchTasks[agent.surfaceID] = pending
                continue
            }

            // Screen-perception gate. When the host can't read the screen we
            // keep the legacy idle-plus-settle behavior below.
            if let screen = integration.readAgentScreen?(
                agent.coreSurfaceID, agent.foregroundPID, agent.agentPID
            ) {
                let normalizedScreen = TerminalScreenClassifier.normalized(screen)
                if !normalizedScreen.isEmpty {
                    pending.lastScreenTail = String(normalizedScreen.suffix(800))
                }
                let assessment = TerminalScreenClassifier.assess(screenText: screen)
                pending.lastAssessment = assessment
                switch assessment {
                case .autoAnswerablePrompt(let ruleID, let keystrokes):
                    if !pending.allowPermissionAutoApproval {
                        // Safety invariant for restored sessions: never auto-approve
                        // interactive prompts; surface them for human confirmation.
                        pending.stability.reset()
                        pending.firstReadyAt = nil
                        if pending.reportedBlockedRuleID != ruleID {
                            pending.reportedBlockedRuleID = ruleID
                            integration.onRemoteLaunchEvent?(.blockedPrompt(
                                surfaceID: agent.surfaceID,
                                remoteSessionID: pending.remoteSessionID,
                                agentID: pending.agentID,
                                ruleID: ruleID,
                                screenTail: pending.lastScreenTail
                            ))
                        }
                        pendingRemoteLaunchTasks[agent.surfaceID] = pending
                        continue
                    }
                    let answers = pending.promptAnswers[ruleID, default: 0]
                    let cooledDown = pending.lastPromptAnswerAt
                        .map { now.timeIntervalSince($0) >= 1 } ?? true
                    if answers < TerminalScreenClassifier.maxAutoAnswersPerRule,
                       cooledDown,
                       integration.sendAgentKeys?(
                           agent.coreSurfaceID, agent.foregroundPID, agent.agentPID, keystrokes
                       ) == true {
                        pending.promptAnswers[ruleID] = answers + 1
                        pending.lastPromptAnswerAt = now
                        Self.log.info(
                            "Answered launch prompt \(ruleID, privacy: .public) for agent \(pending.agentID, privacy: .public)"
                        )
                    }
                    // Never deliver into a prompt, answered or not: wait for
                    // the screen it produces to settle.
                    pending.stability.reset()
                    pending.firstReadyAt = nil
                    pendingRemoteLaunchTasks[agent.surfaceID] = pending
                    continue
                case .blockedPrompt(let ruleID):
                    pending.stability.reset()
                    pending.firstReadyAt = nil
                    if pending.reportedBlockedRuleID != ruleID {
                        pending.reportedBlockedRuleID = ruleID
                        integration.onRemoteLaunchEvent?(.blockedPrompt(
                            surfaceID: agent.surfaceID,
                            remoteSessionID: pending.remoteSessionID,
                            agentID: pending.agentID,
                            ruleID: ruleID,
                            screenTail: pending.lastScreenTail
                        ))
                    }
                    pendingRemoteLaunchTasks[agent.surfaceID] = pending
                    continue
                case .empty, .working:
                    pending.stability.reset()
                    pending.firstReadyAt = nil
                    pendingRemoteLaunchTasks[agent.surfaceID] = pending
                    continue
                case .readyInput, .unknown:
                    if assessment == .readyInput {
                        if pending.firstReadyAt == nil { pending.firstReadyAt = now }
                    } else {
                        pending.firstReadyAt = nil
                    }
                    pending.stability.observe(
                        hash: TerminalScreenClassifier.stabilityHash(screen), at: now
                    )
                    // A known composer whose status line churns (clock,
                    // spinner glyph in the footer) may never hash-stable;
                    // having continuously shown the composer while idle is
                    // proof enough after a longer wait.
                    let composerSettled = assessment == .readyInput
                        && pending.firstReadyAt
                            .map { now.timeIntervalSince($0) >= 2.5 } == true
                    guard pending.stability.isStable(
                        for: Self.launchScreenStableInterval, at: now
                    ) || composerSettled else {
                        pendingRemoteLaunchTasks[agent.surfaceID] = pending
                        continue
                    }
                }
                deliverRemoteLaunchTask(pending, to: agent, now: now)
                continue
            }

            if pending.readyAt == nil {
                pending.readyAt = now.addingTimeInterval(Self.launchScreenStableInterval)
                pendingRemoteLaunchTasks[agent.surfaceID] = pending
                continue
            }
            guard let readyAt = pending.readyAt, now >= readyAt else { continue }
            deliverRemoteLaunchTask(pending, to: agent, now: now)
        }
    }

    private func deliverRemoteLaunchTask(
        _ pending: PendingRemoteLaunch,
        to agent: ChannelAgentSnapshot,
        now: Date
    ) {
        var pending = pending
        if integration.sendAgentMessage?(
            agent.coreSurfaceID,
            agent.foregroundPID,
            agent.agentPID,
            pending.task
        ) == true {
            pendingRemoteLaunchTasks.removeValue(forKey: agent.surfaceID)
            // Keep follow-up remote submissions from colliding with the
            // bracketed-paste -> Enter submission window of the launch task.
            remoteSubmissionDeadlines[agent.sessionID] = now.addingTimeInterval(3)
            integration.onRemoteLaunchEvent?(.delivered(
                surfaceID: agent.surfaceID,
                remoteSessionID: pending.remoteSessionID,
                agentID: pending.agentID
            ))
        } else {
            // Retry shortly, but require the screen to re-settle first so a
            // prompt that appeared in the meantime is seen before we type.
            pending.readyAt = now.addingTimeInterval(0.5)
            pending.stability.reset()
            pending.firstReadyAt = nil
            pendingRemoteLaunchTasks[agent.surfaceID] = pending
        }
    }

    private static func remoteStatus(_ status: AgentStatus) -> String {
        switch status {
        case .idle: return "idle"
        case .processing: return "processing"
        case .running: return "running"
        case .waitingApproval: return "waiting_approval"
        case .waitingQuestion: return "waiting_question"
        case .errored: return "errored"
        }
    }

    static func discoverLocalAgents(
        terminals: [ChannelTerminalIdentity],
        sessions: [String: SessionSnapshot]
    ) -> [ChannelAgentSnapshot] {
        let localSessions = sessions.filter { !$0.value.isRemote }
        let remoteSessions = sessions.filter { $0.value.isRemote }
        var matchedRemoteKeys = Set<String>()

        var discovered: [ChannelAgentSnapshot] = terminals.compactMap { terminal in
            // 1. Check for a remote SSH agent bound to this Adeck SSH surface.
            let isInLocalShell = terminal.executablePath.map(CLIProcessResolver.isInteractiveShell) ?? false
            let hasLiveSSHForeground = terminal.isRemoteSSH || (terminal.foregroundPID > 0 && !isInLocalShell)
            if hasLiveSSHForeground {
                let surfaceRemoteMatches = remoteSessions.filter { _, session in
                    guard session.adeckSurfaceId?.caseInsensitiveCompare(terminal.surfaceID) == .orderedSame,
                          SessionSnapshot.normalizedSupportedSource(session.source) != nil else {
                        return false
                    }
                    return true
                }
                if let hookedRemote = surfaceRemoteMatches.max(by: { lhs, rhs in
                    if lhs.value.telemetryOrigin != rhs.value.telemetryOrigin {
                        return lhs.value.telemetryOrigin == .osc7501 && rhs.value.telemetryOrigin == .hook
                    }
                    let lp = Self.statusPriority(lhs.value.status)
                    let rp = Self.statusPriority(rhs.value.status)
                    if lp != rp { return lp < rp }
                    return lhs.value.lastActivity < rhs.value.lastActivity
                }) {
                    matchedRemoteKeys.insert(hookedRemote.key)
                    let session = hookedRemote.value
                    let source = SessionSnapshot.normalizedSupportedSource(session.source) ?? session.source
                    // Bind agentPID to the local SSH client PID in this process group
                    // so `channelAgentIsCurrent` and PTY capabilities stay sound and
                    // automatically reject stale input if SSH exits back to a local shell.
                    let localSSHPID = terminal.processes.first(where: { proc in
                        let name = proc.executablePath.map { ($0 as NSString).lastPathComponent.lowercased() } ?? ""
                        return name == "ssh" || name == "adeck" || name == "ghostty"
                    })?.pid ?? terminal.foregroundPID
                    let stableID = Self.localAgentID(terminal: terminal, agentPID: localSSHPID)
                    return ChannelAgentSnapshot(
                        id: stableID, shortID: "", sessionID: stableID, hookSessionID: hookedRemote.key,
                        source: source, displayName: Self.sourceDisplayName(source),
                        title: session.sessionTitle ?? terminal.title,
                        cwd: session.cwd ?? terminal.cwd,
                        status: session.status,
                        surfaceID: terminal.surfaceID,
                        coreSurfaceID: terminal.coreSurfaceID,
                        foregroundPID: terminal.foregroundPID,
                        agentPID: localSSHPID,
                        executablePath: terminal.executablePath,
                        lastActivity: session.lastActivity,
                        lastAssistantMessage: session.lastAssistantMessage,
                        interrupted: session.interrupted,
                        isRemote: true,
                        remoteHostId: session.remoteHostId,
                        remoteHostName: session.remoteDisplayName ?? terminal.remoteHost
                    )
                }
            }

            // 2. Standard local agent discovery on this surface.
            // Prefer a process whose executable itself identifies the Agent. A
            // login/shell wrapper may mention the Agent in argv, but its PID is
            // not the hook PID. Only fall back to argv for Node-based launchers.
            let detectedProcess = terminal.processes.lazy.compactMap { process in
                Self.agentSource(
                    pid: process.pid, executablePath: process.executablePath,
                    arguments: []).map { ($0, process) }
            }.first ?? terminal.processes.lazy.filter { process in
                Self.argumentsCanIdentifyAgent(process.executablePath)
            }.compactMap { process in
                Self.agentSource(
                    pid: process.pid, executablePath: process.executablePath,
                    arguments: process.arguments).map { ($0, process) }
            }.first
            let fallbackArguments = Self.argumentsCanIdentifyAgent(terminal.executablePath)
                ? terminal.arguments : []
            let detectedSource = detectedProcess?.0 ?? Self.agentSource(
                pid: terminal.foregroundPID, executablePath: terminal.executablePath,
                arguments: fallbackArguments)
            let processPIDs = Set(terminal.processes.map(\.pid) + [terminal.foregroundPID])
            let matchingSessions = localSessions.filter { _, session in
                guard session.adeckSurfaceId?.caseInsensitiveCompare(terminal.surfaceID) == .orderedSame else {
                    return false
                }
                if session.telemetryOrigin == .osc7501 {
                    guard !isInLocalShell else { return false }
                    return SessionSnapshot.normalizedSupportedSource(session.source) != nil
                }
                guard let cliPID = session.cliPid.map(Int.init), processPIDs.contains(cliPID),
                      let hookSource = SessionSnapshot.normalizedSupportedSource(session.source) else {
                    return false
                }
                guard let detectedSource else { return true }
                return cliPID == detectedProcess?.1.pid && hookSource == detectedSource
            }
            let hooked = matchingSessions.max { lhs, rhs in
                if lhs.value.telemetryOrigin != rhs.value.telemetryOrigin {
                    return lhs.value.telemetryOrigin == .osc7501 && rhs.value.telemetryOrigin == .hook
                }
                let lhsPriority = Self.statusPriority(lhs.value.status)
                let rhsPriority = Self.statusPriority(rhs.value.status)
                if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
                return lhs.value.lastActivity < rhs.value.lastActivity
            }
            guard let source = detectedSource
                    ?? hooked.flatMap({ SessionSnapshot.normalizedSupportedSource($0.value.source) }) else {
                return nil
            }
            let agentPID = detectedProcess?.1.pid ?? hooked?.value.cliPid.map(Int.init)
                ?? terminal.foregroundPID

            let stableID = Self.localAgentID(terminal: terminal, agentPID: agentPID)
            let session = hooked?.value
            return ChannelAgentSnapshot(
                id: stableID, shortID: "", sessionID: stableID, hookSessionID: hooked?.key,
                source: source, displayName: Self.sourceDisplayName(source),
                title: session?.sessionTitle ?? terminal.title, cwd: session?.cwd ?? terminal.cwd,
                status: session?.status ?? .idle, surfaceID: terminal.surfaceID,
                coreSurfaceID: terminal.coreSurfaceID, foregroundPID: terminal.foregroundPID, agentPID: agentPID,
                executablePath: terminal.executablePath, lastActivity: session?.lastActivity ?? .distantPast,
                lastAssistantMessage: session?.lastAssistantMessage, interrupted: session?.interrupted ?? false)
        }

        // 3. Include headless remote SSH agents (e.g. running in remote tmux via
        // RemoteManager) that do not currently have an open Adeck SSH tab.
        let headlessRemotes = remoteSessions
            .filter { key, session in
                !matchedRemoteKeys.contains(key)
                    && (session.adeckSurfaceId == nil || session.adeckSurfaceId?.isEmpty == true)
                    && SessionSnapshot.normalizedSupportedSource(session.source) != nil
            }
            .sorted { $0.value.lastActivity > $1.value.lastActivity }

        for (key, session) in headlessRemotes {
            let source = SessionSnapshot.normalizedSupportedSource(session.source) ?? session.source
            let syntheticSurfaceID = "remote:\(key)"
            discovered.append(ChannelAgentSnapshot(
                id: syntheticSurfaceID,
                shortID: "",
                sessionID: syntheticSurfaceID,
                hookSessionID: key,
                source: source,
                displayName: Self.sourceDisplayName(source),
                title: session.sessionTitle ?? session.displayName,
                cwd: session.cwd,
                status: session.status,
                surfaceID: syntheticSurfaceID,
                coreSurfaceID: "",
                foregroundPID: 0,
                agentPID: 0,
                executablePath: nil,
                lastActivity: session.lastActivity,
                lastAssistantMessage: session.lastAssistantMessage,
                interrupted: session.interrupted,
                isRemote: true,
                remoteHostId: session.remoteHostId,
                remoteHostName: session.remoteDisplayName ?? session.remoteHostId
            ))
        }

        return discovered
    }

    private static func agentSource(
        pid: Int,
        executablePath: String?,
        arguments: [String]
    ) -> String? {
        CLIProcessResolver.currentAgentSource(
            activeHookSource: nil, foregroundPID: pid,
            foregroundExecutablePath: executablePath, foregroundArguments: arguments)
    }

    private static func argumentsCanIdentifyAgent(_ executablePath: String?) -> Bool {
        guard let executablePath else { return false }
        let name = (executablePath as NSString).lastPathComponent.lowercased()
        return ["node", "nodejs", "bun", "deno", "python", "python3"].contains(name)
    }

    private func makePromptSnapshots(appState: AppState) -> [ChannelPromptSnapshot] {
        let agentBySession = Dictionary(uniqueKeysWithValues: agents.compactMap { agent in
            agent.hookSessionID.map { ($0, agent.shortID) }
        })
        var result = appState.permissionQueue.compactMap { request -> ChannelPromptSnapshot? in
            let sessionID = request.event.sessionId ?? "default"
            guard agentBySession[sessionID] != nil else { return nil }
            return ChannelPromptSnapshot(
                id: request.id, shortID: "", kind: .permission, sessionID: sessionID,
                agentShortID: agentBySession[sessionID],
                title: request.event.toolName ?? L10n.shared["channel_permission_title"],
                detail: request.event.toolDescription ?? "", options: [], isSecret: false)
        }
        result += appState.questionQueue.compactMap { request -> ChannelPromptSnapshot? in
            let sessionID = request.event.sessionId ?? "default"
            guard agentBySession[sessionID] != nil else { return nil }
            let options = request.askUserQuestionState?.items.first?.payload.options
                ?? request.question.options ?? []
            return ChannelPromptSnapshot(
                id: request.id, shortID: "", kind: .question, sessionID: sessionID,
                agentShortID: agentBySession[sessionID],
                title: request.question.header ?? L10n.shared["channel_question_title"],
                detail: request.question.isSecret ? L10n.shared["channel_secret_question"] : request.question.question,
                options: request.question.isSecret ? [] : options, isSecret: request.question.isSecret)
        }
        for value in result where promptNumbers[value.id] == nil {
            promptNumbers[value.id] = nextPromptNumber
            nextPromptNumber += 1
        }
        return result.map { value in
            ChannelPromptSnapshot(
                id: value.id, shortID: (value.kind == .permission ? "P" : "Q")
                    + String(promptNumbers[value.id] ?? 0),
                kind: value.kind, sessionID: value.sessionID, agentShortID: value.agentShortID,
                title: value.title, detail: value.detail, options: value.options, isSecret: value.isSecret)
        }
    }

    private func handle(_ message: WeChatInboundMessage) async {
        guard !message.contextToken.isEmpty else { return }
        if let handler = integration.onWeChatInboundMessage {
            await handler(message.text, message.hasUnsupportedMedia)
        } else if message.text.isEmpty, message.hasUnsupportedMedia {
            await sendWeChatText(L10n.shared["channel_media_unsupported"])
        }
    }

    func setWeChatTyping(_ active: Bool) async {
        guard let api, let account, !contextToken.isEmpty else { return }
        if active {
            guard typingTask == nil else { return }
            let token = contextToken
            typingTask = Task {
                while !Task.isCancelled {
                    await api.setTyping(to: account.userID, contextToken: token, active: true)
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                }
            }
        } else {
            typingTask?.cancel()
            typingTask = nil
            await api.setTyping(to: account.userID, contextToken: contextToken, active: false)
        }
    }

    func sendWeChatText(_ text: String) async {
        guard let account, let api, !contextToken.isEmpty else { return }
        let chunks = Self.split(text, limit: 3500)
        for (index, chunk) in chunks.enumerated() {
            do {
                try await api.sendText(to: account.userID, contextToken: contextToken, text: chunk)
            } catch {
                var outbox = WeChatChannelStore.loadOutbox()
                outbox.append(contentsOf: chunks[index...].map {
                    WeChatChannelStore.OutboxItem(id: UUID(), text: $0, createdAt: Date())
                })
                WeChatChannelStore.saveOutbox(Array(outbox.suffix(100)))
                return
            }
        }
    }

    private func flushOutbox(api: WeChatAPI, account: WeChatAccount) async {
        var remaining: [WeChatChannelStore.OutboxItem] = []
        let outbox = WeChatChannelStore.loadOutbox()
        for (index, item) in outbox.enumerated() {
            do { try await api.sendText(to: account.userID, contextToken: contextToken, text: item.text) }
            catch {
                remaining.append(contentsOf: outbox[index...])
                break
            }
        }
        WeChatChannelStore.saveOutbox(remaining)
    }

    private func availableDirectories() -> [String] {
        Array(Set((integration.availableDirectories?() ?? []) + agents.compactMap(\.cwd))).sorted()
    }

    private static func sourceDisplayName(_ source: String) -> String {
        switch SessionSnapshot.normalizedSupportedSource(source) ?? source {
        case "claude": return "Claude Code"
        case "codex": return "Codex"
        case "traecli": return "TraeCli"
        case "cursor-cli": return "Cursor Agent"
        case "gemini": return "Gemini CLI"
        case "google-antigravity", "antigravity", "agy": return "Antigravity"
        case "opencode": return "OpenCode"
        default: return source
        }
    }

    private static func localAgentID(terminal: ChannelTerminalIdentity, agentPID: Int) -> String {
        "local:\(terminal.surfaceID.lowercased()):\(agentPID)"
    }

    private static func statusPriority(_ status: AgentStatus) -> Int {
        switch status {
        case .waitingApproval, .waitingQuestion: return 4
        case .running: return 3
        case .processing: return 2
        case .errored: return 1
        case .idle: return 0
        }
    }

    static func split(_ text: String, limit: Int) -> [String] {
        guard text.count > limit else { return [text] }
        var result: [String] = []
        var remaining = text[...]
        while !remaining.isEmpty {
            let end = remaining.index(remaining.startIndex, offsetBy: min(limit, remaining.count))
            let prefix = remaining[..<end]
            let split: Substring.Index
            if let newline = prefix.lastIndex(of: "\n"), newline > remaining.startIndex {
                split = remaining.index(after: newline)
            } else {
                split = end
            }
            result.append(String(remaining[..<split]))
            remaining = remaining[split...]
        }
        return result
    }

    private static func qrImage(content: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(content.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let representation = NSCIImageRep(ciImage: output)
        let image = NSImage(size: representation.size)
        image.addRepresentation(representation)
        image.isTemplate = false
        return image
    }
}
