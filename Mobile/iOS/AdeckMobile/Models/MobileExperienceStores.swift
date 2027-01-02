import Foundation
import UIKit

// MARK: - Persistent Draft Store

/// Persists unsent drafts across app restarts, strictly partitioned per account.
///
/// Updates the in-memory dictionary synchronously in O(1) while coalescing
/// `UserDefaults` plist writes behind a 500 ms debounce (flushing immediately
/// on clear/remove or app resignation) so typing never blocks the main thread
/// on synchronous `cfprefsd` XPC IPC.
@MainActor
final class MobileDraftStore {
    private nonisolated(unsafe) let defaults: UserDefaults
    private let storageKey: String
    private nonisolated(unsafe) var values: [String: String] = [:]
    private var persistTask: Task<Void, Never>?
    private nonisolated(unsafe) var isDirty = false
    nonisolated(unsafe) private var resignObserver: NSObjectProtocol?
    private let persistDebounce: Duration

    init(
        accountID: String,
        defaults: UserDefaults = .standard,
        persistDebounce: Duration = .milliseconds(500)
    ) {
        self.defaults = defaults
        self.storageKey = "mobile.drafts.v1.\(accountID)"
        self.persistDebounce = persistDebounce
        if let stored = defaults.dictionary(forKey: storageKey) as? [String: String] {
            values = stored
        }
        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushPendingPersistence()
            }
        }
    }

    deinit {
        persistTask?.cancel()
        if isDirty {
            if values.isEmpty {
                defaults.removeObject(forKey: storageKey)
            } else {
                defaults.set(values, forKey: storageKey)
            }
        }
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
    }

    func value(for key: String) -> String {
        values[key] ?? ""
    }

    /// Synchronously updates and persists a draft (preserving immediate
    /// cross-instance visibility for explicit callers and unit tests).
    func set(_ text: String, for key: String) {
        if text.isEmpty {
            guard values.removeValue(forKey: key) != nil else { return }
        } else {
            guard values[key] != text else { return }
            values[key] = text
        }
        persistNow()
    }

    /// Updates the in-memory draft synchronously in O(1) while coalescing
    /// `UserDefaults` plist writes behind `persistDebounce` (flushing immediately
    /// on clear/remove, app resignation, or teardown) so live composer typing
    /// never blocks `@MainActor` on synchronous `cfprefsd` XPC IPC.
    func setDebounced(_ text: String, for key: String) {
        if text.isEmpty {
            guard values.removeValue(forKey: key) != nil else { return }
        } else {
            guard values[key] != text else { return }
            values[key] = text
        }
        schedulePersist()
    }

    func clearIfMatching(_ expected: String, for key: String) {
        guard values[key] == expected else { return }
        values.removeValue(forKey: key)
        persistNow()
    }

    func remove(for key: String) {
        guard values.removeValue(forKey: key) != nil else { return }
        persistNow()
    }

    func clearAll() {
        persistTask?.cancel()
        persistTask = nil
        isDirty = false
        values.removeAll()
        defaults.removeObject(forKey: storageKey)
    }

    func flushPendingPersistence() {
        guard isDirty else { return }
        persistNow()
    }

    private func schedulePersist() {
        isDirty = true
        persistTask?.cancel()
        let delay = persistDebounce
        if delay == .zero {
            persistNow()
            return
        }
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.persistNow()
        }
    }

    private func persistNow() {
        persistTask?.cancel()
        persistTask = nil
        isDirty = false
        if values.isEmpty {
            defaults.removeObject(forKey: storageKey)
        } else {
            defaults.set(values, forKey: storageKey)
        }
    }
}

// MARK: - Offline Outbound Message Queue

struct MobilePendingOutboundMessage: Codable, Identifiable, Equatable, Sendable {
    enum TargetKind: String, Codable, Equatable, Sendable {
        case agent
        case bot
    }

    let id: String
    let operationID: String
    let targetKind: TargetKind
    let deviceID: String
    let sessionID: String
    let text: String
    let createdAt: Date
    var lastError: String?

    init(
        id: String = UUID().uuidString,
        operationID: String = UUID().uuidString,
        targetKind: TargetKind,
        deviceID: String,
        sessionID: String,
        text: String,
        createdAt: Date = Date(),
        lastError: String? = nil
    ) {
        self.id = id
        self.operationID = operationID
        self.targetKind = targetKind
        self.deviceID = deviceID
        self.sessionID = sessionID
        self.text = text
        self.createdAt = createdAt
        self.lastError = lastError
    }
}

/// Bounded FIFO queue that holds unsent mobile messages when the paired Mac is
/// unreachable and flushes them strictly in order once reconnected.
@MainActor
final class MobileOfflineMessageQueue: ObservableObject {
    static let maxQueuedMessages = 32

    @Published private(set) var items: [MobilePendingOutboundMessage] = []
    @Published private(set) var isFlushing = false

    private var activeFlushScopes: Set<String> = []
    private var pendingReflushScopes: Set<String> = []
    private nonisolated(unsafe) let defaults: UserDefaults
    private let storageKey: String

    init(accountID: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.storageKey = "mobile.offlineQueue.v1.\(accountID)"
        load()
    }

    @discardableResult
    func enqueue(
        targetKind: MobilePendingOutboundMessage.TargetKind,
        deviceID: String,
        sessionID: String,
        text: String
    ) -> MobilePendingOutboundMessage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, items.count < Self.maxQueuedMessages else { return nil }
        let entry = MobilePendingOutboundMessage(
            targetKind: targetKind,
            deviceID: deviceID,
            sessionID: sessionID,
            text: trimmed
        )
        items.append(entry)
        persist()
        return entry
    }

    func items(
        targetKind: MobilePendingOutboundMessage.TargetKind,
        deviceID: String,
        sessionID: String? = nil
    ) -> [MobilePendingOutboundMessage] {
        items.filter { item in
            item.targetKind == targetKind
                && item.deviceID == deviceID
                && (sessionID == nil || item.sessionID == sessionID)
        }
    }

    func remove(id: String) {
        items.removeAll { $0.id == id }
        persist()
    }

    func markError(_ error: String?, for id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].lastError = error
        persist()
    }

    func clearError(for id: String) {
        markError(nil, for: id)
    }

    func clearAll() {
        items.removeAll()
        defaults.removeObject(forKey: storageKey)
    }

    /// Flushes matching items strictly in FIFO order, stopping on the first
    /// failure so queued follow-ups never cascade into a broken turn.
    func flush(
        scope: String = "default",
        includeFailed: Bool = false,
        matching predicate: (MobilePendingOutboundMessage) -> Bool,
        deliver: (MobilePendingOutboundMessage) async -> Result<Void, Error>
    ) async {
        if activeFlushScopes.contains(scope) {
            pendingReflushScopes.insert(scope)
            return
        }
        activeFlushScopes.insert(scope)
        isFlushing = !activeFlushScopes.isEmpty
        defer {
            activeFlushScopes.remove(scope)
            pendingReflushScopes.remove(scope)
            isFlushing = !activeFlushScopes.isEmpty
        }

        while true {
            pendingReflushScopes.remove(scope)
            let candidates = items.filter { item in
                guard predicate(item) else { return false }
                return includeFailed || item.lastError == nil
            }
            guard !candidates.isEmpty else { return }

            var stoppedOnFailure = false
            for candidate in candidates {
                guard items.contains(where: { $0.id == candidate.id }) else { continue }
                switch await deliver(candidate) {
                case .success:
                    remove(id: candidate.id)
                case .failure(let error):
                    markError(error.localizedDescription, for: candidate.id)
                    stoppedOnFailure = true
                    break
                }
                if stoppedOnFailure { break }
            }

            if stoppedOnFailure || !pendingReflushScopes.contains(scope) {
                return
            }
        }
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([MobilePendingOutboundMessage].self, from: data) else {
            return
        }
        items = decoded
    }

    private func persist() {
        if items.isEmpty {
            defaults.removeObject(forKey: storageKey)
        } else if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

// MARK: - Needs You Noise-Reduced Attention Inbox

struct MobileAttentionCompletionItem: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let deviceID: String
    let sessionID: String
    let agentID: String
    let displayName: String
    let title: String
    let summary: String
    let completedAt: Date
}

/// Noise-reduced "Needs You" inbox state.
///
/// Aggregates finished top-level agent turns while explicitly filtering out
/// currently running work and dispatched subagent / child workers. Read and
/// cleared states are persisted per account; active approval/question prompts
/// are always pinned and cannot be cleared until resolved.
@MainActor
final class MobileAttentionInboxStore: ObservableObject {
    @Published private(set) var completedItems: [MobileAttentionCompletionItem] = []
    @Published private(set) var readIDs: Set<String> = []
    @Published private(set) var clearedIDs: Set<String> = []

    private var clearedIDOrder: [String] = []
    private var lastObservedStatusByKey: [String: RemoteAgentStatus] = [:]
    private nonisolated(unsafe) let defaults: UserDefaults
    private let storageKey: String

    private struct PersistedState: Codable {
        var completedItems: [MobileAttentionCompletionItem]
        var readIDs: [String]
        var clearedIDs: [String]
    }

    init(accountID: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.storageKey = "mobile.attentionInbox.v1.\(accountID)"
        load()
    }

    /// Detects top-level agent completions (`processing`/`running` -> `idle`)
    /// while skipping running work and child/subagent workers.
    func observeAgents(_ agents: [RemoteAgent], now: Date = Date()) {
        var changed = false
        for agent in agents {
            let key = Self.agentKey(deviceID: agent.device_id, sessionID: agent.session_id)
            let previous = lastObservedStatusByKey[key]
            lastObservedStatusByKey[key] = agent.status

            guard !Self.isChildOrSubagentWorker(agent) else { continue }

            // Record a completion when an active agent finishes its turn.
            if let previous,
               (previous == .processing || previous == .running),
               agent.status == .idle {
                let itemID = "\(key)::\(agent.last_activity)"
                if !completedItems.contains(where: { $0.id == itemID }) && !clearedIDs.contains(itemID) {
                    let item = MobileAttentionCompletionItem(
                        id: itemID,
                        deviceID: agent.device_id,
                        sessionID: agent.session_id,
                        agentID: agent.id,
                        displayName: agent.display_name,
                        title: agent.taskSummary,
                        summary: agent.recentProgressSummary ?? String(localized: "Finished turn"),
                        completedAt: now
                    )
                    completedItems.insert(item, at: 0)
                    if completedItems.count > 60 {
                        completedItems = Array(completedItems.prefix(60))
                    }
                    changed = true
                }
            }
        }
        if changed { persist() }
    }

    var visibleCompletedItems: [MobileAttentionCompletionItem] {
        completedItems.filter { !clearedIDs.contains($0.id) }
    }

    func waitingAgentsWithoutPrompt(
        agents: [RemoteAgent],
        prompts: [RemoteAgentPrompt]
    ) -> [RemoteAgent] {
        let promptedSessions = Set(prompts.map { "\($0.device_id)::\($0.session_id)" })
        return agents.filter { agent in
            agent.status.needsAttention
                && !Self.isChildOrSubagentWorker(agent)
                && !promptedSessions.contains("\(agent.device_id)::\(agent.session_id)")
        }
    }

    func isRead(_ id: String) -> Bool {
        readIDs.contains(id)
    }

    func markRead(_ id: String) {
        guard readIDs.insert(id).inserted else { return }
        persist()
    }

    func markUnread(_ id: String) {
        guard readIDs.remove(id) != nil else { return }
        persist()
    }

    func clearCompleted(id: String) {
        appendClearedID(id)
        readIDs.remove(id)
        completedItems.removeAll { $0.id == id }
        persist()
    }

    func clearAllReadCompleted() {
        let toClear = visibleCompletedItems.filter { readIDs.contains($0.id) }.map(\.id)
        guard !toClear.isEmpty else { return }
        for id in toClear {
            appendClearedID(id)
            readIDs.remove(id)
        }
        completedItems.removeAll { clearedIDs.contains($0.id) }
        persist()
    }

    func markAllCompletedRead() {
        var changed = false
        for item in visibleCompletedItems {
            if readIDs.insert(item.id).inserted {
                changed = true
            }
        }
        if changed { persist() }
    }

    func badgeCount(prompts: [RemoteAgentPrompt], agents: [RemoteAgent]) -> Int {
        let unreadCompletions = visibleCompletedItems.count(where: { !readIDs.contains($0.id) })
        let unpromptedWaiting = waitingAgentsWithoutPrompt(agents: agents, prompts: prompts).count
        return prompts.count + unpromptedWaiting + unreadCompletions
    }

    func clearAll() {
        completedItems.removeAll()
        readIDs.removeAll()
        clearedIDs.removeAll()
        clearedIDOrder.removeAll()
        lastObservedStatusByKey.removeAll()
        defaults.removeObject(forKey: storageKey)
    }

    nonisolated static func isChildOrSubagentWorker(_ agent: RemoteAgent) -> Bool {
        let loweredTitle = agent.title.lowercased()
        let loweredSource = agent.source.lowercased()
        if loweredSource.contains("subagent") || loweredSource.contains("worker") {
            return true
        }
        if loweredTitle.hasPrefix("[worker]") || loweredTitle.hasPrefix("[subagent]") {
            return true
        }
        return false
    }

    private static func agentKey(deviceID: String, sessionID: String) -> String {
        "\(deviceID)::\(sessionID)"
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) else {
            return
        }
        completedItems = decoded.completedItems
        let validIDs = Set(completedItems.map(\.id))
        readIDs = Set(decoded.readIDs).intersection(validIDs)
        clearedIDOrder = Array(decoded.clearedIDs.suffix(200))
        clearedIDs = Set(clearedIDOrder)
    }

    private func appendClearedID(_ id: String) {
        if clearedIDs.insert(id).inserted {
            clearedIDOrder.append(id)
            if clearedIDOrder.count > 200 {
                let evicted = clearedIDOrder.removeFirst()
                clearedIDs.remove(evicted)
            }
        }
    }

    private func persist() {
        let validIDs = Set(completedItems.map(\.id))
        let prunedReadIDs = readIDs.intersection(validIDs)
        if prunedReadIDs != readIDs {
            readIDs = prunedReadIDs
        }
        let state = PersistedState(
            completedItems: completedItems,
            readIDs: Array(prunedReadIDs),
            clearedIDs: Array(clearedIDOrder.suffix(200))
        )
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

// MARK: - Quick Commands Cache & Merger

@MainActor
final class MobileQuickCommandsStore: ObservableObject {
    @Published private(set) var commandsByDevice: [String: [RemoteQuickCommand]] = [:]

    private nonisolated(unsafe) let defaults: UserDefaults
    private let storageKey: String

    init(accountID: String, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.storageKey = "mobile.quickCommands.v1.\(accountID)"
        load()
    }

    func commands(for deviceID: String, kind: RemoteQuickCommandKind? = nil, cwd: String? = nil) -> [RemoteQuickCommand] {
        let base = commandsByDevice[deviceID] ?? Self.fallbackDefaults
        return base.filter { cmd in
            if let kind, cmd.kind != kind { return false }
            return cmd.isAvailable(in: cwd)
        }
    }

    func applyDesktopCommands(_ commands: [RemoteQuickCommand], for deviceID: String) {
        guard !commands.isEmpty || commandsByDevice[deviceID] != nil else { return }
        if commandsByDevice[deviceID] != commands {
            commandsByDevice[deviceID] = commands
            persist()
        }
    }

    func upsertLocal(_ command: RemoteQuickCommand, for deviceID: String) {
        var list = commandsByDevice[deviceID] ?? Self.fallbackDefaults
        if let index = list.firstIndex(where: { $0.id == command.id }) {
            list[index] = command
        } else {
            list.append(command)
        }
        commandsByDevice[deviceID] = list
        persist()
    }

    func deleteLocal(id: String, for deviceID: String) {
        var list = commandsByDevice[deviceID] ?? Self.fallbackDefaults
        list.removeAll { $0.id == id }
        commandsByDevice[deviceID] = list
        persist()
    }

    func clearAll() {
        commandsByDevice.removeAll()
        defaults.removeObject(forKey: storageKey)
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([String: [RemoteQuickCommand]].self, from: data) else {
            return
        }
        commandsByDevice = decoded
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(commandsByDevice) {
            defaults.set(data, forKey: storageKey)
        }
    }

    static var fallbackDefaults: [RemoteQuickCommand] {
        [
            RemoteQuickCommand(
                id: "builtin-git-status",
                title: String(localized: "Git Status"),
                body: "git status --short",
                kind: .terminal,
                auto_enter: true,
                scope: "global",
                workspace: nil
            ),
            RemoteQuickCommand(
                id: "builtin-git-diff-stat",
                title: String(localized: "Git Diff Stat"),
                body: "git diff --stat",
                kind: .terminal,
                auto_enter: true,
                scope: "global",
                workspace: nil
            ),
            RemoteQuickCommand(
                id: "builtin-review-changes",
                title: String(localized: "Review Uncommitted Changes"),
                body: "Review my current uncommitted git diff for bugs, edge cases, and missing tests.",
                kind: .prompt,
                auto_enter: true,
                scope: "global",
                workspace: nil
            ),
            RemoteQuickCommand(
                id: "builtin-summarize-progress",
                title: String(localized: "Summarize Progress"),
                body: "Summarize what has been completed so far, what remains, and any blockers.",
                kind: .prompt,
                auto_enter: true,
                scope: "global",
                workspace: nil
            ),
        ]
    }
}
