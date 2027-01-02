import Foundation

@MainActor
final class MobileBotObserver: ObservableObject {
    @Published private(set) var snapshot: BotConversationSnapshot?
    @Published private(set) var sessions: [BotConversationSummary] = []
    @Published private(set) var selectedConversationID: String?
    @Published private(set) var draft = ""
    @Published private(set) var connected = false
    @Published private(set) var loading = false
    @Published private(set) var isRefreshing = false
    @Published private(set) var isShowingCachedSnapshot = false
    @Published private(set) var submitting = false
    @Published private(set) var creatingSession = false
    @Published private(set) var stopping = false
    @Published private(set) var mutatingSessionIDs: Set<String> = []
    @Published private(set) var error: String?
    @Published private(set) var selectedDeviceID: String?
    @Published private(set) var botProfiles: [RemoteBotProfile] = RemoteBotProfile.builtInDefaults
    @Published private(set) var runtimeDefaults: BotRuntimeDefaults = .empty
    @Published private(set) var executionOverridesByBot: [String: BotExecutionOverrides] = [:]
    @Published private(set) var selectedBotID: String = "assistant"

    var onUnauthorized: ((String) -> Void)?

    var availability: BotAvailability {
        if lastErrorCode == "bots_disabled" { return .unsupported }
        guard let snapshot else { return loading ? .loading : .unavailable }
        guard snapshot.hostOnline else { return .offline }
        guard snapshot.supportsBots else { return .unsupported }
        return .available
    }

    var inputDisabled: Bool {
        switch availability {
        case .available, .offline:
            return false
        case .loading, .unsupported, .unavailable:
            return true
        }
    }

    private struct PendingSubmission: Equatable {
        let conversationID: String
        let operationID: String
        let text: String
        let attachments: [CodexMobileComposerAttachment]
        let overrides: BotExecutionOverrides
        let accountID: String
        var expectedVersion: Int
        let baselineMessageCount: Int
        var dispatched: Bool = false
    }

    private struct DeviceState {
        var snapshot: BotConversationSnapshot?
        var sessions: [BotConversationSummary] = []
        var selectedConversationID: String?
        var hasExplicitSelection = false
        var botProfiles: [RemoteBotProfile] = RemoteBotProfile.builtInDefaults
        var runtimeDefaults: BotRuntimeDefaults = .empty
        var executionOverridesByBot: [String: BotExecutionOverrides] = [:]
        var selectedBotID: String = "assistant"
        var draftsByConversation: [String: String] = [:]
        var pendingSubmissions: [PendingSubmission] = []
        var deliveryQueue: [PendingSubmission] = []
    }

    private let socket = RemoteSocket()
    private var states: [String: DeviceState] = [:]
    private var deliveryTasks: [String: Task<Void, Never>] = [:]
    private var currentAPI: RemoteAPI?
    private var generation = UUID()
    private var loadRequestID: UInt64 = 0
    private var watching = false
    private var socketOpened = false
    private var watchedConversationID: String?
    private var consecutiveResyncCount = 0
    private var retryCount = 0
    private var retryTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var flushTask: Task<Void, Never>?
    private var draftStore: MobileDraftStore?
    private var offlineQueue: MobileOfflineMessageQueue?
    private var sessionCache: MobileSessionCache?
    private var deviceChannel: MobileDeviceChannelManager?
    private var deviceBotsToken: UUID?
    private var deviceStateToken: UUID?
    private var usingEncryptedChannel = false
    private var lastErrorCode: String?
    private var hydrateTask: Task<Void, Never>?
    private var persistSnapshotTask: Task<Void, Never>?
    private var persistSessionsTask: Task<Void, Never>?
    private var lastPrewarmedBotKey: String = ""

    func configureDeviceChannel(_ manager: MobileDeviceChannelManager) {
        self.deviceChannel = manager
    }

    func configurePersistence(
        draftStore: MobileDraftStore,
        offlineQueue: MobileOfflineMessageQueue,
        sessionCache: MobileSessionCache? = nil
    ) {
        self.draftStore = draftStore
        self.offlineQueue = offlineQueue
        self.sessionCache = sessionCache
    }

    func dismissError() {
        error = nil
    }

    @discardableResult
    func enqueueOfflineMessage() -> MobilePendingOutboundMessage? {
        guard let deviceID = selectedDeviceID else { return nil }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let conversationID = activeConversationID(for: deviceID)
        let queued = offlineQueue?.enqueue(
            targetKind: .bot,
            deviceID: deviceID,
            sessionID: conversationID,
            text: text
        )
        if queued != nil {
            setDraft("", deviceID: deviceID, conversationID: conversationID)
        }
        return queued
    }

    func retryOfflineMessage(id: String) {
        offlineQueue?.clearError(for: id)
        guard let deviceID = selectedDeviceID else { return }
        scheduleOfflineFlush(deviceID: deviceID, includeFailed: true)
    }

    func flushOfflineQueueIfReady(deviceID: String, includeFailed: Bool = false) async {
        guard let offlineQueue,
              let api = currentAPI,
              let currentSnapshot = states[deviceID]?.snapshot,
              currentSnapshot.hostOnline,
              currentSnapshot.supportsBots,
              !currentSnapshot.isRunning,
              !submitting else { return }

        let activeID = currentSnapshot.conversation.id
        var stoppedBecauseBusy = false

        await offlineQueue.flush(
            scope: "bot-\(deviceID)",
            includeFailed: includeFailed,
            matching: { item in
                item.targetKind == .bot
                    && item.deviceID == deviceID
                    && (item.sessionID == activeID || item.sessionID == "default")
            },
            deliver: { item in
                guard !stoppedBecauseBusy else {
                    return .failure(CancellationError())
                }
                guard let latest = self.states[deviceID]?.snapshot,
                      latest.hostOnline,
                      latest.supportsBots else {
                    return .failure(RemoteAPIError(code: "device_offline", status: 503))
                }
                if latest.isRunning {
                    // Active run started from prior item; leave remaining queued follow-ups untouched.
                    stoppedBecauseBusy = true
                    return .failure(CancellationError())
                }
                let conversationID = item.sessionID == "default" ? latest.conversation.id : item.sessionID
                guard conversationID == latest.conversation.id else {
                    stoppedBecauseBusy = true
                    return .failure(CancellationError())
                }
                do {
                    let params: [String: Any] = [
                        "conversation_id": conversationID,
                        "operation_id": item.operationID,
                        "expected_version": latest.conversation.version,
                        "text": item.text,
                    ]
                    if let _: BotMutationAcknowledgement = try await self.deviceChannel?.callDecodable(
                        deviceID: deviceID,
                        method: "bots.messages.submit",
                        params: params
                    ) {
                        // Delivered over E2EE v2 Device Channel.
                    } else {
                        let _: BotMutationAcknowledgement = try await api.request(
                            Self.messagesPath(deviceID: deviceID, conversationID: conversationID),
                            method: "POST",
                            body: [
                                "operation_id": item.operationID,
                                "expected_version": latest.conversation.version,
                                "text": item.text,
                            ]
                        )
                    }
                    await self.reload(
                        deviceID: deviceID,
                        api: api,
                        generation: self.generation,
                        conversationID: conversationID
                    )
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }
        )
        // Clear any synthetic CancellationError marker written when pausing for an active run.
        if stoppedBecauseBusy {
            for item in offlineQueue.items(targetKind: .bot, deviceID: deviceID)
            where item.lastError == CancellationError().localizedDescription {
                offlineQueue.clearError(for: item.id)
            }
        }
    }

    func start(api: RemoteAPI, deviceID: String) {
        let wantsEncrypted = deviceChannel?.supportsEncryptedChannel(deviceID: deviceID) == true
        if currentAPI === api, selectedDeviceID == deviceID, watching, usingEncryptedChannel == wantsEncrypted {
            return
        }
        stopWatching()
        currentAPI = api
        selectedDeviceID = deviceID
        usingEncryptedChannel = wantsEncrypted
        lastErrorCode = nil
        publish(deviceID: deviceID)
        watching = true
        generation = UUID()
        let current = generation
        hydrateFromCache(deviceID: deviceID, conversationID: states[deviceID]?.selectedConversationID, generation: current)
        if wantsEncrypted {
            subscribeEncryptedBots(api: api, deviceID: deviceID, generation: current)
        } else {
            socket.onMessage = { [weak self] message in
                guard let self, self.generation == current else { return }
                self.handle(message)
            }
            socket.onClose = { [weak self] _ in
                guard let self, self.generation == current else { return }
                self.scheduleReconnect()
            }
            if states[deviceID]?.snapshot != nil {
                openSocket(api: api, deviceID: deviceID)
            }
        }
        loadTask = Task { [weak self] in
            await self?.reload(deviceID: deviceID, api: api, generation: current)
        }
        Task { [weak self] in
            await self?.refreshBotProfiles()
        }
    }

    func refresh(conversationID: String? = nil) {
        guard let api = currentAPI, let deviceID = selectedDeviceID else { return }
        if let conversationID {
            var state = states[deviceID] ?? DeviceState()
            state.selectedConversationID = conversationID
            state.hasExplicitSelection = true
            states[deviceID] = state
            selectedConversationID = conversationID
            draft = currentDraft(deviceID: deviceID, conversationID: conversationID)
        }
        loadTask?.cancel()
        refreshTask?.cancel()
        refreshTask = nil
        let current = generation
        let explicitTarget = conversationID
            ?? (states[deviceID]?.hasExplicitSelection == true ? states[deviceID]?.selectedConversationID : nil)
        loadTask = Task { [weak self] in
            await self?.reload(
                deviceID: deviceID,
                api: api,
                generation: current,
                conversationID: explicitTarget
            )
        }
    }

    /// Cancels any pending reconnect backoff and reloads Bot state immediately
    /// after an iOS network outage or foreground recovery.
    func handleNetworkRestored() {
        guard watching, let api = currentAPI, let deviceID = selectedDeviceID else { return }
        retryTask?.cancel()
        retryTask = nil
        retryCount = 0
        if !usingEncryptedChannel && !connected {
            socket.close()
            socketOpened = false
            if states[deviceID]?.snapshot != nil {
                openSocket(api: api, deviceID: deviceID)
            }
        }
        refresh()
    }

    func selectSession(_ conversationID: String, botID: String? = nil) {
        guard let deviceID = selectedDeviceID else { return }
        let explicitBotID = botID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedBotID = (explicitBotID?.isEmpty == false ? explicitBotID : nil)
            ?? states[deviceID]?.sessions.first(where: { $0.id == conversationID })?.effectiveBotID
        if let resolvedBotID, !resolvedBotID.isEmpty {
            var state = states[deviceID] ?? DeviceState()
            state.selectedBotID = resolvedBotID
            states[deviceID] = state
            if selectedDeviceID == deviceID {
                selectedBotID = resolvedBotID
            }
        }
        let currentID = states[deviceID]?.selectedConversationID ?? states[deviceID]?.snapshot?.conversation.id
        guard conversationID != currentID || states[deviceID]?.hasExplicitSelection != true else { return }
        var state = states[deviceID] ?? DeviceState()
        state.selectedConversationID = conversationID
        state.hasExplicitSelection = true
        state.pendingSubmissions.removeAll { $0.conversationID != conversationID }
        states[deviceID] = state
        selectedConversationID = conversationID
        draft = currentDraft(deviceID: deviceID, conversationID: conversationID)
        consecutiveResyncCount = 0
        error = nil
        hydrateFromCache(deviceID: deviceID, conversationID: conversationID, generation: generation)
        refresh(conversationID: conversationID)
    }

    private func hydrateFromCache(deviceID: String, conversationID: String?, generation expectedGen: UUID) {
        guard let sessionCache else { return }
        hydrateTask?.cancel()
        hydrateTask = Task { [weak self] in
            async let cachedList = sessionCache.loadBotSessions(deviceID: deviceID)
            async let cachedSnap = sessionCache.loadBotSnapshot(deviceID: deviceID, conversationID: conversationID)
            let (list, snapRecord) = await (cachedList, cachedSnap)
            guard !Task.isCancelled, let self, self.generation == expectedGen, self.selectedDeviceID == deviceID else { return }
            if let list, !list.isEmpty, (self.states[deviceID]?.sessions.isEmpty ?? true) {
                var state = self.states[deviceID] ?? DeviceState()
                state.sessions = list
                self.states[deviceID] = state
                self.sessions = list
            }
            if let snapRecord {
                let currentID = self.states[deviceID]?.snapshot?.conversation.id
                let wantsSpecific = conversationID != nil && currentID != conversationID
                if self.states[deviceID]?.snapshot == nil || wantsSpecific {
                    var state = self.states[deviceID] ?? DeviceState()
                    state.snapshot = snapRecord.snapshot
                    // Only pin `selectedConversationID` when the user explicitly chose a
                    // specific conversation. On default launch (`conversationID == nil`),
                    // keep `selectedConversationID` unpinned so the live reload still
                    // fetches the remote host's newest conversation instead of getting
                    // stuck on an older cached session.
                    if let conversationID {
                        state.selectedConversationID = conversationID
                        state.hasExplicitSelection = true
                    }
                    self.states[deviceID] = state
                    self.snapshot = snapRecord.snapshot
                    self.selectedConversationID = state.selectedConversationID ?? snapRecord.snapshot.conversation.id
                    self.draft = self.currentDraft(deviceID: deviceID, conversationID: snapRecord.snapshot.conversation.id)
                    self.isShowingCachedSnapshot = true
                }
            }
        }
    }

    func selectBot(_ botID: String) {
        guard let deviceID = selectedDeviceID else { return }
        let normalized = botID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return }
        var state = states[deviceID] ?? DeviceState()
        state.selectedBotID = normalized
        states[deviceID] = state
        if selectedDeviceID == deviceID {
            selectedBotID = normalized
        }
        let botSessions = state.sessions.filter { $0.effectiveBotID == normalized }
        if let first = botSessions.first {
            selectSession(first.id)
        } else {
            Task { await createNewSession(agentID: normalized) }
        }
    }

    func refreshBotProfiles() async {
        guard let deviceID = selectedDeviceID else { return }
        guard let overview: BotOverviewResponse = try? await deviceChannel?.callDecodable(
            deviceID: deviceID,
            method: "bots.overview",
            params: [:]
        ) else { return }
        let profiles = (overview.agents ?? [])
            .filter(\.enabled)
            .sorted { lhs, rhs in
                let order: [String: Int] = ["assistant": 0, "coder": 1]
                let lRank = order[lhs.id] ?? 100
                let rRank = order[rhs.id] ?? 100
                if lRank != rRank { return lRank < rRank }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
        var state = states[deviceID] ?? DeviceState()
        if !profiles.isEmpty {
            state.botProfiles = profiles
        }
        if let defaults = overview.runtime_defaults {
            state.runtimeDefaults = defaults
        }
        states[deviceID] = state
        if selectedDeviceID == deviceID {
            if !profiles.isEmpty {
                botProfiles = profiles
            }
            if let defaults = overview.runtime_defaults {
                runtimeDefaults = defaults
            }
        }
    }

    func executionOverrides(forBotID botID: String) -> BotExecutionOverrides {
        executionOverridesByBot[botID] ?? .empty
    }

    func effectiveExecution(for bot: RemoteBotProfile) -> EffectiveBotExecution {
        EffectiveBotExecution.resolve(
            overrides: executionOverrides(forBotID: bot.id),
            bot: bot,
            conversation: snapshot?.conversation,
            runtimeDefaults: runtimeDefaults
        )
    }

    func setCoordinatorCLI(_ cli: String?, forBotID botID: String) {
        updateExecutionOverrides(forBotID: botID) { overrides in
            let next = cli?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = (next?.isEmpty == false) ? next : nil
            if overrides.coordinatorCLI != normalized {
                overrides.coordinatorCLI = normalized
                overrides.model = nil
                overrides.reasoningEffort = nil
                if let targetCLI = normalized {
                    let allowedModes = CodexMobileAgentCapabilities.forAgent(targetCLI).modes
                    if let currentMode = CodexMobilePermissionMode(rawModeValue: overrides.permissionMode),
                       !allowedModes.contains(currentMode) {
                        overrides.permissionMode = nil
                    }
                }
            }
        }
    }

    func setModel(_ modelID: String?, effort: String? = nil, forBotID botID: String) {
        updateExecutionOverrides(forBotID: botID) { overrides in
            let next = modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
            overrides.model = (next?.isEmpty == false) ? next : nil
            if let effort {
                let trimmedEffort = effort.trimmingCharacters(in: .whitespacesAndNewlines)
                overrides.reasoningEffort = trimmedEffort.isEmpty ? nil : trimmedEffort
            }
        }
    }

    func setReasoningEffort(_ effort: String?, forBotID botID: String) {
        updateExecutionOverrides(forBotID: botID) { overrides in
            let next = effort?.trimmingCharacters(in: .whitespacesAndNewlines)
            overrides.reasoningEffort = (next?.isEmpty == false) ? next : nil
        }
    }

    func setPermissionMode(_ mode: String?, forBotID botID: String) {
        updateExecutionOverrides(forBotID: botID) { overrides in
            let next = mode?.trimmingCharacters(in: .whitespacesAndNewlines)
            overrides.permissionMode = (next?.isEmpty == false) ? next : nil
        }
    }

    func setWorkspacePath(_ path: String?, forBotID botID: String) {
        updateExecutionOverrides(forBotID: botID) { overrides in
            let next = path?.trimmingCharacters(in: .whitespacesAndNewlines)
            overrides.workspacePath = (next?.isEmpty == false) ? next : nil
        }
    }

    func pendingAttachments(forOptimisticMessageID messageID: String) -> [CodexMobileComposerAttachment] {
        guard let deviceID = selectedDeviceID,
              messageID.hasPrefix("optimistic-") else { return [] }
        let opID = String(messageID.dropFirst("optimistic-".count))
        return states[deviceID]?.pendingSubmissions.first(where: { $0.operationID == opID })?.attachments ?? []
    }

    private func updateExecutionOverrides(
        forBotID botID: String,
        _ mutate: (inout BotExecutionOverrides) -> Void
    ) {
        guard let deviceID = selectedDeviceID else { return }
        var state = states[deviceID] ?? DeviceState()
        var current = state.executionOverridesByBot[botID] ?? .empty
        mutate(&current)
        if current.isEmpty {
            state.executionOverridesByBot.removeValue(forKey: botID)
        } else {
            state.executionOverridesByBot[botID] = current
        }
        states[deviceID] = state
        if selectedDeviceID == deviceID {
            executionOverridesByBot = state.executionOverridesByBot
        }
    }

    func createNewSession(agentID requestedBotID: String? = nil) async {
        guard let api = currentAPI,
              let deviceID = selectedDeviceID,
              !creatingSession,
              availability == .available
        else { return }
        let explicitBotID = requestedBotID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let botID = (explicitBotID?.isEmpty == false ? explicitBotID : nil)
            ?? states[deviceID]?.selectedBotID
            ?? selectedBotID
            ?? "assistant"
        // Avoid spawning redundant empty sessions when the current session is already blank and idle.
        if let current = snapshot,
           current.messages.isEmpty,
           current.activeRun == nil,
           current.conversation.effectiveBotID == botID {
            selectedConversationID = current.conversation.id
            states[deviceID]?.selectedConversationID = current.conversation.id
            states[deviceID]?.hasExplicitSelection = true
            return
        }
        var state = states[deviceID] ?? DeviceState()
        state.selectedBotID = botID
        states[deviceID] = state
        if selectedDeviceID == deviceID {
            selectedBotID = botID
        }
        loadTask?.cancel()
        refreshTask?.cancel()
        refreshTask = nil
        creatingSession = true
        error = nil
        defer { creatingSession = false }
        do {
            let created: BotConversationSnapshot
            if let rpc: BotConversationSnapshot = try await deviceChannel?.callDecodable(
                deviceID: deviceID,
                method: "bots.conversations.create",
                params: ["agent_id": botID]
            ) {
                created = rpc
            } else {
                created = try await api.request(
                    Self.createConversationPath(deviceID: deviceID),
                    method: "POST",
                    body: ["agent_id": botID]
                )
            }
            guard currentAPI === api else { return }
            loadRequestID &+= 1
            var state = states[deviceID] ?? DeviceState()
            state.selectedConversationID = created.conversation.id
            state.hasExplicitSelection = true
            state.pendingSubmissions.removeAll { $0.conversationID != created.conversation.id }
            states[deviceID] = state
            save(created, deviceID: deviceID)
            if let listed = try? await loadConversationList(api: api, deviceID: deviceID) {
                guard currentAPI === api else { return }
                saveSessions(listed.items, deviceID: deviceID)
            } else {
                upsertSessionSummary(from: created, deviceID: deviceID)
            }
            if watching, selectedDeviceID == deviceID {
                watchCurrentConversation(api: api, deviceID: deviceID, snapshot: created)
            }
        } catch {
            guard currentAPI === api else { return }
            if selectedDeviceID == deviceID {
                self.error = error.localizedDescription
            }
            handleUnauthorized(error)
        }
    }

    func renameSession(_ conversationID: String, title: String) async {
        guard let api = currentAPI,
              let deviceID = selectedDeviceID,
              !mutatingSessionIDs.contains(conversationID) else { return }
        mutatingSessionIDs.insert(conversationID)
        defer { mutatingSessionIDs.remove(conversationID) }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: [String: Any] = ["title": trimmed.isEmpty ? NSNull() : trimmed]
        error = nil
        do {
            let updated: BotConversationSummary
            if let rpc: BotConversationSummary = try await deviceChannel?.callDecodable(
                deviceID: deviceID,
                method: "bots.conversations.update",
                params: [
                    "conversation_id": conversationID,
                    "title": trimmed.isEmpty ? NSNull() : trimmed,
                ]
            ) {
                updated = rpc
            } else {
                updated = try await api.request(
                    Self.conversationPath(deviceID: deviceID, conversationID: conversationID),
                    method: "PATCH",
                    body: body
                )
            }
            guard currentAPI === api else { return }
            applyUpdatedSummary(updated, deviceID: deviceID)
            if let listed = try? await loadConversationList(api: api, deviceID: deviceID) {
                guard currentAPI === api else { return }
                saveSessions(listed.items, deviceID: deviceID)
            }
        } catch {
            guard currentAPI === api else { return }
            if selectedDeviceID == deviceID {
                self.error = error.localizedDescription
            }
            handleUnauthorized(error)
        }
    }

    func togglePinSession(_ session: BotConversationSummary) async {
        guard let api = currentAPI,
              let deviceID = selectedDeviceID,
              !mutatingSessionIDs.contains(session.id) else { return }
        mutatingSessionIDs.insert(session.id)
        defer { mutatingSessionIDs.remove(session.id) }
        error = nil
        do {
            let updated: BotConversationSummary
            if let rpc: BotConversationSummary = try await deviceChannel?.callDecodable(
                deviceID: deviceID,
                method: "bots.conversations.update",
                params: [
                    "conversation_id": session.id,
                    "pinned": !session.pinned,
                ]
            ) {
                updated = rpc
            } else {
                updated = try await api.request(
                    Self.conversationPath(deviceID: deviceID, conversationID: session.id),
                    method: "PATCH",
                    body: ["pinned": !session.pinned]
                )
            }
            guard currentAPI === api else { return }
            applyUpdatedSummary(updated, deviceID: deviceID)
            if let listed = try? await loadConversationList(api: api, deviceID: deviceID) {
                guard currentAPI === api else { return }
                saveSessions(listed.items, deviceID: deviceID)
            }
        } catch {
            guard currentAPI === api else { return }
            if selectedDeviceID == deviceID {
                self.error = error.localizedDescription
            }
            handleUnauthorized(error)
        }
    }

    func deleteSession(_ conversationID: String) async {
        guard let api = currentAPI,
              let deviceID = selectedDeviceID,
              !mutatingSessionIDs.contains(conversationID) else { return }
        mutatingSessionIDs.insert(conversationID)
        defer { mutatingSessionIDs.remove(conversationID) }
        loadTask?.cancel()
        refreshTask?.cancel()
        refreshTask = nil
        error = nil
        do {
            if let _: BotConversationDeleteResult = try await deviceChannel?.callDecodable(
                deviceID: deviceID,
                method: "bots.conversations.delete",
                params: ["conversation_id": conversationID]
            ) {
                // Deleted over E2EE v2 Device Channel.
            } else {
                let _: BotConversationDeleteResult = try await api.request(
                    Self.conversationPath(deviceID: deviceID, conversationID: conversationID),
                    method: "DELETE"
                )
            }
            guard currentAPI === api else { return }
            var remaining = (states[deviceID]?.sessions ?? []).filter { $0.id != conversationID }
            saveSessions(remaining, deviceID: deviceID)
            states[deviceID]?.draftsByConversation.removeValue(forKey: conversationID)
            draftStore?.remove(for: Self.draftKey(deviceID: deviceID, conversationID: conversationID))
            if let sessionCache {
                Task { await sessionCache.deleteBotSnapshot(deviceID: deviceID, conversationID: conversationID) }
            }
            states[deviceID]?.pendingSubmissions.removeAll { $0.conversationID == conversationID }
            states[deviceID]?.deliveryQueue.removeAll { $0.conversationID == conversationID }
            let wasSelected = states[deviceID]?.selectedConversationID == conversationID
                || states[deviceID]?.snapshot?.conversation.id == conversationID
            if wasSelected {
                let nextID = remaining.first?.id
                var state = states[deviceID] ?? DeviceState()
                state.selectedConversationID = nextID
                state.hasExplicitSelection = nextID != nil
                state.snapshot = nil
                states[deviceID] = state
                if selectedDeviceID == deviceID {
                    loading = true
                    selectedConversationID = nextID
                    snapshot = nil
                    draft = currentDraft(deviceID: deviceID, conversationID: nextID ?? "default")
                }
                await reload(
                    deviceID: deviceID,
                    api: api,
                    generation: generation,
                    conversationID: nextID
                )
            } else if let listed = try? await loadConversationList(api: api, deviceID: deviceID) {
                guard currentAPI === api else { return }
                remaining = listed.items
                saveSessions(remaining, deviceID: deviceID)
            }
        } catch {
            guard currentAPI === api else { return }
            if selectedDeviceID == deviceID {
                self.error = error.localizedDescription
            }
            handleUnauthorized(error)
        }
    }

    func stopWatching() {
        generation = UUID()
        watching = false
        retryTask?.cancel()
        loadTask?.cancel()
        refreshTask?.cancel()
        flushTask?.cancel()
        hydrateTask?.cancel()
        retryTask = nil
        loadTask = nil
        refreshTask = nil
        flushTask = nil
        hydrateTask = nil
        if let token = deviceBotsToken {
            deviceChannel?.unsubscribe(topic: "bots", token: token)
            deviceBotsToken = nil
        }
        if let token = deviceStateToken {
            deviceChannel?.removeStateListener(token)
            deviceStateToken = nil
        }
        usingEncryptedChannel = false
        socket.close()
        socketOpened = false
        watchedConversationID = nil
        consecutiveResyncCount = 0
        retryCount = 0
        connected = false
    }

    func stop(clear: Bool = true) {
        stopWatching()
        currentAPI = nil
        selectedDeviceID = nil
        loading = false
        submitting = false
        creatingSession = false
        stopping = false
        error = nil
        if clear {
            for task in deliveryTasks.values { task.cancel() }
            deliveryTasks.removeAll()
            states = [:]
            snapshot = nil
            sessions = []
            selectedConversationID = nil
            runtimeDefaults = .empty
            executionOverridesByBot = [:]
            draft = ""
        }
    }

    func setDraft(_ value: String) {
        guard let selectedDeviceID else {
            if draft != value {
                draft = value
            }
            return
        }
        setDraft(value, deviceID: selectedDeviceID, publish: true)
    }

    /// Updates the in-memory and debounced persistent draft WITHOUT triggering
    /// `@Published var draft` objectWillChange so typing inside `BotChatSheet`'s
    /// isolated composer host never invalidates the entire transcript view.
    func setDraftSilently(_ value: String) {
        guard let selectedDeviceID else { return }
        setDraft(value, deviceID: selectedDeviceID, publish: false)
    }

    private static func isTransientDeliveryError(_ error: Error) -> Bool {
        if let apiError = error as? RemoteAPIError {
            return ["network", "timeout", "disconnected", "device_offline", "reconnecting", "device_switched"]
                .contains(apiError.code)
        }
        if error is URLError { return true }
        return false
    }

    private func syncSubmittingState(for deviceID: String) {
        if selectedDeviceID == deviceID {
            let state = states[deviceID]
            submitting = !(state?.deliveryQueue.isEmpty ?? true) || deliveryTasks[deviceID] != nil
        }
    }

    /// Zero-wait frame-0 optimistic submit: synchronously clears the composer,
    /// appends an optimistic user message bubble, and dispatches via a per-device
    /// FIFO background queue without blocking subsequent typing or sends.
    func submit(
        text overrideText: String? = nil,
        attachments: [CodexMobileComposerAttachment] = [],
        overrides: BotExecutionOverrides = .empty,
        accountID: String = "default"
    ) async {
        guard let api = currentAPI,
              let deviceID = selectedDeviceID,
              let currentSnapshot = snapshot,
              !inputDisabled
        else { return }
        let rawText = (overrideText ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        let text = rawText.isEmpty && !attachments.isEmpty
            ? String(localized: "Please inspect the attached image.")
            : rawText
        guard !text.isEmpty || !attachments.isEmpty else { return }

        let conversationID = currentSnapshot.conversation.id
        let operationID = UUID().uuidString
        let expectedVersion = currentSnapshot.conversation.version
        let baselineRealCount = currentSnapshot.messages.filter { !$0.id.hasPrefix("optimistic-") }.count
        let submission = PendingSubmission(
            conversationID: conversationID,
            operationID: operationID,
            text: text,
            attachments: attachments,
            overrides: overrides,
            accountID: accountID,
            expectedVersion: expectedVersion,
            baselineMessageCount: baselineRealCount
        )

        var state = states[deviceID] ?? DeviceState()
        state.selectedConversationID = conversationID
        state.hasExplicitSelection = true
        state.pendingSubmissions.append(submission)
        state.deliveryQueue.append(submission)
        states[deviceID] = state

        let optimistic = BotMessage(
            id: "optimistic-" + operationID,
            ordinal: (currentSnapshot.messages.map(\.ordinal).max() ?? 0) + 1,
            role: .user,
            content: text,
            status: .pending,
            client_operation_id: operationID,
            localAttachmentCount: attachments.count
        )
        let optimisticSnapshot = BotConversationSnapshot(
            conversation: currentSnapshot.conversation,
            messages: currentSnapshot.messages + [optimistic],
            activeRun: currentSnapshot.activeRun,
            actions: currentSnapshot.actions,
            openAttentions: currentSnapshot.openAttentions,
            hostOnline: currentSnapshot.hostOnline,
            supportsBots: currentSnapshot.supportsBots
        )
        // Frame-0 commit: clear the composer draft immediately and render the bubble.
        setDraft("", deviceID: deviceID, conversationID: conversationID)
        error = nil
        save(optimisticSnapshot, deviceID: deviceID)
        startDeliveryLoopIfNeeded(deviceID: deviceID, api: api, expectedGeneration: generation)
    }

    private func startDeliveryLoopIfNeeded(
        deviceID: String,
        api: RemoteAPI,
        expectedGeneration: UUID
    ) {
        guard deliveryTasks[deviceID] == nil else {
            syncSubmittingState(for: deviceID)
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.drainDeliveryQueue(
                deviceID: deviceID,
                api: api,
                expectedGeneration: expectedGeneration
            )
        }
        deliveryTasks[deviceID] = task
        syncSubmittingState(for: deviceID)
    }

    private func drainDeliveryQueue(
        deviceID: String,
        api: RemoteAPI,
        expectedGeneration: UUID
    ) async {
        defer {
            deliveryTasks.removeValue(forKey: deviceID)
            syncSubmittingState(for: deviceID)
        }
        while !Task.isCancelled {
            guard currentAPI === api, generation == expectedGeneration else { return }
            guard var state = states[deviceID], !state.deliveryQueue.isEmpty else { return }
            // Keep follow-ups in FIFO order while a run is active. The optimistic
            // bubble is already visible; the host rejects concurrent Bot runs with
            // `bot_busy`, so wait for the run to settle before dispatching.
            if state.snapshot?.isRunning == true {
                try? await Task.sleep(for: .milliseconds(700))
                continue
            }
            let item = state.deliveryQueue.removeFirst()
            states[deviceID] = state
            let versionToSend = states[deviceID]?.snapshot?.conversation.id == item.conversationID
                ? (states[deviceID]?.snapshot?.conversation.version ?? item.expectedVersion)
                : item.expectedVersion

            do {
                var rpcParams: [String: Any] = [
                    "conversation_id": item.conversationID,
                    "operation_id": item.operationID,
                    "expected_version": versionToSend,
                    "text": item.text,
                ]
                var httpBody: [String: Any] = [
                    "operation_id": item.operationID,
                    "expected_version": versionToSend,
                    "text": item.text,
                ]
                for (key, value) in item.overrides.rpcFields {
                    rpcParams[key] = value
                    httpBody[key] = value
                }
                if item.attachments.count == 1 {
                    let payload = item.attachments[0].attachment.payload
                    rpcParams["attachment"] = payload
                    httpBody["attachment"] = payload
                } else if item.attachments.count > 1 {
                    let payloads = item.attachments.prefix(6).map(\.attachment.payload)
                    rpcParams["attachments"] = payloads
                    httpBody["attachments"] = payloads
                }

                let ack: BotMutationAcknowledgement
                if let rpcAck: BotMutationAcknowledgement = try await deviceChannel?.callDecodable(
                    deviceID: deviceID,
                    method: "bots.messages.submit",
                    params: rpcParams
                ) {
                    // Submitted over E2EE v2 Device Channel.
                    ack = rpcAck
                } else {
                    ack = try await api.request(
                        Self.messagesPath(deviceID: deviceID, conversationID: item.conversationID),
                        method: "POST",
                        body: httpBody
                    )
                }
                if !item.attachments.isEmpty {
                    let imageItems = item.attachments.filter { $0.isImage && $0.previewImage != nil && !$0.attachment.data.isEmpty }
                    if let paths = ack.attachment_paths, paths.count == item.attachments.count {
                        for (path, attachmentItem) in zip(paths, item.attachments) {
                            guard attachmentItem.isImage,
                                  let preview = attachmentItem.previewImage,
                                  !attachmentItem.attachment.data.isEmpty else { continue }
                            MobileImagePipeline.shared.seedUploadedImage(
                                accountID: item.accountID,
                                deviceID: deviceID,
                                path: path,
                                image: preview,
                                data: attachmentItem.attachment.data,
                                mimeType: attachmentItem.attachment.mediaType
                            )
                        }
                    } else if !imageItems.isEmpty {
                        MobileImagePipeline.shared.recordPendingLocalUpload(
                            accountID: item.accountID,
                            deviceID: deviceID,
                            sessionID: item.conversationID,
                            promptText: item.text,
                            payloads: imageItems.compactMap { entry in
                                guard let preview = entry.previewImage else { return nil }
                                return MobileImagePipeline.LocalUploadPayload(
                                    image: preview,
                                    data: entry.attachment.data,
                                    mimeType: entry.attachment.mediaType
                                )
                            }
                        )
                    }
                }
                guard currentAPI === api, generation == expectedGeneration else { return }
                if let idx = states[deviceID]?.pendingSubmissions.firstIndex(where: { $0.operationID == item.operationID }) {
                    states[deviceID]?.pendingSubmissions[idx].dispatched = true
                }
                let reloaded = await reload(
                    deviceID: deviceID,
                    api: api,
                    generation: expectedGeneration,
                    conversationID: item.conversationID
                )
                if !reloaded {
                    // Schedule a gentle follow-up refresh so the optimistic bubble does not stick as .pending.
                    scheduleRefresh(delay: .seconds(1), refreshSessions: false)
                }
            } catch {
                guard currentAPI === api, generation == expectedGeneration else { return }
                states[deviceID]?.pendingSubmissions.removeAll { $0.operationID == item.operationID }
                // Remove only the failed optimistic message from the current snapshot without
                // clobbering newer updates or pulling the user back from another conversation.
                if let live = states[deviceID]?.snapshot, live.conversation.id == item.conversationID {
                    let cleaned = live.messages.filter { $0.id != "optimistic-" + item.operationID }
                    save(BotConversationSnapshot(
                        conversation: live.conversation,
                        messages: cleaned,
                        activeRun: live.activeRun,
                        actions: live.actions,
                        openAttentions: live.openAttentions,
                        hostOnline: live.hostOnline,
                        supportsBots: live.supportsBots
                    ), deviceID: deviceID)
                }
                if item.attachments.isEmpty,
                   Self.isTransientDeliveryError(error),
                   let offlineQueue,
                   offlineQueue.enqueue(
                       targetKind: .bot,
                       deviceID: deviceID,
                       sessionID: item.conversationID,
                       text: item.text
                   ) != nil {
                    // Migrated cleanly to offline resend queue; remove transient bubble without clobbering draft.
                    continue
                }
                if currentDraft(deviceID: deviceID, conversationID: item.conversationID)
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    setDraft(item.text, deviceID: deviceID, conversationID: item.conversationID)
                }
                if selectedDeviceID == deviceID {
                    self.error = error.localizedDescription
                }
                if let apiError = error as? RemoteAPIError,
                   ["conversation_changed", "bot_busy", "not_found", "conversation_not_found"].contains(apiError.code) {
                    _ = await reload(
                        deviceID: deviceID,
                        api: api,
                        generation: expectedGeneration,
                        conversationID: item.conversationID,
                        preserveError: true
                    )
                } else {
                    handleUnauthorized(error)
                }
            }
        }
    }

    func cancelActiveRun() async {
        guard let api = currentAPI,
              let deviceID = selectedDeviceID,
              let conversationID = snapshot?.conversation.id,
              let run = snapshot?.activeRun,
              run.state.isActive,
              !stopping
        else { return }
        stopping = true
        error = nil
        defer { stopping = false }
        do {
            if let _: BotMutationAcknowledgement = try await deviceChannel?.callDecodable(
                deviceID: deviceID,
                method: "bots.runs.cancel",
                params: [
                    "conversation_id": conversationID,
                    "run_id": run.id,
                ]
            ) {
                // Canceled over E2EE v2 Device Channel.
            } else {
                let _: BotMutationAcknowledgement = try await api.request(
                    Self.cancelPath(conversationID: conversationID, runID: run.id),
                    method: "POST",
                    body: [:]
                )
            }
            guard currentAPI === api else { return }
            _ = await reload(
                deviceID: deviceID,
                api: api,
                generation: generation,
                conversationID: conversationID
            )
        } catch {
            guard currentAPI === api else { return }
            if selectedDeviceID == deviceID {
                self.error = error.localizedDescription
            }
            handleUnauthorized(error)
        }
    }

    func resolveAttention(
        _ attention: RemoteBotAttention,
        allow: Bool,
        answer: String? = nil
    ) async {
        guard let api = currentAPI,
              let deviceID = selectedDeviceID
        else { return }
        let decision = answer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? "reply"
            : (allow ? "allow" : "deny")
        var params: [String: Any] = [
            "attention_id": attention.id,
            "allow": allow,
            "decision": decision,
        ]
        if let answer, !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            params["answer"] = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        do {
            let _: BotMutationAcknowledgement? = try await deviceChannel?.callDecodable(
                deviceID: deviceID,
                method: "bots.attentions.resolve",
                params: params
            )
            guard currentAPI === api else { return }
            _ = await reload(
                deviceID: deviceID,
                api: api,
                generation: generation,
                conversationID: snapshot?.conversation.id
            )
        } catch {
            guard currentAPI === api else { return }
            if selectedDeviceID == deviceID {
                self.error = error.localizedDescription
            }
            handleUnauthorized(error)
        }
    }

    static func conversationsPath(deviceID: String, limit: Int = 50) -> String {
        "devices/\(deviceID)/bots/conversations?limit=\(max(1, min(limit, 100)))"
    }

    static func createConversationPath(deviceID: String) -> String {
        "devices/\(deviceID)/bots/conversations"
    }

    static func conversationPath(deviceID: String, conversationID: String) -> String {
        "devices/\(deviceID)/bots/conversations/\(conversationID)"
    }

    static func messagesPath(deviceID: String, conversationID: String? = nil) -> String {
        if let conversationID {
            return "devices/\(deviceID)/bots/conversations/\(conversationID)/messages"
        }
        return "devices/\(deviceID)/bots/messages"
    }

    static func cancelPath(conversationID: String, runID: String) -> String {
        "bots/conversations/\(conversationID)/runs/\(runID)/cancel"
    }

    func ingest(_ value: BotConversationSnapshot) {
        save(value, deviceID: value.conversation.device_id)
    }

    func ingestSessions(_ items: [BotConversationSummary], deviceID: String) {
        saveSessions(items, deviceID: deviceID)
    }

    @discardableResult
    func ingest(_ event: BotEvent) -> BotEventHandling {
        guard let deviceID = selectedDeviceID,
              let current = states[deviceID]?.snapshot,
              current.conversation.id == event.conversation_id
        else { return .ignored }
        guard event.sequence == current.eventCursor + 1 else {
            if event.sequence <= current.eventCursor { return .ignored }
            // Coalesce gap resyncs with backoff instead of firing a zero-delay reload storm.
            if refreshTask == nil {
                consecutiveResyncCount += 1
                scheduleRefresh(
                    delay: Self.resyncBackoff(attempt: consecutiveResyncCount),
                    refreshSessions: false
                )
            }
            return .resync
        }
        let conversation = BotConversation(
            id: current.conversation.id,
            device_id: current.conversation.device_id,
            agentID: current.conversation.agentID,
            title: current.conversation.title,
            version: event.conversation_version ?? current.conversation.version,
            active_run_id: current.conversation.active_run_id,
            latest_event_sequence: event.sequence,
            pinned: current.conversation.pinned,
            pinned_at: current.conversation.pinned_at,
            created_at: current.conversation.created_at,
            updated_at: current.conversation.updated_at
        )
        save(BotConversationSnapshot(
            conversation: conversation,
            messages: current.messages,
            activeRun: current.activeRun,
            actions: current.actions,
            hostOnline: current.hostOnline,
            supportsBots: current.supportsBots
        ), deviceID: deviceID)
        consecutiveResyncCount = 0
        scheduleRefresh(immediate: false)
        return .refresh
    }

    func showCached(deviceID: String) {
        selectedDeviceID = deviceID
        publish(deviceID: deviceID)
    }

    private static func draftKey(deviceID: String, conversationID: String) -> String {
        "bot::\(deviceID)::\(conversationID)"
    }

    private func activeConversationID(for deviceID: String) -> String {
        states[deviceID]?.selectedConversationID
            ?? states[deviceID]?.snapshot?.conversation.id
            ?? "default"
    }

    private func currentDraft(deviceID: String, conversationID: String) -> String {
        if let value = states[deviceID]?.draftsByConversation[conversationID] {
            return value
        }
        let key = Self.draftKey(deviceID: deviceID, conversationID: conversationID)
        if let persisted = draftStore?.value(for: key), !persisted.isEmpty {
            return persisted
        }
        return ""
    }

    private func setDraft(
        _ value: String,
        deviceID: String,
        conversationID: String? = nil,
        publish: Bool = true
    ) {
        let convID = conversationID ?? activeConversationID(for: deviceID)
        var state = states[deviceID] ?? DeviceState()
        state.draftsByConversation[convID] = value
        states[deviceID] = state
        draftStore?.setDebounced(value, for: Self.draftKey(deviceID: deviceID, conversationID: convID))
        if publish,
           selectedDeviceID == deviceID && activeConversationID(for: deviceID) == convID,
           draft != value {
            draft = value
        }
    }

    private func publish(deviceID: String) {
        let state = states[deviceID] ?? DeviceState()
        let convID = state.selectedConversationID ?? state.snapshot?.conversation.id ?? "default"
        snapshot = state.snapshot
        sessions = state.sessions
        selectedConversationID = state.selectedConversationID ?? state.snapshot?.conversation.id
        botProfiles = state.botProfiles
        runtimeDefaults = state.runtimeDefaults
        executionOverridesByBot = state.executionOverridesByBot
        selectedBotID = state.selectedBotID
            ?? state.snapshot?.conversation.effectiveBotID
            ?? "assistant"
        draft = currentDraft(deviceID: deviceID, conversationID: convID)
        error = nil
    }

    private func save(_ value: BotConversationSnapshot, deviceID: String) {
        var state = states[deviceID] ?? DeviceState()
        let convID = value.conversation.id
        var reconciled = value
        if !state.pendingSubmissions.isEmpty {
            let realMessages = value.messages.filter { !$0.id.hasPrefix("optimistic-") }
            var remainingPending: [PendingSubmission] = []
            var appendedOptimistics: [BotMessage] = []
            var nextOrdinal = (value.messages.map(\.ordinal).max() ?? 0) + 1

            for var pending in state.pendingSubmissions {
                guard pending.conversationID == convID else {
                    remainingPending.append(pending)
                    continue
                }
                let confirmedByOpID = realMessages.contains(where: {
                    $0.client_operation_id == pending.operationID
                })
                let confirmedByTailText = realMessages.count > pending.baselineMessageCount
                    && realMessages.dropFirst(pending.baselineMessageCount).contains(where: {
                        guard $0.role == .user else { return false }
                        let trimmed = $0.content.trimmingCharacters(in: .whitespacesAndNewlines)
                        if trimmed == pending.text { return true }
                        let cleaned = CodexUserPromptImageExtractor.extract(from: trimmed).cleanedText
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        return !cleaned.isEmpty && cleaned == pending.text
                    })
                if confirmedByOpID || confirmedByTailText {
                    let existing = currentDraft(deviceID: deviceID, conversationID: convID)
                    if existing.trimmingCharacters(in: .whitespacesAndNewlines) == pending.text {
                        state.draftsByConversation[convID] = ""
                        draftStore?.remove(for: Self.draftKey(deviceID: deviceID, conversationID: convID))
                    }
                    continue
                }
                pending.expectedVersion = value.conversation.version
                remainingPending.append(pending)
                // Preserve in-flight optimistic user message across concurrent reloads so it never flickers away.
                let optimisticID = "optimistic-" + pending.operationID
                if !value.messages.contains(where: { $0.id == optimisticID || $0.client_operation_id == pending.operationID }) {
                    appendedOptimistics.append(BotMessage(
                        id: optimisticID,
                        ordinal: nextOrdinal,
                        role: .user,
                        content: pending.text,
                        status: .pending,
                        client_operation_id: pending.operationID,
                        localAttachmentCount: pending.attachments.count
                    ))
                    nextOrdinal += 1
                }
            }
            state.pendingSubmissions = remainingPending
            if !appendedOptimistics.isEmpty {
                reconciled = BotConversationSnapshot(
                    conversation: value.conversation,
                    messages: value.messages + appendedOptimistics,
                    activeRun: value.activeRun,
                    actions: value.actions,
                    openAttentions: value.openAttentions,
                    hostOnline: value.hostOnline,
                    supportsBots: value.supportsBots
                )
            }
        }
        state.snapshot = reconciled
        state.selectedConversationID = convID
        if let agentID = reconciled.conversation.agentID?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !agentID.isEmpty {
            state.selectedBotID = agentID
        }
        states[deviceID] = state
        if selectedDeviceID == deviceID {
            if snapshot != reconciled { snapshot = reconciled }
            if selectedConversationID != convID { selectedConversationID = convID }
            if selectedBotID != state.selectedBotID { selectedBotID = state.selectedBotID }
            let nextDraft = currentDraft(deviceID: deviceID, conversationID: convID)
            if draft != nextDraft { draft = nextDraft }
            if isShowingCachedSnapshot { isShowingCachedSnapshot = false }
        }
        prewarmBotMarkdownIfNeeded(reconciled)
        if let sessionCache {
            let persistDelay: Duration = reconciled.isRunning ? .seconds(2) : .milliseconds(400)
            persistSnapshotTask?.cancel()
            persistSnapshotTask = Task(priority: .utility) {
                try? await Task.sleep(for: persistDelay)
                guard !Task.isCancelled else { return }
                await sessionCache.saveBotSnapshot(reconciled, deviceID: deviceID)
            }
        }
        if !submitting, reconciled.hostOnline, reconciled.supportsBots, !reconciled.isRunning,
           let offlineQueue,
           offlineQueue.items(targetKind: .bot, deviceID: deviceID).contains(where: {
               $0.lastError == nil && ($0.sessionID == convID || $0.sessionID == "default")
           }) {
            scheduleOfflineFlush(deviceID: deviceID, includeFailed: false)
        }
    }

    private func prewarmBotMarkdownIfNeeded(_ snapshot: BotConversationSnapshot) {
        let settledMessages = snapshot.messages.filter {
            $0.role != .user && $0.status != .streaming && !$0.content.isEmpty
        }
        guard !settledMessages.isEmpty else { return }
        let tail = settledMessages.suffix(12)
        let last = tail.last
        let prewarmKey = "\(snapshot.conversation.id)|\(settledMessages.count)|\(last?.id ?? ""):\(last?.revision ?? 0)"
        guard prewarmKey != lastPrewarmedBotKey else { return }
        lastPrewarmedBotKey = prewarmKey
        let texts = tail.map(\.content)
        let workingDir = snapshot.conversation.defaultWorkspace
        Task.detached(priority: .utility) {
            MarkdownRenderCache.shared.prewarm(
                markdownTexts: texts,
                workingDirectory: workingDir,
                fontSize: 15
            )
        }
    }

    private func scheduleOfflineFlush(deviceID: String, includeFailed: Bool) {
        flushTask?.cancel()
        let current = generation
        flushTask = Task { [weak self] in
            guard let self, self.generation == current else { return }
            await self.flushOfflineQueueIfReady(deviceID: deviceID, includeFailed: includeFailed)
        }
    }

    private func saveSessions(_ items: [BotConversationSummary], deviceID: String) {
        var state = states[deviceID] ?? DeviceState()
        state.sessions = items
        states[deviceID] = state
        if selectedDeviceID == deviceID, sessions != items {
            sessions = items
        }
        if let sessionCache {
            persistSessionsTask?.cancel()
            persistSessionsTask = Task {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                await sessionCache.saveBotSessions(items, deviceID: deviceID)
            }
        }
    }

    private func applyUpdatedSummary(_ updated: BotConversationSummary, deviceID: String) {
        var list = states[deviceID]?.sessions ?? []
        if let index = list.firstIndex(where: { $0.id == updated.id }) {
            list[index] = updated
            saveSessions(list, deviceID: deviceID)
        }
        if let current = states[deviceID]?.snapshot, current.conversation.id == updated.id {
            let conversation = BotConversation(
                id: current.conversation.id,
                device_id: current.conversation.device_id,
                agentID: updated.agentID ?? current.conversation.agentID,
                title: updated.title,
                version: current.conversation.version,
                active_run_id: current.conversation.active_run_id,
                latest_event_sequence: current.conversation.latest_event_sequence,
                pinned: updated.pinned,
                pinned_at: updated.pinned_at,
                created_at: current.conversation.created_at,
                updated_at: current.conversation.updated_at
            )
            save(BotConversationSnapshot(
                conversation: conversation,
                messages: current.messages,
                activeRun: current.activeRun,
                actions: current.actions,
                hostOnline: current.hostOnline,
                supportsBots: current.supportsBots
            ), deviceID: deviceID)
        }
    }

    private func upsertSessionSummary(from snapshot: BotConversationSnapshot, deviceID: String) {
        let preview = snapshot.messages
            .last(where: { !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            .map { String($0.content.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160)) }
        let updated = BotConversationSummary(
            id: snapshot.conversation.id,
            device_id: snapshot.conversation.device_id,
            agentID: snapshot.conversation.agentID,
            title: snapshot.conversation.title,
            preview: preview,
            message_count: snapshot.messages.count,
            has_active_run: snapshot.isRunning,
            active_run_state: snapshot.activeRun?.state,
            pinned: snapshot.conversation.pinned,
            pinned_at: snapshot.conversation.pinned_at,
            created_at: snapshot.conversation.created_at,
            updated_at: snapshot.conversation.updated_at
        )
        var list = states[deviceID]?.sessions ?? []
        if let index = list.firstIndex(where: { $0.id == updated.id }) {
            list[index] = updated
        } else {
            list.insert(updated, at: 0)
        }
        saveSessions(list, deviceID: deviceID)
    }

    static func resyncBackoff(attempt: Int) -> Duration {
        switch attempt {
        case ...1:
            return .milliseconds(150)
        case 2:
            return .milliseconds(500)
        case 3:
            return .seconds(1)
        case 4:
            return .seconds(2)
        case 5:
            return .seconds(5)
        default:
            return .seconds(10)
        }
    }

    func shouldSendWatchBot(for conversationID: String) -> Bool {
        !socketOpened || watchedConversationID != conversationID
    }

    func shouldResync(conversationID: String?, latestEventSequence: Int?) -> Bool {
        guard let deviceID = selectedDeviceID else { return false }
        let activeConversationID = states[deviceID]?.selectedConversationID
            ?? states[deviceID]?.snapshot?.conversation.id
        if let conversationID, let activeConversationID, conversationID != activeConversationID {
            return false
        }
        if let latestEventSequence,
           let current = states[deviceID]?.snapshot,
           conversationID == nil || current.conversation.id == conversationID,
           current.eventCursor >= latestEventSequence {
            return false
        }
        return true
    }

    private func loadConversationList(api: RemoteAPI, deviceID: String, limit: Int = 50) async throws -> BotConversationListResponse {
        if let rpc: BotConversationListResponse = try await deviceChannel?.callDecodable(
            deviceID: deviceID,
            method: "bots.conversations.list",
            params: ["limit": max(1, min(limit, 100))]
        ) {
            return rpc
        }
        return try await api.request(Self.conversationsPath(deviceID: deviceID, limit: limit))
    }

    private func subscribeEncryptedBots(api: RemoteAPI, deviceID: String, generation expectedGen: UUID) {
        guard let channel = deviceChannel else { return }
        channel.ensureConnected(deviceID: deviceID, api: api)
        let syncStatus: () -> Void = { [weak self, weak channel] in
            guard let self, let channel, self.generation == expectedGen, self.selectedDeviceID == deviceID else { return }
            let wasConnected = self.connected
            let nowConnected = channel.isEncrypted(for: deviceID)
            if self.connected != nowConnected {
                self.connected = nowConnected
            }
            if nowConnected && !wasConnected {
                // Clear stale transient network/timeout errors as soon as the encrypted channel
                // recovers and automatically re-sync so the UI never displays a green "Connected"
                // badge alongside a stale "Unable to connect" banner ("似连非连").
                let hadTransientError = self.error != nil
                    && self.lastErrorCode != "bots_disabled"
                    && self.lastErrorCode != "host_key_mismatch"
                if hadTransientError {
                    self.error = nil
                    self.lastErrorCode = nil
                }
                if hadTransientError || self.snapshot == nil || self.isShowingCachedSnapshot {
                    self.scheduleRefresh(delay: .milliseconds(150), refreshSessions: true)
                }
                Task { [weak self] in
                    await self?.refreshBotProfiles()
                }
                self.scheduleOfflineFlush(deviceID: deviceID, includeFailed: false)
            }
        }
        deviceStateToken = channel.addStateListener(syncStatus)
        deviceBotsToken = channel.subscribe(topic: "bots") { [weak self] raw in
            guard let self, self.generation == expectedGen, self.selectedDeviceID == deviceID else { return }
            guard let dict = raw as? [String: Any] else { return }
            let eventConvID = (dict["conversation_id"] as? String) ?? (dict["session_id"] as? String)
            let status = dict["status"] as? String
            let content = dict["content"] as? String
            let runID = dict["run_id"] as? String
            let activeConvID = self.states[deviceID]?.selectedConversationID
                ?? self.states[deviceID]?.snapshot?.conversation.id

            if status == "streaming", let content,
               eventConvID == nil || eventConvID == activeConvID,
               let cur = self.states[deviceID]?.snapshot,
               eventConvID == nil || cur.conversation.id == eventConvID {
                var msgs = cur.messages
                let streamingID = runID.map { "streaming-\($0)" } ?? "streaming-\(cur.conversation.id)"
                if let idx = msgs.firstIndex(where: { $0.role == .assistant && ($0.status == .streaming || $0.id == streamingID) }) {
                    let prev = msgs[idx]
                    msgs[idx] = BotMessage(
                        id: prev.id,
                        run_id: prev.run_id ?? runID,
                        ordinal: prev.ordinal,
                        role: .assistant,
                        content: content,
                        status: .streaming,
                        revision: prev.revision + 1,
                        client_operation_id: prev.client_operation_id,
                        created_at: prev.created_at,
                        updated_at: prev.updated_at
                    )
                } else {
                    let nextOrdinal = (msgs.map(\.ordinal).max() ?? 0) + 1
                    msgs.append(BotMessage(
                        id: streamingID,
                        run_id: runID,
                        ordinal: nextOrdinal,
                        role: .assistant,
                        content: content,
                        status: .streaming
                    ))
                }
                self.save(BotConversationSnapshot(
                    conversation: cur.conversation,
                    messages: msgs,
                    activeRun: cur.activeRun,
                    actions: cur.actions,
                    hostOnline: cur.hostOnline,
                    supportsBots: cur.supportsBots
                ), deviceID: deviceID)
                self.connected = true
                return
            }

            let sameConv = (eventConvID == nil || eventConvID == activeConvID)
            self.scheduleRefresh(
                delay: sameConv ? .milliseconds(120) : .milliseconds(250),
                refreshSessions: true
            )
        }
        syncStatus()
    }

    private func watchCurrentConversation(
        api: RemoteAPI,
        deviceID: String,
        snapshot: BotConversationSnapshot
    ) {
        if usingEncryptedChannel {
            watchedConversationID = snapshot.conversation.id
            return
        }
        if !socketOpened {
            openSocket(api: api, deviceID: deviceID)
            return
        }
        guard watchedConversationID != snapshot.conversation.id else { return }
        watchedConversationID = snapshot.conversation.id
        socket.send([
            "type": "watch_bot",
            "device_id": deviceID,
            "conversation_id": snapshot.conversation.id,
            "after": snapshot.eventCursor,
        ])
    }

    private func openSocket(api: RemoteAPI, deviceID: String) {
        guard let conversation = states[deviceID]?.snapshot?.conversation else { return }
        socket.open(api: api, role: "mobile")
        socketOpened = true
        watchedConversationID = conversation.id
        socket.send([
            "type": "watch_bot",
            "device_id": deviceID,
            "conversation_id": conversation.id,
            "after": conversation.latest_event_sequence,
        ])
    }

    private func handle(_ message: [String: Any]) {
        switch message["type"] as? String {
        case "pong":
            connected = true
            retryCount = 0
        case "bot_event":
            connected = true
            retryCount = 0
            var payload = message["event"] as? [String: Any] ?? message
            payload["conversation_id"] = message["conversation_id"]
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let event = try? JSONDecoder().decode(BotEvent.self, from: data)
            else { return }
            _ = ingest(event)
        case "bot_resync_required":
            connected = true
            retryCount = 0
            let conversationID = message["conversation_id"] as? String
            let latestSequence = message["latest_event_sequence"] as? Int
            guard shouldResync(
                conversationID: conversationID,
                latestEventSequence: latestSequence
            ) else { return }
            consecutiveResyncCount += 1
            scheduleRefresh(
                delay: Self.resyncBackoff(attempt: consecutiveResyncCount),
                refreshSessions: false
            )
        case "error":
            let code = message["code"] as? String ?? "network"
            if ["session_revoked", "account_disabled", "unauthorized"].contains(code) {
                stop()
                onUnauthorized?(code)
            } else {
                error = RemoteAPIError(code: code, status: 0).localizedDescription
                scheduleReconnect()
            }
        default:
            break
        }
    }

    @discardableResult
    private func reload(
        deviceID: String,
        api: RemoteAPI,
        generation expectedGeneration: UUID,
        conversationID: String? = nil,
        preserveError: Bool = false,
        refreshSessions: Bool = true
    ) async -> Bool {
        let targetConversationID = conversationID
            ?? (states[deviceID]?.hasExplicitSelection == true ? states[deviceID]?.selectedConversationID : nil)
        loadRequestID &+= 1
        let reqID = loadRequestID
        if selectedDeviceID == deviceID {
            let hasVisibleSnapshot = snapshot != nil
            loading = !hasVisibleSnapshot
            isRefreshing = hasVisibleSnapshot
        }
        defer {
            if selectedDeviceID == deviceID && loadRequestID == reqID {
                loading = false
                isRefreshing = false
            }
        }
        do {
            let value: BotConversationSnapshot
            do {
                if let rpc: BotConversationSnapshot = try await deviceChannel?.callDecodable(
                    deviceID: deviceID,
                    method: "bots.conversations.snapshot",
                    params: targetConversationID.map { ["conversation_id": $0] } ?? [:]
                ) {
                    value = rpc
                } else {
                    let path = targetConversationID.map {
                        Self.conversationPath(deviceID: deviceID, conversationID: $0)
                    } ?? "devices/\(deviceID)/bots"
                    value = try await api.request(path)
                }
            } catch let apiError as RemoteAPIError
                where targetConversationID != nil
                    && ["not_found", "conversation_not_found"].contains(apiError.code)
            {
                guard !Task.isCancelled, loadRequestID == reqID else { return false }
                states[deviceID]?.selectedConversationID = nil
                states[deviceID]?.hasExplicitSelection = false
                if let staleID = targetConversationID, let sessionCache {
                    Task { await sessionCache.deleteBotSnapshot(deviceID: deviceID, conversationID: staleID) }
                }
                if let rpc: BotConversationSnapshot = try await deviceChannel?.callDecodable(
                    deviceID: deviceID,
                    method: "bots.conversations.snapshot",
                    params: [:]
                ) {
                    value = rpc
                } else {
                    value = try await api.request("devices/\(deviceID)/bots")
                }
            }
            guard !Task.isCancelled,
                  currentAPI === api,
                  generation == expectedGeneration,
                  loadRequestID == reqID,
                  selectedDeviceID == deviceID || states[deviceID] != nil else { return false }
            if let targetConversationID,
               let latestSelection = states[deviceID]?.selectedConversationID,
               latestSelection != targetConversationID {
                return false
            }
            lastErrorCode = nil
            save(value, deviceID: deviceID)
            consecutiveResyncCount = 0
            let shouldLoadSessions = refreshSessions || (states[deviceID]?.sessions.isEmpty ?? true)
            if shouldLoadSessions,
               let listed = try? await loadConversationList(api: api, deviceID: deviceID) {
                guard !Task.isCancelled, currentAPI === api, generation == expectedGeneration else { return true }
                saveSessions(listed.items, deviceID: deviceID)
            } else {
                upsertSessionSummary(from: value, deviceID: deviceID)
            }
            if !preserveError { error = nil }
            if watching, generation == expectedGeneration, selectedDeviceID == deviceID {
                watchCurrentConversation(api: api, deviceID: deviceID, snapshot: value)
            }
            return true
        } catch is CancellationError {
            return false
        } catch let urlError as URLError where urlError.code == .cancelled {
            return false
        } catch {
            guard !Task.isCancelled,
                  currentAPI === api,
                  generation == expectedGeneration,
                  loadRequestID == reqID else { return false }
            let code = (error as? RemoteAPIError)?.code
            lastErrorCode = code
            if selectedDeviceID == deviceID {
                self.error = (code == "bots_disabled" || code == "host_key_mismatch")
                    ? nil
                    : error.localizedDescription
            }
            handleUnauthorized(error)
            return false
        }
    }

    private func scheduleRefresh(immediate: Bool) {
        scheduleRefresh(delay: immediate ? .zero : .milliseconds(120), refreshSessions: false)
    }

    private func scheduleRefresh(delay: Duration, refreshSessions: Bool) {
        guard let api = currentAPI, let deviceID = selectedDeviceID else { return }
        refreshTask?.cancel()
        let current = generation
        let conversationID = states[deviceID]?.hasExplicitSelection == true
            ? states[deviceID]?.selectedConversationID
            : nil
        refreshTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self, self.generation == current else { return }
            self.refreshTask = nil
            _ = await self.reload(
                deviceID: deviceID,
                api: api,
                generation: current,
                conversationID: conversationID,
                refreshSessions: refreshSessions
            )
        }
    }

    private func scheduleReconnect() {
        guard watching, retryTask == nil, let api = currentAPI, let deviceID = selectedDeviceID else { return }
        connected = false
        socket.close()
        socketOpened = false
        watchedConversationID = nil
        consecutiveResyncCount = 0
        retryCount += 1
        let exponent = min(retryCount - 1, 4)
        let delay = min(Double(1 << exponent), 15)
        let current = generation
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.generation == current, self.watching else { return }
            self.retryTask = nil
            if self.states[deviceID]?.snapshot != nil {
                self.openSocket(api: api, deviceID: deviceID)
            } else {
                _ = await self.reload(deviceID: deviceID, api: api, generation: current)
            }
        }
    }

    private func handleUnauthorized(_ error: Error) {
        guard let apiError = error as? RemoteAPIError, apiError.unauthorized else { return }
        stop()
        onUnauthorized?(apiError.code)
    }
}
