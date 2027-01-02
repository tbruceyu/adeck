import Foundation

@MainActor
final class MobileAgentObserver: ObservableObject {
    enum ConnectionPhase: Equatable, Sendable {
        case idle
        case connecting
        case connected
        case reconnecting
    }

    @Published private(set) var agents: [RemoteAgent] = [] {
        didSet {
            var nextByID: [String: RemoteAgent] = Dictionary(minimumCapacity: agents.count)
            var nextIdentitySet: Set<String> = Set(minimumCapacity: agents.count)
            for agent in agents {
                nextByID[agent.id] = agent
                nextIdentitySet.insert(
                    "\(agent.device_id)|\(agent.session_id)|\(agent.hook_session_id ?? "")|\(agent.provider_session_id ?? "")|\(agent.transcript_path ?? "")"
                )
            }
            agentsByID = nextByID
            if nextIdentitySet != liveSessionIdentityKeys {
                liveSessionIdentityKeys = nextIdentitySet
                archivedSessionsCache.removeAll(keepingCapacity: true)
            }
        }
    }
    @Published private(set) var savedSessions: [SavedAgentSessionRecord] = [] {
        didSet {
            if savedSessions != oldValue {
                archivedSessionsCache.removeAll(keepingCapacity: true)
            }
        }
    }
    @Published private(set) var syncedHistoryByDevice: [String: [RemoteHistorySessionSummary]] = [:] {
        didSet {
            if syncedHistoryByDevice != oldValue {
                archivedSessionsCache.removeAll(keepingCapacity: true)
            }
        }
    }
    @Published private(set) var isSyncingHistory = false
    @Published private(set) var prompts: [RemoteAgentPrompt] = []
    @Published private(set) var catalogs: [String: RemoteAgentCatalog] = [:]
    @Published private(set) var connected = false
    @Published private(set) var connectionPhase: ConnectionPhase = .idle
    @Published private(set) var hasReceivedInitialSnapshot = false
    @Published private(set) var isShowingCachedSnapshot = false
    @Published private(set) var isSyncingSnapshot = false
    @Published private(set) var error: String?
    /// Last optimistic prompt ID whose auto-resume launch RPC settled after a
    /// saved-to-live view transition, allowing an already-mounted live thread
    /// view to advance its carried-over bubble from `.sending` to `.sent`.
    @Published private(set) var lastSettledOptimisticID: String?

    /// O(1) lookup table synchronized with `agents` so thread detail views avoid
    /// linear scans over `agents` on every render.
    private(set) var agentsByID: [String: RemoteAgent] = [:]

    func agent(id: String) -> RemoteAgent? {
        agentsByID[id]
    }

    var onUnauthorized: ((String) -> Void)?
    var deviceNameProvider: ((String) -> String)?

    private struct PromptOrderTrack {
        var timestamp: String
        var lastPromptKey: String?
        var userMessageCount: Int
    }

    private let socket = RemoteSocket()
    private var drafts: [String: String] = [:]
    private var stablePromptOrderBySession: [String: PromptOrderTrack] = [:]
    private var liveSessionIdentityKeys: Set<String> = []
    private var executionDetailCache: [String: RemoteAgentExecutionDetail] = [:]
    private var executionDetailFingerprintByKey: [String: String] = [:]
    private var executionDetailLastActivity: [String: String] = [:]
    private var executionDetailOrder: [String] = []
    private var archivedSessionsCache: [String: (deviceName: String, records: [SavedAgentSessionRecord])] = [:]
    private var timelineStateCache: [String: AgentThreadTimelineState] = [:]
    private var serializedSendTails: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    private var followUpFlushGate = CodexMobileFollowUpFlushGate()
    private var followUpFlushTasks: [String: Task<Void, Never>] = [:]
    private var followUpFlushTargets: [String: Date] = [:]
    private var activeFollowUpHandlers: [String: (token: UUID, deliver: @MainActor (CodexMobileQueuedFollowUp, RemoteAgent) -> Void)] = [:]
    private static let maxCachedDetails = 30

    private var retryTask: Task<Void, Never>?
    private var retryCount = 0
    private var socketOpened = false
    private var flushTask: Task<Void, Never>?
    private var rawDecodeTask: Task<Void, Never>?
    private var offlineFlushTask: Task<Void, Never>?
    private var snapshotPersistTasks: [String: Task<Void, Never>] = [:]
    private var detailPersistTasks: [String: Task<Void, Never>] = [:]
    private var historySyncTasks: [String: Task<Void, Never>] = [:]
    private var syncedHistorySignatureByDevice: [String: Int64] = [:]
    private var cachedDetailSessionIDsByDevice: [String: Set<String>] = [:] {
        didSet { archivedSessionsCache.removeAll(keepingCapacity: true) }
    }
    /// Logical session identifiers observed in an active/executing state during
    /// the current app run, keyed by `device_id`. Never auto-evicted within the
    /// current run so executing threads stay pinned in the left sidebar even
    /// after settling to idle or leaving the live snapshot.
    private(set) var runPinnedSessionTokensByDevice: [String: Set<String>] = [:]
    /// Latest live snapshot for every session observed executing during this
    /// app run, used as a fallback ended record if it exits live `agents`
    /// before history sync catches up.
    private var runPinnedSnapshotsByDevice: [String: [String: (agent: RemoteAgent, lastSeenAt: Date)]] = [:]
    private var hydrateTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var generation = UUID()
    private var currentAPI: RemoteAPI?
    private var watchedDeviceIDs: [String] = []
    private var encryptedWatchedDeviceIDs: [String] = []
    private var legacyWatchedDeviceIDs: [String] = []
    private var snapshots: [String: RemoteAgentDeviceSnapshot] = [:]
    private var pendingSnapshots: [String: RemoteAgentDeviceSnapshot] = [:]
    private var pendingRawSnapshots: [String: (data: Data, fallbackDeviceID: String)] = [:]
    private var awaitingFreshSnapshotDevices: Set<String> = []
    private var hydratedSavedSessionsDevices: Set<String> = []
    private var draftStore: MobileDraftStore?
    private var offlineQueue: MobileOfflineMessageQueue?
    private var attentionInbox: MobileAttentionInboxStore?
    private var quickCommands: MobileQuickCommandsStore?
    private var sessionCache: MobileSessionCache?
    private var deviceChannel: MobileDeviceChannelManager?
    private var deviceAgentsToken: UUID?
    private var deviceStateToken: UUID?

    func configureDeviceChannel(_ manager: MobileDeviceChannelManager) {
        self.deviceChannel = manager
    }

    func configurePersistence(
        draftStore: MobileDraftStore,
        offlineQueue: MobileOfflineMessageQueue,
        attentionInbox: MobileAttentionInboxStore,
        quickCommands: MobileQuickCommandsStore,
        sessionCache: MobileSessionCache? = nil
    ) {
        self.draftStore = draftStore
        self.offlineQueue = offlineQueue
        self.attentionInbox = attentionInbox
        self.quickCommands = quickCommands
        self.sessionCache = sessionCache
    }

    func ingestHistorySummariesForTesting(
        _ summaries: [RemoteHistorySessionSummary],
        deviceID: String
    ) {
        syncedHistoryByDevice[deviceID] = summaries
    }

    /// Archived / historical sessions for `deviceID` that are NOT currently in the live `agents` list,
    /// combining locally cached `savedSessions` with the lightweight machine-wide `syncedHistoryByDevice`
    /// index synced via `agents.history`, deduplicated by logical session identity.
    func archivedSessions(for deviceID: String) -> [SavedAgentSessionRecord] {
        let deviceName = deviceNameProvider?(deviceID) ?? deviceID
        if let cached = archivedSessionsCache[deviceID], cached.deviceName == deviceName {
            return cached.records
        }

        let liveAgents = agents.filter { $0.device_id == deviceID }
        let liveSessionIDs = Set(liveAgents.map(\.session_id))
        var liveStableTokens = Set<String>()
        var liveTokenlessAgents: [RemoteAgent] = []
        for live in liveAgents {
            let tokens = live.stableIdentityTokens
            if tokens.isEmpty {
                liveTokenlessAgents.append(live)
            } else {
                liveStableTokens.formUnion(tokens)
            }
        }
        let cachedDetailIDs = cachedDetailSessionIDsByDevice[deviceID] ?? []

        var allCandidates: [SavedAgentSessionRecord] = savedSessions.filter { record in
            record.deviceID == deviceID && !record.agent.isBotExecutionRecord
        }

        if let synced = syncedHistoryByDevice[deviceID], !synced.isEmpty {
            allCandidates.reserveCapacity(allCandidates.count + synced.count)
            for item in synced where !item.isBotExecutionRecord {
                let key = "\(deviceID)::\(item.session_id)"
                let hasDetail = executionDetailCache[key] != nil || cachedDetailIDs.contains(item.session_id)
                allCandidates.append(SavedAgentSessionRecord(
                    deviceID: deviceID,
                    sessionID: item.session_id,
                    deviceName: deviceName,
                    agent: item.toRemoteAgent(deviceID: deviceID),
                    lastSeenLiveAt: item.lastModifiedDate,
                    hasCachedDetail: hasDetail
                ))
            }
        }

        let candidates = allCandidates.filter { record in
            guard !liveSessionIDs.contains(record.sessionID) else {
                return false
            }
            let tokens = record.agent.stableIdentityTokens
            if !tokens.isEmpty {
                if !liveStableTokens.isDisjoint(with: tokens) {
                    return false
                }
                if liveTokenlessAgents.isEmpty {
                    return true
                }
                return !liveTokenlessAgents.contains { live in
                    live.representsSameLogicalSession(as: record.agent)
                }
            }
            return !liveAgents.contains { live in
                live.representsSameLogicalSession(as: record.agent)
            }
        }

        // Collapse duplicate archived rows representing the same ended conversation
        // in O(N) average time using session_id and stable-token indices, preserving
        // exact `representsSameLogicalSession` fallback semantics for tokenless rows.
        var deduplicated: [SavedAgentSessionRecord] = []
        deduplicated.reserveCapacity(candidates.count)
        var indexBySessionID: [String: Int] = Dictionary(minimumCapacity: candidates.count)
        var indexByStableToken: [String: Int] = Dictionary(minimumCapacity: candidates.count * 2)
        var tokenlessIndices: [Int] = []

        func indexRecord(_ record: SavedAgentSessionRecord, at index: Int, tokens: Set<String>) {
            indexBySessionID[record.sessionID] = index
            if !tokens.isEmpty {
                for token in tokens {
                    indexByStableToken[token] = index
                }
            } else if !tokenlessIndices.contains(index) {
                tokenlessIndices.append(index)
            }
        }

        for record in candidates {
            let tokens = record.agent.stableIdentityTokens
            var matchedIndex = indexBySessionID[record.sessionID]
            if matchedIndex == nil, !tokens.isEmpty {
                for token in tokens {
                    if let idx = indexByStableToken[token] {
                        matchedIndex = idx
                        break
                    }
                }
                if matchedIndex == nil && !tokenlessIndices.isEmpty {
                    for idx in tokenlessIndices where deduplicated[idx].agent.representsSameLogicalSession(as: record.agent) {
                        matchedIndex = idx
                        break
                    }
                }
            } else if matchedIndex == nil {
                matchedIndex = deduplicated.firstIndex {
                    $0.agent.representsSameLogicalSession(as: record.agent)
                }
            }

            if let existingIndex = matchedIndex {
                let existing = deduplicated[existingIndex]
                let merged: SavedAgentSessionRecord
                if Self.shouldPreferArchivedRecord(record, over: existing) {
                    merged = Self.mergeArchivedRecord(primary: record, secondary: existing)
                } else {
                    merged = Self.mergeArchivedRecord(primary: existing, secondary: record)
                }
                deduplicated[existingIndex] = merged
                indexBySessionID[record.sessionID] = existingIndex
                indexBySessionID[existing.sessionID] = existingIndex
                let mergedTokens = merged.agent.stableIdentityTokens
                indexRecord(merged, at: existingIndex, tokens: mergedTokens)
                if !mergedTokens.isEmpty {
                    tokenlessIndices.removeAll { $0 == existingIndex }
                }
            } else {
                let newIndex = deduplicated.count
                deduplicated.append(record)
                indexRecord(record, at: newIndex, tokens: tokens)
            }
        }

        // Precompute sort timestamps once (Schwartzian transform) instead of inside the comparator.
        let keyed = deduplicated.map { record in
            (
                record: record,
                date: record.agent.promptOrderDate,
                rawTimestamp: record.agent.effectivePromptSubmittedAt
            )
        }
        let sorted = keyed.sorted { lhs, rhs in
            if lhs.date != rhs.date {
                return lhs.date > rhs.date
            }
            if lhs.rawTimestamp != rhs.rawTimestamp {
                return lhs.rawTimestamp > rhs.rawTimestamp
            }
            return lhs.record.agent.id < rhs.record.agent.id
        }.map(\.record)

        archivedSessionsCache[deviceID] = (deviceName: deviceName, records: sorted)
        return sorted
    }

    private static func mergeArchivedRecord(
        primary: SavedAgentSessionRecord,
        secondary: SavedAgentSessionRecord
    ) -> SavedAgentSessionRecord {
        let p = primary.agent
        let s = secondary.agent
        let mergedTranscript = (p.transcript_path?.isEmpty == false) ? p.transcript_path : s.transcript_path
        let mergedProviderSID = (p.provider_session_id?.isEmpty == false) ? p.provider_session_id : s.provider_session_id
        let mergedHasDetail = primary.hasCachedDetail || secondary.hasCachedDetail
        if mergedTranscript == p.transcript_path
            && mergedProviderSID == p.provider_session_id
            && mergedHasDetail == primary.hasCachedDetail {
            return primary
        }
        let mergedAgent = RemoteAgent(
            id: p.id,
            session_id: p.session_id,
            device_id: p.device_id,
            source: p.source,
            display_name: p.display_name,
            title: p.title,
            cwd: p.cwd ?? s.cwd,
            status: p.status,
            terminal_id: p.terminal_id,
            foreground_pid: p.foreground_pid,
            agent_pid: p.agent_pid,
            current_tool: p.current_tool,
            tool_description: p.tool_description,
            last_user_prompt: p.last_user_prompt,
            last_assistant_message: p.last_assistant_message,
            messages: p.messages,
            last_activity: p.last_activity,
            prompt_submitted_at: p.prompt_submitted_at,
            interrupted: p.interrupted,
            is_remote: p.is_remote,
            remote_host_id: p.remote_host_id,
            remote_host_name: p.remote_host_name,
            model: p.model,
            reasoning_effort: p.reasoning_effort,
            permission_mode: p.permission_mode,
            provider_id: p.provider_id,
            provider_name: p.provider_name,
            origin: p.origin,
            hook_session_id: p.hook_session_id,
            provider_session_id: mergedProviderSID,
            transcript_path: mergedTranscript,
            conversation_generation: p.conversation_generation,
            conversation_cleared: p.conversation_cleared,
            pending_launch: p.pending_launch
        )
        return SavedAgentSessionRecord(
            deviceID: primary.deviceID,
            sessionID: primary.sessionID,
            deviceName: primary.deviceName,
            agent: mergedAgent,
            lastSeenLiveAt: max(primary.lastSeenLiveAt, secondary.lastSeenLiveAt),
            hasCachedDetail: mergedHasDetail
        )
    }

    private static func shouldPreferArchivedRecord(
        _ candidate: SavedAgentSessionRecord,
        over existing: SavedAgentSessionRecord
    ) -> Bool {
        if candidate.hasCachedDetail != existing.hasCachedDetail {
            return candidate.hasCachedDetail
        }
        if candidate.agent.last_activity != existing.agent.last_activity {
            return candidate.agent.last_activity > existing.agent.last_activity
        }
        return candidate.lastSeenLiveAt > existing.lastSeenLiveAt
    }

    func savedSession(agentID: String) -> SavedAgentSessionRecord? {
        if let saved = savedSessions.first(where: { $0.agent.id == agentID }) {
            return saved
        }
        for (deviceID, items) in syncedHistoryByDevice {
            if let match = items.first(where: { "\($0.source)::\($0.session_id)" == agentID || "\(deviceID)::history::\($0.source)::\($0.session_id)" == agentID }) {
                let key = "\(deviceID)::\(match.session_id)"
                let hasDetail = executionDetailCache[key] != nil
                    || (cachedDetailSessionIDsByDevice[deviceID]?.contains(match.session_id) == true)
                return SavedAgentSessionRecord(
                    deviceID: deviceID,
                    sessionID: match.session_id,
                    deviceName: deviceNameProvider?(deviceID) ?? deviceID,
                    agent: match.toRemoteAgent(deviceID: deviceID),
                    lastSeenLiveAt: match.lastModifiedDate,
                    hasCachedDetail: hasDetail
                )
            }
        }
        for (deviceID, entries) in runPinnedSnapshotsByDevice {
            if let match = entries.values.first(where: { $0.agent.id == agentID }) {
                let key = "\(deviceID)::\(match.agent.session_id)"
                let hasDetail = executionDetailCache[key] != nil
                    || (cachedDetailSessionIDsByDevice[deviceID]?.contains(match.agent.session_id) == true)
                return SavedAgentSessionRecord(
                    deviceID: deviceID,
                    sessionID: match.agent.session_id,
                    deviceName: deviceNameProvider?(deviceID) ?? deviceID,
                    agent: match.agent.asEndedSnapshot(),
                    lastSeenLiveAt: match.lastSeenAt,
                    hasCachedDetail: hasDetail
                )
            }
        }
        return nil
    }

    /// Registers a historical session returned by `sessions.search` into the in-memory
    /// synced history index so `CodexThreadDetailView` can open and fetch its turns via
    /// `agents.detail` even if it predates the initial `agents.history` window.
    func registerTransientHistorySession(
        _ summary: RemoteHistorySessionSummary,
        deviceID: String
    ) -> String {
        var existing = syncedHistoryByDevice[deviceID] ?? []
        if !existing.contains(where: { $0.session_id == summary.session_id && $0.source == summary.source }) {
            existing.append(summary)
            syncedHistoryByDevice[deviceID] = existing
            archivedSessionsCache.removeValue(forKey: deviceID)
        }
        return "\(deviceID)::history::\(summary.source)::\(summary.session_id)"
    }

    /// Returns logical session tokens for all sessions observed executing during
    /// the current app run on `deviceID`.
    func runPinnedTokens(for deviceID: String) -> Set<String> {
        runPinnedSessionTokensByDevice[deviceID] ?? []
    }

    /// Returns fallback ended session records for sessions that were observed
    /// executing during the current app run on `deviceID` and are no longer in
    /// the live `agents` list, ensuring they never disappear from the sidebar
    /// during this app run even before remote history sync catches up.
    func runPinnedFallbackRecords(for deviceID: String) -> [SavedAgentSessionRecord] {
        guard let entries = runPinnedSnapshotsByDevice[deviceID], !entries.isEmpty else {
            return []
        }
        let deviceName = deviceNameProvider?(deviceID) ?? deviceID
        let liveAgents = agents.filter { $0.device_id == deviceID }
        let liveSessionIDs = Set(liveAgents.map(\.session_id))
        var liveStableTokens = Set<String>()
        for live in liveAgents {
            liveStableTokens.formUnion(live.stableIdentityTokens)
        }
        let cachedDetailIDs = cachedDetailSessionIDsByDevice[deviceID] ?? []

        var records: [SavedAgentSessionRecord] = []
        records.reserveCapacity(entries.count)
        for (_, entry) in entries {
            let agent = entry.agent
            guard !agent.isBotExecutionRecord else { continue }
            if liveSessionIDs.contains(agent.session_id) { continue }
            let tokens = agent.stableIdentityTokens
            if !tokens.isEmpty && !liveStableTokens.isDisjoint(with: tokens) { continue }
            if liveAgents.contains(where: { $0.representsSameLogicalSession(as: agent) }) { continue }

            let key = "\(deviceID)::\(agent.session_id)"
            let hasDetail = executionDetailCache[key] != nil || cachedDetailIDs.contains(agent.session_id)
            records.append(SavedAgentSessionRecord(
                deviceID: deviceID,
                sessionID: agent.session_id,
                deviceName: deviceName,
                agent: agent.asEndedSnapshot(),
                lastSeenLiveAt: entry.lastSeenAt,
                hasCachedDetail: hasDetail
            ))
        }
        return records
    }

    private func recordRunPinnedExecutingAgents(_ liveAgents: [RemoteAgent]) {
        let now = Date()
        for agent in liveAgents where !agent.isBotExecutionRecord {
            var tokens = runPinnedSessionTokensByDevice[agent.device_id] ?? []
            let alreadyPinned = tokens.contains(agent.session_id)
                || tokens.contains(agent.id)
                || !agent.stableIdentityTokens.isDisjoint(with: tokens)
            guard agent.status.isActive || alreadyPinned else { continue }
            tokens.insert(agent.session_id)
            tokens.insert(agent.id)
            tokens.formUnion(agent.stableIdentityTokens)
            runPinnedSessionTokensByDevice[agent.device_id] = tokens
            runPinnedSnapshotsByDevice[agent.device_id, default: [:]][agent.session_id] = (agent, now)
        }
    }

    func deleteSavedSession(deviceID: String, sessionID: String) {
        let key = "\(deviceID)::\(sessionID)"
        var removedRunPinned = false
        if let removed = runPinnedSnapshotsByDevice[deviceID]?.removeValue(forKey: sessionID) {
            removedRunPinned = true
            runPinnedSessionTokensByDevice[deviceID]?.remove(sessionID)
            runPinnedSessionTokensByDevice[deviceID]?.remove(removed.agent.id)
            for token in removed.agent.stableIdentityTokens {
                runPinnedSessionTokensByDevice[deviceID]?.remove(token)
            }
        } else if runPinnedSessionTokensByDevice[deviceID]?.remove(sessionID) != nil {
            removedRunPinned = true
        }
        archivedSessionsCache.removeValue(forKey: deviceID)
        if removedRunPinned {
            objectWillChange.send()
        }
        savedSessions.removeAll { $0.deviceID == deviceID && $0.sessionID == sessionID }
        syncedHistoryByDevice[deviceID]?.removeAll { $0.session_id == sessionID }
        cachedDetailSessionIDsByDevice[deviceID]?.remove(sessionID)
        executionDetailCache.removeValue(forKey: key)
        executionDetailLastActivity.removeValue(forKey: key)
        timelineStateCache.removeValue(forKey: key)
        executionDetailOrder.removeAll { $0 == key }
        guard let sessionCache else { return }
        Task {
            await sessionCache.deleteSavedAgentSession(deviceID: deviceID, sessionID: sessionID)
        }
    }

    /// Lightweightly syncs basic metadata for all historical CLI Agent sessions
    /// on `deviceID` over the encrypted device channel (`agents.history`), using
    /// `known_signature` so unchanged indexes return a tiny `unchanged: true` reply.
    func syncHistoryIndex(deviceID: String, force: Bool = false) {
        guard let api = currentAPI else { return }
        guard deviceChannel?.supportsEncryptedChannel(deviceID: deviceID) == true else { return }
        if !force, historySyncTasks[deviceID] != nil {
            return
        }
        historySyncTasks[deviceID]?.cancel()
        let currentGen = generation
        let knownSig = force ? nil : syncedHistorySignatureByDevice[deviceID]
        isSyncingHistory = true

        historySyncTasks[deviceID] = Task { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.historySyncTasks.removeValue(forKey: deviceID)
                    self.isSyncingHistory = !self.historySyncTasks.isEmpty
                }
            }
            do {
                guard let resp = try await api.agentHistory(
                    deviceID: deviceID,
                    maxTotal: 1_500,
                    limitPerDir: nil,
                    knownSignature: knownSig
                ) else {
                    return
                }
                guard !Task.isCancelled, let self, self.generation == currentGen else { return }
                self.syncedHistorySignatureByDevice[deviceID] = resp.signature
                if !resp.unchanged, let items = resp.items {
                    let filteredItems = items.filter { !$0.isBotExecutionRecord }
                    self.syncedHistoryByDevice[deviceID] = filteredItems
                    if let cache = self.sessionCache {
                        let record = CachedHistoryIndexRecord(
                            signature: resp.signature,
                            total: filteredItems.count,
                            truncated: resp.truncated,
                            items: filteredItems,
                            syncedAt: Date()
                        )
                        Task {
                            await cache.saveHistoryIndex(record, deviceID: deviceID)
                        }
                    }
                }
            } catch {
                // Lightweight history sync is best-effort and never blocks live threads.
            }
        }
    }

    func pausePrefetchForForegroundLoad() {
        prefetchTask?.cancel()
        prefetchTask = nil
        for (_, task) in historySyncTasks { task.cancel() }
        historySyncTasks.removeAll()
        isSyncingHistory = false
    }

    func clearInMemoryCaches() {
        executionDetailCache.removeAll()
        executionDetailLastActivity.removeAll()
        executionDetailOrder.removeAll()
        timelineStateCache.removeAll()
        savedSessions.removeAll()
        stablePromptOrderBySession.removeAll()
    }

    /// Hydrates cached snapshot & saved historical sessions from SQLite for instant
    /// Frame-0 display on cold start or remote host switch.
    func hydrateFromCache(deviceID: String) {
        guard let sessionCache else { return }
        hydrateTask?.cancel()
        let currentGen = generation
        hydrateTask = Task { [weak self] in
            async let cachedSnap = sessionCache.loadAgentSnapshot(deviceID: deviceID)
            async let cachedSaved = sessionCache.loadSavedAgentSessions(deviceID: deviceID)
            async let cachedHistory = sessionCache.loadHistoryIndex(deviceID: deviceID)
            async let cachedDetailIDs = sessionCache.loadCachedAgentDetailSessionIDs(deviceID: deviceID)
            let (snap, saved, historyIndex, detailIDs) = await (cachedSnap, cachedSaved, cachedHistory, cachedDetailIDs)
            guard !Task.isCancelled, let self, self.generation == currentGen || self.watchedDeviceIDs.contains(deviceID) || self.watchedDeviceIDs.isEmpty else { return }
            self.savedSessions = saved.filter { !$0.agent.isBotExecutionRecord }
            self.cachedDetailSessionIDsByDevice[deviceID] = detailIDs
            if let historyIndex {
                if self.syncedHistoryByDevice[deviceID] == nil {
                    self.syncedHistoryByDevice[deviceID] = historyIndex.items.filter { !$0.isBotExecutionRecord }
                }
                if self.syncedHistorySignatureByDevice[deviceID] == nil {
                    self.syncedHistorySignatureByDevice[deviceID] = historyIndex.signature
                }
            }
            if let snap, self.snapshots[deviceID] == nil {
                // Only apply cached snapshot when no fresh live snapshot has arrived yet.
                self.snapshots[deviceID] = RemoteAgentDeviceSnapshot(
                    device_id: snap.device_id,
                    revision: snap.revision,
                    agents: snap.agents,
                    prompts: [], // Never resurrect stale interactive prompts from disk cache.
                    catalog: snap.catalog
                )
                self.isShowingCachedSnapshot = true
                self.publishSnapshots(isFromCache: true)
            }
        }
    }

    func cachedExecutionDetail(deviceID: String, sessionID: String) -> RemoteAgentExecutionDetail? {
        executionDetailCache["\(deviceID)::\(sessionID)"]
    }

    func cachedExecutionDetailLastActivity(deviceID: String, sessionID: String) -> String? {
        executionDetailLastActivity["\(deviceID)::\(sessionID)"]
    }

    /// Loads an execution detail from L1 memory or asynchronously from L2 SQLite cache.
    func loadCachedExecutionDetail(deviceID: String, sessionID: String) async -> CachedAgentDetailRecord? {
        let key = "\(deviceID)::\(sessionID)"
        if let detail = executionDetailCache[key] {
            return CachedAgentDetailRecord(
                detail: detail,
                lastActivity: executionDetailLastActivity[key] ?? "",
                cachedAt: Date()
            )
        }
        guard let sessionCache else { return nil }
        guard let record = await sessionCache.loadAgentDetail(deviceID: deviceID, sessionID: sessionID) else {
            return nil
        }
        executionDetailCache[key] = record.detail
        executionDetailLastActivity[key] = record.lastActivity
        touchDetailOrder(key)
        return record
    }

    func cachedTimelineState(deviceID: String, sessionID: String) -> AgentThreadTimelineState? {
        timelineStateCache["\(deviceID)::\(sessionID)"]
    }

    /// Purges all L1 and L2 cached conversation detail/timeline entries for a
    /// live surface whose conversation was cleared or switched in place (`/clear`,
    /// `/new`, `/resume`) so stale turns cannot be resurrected.
    func clearCachedConversationState(deviceID: String, sessionID: String) {
        let key = "\(deviceID)::\(sessionID)"
        detailPersistTasks.removeValue(forKey: key)?.cancel()
        executionDetailCache.removeValue(forKey: key)
        executionDetailLastActivity.removeValue(forKey: key)
        timelineStateCache.removeValue(forKey: key)
        executionDetailOrder.removeAll { $0 == key }
        cachedDetailSessionIDsByDevice[deviceID]?.remove(sessionID)
        stablePromptOrderBySession.removeValue(forKey: key)
        if let sessionCache {
            Task {
                await sessionCache.deleteAgentDetail(deviceID: deviceID, sessionID: sessionID)
            }
        }
    }

    /// Finds the newly launched live agent matching a pending saved-session resume,
    /// preferring exact launch `operationID` match, then logical session identity,
    /// then any newly appeared agent on the same remote host.
    static func matchResumedLiveAgent(
        in agents: [RemoteAgent],
        sourceAgent: RemoteAgent,
        launchOperationID: String?,
        knownAgentIDs: Set<String>
    ) -> RemoteAgent? {
        let sameDevice = agents.filter { $0.device_id == sourceAgent.device_id }
        if let opID = launchOperationID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !opID.isEmpty,
           let byOperation = sameDevice.first(where: { $0.session_id == opID }) {
            return byOperation
        }
        if let byLogical = sameDevice.first(where: { $0.representsSameLogicalSession(as: sourceAgent) }) {
            return byLogical
        }
        return sameDevice.first(where: { !knownAgentIDs.contains($0.id) })
    }

    /// Carries over cached historical turns, optimistic user prompts, queued
    /// follow-ups, and any newly typed draft from a saved historical session
    /// onto the live session that resumed it.
    func carryOverSavedSessionState(
        from savedAgent: RemoteAgent,
        to liveAgent: RemoteAgent
    ) {
        let sourceKey = "\(savedAgent.device_id)::\(savedAgent.session_id)"
        let targetKey = "\(liveAgent.device_id)::\(liveAgent.session_id)"

        if sourceKey != targetKey {
            if let savedTimeline = timelineStateCache[sourceKey] {
                let carried = savedTimeline.carriedOverForResume(
                    newSessionID: liveAgent.session_id,
                    liveAgent: liveAgent
                )
                timelineStateCache[targetKey] = carried
                if let detail = carried.committedDetail {
                    executionDetailCache[targetKey] = detail
                    executionDetailLastActivity[targetKey] = ""
                }
                touchDetailOrder(targetKey)
            } else if let savedDetail = executionDetailCache[sourceKey] {
                let seeded = AgentThreadTimelineState(
                    initialDetail: savedDetail,
                    liveAgent: savedAgent,
                    isDisconnected: true
                ).carriedOverForResume(
                    newSessionID: liveAgent.session_id,
                    liveAgent: liveAgent
                )
                timelineStateCache[targetKey] = seeded
                if let detail = seeded.committedDetail {
                    executionDetailCache[targetKey] = detail
                    executionDetailLastActivity[targetKey] = ""
                }
                touchDetailOrder(targetKey)
            }

            let pendingDraft = draft(for: savedAgent)
            if !pendingDraft.isEmpty && draft(for: liveAgent).isEmpty {
                setDraft(pendingDraft, for: liveAgent)
                clearDraft(pendingDraft, for: savedAgent)
            }

            CodexMobileFollowUpStore.shared.migrateSession(
                fromDeviceID: savedAgent.device_id,
                fromSessionID: savedAgent.session_id,
                toDeviceID: liveAgent.device_id,
                toSessionID: liveAgent.session_id
            )
        }
        evaluateFollowUpFlush(deviceID: liveAgent.device_id, sessionID: liveAgent.session_id)
    }

    /// Marks an optimistic prompt as `.sent` across any cached timeline state
    /// that carried it over during a saved-session auto-resume handoff.
    func markOptimisticLaunchSettled(
        optimisticID: String,
        deviceID: String
    ) {
        let prefix = "\(deviceID)::"
        for (key, var state) in timelineStateCache where key.hasPrefix(prefix) {
            guard state.optimisticMessages.contains(where: { $0.id == optimisticID }) else { continue }
            let sessionID = String(key.dropFirst(prefix.count))
            let live = agents.first(where: { $0.device_id == deviceID && $0.session_id == sessionID })
            state.markOptimisticMessageSent(
                id: optimisticID,
                liveAgent: live,
                isDisconnected: live == nil
            )
            timelineStateCache[key] = state
        }
        lastSettledOptimisticID = optimisticID
    }

    private static func detailPersistenceFingerprint(_ detail: RemoteAgentExecutionDetail) -> String {
        let lastTurn = detail.turns.last
        let lastRespLen = lastTurn?.responses.last?.utf8.count ?? 0
        let lastTimelineCount = lastTurn?.timeline?.count ?? 0
        let lastToolsCount = lastTurn?.tools.count ?? 0
        let lastDiffsCount = lastTurn?.diffs.count ?? 0
        let firstTurnID = detail.turns.first?.id ?? ""
        return "\(detail.session_id)|\(detail.content_signature ?? -1)|\(detail.turns.count)|\(firstTurnID)|\(lastTurn?.id ?? "")|\(lastTimelineCount)|\(lastToolsCount)|\(lastDiffsCount)|\(lastRespLen)"
    }

    func cacheTimelineState(
        _ state: AgentThreadTimelineState,
        deviceID: String,
        sessionID: String,
        lastActivity: String? = nil
    ) {
        let key = "\(deviceID)::\(sessionID)"
        timelineStateCache[key] = state
        if let detail = state.committedDetail {
            let nextFP = Self.detailPersistenceFingerprint(detail)
            let isNewKey = executionDetailCache[key] == nil
            let detailChanged = isNewKey || executionDetailFingerprintByKey[key] != nextFP
            if detailChanged {
                executionDetailCache[key] = detail
                executionDetailFingerprintByKey[key] = nextFP
                if isNewKey {
                    archivedSessionsCache.removeAll(keepingCapacity: true)
                }
                let resolvedActivity = lastActivity
                    ?? agents.first(where: { $0.device_id == deviceID && $0.session_id == sessionID })?.last_activity
                    ?? executionDetailLastActivity[key]
                    ?? ""
                executionDetailLastActivity[key] = resolvedActivity
                schedulePersistDetail(detail, deviceID: deviceID, sessionID: sessionID, lastActivity: resolvedActivity)
            }
        }
        touchDetailOrder(key)
    }

    func cacheExecutionDetail(
        _ detail: RemoteAgentExecutionDetail,
        deviceID: String,
        sessionID: String,
        lastActivity: String? = nil
    ) {
        let key = "\(deviceID)::\(sessionID)"
        let nextFP = Self.detailPersistenceFingerprint(detail)
        let isNewKey = executionDetailCache[key] == nil
        let detailChanged = isNewKey || executionDetailFingerprintByKey[key] != nextFP
        executionDetailCache[key] = detail
        executionDetailFingerprintByKey[key] = nextFP
        if isNewKey {
            archivedSessionsCache.removeAll(keepingCapacity: true)
        }
        let resolvedActivity = lastActivity
            ?? agents.first(where: { $0.device_id == deviceID && $0.session_id == sessionID })?.last_activity
            ?? executionDetailLastActivity[key]
            ?? ""
        executionDetailLastActivity[key] = resolvedActivity
        touchDetailOrder(key)
        if detailChanged {
            schedulePersistDetail(detail, deviceID: deviceID, sessionID: sessionID, lastActivity: resolvedActivity)
        }
    }

    func markExecutionDetailValidated(
        deviceID: String,
        sessionID: String,
        lastActivity: String,
        snapshotRevision: Int?
    ) {
        let key = "\(deviceID)::\(sessionID)"
        executionDetailLastActivity[key] = lastActivity
        guard let sessionCache else { return }
        Task {
            await sessionCache.markAgentDetailValidated(
                deviceID: deviceID,
                sessionID: sessionID,
                lastActivity: lastActivity,
                snapshotRevision: snapshotRevision
            )
        }
    }

    private func touchDetailOrder(_ key: String) {
        executionDetailOrder.removeAll { $0 == key }
        executionDetailOrder.append(key)
        while executionDetailOrder.count > Self.maxCachedDetails {
            let evicted = executionDetailOrder.removeFirst()
            executionDetailCache.removeValue(forKey: evicted)
            executionDetailFingerprintByKey.removeValue(forKey: evicted)
            executionDetailLastActivity.removeValue(forKey: evicted)
            timelineStateCache.removeValue(forKey: evicted)
        }
    }

    private func schedulePersistDetail(
        _ detail: RemoteAgentExecutionDetail,
        deviceID: String,
        sessionID: String,
        lastActivity: String
    ) {
        guard let sessionCache else { return }
        let key = "\(deviceID)::\(sessionID)"
        detailPersistTasks[key]?.cancel()
        detailPersistTasks[key] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await sessionCache.saveAgentDetail(
                detail,
                deviceID: deviceID,
                sessionID: sessionID,
                lastActivity: lastActivity
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.detailPersistTasks.removeValue(forKey: key)
                let inserted = self.cachedDetailSessionIDsByDevice[deviceID, default: []].insert(sessionID).inserted
                if inserted {
                    self.archivedSessionsCache.removeAll(keepingCapacity: true)
                }
                if let idx = self.savedSessions.firstIndex(where: { $0.deviceID == deviceID && $0.sessionID == sessionID }),
                   !self.savedSessions[idx].hasCachedDetail {
                    let prev = self.savedSessions[idx]
                    self.savedSessions[idx] = SavedAgentSessionRecord(
                        deviceID: prev.deviceID,
                        sessionID: prev.sessionID,
                        deviceName: prev.deviceName,
                        agent: prev.agent,
                        lastSeenLiveAt: prev.lastSeenLiveAt,
                        hasCachedDetail: true
                    )
                }
            }
        }
    }

    /// Marks the currently selected remote host offline without erasing cached
    /// sessions from the sidebar so the user can continue reading history offline.
    func markDeviceOfflinePreservingCache(deviceID: String) {
        stop(clearSnapshots: false)
        prompts = []
        isShowingCachedSnapshot = !agents.isEmpty || !savedSessions.isEmpty
        isSyncingSnapshot = false
        hydrateFromCache(deviceID: deviceID)
    }

    func start(api: RemoteAPI, deviceIDs: [String]) {
        let normalized = Array(Set(deviceIDs)).sorted()
        let encryptedIDs = normalized.filter { deviceChannel?.supportsEncryptedChannel(deviceID: $0) == true }
        let legacyIDs = normalized.filter { !encryptedIDs.contains($0) }
        if currentAPI === api,
           watchedDeviceIDs == normalized,
           encryptedWatchedDeviceIDs == encryptedIDs,
           legacyWatchedDeviceIDs == legacyIDs,
           (connected || socketOpened || deviceAgentsToken != nil || retryTask != nil) {
            return
        }
        stop(clearSnapshots: false)
        currentAPI = api
        watchedDeviceIDs = normalized
        encryptedWatchedDeviceIDs = encryptedIDs
        legacyWatchedDeviceIDs = legacyIDs
        snapshots = snapshots.filter { normalized.contains($0.key) }
        hasReceivedInitialSnapshot = !isShowingCachedSnapshot && normalized.allSatisfy { snapshots[$0] != nil }
        isSyncingSnapshot = !normalized.isEmpty
        connectionPhase = normalized.isEmpty ? .idle : .connecting
        publishSnapshots(isFromCache: isShowingCachedSnapshot)
        if let primary = normalized.first {
            hydrateFromCache(deviceID: primary)
        }
        guard !normalized.isEmpty else { return }

        generation = UUID()
        let current = generation

        if !encryptedIDs.isEmpty, let channel = deviceChannel {
            awaitingFreshSnapshotDevices.formUnion(encryptedIDs)
            if let primary = encryptedIDs.first {
                channel.ensureConnected(deviceID: primary, api: api)
            }
            let syncEncryptedState: () -> Void = { [weak self, weak channel] in
                guard let self, let channel, self.generation == current else { return }
                guard self.legacyWatchedDeviceIDs.isEmpty else { return }
                if channel.hostKeyMismatch != nil {
                    self.connected = false
                    self.connectionPhase = .idle
                    self.error = RemoteAPIError(code: "host_key_mismatch", status: 0).localizedDescription
                } else if channel.state == .connected {
                    let wasDisconnected = !self.connected
                    self.connected = true
                    self.connectionPhase = .connected
                    self.error = nil
                    if wasDisconnected {
                        self.triggerOfflineFlush(includeFailed: false)
                        self.evaluateFollowUpFlushes()
                        for deviceID in self.encryptedWatchedDeviceIDs {
                            self.syncHistoryIndex(deviceID: deviceID)
                        }
                    }
                } else if channel.state == .connecting {
                    self.connected = false
                    self.connectionPhase = self.hasReceivedInitialSnapshot ? .reconnecting : .connecting
                } else {
                    self.connected = false
                    self.connectionPhase = .reconnecting
                    self.error = channel.error
                }
            }
            deviceStateToken = channel.addStateListener(syncEncryptedState)
            deviceAgentsToken = channel.subscribeRaw(topic: "agents") { [weak self] rawData in
                guard let self, self.generation == current else { return }
                let fallbackID = self.encryptedWatchedDeviceIDs.first ?? ""
                self.ingestRawSnapshot(rawData, fallbackDeviceID: fallbackID)
            }
            syncEncryptedState()
        }

        if !legacyIDs.isEmpty {
            socket.onMessage = { [weak self] message in
                guard let self, self.generation == current else { return }
                self.handle(message)
            }
            socket.onClose = { [weak self] _ in
                guard let self, self.generation == current else { return }
                self.socketOpened = false
                self.scheduleReconnect()
            }
            open(api: api)
        }
    }

    func probeNow() {
        if !encryptedWatchedDeviceIDs.isEmpty {
            deviceChannel?.probeNow()
        }
        guard let api = currentAPI, !legacyWatchedDeviceIDs.isEmpty else { return }
        if connected || socketOpened {
            socket.probeNow()
        } else if retryTask != nil {
            retryTask?.cancel()
            retryTask = nil
            connectionPhase = .reconnecting
            open(api: api)
        }
    }

    func stop(clearSnapshots: Bool = true) {
        generation = UUID()
        retryTask?.cancel()
        retryTask = nil
        retryCount = 0
        flushTask?.cancel()
        flushTask = nil
        rawDecodeTask?.cancel()
        rawDecodeTask = nil
        offlineFlushTask?.cancel()
        offlineFlushTask = nil
        cancelAllFollowUpFlushes(resetGate: true)
        prefetchTask?.cancel()
        prefetchTask = nil
        for (_, task) in historySyncTasks { task.cancel() }
        historySyncTasks.removeAll()
        if isSyncingHistory { isSyncingHistory = false }
        if let token = deviceAgentsToken {
            deviceChannel?.unsubscribeRaw(topic: "agents", token: token)
            deviceAgentsToken = nil
        }
        if let token = deviceStateToken {
            deviceChannel?.removeStateListener(token)
            deviceStateToken = nil
        }
        socket.close()
        socketOpened = false
        if connected { connected = false }
        if isSyncingSnapshot { isSyncingSnapshot = false }
        if connectionPhase != .idle { connectionPhase = .idle }
        currentAPI = nil
        watchedDeviceIDs = []
        encryptedWatchedDeviceIDs = []
        legacyWatchedDeviceIDs = []
        pendingSnapshots = [:]
        pendingRawSnapshots = [:]
        awaitingFreshSnapshotDevices = []
        if clearSnapshots {
            hydrateTask?.cancel()
            hydrateTask = nil
            snapshots = [:]
            if !agents.isEmpty { agents = [] }
            if !savedSessions.isEmpty { savedSessions = [] }
            if !syncedHistoryByDevice.isEmpty { syncedHistoryByDevice = [:] }
            syncedHistorySignatureByDevice = [:]
            cachedDetailSessionIDsByDevice = [:]
            executionDetailFingerprintByKey = [:]
            hydratedSavedSessionsDevices = []
            runPinnedSessionTokensByDevice = [:]
            runPinnedSnapshotsByDevice = [:]
            if !prompts.isEmpty { prompts = [] }
            if !catalogs.isEmpty { catalogs = [:] }
            if hasReceivedInitialSnapshot { hasReceivedInitialSnapshot = false }
            if isShowingCachedSnapshot { isShowingCachedSnapshot = false }
        }
    }

    /// Serializes outbound send operations per `(deviceID, sessionID)` in strict
    /// FIFO order in the background without blocking the composer UI.
    func enqueueSerializedSend(
        deviceID: String,
        sessionID: String,
        operation: @escaping @MainActor () async -> Void
    ) {
        let key = "\(deviceID)::\(sessionID)"
        let previous = serializedSendTails[key]?.task
        let token = UUID()
        let next = Task { @MainActor [weak self] in
            await previous?.value
            await operation()
            if let self, self.serializedSendTails[key]?.token == token {
                self.serializedSendTails.removeValue(forKey: key)
            }
        }
        serializedSendTails[key] = (token, next)
    }

    func sendMessage(
        _ text: String,
        to agent: RemoteAgent,
        attachment: RemoteAgentAttachment? = nil,
        force: Bool = false,
        deliveryMode: String? = nil
    ) async throws -> RemoteAgentActionResult {
        try await sendMessage(
            text,
            to: agent,
            attachments: attachment.map { [$0] } ?? [],
            force: force,
            deliveryMode: deliveryMode
        )
    }

    func sendMessage(
        _ text: String,
        to agent: RemoteAgent,
        attachments: [RemoteAgentAttachment],
        force: Bool = false,
        deliveryMode: String? = nil
    ) async throws -> RemoteAgentActionResult {
        var payload: [String: Any] = ["text": text]
        if force {
            payload["force"] = true
        }
        if let deliveryMode, !deliveryMode.isEmpty {
            payload["delivery_mode"] = deliveryMode
        }
        if attachments.count == 1 {
            payload["attachment"] = attachments[0].payload
        } else if attachments.count > 1 {
            payload["attachments"] = attachments.prefix(6).map(\.payload)
        }
        do {
            return try await perform(
                action: "send_message",
                agent: agent,
                payload: payload
            )
        } catch let apiError as RemoteAPIError
            where attachments.count > 1 && (apiError.code == "invalid_text" || apiError.code == "invalid_attachment") {
            // Backward-compatible fallback for servers that only accept a single `attachment`.
            var firstPayload: [String: Any] = [
                "text": text,
                "attachment": attachments[0].payload,
            ]
            if force { firstPayload["force"] = true }
            if let deliveryMode, !deliveryMode.isEmpty { firstPayload["delivery_mode"] = deliveryMode }
            var lastResult = try await perform(
                action: "send_message",
                agent: agent,
                payload: firstPayload
            )
            var collectedPaths = lastResult.attachment_paths ?? []
            for extra in attachments.dropFirst().prefix(5) {
                var extraPayload: [String: Any] = [
                    "text": "",
                    "attachment": extra.payload,
                ]
                if force { extraPayload["force"] = true }
                if let deliveryMode, !deliveryMode.isEmpty { extraPayload["delivery_mode"] = deliveryMode }
                lastResult = try await perform(
                    action: "send_message",
                    agent: agent,
                    payload: extraPayload
                )
                if let extraPaths = lastResult.attachment_paths {
                    collectedPaths.append(contentsOf: extraPaths)
                }
            }
            return RemoteAgentActionResult(
                accepted: lastResult.accepted,
                delivery: lastResult.delivery,
                attachment_paths: collectedPaths.isEmpty ? nil : collectedPaths
            )
        }
    }

    func dismissOverlayAndFlush(for agent: RemoteAgent) async throws {
        _ = try await perform(action: "dismiss_overlay_and_flush", agent: agent)
    }

    func cancelHostQueuedItem(_ itemID: String?, for agent: RemoteAgent) async throws {
        var payload: [String: Any] = [:]
        if let itemID, !itemID.isEmpty {
            payload["item_id"] = itemID
        }
        _ = try await perform(action: "cancel_host_queued", agent: agent, payload: payload)
    }

    func promoteTerminalQueue(for agent: RemoteAgent) async throws {
        _ = try await perform(action: "promote_terminal_queue", agent: agent)
    }

    func interrupt(_ agent: RemoteAgent) async throws {
        _ = try await perform(action: "interrupt", agent: agent)
    }

    /// Switches the live Agent's permission mode on the remote host via
    /// `switch_permission_mode` (Shift+Tab cycling / native CLI command), with
    /// graceful fallback to `send_message` for older relays or hosts that do
    /// not yet recognize `switch_permission_mode`.
    func switchPermissionMode(
        _ rawMode: String,
        for agent: RemoteAgent,
        fallbackCommand: String?
    ) async throws {
        do {
            _ = try await perform(
                action: "switch_permission_mode",
                agent: agent,
                payload: ["mode": rawMode]
            )
        } catch let apiError as RemoteAPIError
            where (apiError.code == "invalid_agent_action" || apiError.code == "unsupported_permission_mode") {
            if let fallbackCommand, !fallbackCommand.isEmpty {
                _ = try await sendMessage(fallbackCommand, to: agent)
            } else {
                throw apiError
            }
        }
    }

    func close(_ agent: RemoteAgent) async throws {
        _ = try await perform(action: "close_session", agent: agent)
        let key = draftKey(agent)
        drafts.removeValue(forKey: key)
        draftStore?.remove(for: key)
    }

    func draft(for agent: RemoteAgent) -> String {
        let key = draftKey(agent)
        return drafts[key] ?? draftStore?.value(for: key) ?? ""
    }

    func setDraft(_ value: String, for agent: RemoteAgent) {
        let key = draftKey(agent)
        if value.isEmpty {
            drafts.removeValue(forKey: key)
        } else {
            drafts[key] = value
        }
        draftStore?.setDebounced(value, for: key)
    }

    func clearDraft(_ expectedValue: String, for agent: RemoteAgent) {
        let key = draftKey(agent)
        let current = drafts[key] ?? draftStore?.value(for: key) ?? ""
        if current == expectedValue
            || current.trimmingCharacters(in: .whitespacesAndNewlines)
                == expectedValue.trimmingCharacters(in: .whitespacesAndNewlines) {
            drafts.removeValue(forKey: key)
            draftStore?.remove(for: key)
        }
    }

    func clearDrafts() {
        drafts = [:]
    }

    @discardableResult
    func enqueueOfflineMessage(_ text: String, for agent: RemoteAgent) -> MobilePendingOutboundMessage? {
        offlineQueue?.enqueue(
            targetKind: .agent,
            deviceID: agent.device_id,
            sessionID: agent.session_id,
            text: text
        )
    }

    func retryOfflineMessage(id: String) {
        offlineQueue?.clearError(for: id)
        triggerOfflineFlush(includeFailed: true)
    }

    func flushOfflineMessages(includeFailed: Bool = false) async {
        guard let offlineQueue, connected else { return }
        await offlineQueue.flush(
            scope: "agent",
            includeFailed: includeFailed,
            matching: { item in
                item.targetKind == .agent
                    && self.agents.contains(where: {
                        $0.device_id == item.deviceID && $0.session_id == item.sessionID
                    })
            },
            deliver: { item in
                guard let target = self.agents.first(where: {
                    $0.device_id == item.deviceID && $0.session_id == item.sessionID
                }) else {
                    return .failure(RemoteAPIError(code: "agent_unavailable", status: 404))
                }
                do {
                    _ = try await self.sendMessage(item.text, to: target)
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }
        )
    }

    func upsertQuickCommand(_ command: RemoteQuickCommand, deviceID: String) async throws {
        guard let api = currentAPI else { throw RemoteAPIError(code: "network", status: 0) }
        let opID = UUID().uuidString
        let payload: [String: Any] = ["command": command.payload]
        let result: RemoteAgentActionResult = try await executeRequest {
            if let rpc: RemoteAgentActionResult = try await self.deviceChannel?.callDecodable(
                deviceID: deviceID,
                method: "agents.action",
                params: ["operation_id": opID, "action": "upsert_quick_command", "payload": payload]
            ) {
                return rpc
            }
            return try await api.request(
                "devices/" + deviceID + "/agent-actions",
                method: "POST",
                body: [
                    "operation_id": opID,
                    "action": "upsert_quick_command",
                    "command": command.payload,
                ]
            )
        }
        try ensureAccepted(result)
    }

    func deleteQuickCommand(id: String, deviceID: String) async throws {
        guard let api = currentAPI else { throw RemoteAPIError(code: "network", status: 0) }
        let opID = UUID().uuidString
        let payload: [String: Any] = ["command_id": id]
        let result: RemoteAgentActionResult = try await executeRequest {
            if let rpc: RemoteAgentActionResult = try await self.deviceChannel?.callDecodable(
                deviceID: deviceID,
                method: "agents.action",
                params: ["operation_id": opID, "action": "delete_quick_command", "payload": payload]
            ) {
                return rpc
            }
            return try await api.request(
                "devices/" + deviceID + "/agent-actions",
                method: "POST",
                body: [
                    "operation_id": opID,
                    "action": "delete_quick_command",
                    "command_id": id,
                ]
            )
        }
        try ensureAccepted(result)
    }

    func sessions(deviceID: String, agentID: String, cwd: String) async throws -> [RemoteAgentSession] {
        guard !RemoteAgent.isBotManagedPath(cwd) else { return [] }
        guard let api = currentAPI else { throw RemoteAPIError(code: "network", status: 0) }
        let params: [String: Any] = ["agent_id": agentID, "cwd": cwd, "limit": 30]
        let list: [RemoteAgentSession] = try await executeRequest {
            if let rpc: [RemoteAgentSession] = try await self.deviceChannel?.callDecodable(
                deviceID: deviceID,
                method: "agents.sessions",
                params: params
            ) {
                return rpc
            }
            return try await api.request(
                "devices/" + deviceID + "/agent-sessions",
                method: "POST",
                body: params
            )
        }
        return list.filter { !$0.isBotExecutionRecord(cwd: cwd) }
    }

    func resolve(_ prompt: RemoteAgentPrompt, decision: String, answer: String? = nil) async throws {
        guard let api = currentAPI else { throw RemoteAPIError(code: "network", status: 0) }
        let opID = UUID().uuidString
        var actionPayload: [String: Any] = [
            "prompt_id": prompt.id,
            "decision": decision,
        ]
        if let answer { actionPayload["answer"] = answer }
        var body = actionPayload
        body["operation_id"] = opID
        body["action"] = "resolve_prompt"
        let result: RemoteAgentActionResult = try await executeRequest {
            if let rpc: RemoteAgentActionResult = try await self.deviceChannel?.callDecodable(
                deviceID: prompt.device_id,
                method: "agents.action",
                params: ["operation_id": opID, "action": "resolve_prompt", "payload": actionPayload]
            ) {
                return rpc
            }
            return try await api.request(
                "devices/" + prompt.device_id + "/agent-actions",
                method: "POST",
                body: body
            )
        }
        try ensureAccepted(result)
    }

    func answerTerminalQuestion(
        _ answers: [RemoteTerminalQuestionAnswerPayload],
        for agent: RemoteAgent
    ) async throws {
        _ = try await perform(
            action: "answer_terminal_question",
            agent: agent,
            payload: ["answers": answers.map(\.dictionary)]
        )
    }

    @discardableResult
    func launch(
        deviceID: String,
        agentID: String,
        modelID: String,
        cwd: String,
        task: String,
        mode: String,
        resumeSessionID: String? = nil,
        reasoningEffort: String? = nil,
        allowEmptyTask: Bool = false,
        attachments: [RemoteAgentAttachment] = [],
        operationID: String = UUID().uuidString
    ) async throws -> RemoteAgentActionResult {
        guard let api = currentAPI else { throw RemoteAPIError(code: "network", status: 0) }
        let opID = operationID
        var actionPayload: [String: Any] = [
            "agent_id": agentID,
            "model_id": modelID,
            "cwd": cwd,
            "task": task,
            "mode": mode,
        ]
        if let resumeSessionID, !resumeSessionID.isEmpty {
            actionPayload["resume_session_id"] = resumeSessionID
        }
        if let reasoningEffort = reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines),
           !reasoningEffort.isEmpty {
            actionPayload["reasoning_effort"] = reasoningEffort
        }
        if allowEmptyTask
            || (resumeSessionID?.isEmpty == false
                && task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && attachments.isEmpty) {
            actionPayload["allow_empty_task"] = true
        }
        if attachments.count == 1 {
            actionPayload["attachment"] = attachments[0].payload
        } else if attachments.count > 1 {
            actionPayload["attachments"] = attachments.prefix(6).map(\.payload)
        }
        var body = actionPayload
        body["operation_id"] = opID
        body["action"] = "launch"
        let result: RemoteAgentActionResult = try await executeRequest {
            if let rpc: RemoteAgentActionResult = try await self.deviceChannel?.callDecodable(
                deviceID: deviceID,
                method: "agents.action",
                params: ["operation_id": opID, "action": "launch", "payload": actionPayload]
            ) {
                return rpc
            }
            return try await api.request(
                "devices/" + deviceID + "/agent-actions",
                method: "POST",
                body: body
            )
        }
        try ensureAccepted(result)
        return result
    }

    // MARK: - Queued Follow-Up Auto-Flush Coordination

    @discardableResult
    func registerActiveFollowUpHandler(
        deviceID: String,
        sessionID: String,
        deliver: @escaping @MainActor (CodexMobileQueuedFollowUp, RemoteAgent) -> Void
    ) -> UUID {
        let key = CodexMobileFollowUpStore.key(deviceID: deviceID, sessionID: sessionID)
        let token = UUID()
        activeFollowUpHandlers[key] = (token: token, deliver: deliver)
        evaluateFollowUpFlush(deviceID: deviceID, sessionID: sessionID)
        return token
    }

    func unregisterActiveFollowUpHandler(
        deviceID: String,
        sessionID: String,
        token: UUID?
    ) {
        guard let token else { return }
        let key = CodexMobileFollowUpStore.key(deviceID: deviceID, sessionID: sessionID)
        if activeFollowUpHandlers[key]?.token == token {
            activeFollowUpHandlers.removeValue(forKey: key)
        }
    }

    func noteFollowUpFlushCompleted(
        deviceID: String,
        sessionID: String,
        outcome: CodexMobileFollowUpFlushGate.FlushOutcome
    ) {
        let key = CodexMobileFollowUpStore.key(deviceID: deviceID, sessionID: sessionID)
        followUpFlushGate.completeFlush(for: key, outcome: outcome)
        evaluateFollowUpFlush(deviceID: deviceID, sessionID: sessionID)
    }

    func evaluateFollowUpFlushes() {
        guard !isShowingCachedSnapshot else {
            cancelAllFollowUpFlushes(resetGate: false)
            return
        }
        let followUpStore = CodexMobileFollowUpStore.shared
        let queuedKeys = followUpStore.queuedSessionKeys

        // Update active-status observations for all live agents first so any
        // post-send cooldown clears immediately once the agent begins a turn.
        var agentsByKey: [String: RemoteAgent] = [:]
        for agent in agents {
            let key = CodexMobileFollowUpStore.key(deviceID: agent.device_id, sessionID: agent.session_id)
            agentsByKey[key] = agent
            followUpFlushGate.observeAgentStatus(agent.status, for: key)
        }

        for key in Array(followUpFlushTasks.keys) where !queuedKeys.contains(key) {
            followUpFlushTasks.removeValue(forKey: key)?.cancel()
            followUpFlushTargets.removeValue(forKey: key)
        }

        for key in queuedKeys {
            guard let agent = agentsByKey[key] else {
                followUpFlushTasks.removeValue(forKey: key)?.cancel()
                followUpFlushTargets.removeValue(forKey: key)
                continue
            }
            scheduleFollowUpFlushIfEligible(for: agent)
        }
    }

    func evaluateFollowUpFlush(deviceID: String, sessionID: String) {
        let key = CodexMobileFollowUpStore.key(deviceID: deviceID, sessionID: sessionID)
        guard !isShowingCachedSnapshot,
              let agent = agents.first(where: {
                  $0.device_id == deviceID && $0.session_id == sessionID
              }) else {
            followUpFlushTasks.removeValue(forKey: key)?.cancel()
            followUpFlushTargets.removeValue(forKey: key)
            return
        }
        followUpFlushGate.observeAgentStatus(agent.status, for: key)
        scheduleFollowUpFlushIfEligible(for: agent)
    }

    private func cancelAllFollowUpFlushes(resetGate: Bool) {
        for (_, task) in followUpFlushTasks {
            task.cancel()
        }
        followUpFlushTasks.removeAll()
        followUpFlushTargets.removeAll()
        if resetGate {
            followUpFlushGate.resetAll()
        }
    }

    private func hasActivePrompts(for agent: RemoteAgent) -> Bool {
        prompts.contains { prompt in
            prompt.device_id == agent.device_id
                && (prompt.session_id == agent.session_id || prompt.agent_id == agent.id)
        }
    }

    private func scheduleFollowUpFlushIfEligible(for agent: RemoteAgent) {
        let key = CodexMobileFollowUpStore.key(deviceID: agent.device_id, sessionID: agent.session_id)
        let now = Date()
        let hasQueued = CodexMobileFollowUpStore.shared.hasQueuedItems(
            deviceID: agent.device_id,
            sessionID: agent.session_id
        )
        guard let delay = followUpFlushGate.nextFlushDelay(
            for: key,
            isConnected: connected && !isShowingCachedSnapshot,
            agentStatus: agent.status,
            hasPendingLaunch: agent.hasPendingLaunch,
            hasActivePrompts: hasActivePrompts(for: agent),
            hasQueuedItems: hasQueued,
            now: now
        ) else {
            followUpFlushTasks.removeValue(forKey: key)?.cancel()
            followUpFlushTargets.removeValue(forKey: key)
            return
        }

        let desiredFireAt = now.addingTimeInterval(delay)
        // Avoid cancelling and starving an already-scheduled timer when unrelated
        // snapshots arrive while the agent stays idle.
        if let existingTask = followUpFlushTasks[key],
           !existingTask.isCancelled,
           let existingTarget = followUpFlushTargets[key],
           existingTarget <= desiredFireAt.addingTimeInterval(0.05) {
            return
        }

        followUpFlushTasks[key]?.cancel()
        followUpFlushTargets[key] = desiredFireAt
        let currentGen = generation
        let deviceID = agent.device_id
        let sessionID = agent.session_id

        followUpFlushTasks[key] = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(for: .milliseconds(max(1, Int((delay * 1000).rounded()))))
            }
            guard !Task.isCancelled, let self, self.generation == currentGen else { return }
            self.followUpFlushTasks.removeValue(forKey: key)
            self.followUpFlushTargets.removeValue(forKey: key)
            self.fireFollowUpFlush(deviceID: deviceID, sessionID: sessionID)
        }
    }

    private func fireFollowUpFlush(deviceID: String, sessionID: String) {
        let key = CodexMobileFollowUpStore.key(deviceID: deviceID, sessionID: sessionID)
        guard !isShowingCachedSnapshot,
              let agent = agents.first(where: {
                  $0.device_id == deviceID && $0.session_id == sessionID
              }) else { return }

        let followUpStore = CodexMobileFollowUpStore.shared
        guard followUpFlushGate.nextFlushDelay(
            for: key,
            isConnected: connected && !isShowingCachedSnapshot,
            agentStatus: agent.status,
            hasPendingLaunch: agent.hasPendingLaunch,
            hasActivePrompts: hasActivePrompts(for: agent),
            hasQueuedItems: followUpStore.hasQueuedItems(deviceID: deviceID, sessionID: sessionID),
            now: Date()
        ) != nil else {
            return
        }

        guard let next = followUpStore.popNext(deviceID: deviceID, sessionID: sessionID) else {
            return
        }
        followUpFlushGate.beginFlush(for: key)

        if let active = activeFollowUpHandlers[key] {
            active.deliver(next, agent)
            return
        }

        deliverBackgroundFollowUp(next, to: agent)
    }

    private func deliverBackgroundFollowUp(
        _ item: CodexMobileQueuedFollowUp,
        to agent: RemoteAgent
    ) {
        let value = AgentSkillPrompt.build(
            skillName: item.skillName,
            text: item.text,
            imageDefaultText: RemoteAttachmentPromptDefaults.defaultText(for: item.attachments.map(\.attachment))
        )
        if !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            CodexMobileFollowUpStore.shared.recordHistory(
                item.text,
                deviceID: agent.device_id,
                sessionID: agent.session_id
            )
        }

        var state = cachedTimelineState(deviceID: agent.device_id, sessionID: agent.session_id)
            ?? AgentThreadTimelineState(
                initialDetail: cachedExecutionDetail(deviceID: agent.device_id, sessionID: agent.session_id),
                liveAgent: agent,
                isDisconnected: false
            )
        let optimisticID = state.appendOptimisticMessage(
            text: value,
            attachmentCount: item.attachments.count,
            liveAgent: agent,
            isDisconnected: false
        )
        if optimisticID != nil {
            cacheTimelineState(state, deviceID: agent.device_id, sessionID: agent.session_id)
        }

        enqueueSerializedSend(deviceID: agent.device_id, sessionID: agent.session_id) { [weak self] in
            guard let self else { return }
            let target = self.agents.first(where: {
                $0.device_id == agent.device_id && $0.session_id == agent.session_id
            }) ?? agent
            do {
                let actionResult = try await self.sendMessage(
                    value,
                    to: target,
                    attachments: item.attachments.map(\.attachment),
                    force: false
                )
                if !item.attachments.isEmpty,
                   let paths = actionResult.attachment_paths,
                   paths.count == item.attachments.count {
                    for (path, attachmentItem) in zip(paths, item.attachments) {
                        guard attachmentItem.isImage,
                              let preview = attachmentItem.previewImage,
                              !attachmentItem.attachment.data.isEmpty else { continue }
                        MobileImagePipeline.shared.seedUploadedImage(
                            accountID: "default",
                            deviceID: agent.device_id,
                            path: path,
                            image: preview,
                            data: attachmentItem.attachment.data,
                            mimeType: attachmentItem.attachment.mediaType
                        )
                    }
                }
                if let optimisticID,
                   var cached = self.cachedTimelineState(deviceID: agent.device_id, sessionID: agent.session_id) {
                    cached.markOptimisticMessageSent(
                        id: optimisticID,
                        liveAgent: target,
                        isDisconnected: false
                    )
                    self.cacheTimelineState(cached, deviceID: agent.device_id, sessionID: agent.session_id)
                }
                self.noteFollowUpFlushCompleted(
                    deviceID: agent.device_id,
                    sessionID: agent.session_id,
                    outcome: .sent
                )
            } catch {
                if let apiError = error as? RemoteAPIError, apiError.code == "agent_busy" {
                    CodexMobileFollowUpStore.shared.requeueFront(
                        item,
                        deviceID: agent.device_id,
                        sessionID: agent.session_id
                    )
                    if let optimisticID,
                       var cached = self.cachedTimelineState(deviceID: agent.device_id, sessionID: agent.session_id) {
                        cached.removeOptimisticMessage(
                            id: optimisticID,
                            liveAgent: target,
                            isDisconnected: false
                        )
                        self.cacheTimelineState(cached, deviceID: agent.device_id, sessionID: agent.session_id)
                    }
                    self.noteFollowUpFlushCompleted(
                        deviceID: agent.device_id,
                        sessionID: agent.session_id,
                        outcome: .busyRetry
                    )
                    return
                }
                if item.attachments.isEmpty, Self.isTransportOfflineError(error),
                   self.enqueueOfflineMessage(value, for: target) != nil {
                    if let optimisticID,
                       var cached = self.cachedTimelineState(deviceID: agent.device_id, sessionID: agent.session_id) {
                        cached.removeOptimisticMessage(
                            id: optimisticID,
                            liveAgent: target,
                            isDisconnected: false
                        )
                        self.cacheTimelineState(cached, deviceID: agent.device_id, sessionID: agent.session_id)
                    }
                    self.noteFollowUpFlushCompleted(
                        deviceID: agent.device_id,
                        sessionID: agent.session_id,
                        outcome: .failedOrOffline
                    )
                    return
                }
                if let optimisticID,
                   var cached = self.cachedTimelineState(deviceID: agent.device_id, sessionID: agent.session_id) {
                    cached.markOptimisticMessageFailed(
                        id: optimisticID,
                        error: error.localizedDescription,
                        liveAgent: target,
                        isDisconnected: false
                    )
                    self.cacheTimelineState(cached, deviceID: agent.device_id, sessionID: agent.session_id)
                }
                self.noteFollowUpFlushCompleted(
                    deviceID: agent.device_id,
                    sessionID: agent.session_id,
                    outcome: .failedOrOffline
                )
            }
        }
    }

    static func isTransportOfflineError(_ error: Error) -> Bool {
        if error is URLError { return true }
        if let apiError = error as? RemoteAPIError {
            return ["network", "device_offline", "host_offline", "timeout"].contains(apiError.code)
                || apiError.status == 0
                || (502...504).contains(apiError.status)
        }
        return false
    }

    private func perform(
        action: String,
        agent: RemoteAgent,
        payload: [String: Any] = [:]
    ) async throws -> RemoteAgentActionResult {
        guard let api = currentAPI else { throw RemoteAPIError(code: "network", status: 0) }
        let opID = UUID().uuidString
        var actionPayload = payload
        actionPayload["session_id"] = agent.session_id
        actionPayload["expected_foreground_pid"] = agent.foreground_pid
        actionPayload["expected_agent_pid"] = agent.agent_pid
        var body = actionPayload
        body["operation_id"] = opID
        body["action"] = action
        let result: RemoteAgentActionResult = try await executeRequest {
            if let rpc: RemoteAgentActionResult = try await self.deviceChannel?.callDecodable(
                deviceID: agent.device_id,
                method: "agents.action",
                params: ["operation_id": opID, "action": action, "payload": actionPayload]
            ) {
                return rpc
            }
            return try await api.request(
                "devices/" + agent.device_id + "/agent-actions",
                method: "POST",
                body: body
            )
        }
        try ensureAccepted(result)
        return result
    }

    private func executeRequest<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let apiError as RemoteAPIError where apiError.unauthorized {
            stop(clearSnapshots: true)
            onUnauthorized?(apiError.code)
            throw apiError
        }
    }

    private func ensureAccepted(_ result: RemoteAgentActionResult) throws {
        guard result.accepted else {
            throw RemoteAPIError(code: "agent_input_rejected", status: 409)
        }
    }

    private func draftKey(_ agent: RemoteAgent) -> String {
        agent.device_id + "\u{1f}" + agent.session_id
    }

    private func open(api: RemoteAPI) {
        guard !legacyWatchedDeviceIDs.isEmpty else { return }
        socketOpened = true
        // Accept the first snapshot after any fresh open regardless of revision counter
        // so Mac app restarts that reset revisions never deadlock updates.
        awaitingFreshSnapshotDevices.formUnion(legacyWatchedDeviceIDs)
        socket.open(api: api, role: "mobile")
        for deviceID in legacyWatchedDeviceIDs {
            socket.send(["type": "watch_agents", "device_id": deviceID])
        }
    }

    private func handle(_ message: [String: Any]) {
        switch message["type"] as? String {
        case "pong":
            let wasDisconnected = !connected
            connected = true
            connectionPhase = .connected
            retryCount = 0
            if wasDisconnected {
                triggerOfflineFlush(includeFailed: false)
                evaluateFollowUpFlushes()
            }
        case "agent_update":
            guard let data = try? JSONSerialization.data(withJSONObject: message),
                  let snapshot = try? JSONDecoder().decode(RemoteAgentDeviceSnapshot.self, from: data),
                  watchedDeviceIDs.contains(snapshot.device_id)
            else { return }
            ingest(snapshot)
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

    /// Coalesces raw encrypted `"agents"` payloads BEFORE JSON decoding so bursts
    /// inside the 120 ms window decode only the latest frame off `@MainActor`.
    private func ingestRawSnapshot(_ rawData: Data, fallbackDeviceID: String) {
        let wasDisconnected = !connected
        let isFirstForDevice = snapshots[fallbackDeviceID] == nil
            || awaitingFreshSnapshotDevices.contains(fallbackDeviceID)
        pendingRawSnapshots[fallbackDeviceID] = (rawData, fallbackDeviceID)
        if !connected { connected = true }
        if connectionPhase != .connected { connectionPhase = .connected }
        retryCount = 0
        if error != nil { error = nil }
        if isFirstForDevice {
            flushPendingRawSnapshotsThenCommit(syncHistoryOnFirst: true)
        } else {
            scheduleFlush()
        }
        if wasDisconnected {
            triggerOfflineFlush(includeFailed: false)
            evaluateFollowUpFlushes()
        }
    }

    func ingest(_ snapshot: RemoteAgentDeviceSnapshot) {
        let wasDisconnected = !connected
        let isFirstForDevice = snapshots[snapshot.device_id] == nil
            || awaitingFreshSnapshotDevices.contains(snapshot.device_id)
        pendingSnapshots[snapshot.device_id] = snapshot
        if !connected { connected = true }
        if connectionPhase != .connected { connectionPhase = .connected }
        retryCount = 0
        if error != nil { error = nil }
        if isFirstForDevice {
            flushPendingSnapshotsNow()
            syncHistoryIndex(deviceID: snapshot.device_id)
        } else {
            scheduleFlush()
        }
        if wasDisconnected {
            triggerOfflineFlush(includeFailed: false)
            evaluateFollowUpFlushes()
        }
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        let current = generation
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, self.generation == current else { return }
            self.flushTask = nil
            if !self.pendingRawSnapshots.isEmpty {
                self.flushPendingRawSnapshotsThenCommit(syncHistoryOnFirst: false)
            } else {
                self.flushPendingSnapshotsNow()
            }
        }
    }

    private func flushPendingRawSnapshotsThenCommit(syncHistoryOnFirst: Bool) {
        let rawBatch = pendingRawSnapshots
        pendingRawSnapshots.removeAll(keepingCapacity: true)
        guard !rawBatch.isEmpty else {
            if !pendingSnapshots.isEmpty {
                flushPendingSnapshotsNow()
            }
            return
        }
        let current = generation
        let watched = Set(watchedDeviceIDs)
        rawDecodeTask?.cancel()
        rawDecodeTask = Task { [weak self] in
            let decoded: [RemoteAgentDeviceSnapshot] = await Task.detached(priority: .userInitiated) {
                let decoder = JSONDecoder()
                var out: [RemoteAgentDeviceSnapshot] = []
                out.reserveCapacity(rawBatch.count)
                for (_, entry) in rawBatch {
                    if let snap = try? decoder.decode(RemoteAgentDeviceSnapshot.self, from: entry.data) {
                        let resolved = snap.withFallbackDeviceID(entry.fallbackDeviceID)
                        if watched.contains(resolved.device_id) {
                            out.append(resolved)
                        }
                    }
                }
                return out
            }.value
            guard !Task.isCancelled, let self, self.generation == current else { return }
            var firstSyncDevices: [String] = []
            for snap in decoded {
                let isFirst = self.snapshots[snap.device_id] == nil
                    || self.awaitingFreshSnapshotDevices.contains(snap.device_id)
                self.pendingSnapshots[snap.device_id] = snap
                if syncHistoryOnFirst || isFirst {
                    firstSyncDevices.append(snap.device_id)
                }
            }
            self.flushPendingSnapshotsNow()
            for devID in firstSyncDevices {
                self.syncHistoryIndex(deviceID: devID)
            }
        }
    }

    private func flushPendingSnapshotsNow() {
        flushTask?.cancel()
        flushTask = nil
        var updatedSnapshots: [RemoteAgentDeviceSnapshot] = []
        for (deviceID, snapshot) in pendingSnapshots {
            let isFreshBaseline = awaitingFreshSnapshotDevices.remove(deviceID) != nil
            if isFreshBaseline || snapshot.revision >= (snapshots[deviceID]?.revision ?? -1) {
                snapshots[deviceID] = snapshot
                updatedSnapshots.append(snapshot)
            }
        }
        pendingSnapshots = [:]
        if !watchedDeviceIDs.isEmpty {
            let nextInitial = watchedDeviceIDs.allSatisfy { snapshots[$0] != nil }
            if hasReceivedInitialSnapshot != nextInitial {
                hasReceivedInitialSnapshot = nextInitial
            }
        }
        if isShowingCachedSnapshot { isShowingCachedSnapshot = false }
        if isSyncingSnapshot { isSyncingSnapshot = false }
        publishSnapshots(isFromCache: false)
        for snap in updatedSnapshots {
            schedulePersistSnapshot(snap)
        }
        if !updatedSnapshots.isEmpty {
            schedulePrefetchRecentDetails()
        }
    }

    private func schedulePersistSnapshot(_ snapshot: RemoteAgentDeviceSnapshot) {
        guard let sessionCache else { return }
        let deviceID = snapshot.device_id
        let deviceName = deviceNameProvider?(deviceID) ?? deviceID
        let hasActiveStreaming = snapshot.agents.contains { $0.status.isActive }
        let needsInitialHydration = !hydratedSavedSessionsDevices.contains(deviceID)
        // Throttle repetitive SQLite snapshot writes during active streaming bursts
        // while keeping idle/initial persistence prompt so ended sessions archive immediately.
        let debounce: Duration = (hasActiveStreaming && !needsInitialHydration)
            ? .milliseconds(2000)
            : .milliseconds(160)
        snapshotPersistTasks[deviceID]?.cancel()
        snapshotPersistTasks[deviceID] = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            let archiveChanged = await sessionCache.saveAgentSnapshot(snapshot, deviceName: deviceName)
            let mustReload = archiveChanged || needsInitialHydration
            guard mustReload else {
                await MainActor.run { [weak self] in
                    self?.snapshotPersistTasks.removeValue(forKey: deviceID)
                }
                return
            }
            let updatedSaved = await sessionCache.loadSavedAgentSessions(deviceID: deviceID)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.snapshotPersistTasks.removeValue(forKey: deviceID)
                self.hydratedSavedSessionsDevices.insert(deviceID)
                if self.watchedDeviceIDs.contains(deviceID) || self.watchedDeviceIDs.isEmpty {
                    let filtered = updatedSaved.filter { !$0.agent.isBotExecutionRecord }
                    if self.savedSessions != filtered {
                        self.savedSessions = filtered
                    }
                }
            }
        }
    }

    /// Low-priority background prefetch for top 2 most-recent sessions using a small
    /// tail window (`maxTurns: 4`) and conditional `knownContentSignature` checks.
    /// Waits 4 seconds after connect and cancels immediately when the user opens a
    /// thread so prefetch traffic never head-of-line blocks foreground session loads.
    private func schedulePrefetchRecentDetails() {
        guard connected, let api = currentAPI, sessionCache != nil else { return }
        let candidates = Array(agents.prefix(2))
        guard !candidates.isEmpty else { return }
        prefetchTask?.cancel()
        let current = generation
        prefetchTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4.0))
            guard !Task.isCancelled, let self, self.generation == current, self.connected else { return }
            for agent in candidates {
                guard !Task.isCancelled, self.generation == current, self.connected else { return }
                let cached = await self.loadCachedExecutionDetail(
                    deviceID: agent.device_id,
                    sessionID: agent.session_id
                )
                // Skip idle sessions whose cached last_activity already matches.
                if let cached,
                   agent.status == .idle,
                   cached.lastActivity == agent.last_activity,
                   !cached.detail.turns.isEmpty {
                    continue
                }
                do {
                    let result = try await api.agentDetailResult(
                        deviceID: agent.device_id,
                        sessionID: agent.session_id,
                        terminalID: agent.terminal_id,
                        source: agent.source,
                        cwd: agent.cwd,
                        maxTurns: 4,
                        knownContentSignature: cached?.detail.content_signature
                    )
                    guard !Task.isCancelled, self.generation == current else { return }
                    switch result {
                    case .unchanged(_, _, let rev, _):
                        self.markExecutionDetailValidated(
                            deviceID: agent.device_id,
                            sessionID: agent.session_id,
                            lastActivity: agent.last_activity,
                            snapshotRevision: rev
                        )
                    case .detail(let detail):
                        self.cacheExecutionDetail(
                            detail,
                            deviceID: agent.device_id,
                            sessionID: agent.session_id,
                            lastActivity: agent.last_activity
                        )
                    }
                } catch {
                    // Prefetch is strictly best-effort.
                }
            }
        }
    }

    private func resolveStablePromptTimestamp(for agent: RemoteAgent) -> RemoteAgent {
        let key = "\(agent.device_id)::\(agent.session_id)"
        let normalizedPrompt: String? = {
            guard let raw = agent.last_user_prompt?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return raw
        }()
        let userMessageCount = agent.conversationMessages.filter(\.is_user).count

        if let hostPromptAt = agent.prompt_submitted_at?.trimmingCharacters(in: .whitespacesAndNewlines),
           !hostPromptAt.isEmpty {
            stablePromptOrderBySession[key] = PromptOrderTrack(
                timestamp: hostPromptAt,
                lastPromptKey: normalizedPrompt,
                userMessageCount: userMessageCount
            )
            return agent
        }

        // Legacy host fallback: freeze the first observed timestamp and advance it
        // ONLY when a new user prompt is submitted, never on tool/streaming ticks.
        if var existing = stablePromptOrderBySession[key] {
            let promptChanged = normalizedPrompt != nil
                && existing.lastPromptKey != nil
                && normalizedPrompt != existing.lastPromptKey
            let firstPromptArrived = normalizedPrompt != nil && existing.lastPromptKey == nil
            let userCountGrew = userMessageCount > existing.userMessageCount
            if promptChanged || firstPromptArrived || userCountGrew {
                existing.timestamp = agent.last_activity
                existing.lastPromptKey = normalizedPrompt ?? existing.lastPromptKey
                existing.userMessageCount = max(existing.userMessageCount, userMessageCount)
                stablePromptOrderBySession[key] = existing
            }
            return agent.withPromptSubmittedAt(existing.timestamp)
        } else {
            let initial = agent.last_activity
            stablePromptOrderBySession[key] = PromptOrderTrack(
                timestamp: initial,
                lastPromptKey: normalizedPrompt,
                userMessageCount: userMessageCount
            )
            return agent.withPromptSubmittedAt(initial)
        }
    }

    private func publishSnapshots(isFromCache: Bool = false) {
        let previousByKey = Dictionary(
            agents.map { ("\($0.device_id)::\($0.session_id)", $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        let resolvedAgents = snapshots.values
            .flatMap(\.agents)
            .map { resolveStablePromptTimestamp(for: $0) }
        if !isFromCache {
            for next in resolvedAgents {
                let key = "\(next.device_id)::\(next.session_id)"
                if let previous = previousByKey[key],
                   AgentThreadTimelineState.didSwitchConversation(from: previous, to: next) {
                    clearCachedConversationState(deviceID: next.device_id, sessionID: next.session_id)
                }
            }
        }
        // Precompute sort timestamps once (Schwartzian transform) instead of inside the comparator.
        let sortedAgents = resolvedAgents
            .map { (agent: $0, date: $0.promptOrderDate, raw: $0.effectivePromptSubmittedAt) }
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                if lhs.raw != rhs.raw { return lhs.raw > rhs.raw }
                return lhs.agent.id < rhs.agent.id
            }
            .map(\.agent)
        if agents != sortedAgents {
            agents = sortedAgents
        }
        let nextPrompts: [RemoteAgentPrompt] = isFromCache ? [] : snapshots.values
            .flatMap(\.prompts)
            .sorted { lhs, rhs in
                if lhs.device_id != rhs.device_id { return lhs.device_id < rhs.device_id }
                if lhs.session_id != rhs.session_id { return lhs.session_id < rhs.session_id }
                return lhs.id < rhs.id
            }
        if prompts != nextPrompts {
            prompts = nextPrompts
        }
        let nextCatalogs: [String: RemoteAgentCatalog] = snapshots.reduce(into: [:]) { result, entry in
            let catalog = entry.value.catalog ?? .empty
            result[entry.key] = catalog
            if !catalog.quick_commands.isEmpty {
                quickCommands?.applyDesktopCommands(catalog.quick_commands, for: entry.key)
            }
        }
        if catalogs != nextCatalogs {
            catalogs = nextCatalogs
        }
        if !isFromCache {
            recordRunPinnedExecutingAgents(agents)
            attentionInbox?.observeAgents(agents)
        }

        // Only auto-flush if there are eligible, non-failed offline items waiting for these agents.
        if !isFromCache, connected, let offlineQueue,
           offlineQueue.items.contains(where: { item in
               item.targetKind == .agent
                   && item.lastError == nil
                   && agents.contains(where: { $0.device_id == item.deviceID && $0.session_id == item.sessionID })
           }) {
            triggerOfflineFlush(includeFailed: false)
        }

        if !isFromCache {
            evaluateFollowUpFlushes()
        }
    }

    private func triggerOfflineFlush(includeFailed: Bool) {
        guard connected else { return }
        offlineFlushTask?.cancel()
        let current = generation
        offlineFlushTask = Task { [weak self] in
            guard let self, self.generation == current else { return }
            await self.flushOfflineMessages(includeFailed: includeFailed)
        }
    }

    private func scheduleReconnect() {
        guard retryTask == nil, let api = currentAPI else { return }
        connected = false
        socketOpened = false
        connectionPhase = .reconnecting
        socket.close()
        retryCount += 1
        let exponent = min(retryCount - 1, 4)
        let delay = min(Double(1 << exponent), 15)
        let current = generation
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.generation == current else { return }
            self.retryTask = nil
            self.open(api: api)
        }
    }
}
