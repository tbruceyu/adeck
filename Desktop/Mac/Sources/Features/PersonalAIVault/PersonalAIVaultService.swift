#if os(macOS)
import AdeckHUD
import Combine
import Foundation
import OSLog

/// Canonical store and bidirectional sync coordinator for Adeck Personal AI Vault.
/// Works offline-first on local disk, seamlessly syncs with Adeck Cloud Server
/// (`/api/vault/sync`) when signed into `RemoteAccessController`, and bridges the
/// local headless `AdeckDaemon` daemon over HTTP/UDS.
@MainActor
final class PersonalAIVaultService: ObservableObject {
    static let shared = PersonalAIVaultService()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "PersonalAIVault"
    )

    static let autoSyncDefaultsKey = "personalAIVault.autoSyncEnabled"
    static let secretRedactionDefaultsKey = "personalAIVault.redactSecrets"
    static let uploadScopeMemoriesKey = "personalAIVault.uploadScope.memories"
    static let uploadScopeAgentsKey = "personalAIVault.uploadScope.agents"
    static let uploadScopeConfigsKey = "personalAIVault.uploadScope.configs"
    static let uploadScopeSessionsKey = "personalAIVault.uploadScope.sessions"

    struct DiscoveredLocalAsset: Identifiable, Equatable, Sendable {
        let id: String
        let kind: VaultConfigKind
        let slug: String
        let title: String
        let sourcePath: String
        let description: String
        let payload: [String: VaultJSONValue]
    }

    private struct PersistedVaultState: Codable {
        var schemaVersion: Int = 1
        var syncCursor: Int = 0
        var lastSyncedAt: String?
        var agents: [VaultAgentProfile] = VaultAgentProfile.builtInDefaults
        var memories: [VaultMemoryItem] = []
        var configs: [VaultConfigAsset] = []
        var sessions: [VaultInteractionSession] = []
    }

    @Published private(set) var agents: [VaultAgentProfile] = VaultAgentProfile.builtInDefaults
    @Published private(set) var memories: [VaultMemoryItem] = []
    @Published private(set) var configs: [VaultConfigAsset] = []
    @Published private(set) var sessions: [VaultInteractionSession] = []
    @Published private(set) var syncedDevices: [VaultDeviceSyncInfo] = []

    @Published private(set) var syncCursor: Int = 0
    @Published private(set) var lastSyncedAt: String?
    @Published private(set) var isSyncing: Bool = false
    @Published private(set) var lastSyncError: String?
    @Published private(set) var statusBanner: String?

    @Published private(set) var daemonHealth: AdeckDaemonHealth?
    @Published private(set) var daemonTargets: [AdeckDaemonTarget] = []
    @Published private(set) var daemonChannels: [AdeckDaemonChannel] = []
    @Published private(set) var daemonCloudStatus: AdeckDaemonCloudStatus?
    @Published private(set) var daemonProjects: [VaultSyncProjectItem] = []
    @Published private(set) var isLoadingProjects: Bool = false
    @Published private(set) var isUpdatingWhitelist: Bool = false
    @Published private(set) var daemonReachable: Bool = false

    private var isApplyingDaemonSnapshot: Bool = false

    @Published var autoSyncEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoSyncEnabled, forKey: Self.autoSyncDefaultsKey)
            guard !isApplyingDaemonSnapshot, autoSyncEnabled != oldValue else { return }
            syncSettingsToDaemon(autoSyncEnabled: autoSyncEnabled)
        }
    }
    @Published var redactSecrets: Bool {
        didSet {
            UserDefaults.standard.set(redactSecrets, forKey: Self.secretRedactionDefaultsKey)
            guard !isApplyingDaemonSnapshot, redactSecrets != oldValue else { return }
            syncSettingsToDaemon(redactSecrets: redactSecrets)
        }
    }
    @Published var uploadScope: VaultUploadScope {
        didSet {
            guard uploadScope != oldValue else { return }
            UserDefaults.standard.set(uploadScope.memories, forKey: Self.uploadScopeMemoriesKey)
            UserDefaults.standard.set(uploadScope.agents, forKey: Self.uploadScopeAgentsKey)
            UserDefaults.standard.set(uploadScope.configs, forKey: Self.uploadScopeConfigsKey)
            UserDefaults.standard.set(uploadScope.sessions, forKey: Self.uploadScopeSessionsKey)
            guard !isApplyingDaemonSnapshot else { return }
            syncSettingsToDaemon(uploadScope: uploadScope)
        }
    }

    private let storageURL: URL
    private let daemonClient: AdeckDaemonClient
    private let isFeatureEnabled: @MainActor () -> Bool
    private var lastHandledFeatureEnabled: Bool
    private var isPausingDaemonAutoSync: Bool = false
    private var cancellables: Set<AnyCancellable> = []
    private var debouncedSyncTask: Task<Void, Never>?

    var desiredDaemonAutoSyncEnabled: Bool {
        isFeatureEnabled() && autoSyncEnabled
    }

    var activeAgents: [VaultAgentProfile] {
        agents.filter { $0.deletedAt == nil }
    }

    var activeMemories: [VaultMemoryItem] {
        memories
            .filter { $0.deletedAt == nil }
            .sorted { lhs, rhs in
                if lhs.pinned != rhs.pinned { return lhs.pinned && !rhs.pinned }
                return lhs.updatedAt > rhs.updatedAt
            }
    }

    var proposedMemories: [VaultMemoryItem] {
        activeMemories.filter { $0.status == .proposed }
    }

    var activeConfigs: [VaultConfigAsset] {
        configs.filter { $0.deletedAt == nil }
    }

    var activeSessions: [VaultInteractionSession] {
        sessions
            .filter { $0.deletedAt == nil }
            .sorted { lhs, rhs in
                if lhs.starred != rhs.starred { return lhs.starred && !rhs.starred }
                return lhs.updatedAt > rhs.updatedAt
            }
    }

    var isCloudSignedIn: Bool {
        RemoteAccessController.shared.authenticatedVaultContext != nil
            || daemonCloudStatus?.configured == true
    }

    /// Canonical live sync phase projected from `adeck-daemon` (Single Source of Truth).
    var effectiveSyncPhase: VaultCloudSyncPhase {
        if isSyncing || daemonCloudStatus?.isSyncing == true {
            return .syncing
        }
        if let status = daemonCloudStatus {
            if status.configured {
                return status.syncPhase
            }
            if RemoteAccessController.shared.authenticatedVaultContext != nil {
                return lastSyncError != nil ? .error : (lastSyncedAt != nil ? .synced : .idle)
            }
            return .unconfigured
        }
        guard RemoteAccessController.shared.authenticatedVaultContext != nil else {
            return .unconfigured
        }
        if lastSyncError != nil { return .error }
        return lastSyncedAt != nil ? .synced : .idle
    }

    var effectiveIsSyncing: Bool {
        isSyncing || daemonCloudStatus?.isSyncing == true
    }

    var effectiveSyncProgress: VaultCloudSyncProgress? {
        daemonCloudStatus?.syncProgress
    }

    var effectiveLastSyncedAt: String? {
        daemonCloudStatus?.lastSyncedAt ?? lastSyncedAt
    }

    var effectiveSyncError: String? {
        daemonCloudStatus?.lastError ?? lastSyncError
    }

    var whitelistedProjectsCount: Int {
        daemonCloudStatus?.whitelistedProjectCount ?? uploadScope.projectWhitelist.count
    }

    var uploadedSessionsCount: Int {
        daemonCloudStatus?.uploadedSessionCount ?? 0
    }

    var pendingSessionsCount: Int {
        daemonCloudStatus?.pendingSessionCount ?? 0
    }

    var effectiveSyncRevision: Int {
        max(syncCursor, daemonCloudStatus?.lastSyncRevision ?? 0)
    }

    /// Applies a canonical `AdeckDaemonCloudStatus` snapshot pushed by `adeck-daemon`
    /// over SSE (`cloud.sync_state`) or HTTP without echoing settings back.
    func applyDaemonCloudStatusSnapshot(_ status: AdeckDaemonCloudStatus) {
        daemonReachable = true
        daemonCloudStatus = status
        isApplyingDaemonSnapshot = true
        defer { isApplyingDaemonSnapshot = false }
        if status.configured {
            // While the experimental Adeck Cloud toggle is OFF, daemon auto-sync is
            // forcibly suspended; preserve the user's stored autoSyncEnabled preference
            // so turning the toggle ON later restores their choice.
            if isFeatureEnabled(), autoSyncEnabled != status.autoSyncEnabled {
                autoSyncEnabled = status.autoSyncEnabled
            }
            if redactSecrets != status.redactSecrets {
                redactSecrets = status.redactSecrets
            }
            if let remoteScope = status.uploadScope, uploadScope != remoteScope {
                uploadScope = remoteScope
            }
            if let synced = status.lastSyncedAt {
                lastSyncedAt = synced
            }
            if status.lastSyncRevision > syncCursor {
                syncCursor = status.lastSyncRevision
            }
        }
    }

    /// Reconciles `adeck-daemon`'s background sync state with the experimental
    /// Adeck Cloud gate on app launch or daemon reconnection.
    func reconcileExperimentalGateWithDaemon() async {
        guard FileManager.default.fileExists(atPath: AdeckDaemonClient.controlSocketPath) else {
            return
        }
        if !isFeatureEnabled() {
            await pauseDaemonAutoSyncIfDisabled()
        } else {
            await refreshLocalDaemon()
        }
    }

    /// Suspends `adeck-daemon`'s 60-second background cloud sync while the
    /// experimental Adeck Cloud feature is disabled, without clearing shared
    /// Adeck account credentials used by Remote Access.
    func pauseDaemonAutoSyncIfDisabled() async {
        guard !isFeatureEnabled(), !isPausingDaemonAutoSync else { return }
        guard FileManager.default.fileExists(atPath: AdeckDaemonClient.controlSocketPath) else {
            return
        }
        isPausingDaemonAutoSync = true
        defer { isPausingDaemonAutoSync = false }

        let currentStatus: AdeckDaemonCloudStatus?
        if let existing = daemonCloudStatus {
            currentStatus = existing
        } else {
            currentStatus = try? await daemonClient.fetchCloudStatus()
        }
        guard let status = currentStatus else { return }
        if status.configured && status.autoSyncEnabled {
            if let paused = try? await daemonClient.updateCloudSettings(autoSyncEnabled: false) {
                applyDaemonCloudStatusSnapshot(paused)
            }
        } else {
            applyDaemonCloudStatusSnapshot(status)
        }
    }

    /// Reacts immediately when Settings → Experimental Features toggles Adeck Cloud.
    func handleExperimentalFeatureToggleChange(enabled: Bool) {
        guard enabled != lastHandledFeatureEnabled else { return }
        lastHandledFeatureEnabled = enabled
        if !enabled {
            CloudSyncExtensionRegistry.shared.service.dismissTitlebarPanel(restoreFocus: false)
            debouncedSyncTask?.cancel()
            debouncedSyncTask = nil
            Task { [weak self] in
                await self?.pauseDaemonAutoSyncIfDisabled()
            }
        } else {
            Task { [weak self] in
                guard let self else { return }
                await self.refreshLocalDaemon()
                if self.daemonReachable,
                   let status = self.daemonCloudStatus,
                   status.configured,
                   status.autoSyncEnabled != self.autoSyncEnabled,
                   let updated = try? await self.daemonClient.updateCloudSettings(
                       autoSyncEnabled: self.autoSyncEnabled
                   ) {
                    self.applyDaemonCloudStatusSnapshot(updated)
                }
                await self.refreshCloudProjects(force: false)
            }
        }
    }

    private func syncSettingsToDaemon(
        autoSyncEnabled: Bool? = nil,
        redactSecrets: Bool? = nil,
        uploadScope: VaultUploadScope? = nil
    ) {
        guard isFeatureEnabled(), daemonReachable, daemonCloudStatus?.configured == true else { return }
        Task { [weak self] in
            guard let self else { return }
            if let updated = try? await self.daemonClient.updateCloudSettings(
                autoSyncEnabled: autoSyncEnabled,
                redactSecrets: redactSecrets,
                uploadScope: uploadScope
            ) {
                self.applyDaemonCloudStatusSnapshot(updated)
            }
        }
    }

    init(
        storageURL: URL? = nil,
        daemonClient: AdeckDaemonClient = .shared,
        observeRemoteAccount: Bool = true,
        isFeatureEnabled: @escaping @MainActor () -> Bool = {
            CloudExtensionBootstrap.registerIfAvailable()
            return CloudAccountExtensionRegistry.shared.isCloudAccountAvailable
                && ExperimentalFeaturesSettings.isPersonalAIVaultEnabled()
        }
    ) {
        self.storageURL = storageURL ?? Self.defaultStorageURL()
        self.daemonClient = daemonClient
        self.isFeatureEnabled = isFeatureEnabled
        self.lastHandledFeatureEnabled = isFeatureEnabled()
        if UserDefaults.standard.object(forKey: Self.autoSyncDefaultsKey) == nil {
            UserDefaults.standard.set(true, forKey: Self.autoSyncDefaultsKey)
        }
        if UserDefaults.standard.object(forKey: Self.secretRedactionDefaultsKey) == nil {
            UserDefaults.standard.set(true, forKey: Self.secretRedactionDefaultsKey)
        }
        self.autoSyncEnabled = UserDefaults.standard.bool(forKey: Self.autoSyncDefaultsKey)
        self.redactSecrets = UserDefaults.standard.bool(forKey: Self.secretRedactionDefaultsKey)
        self.uploadScope = VaultUploadScope(
            memories: UserDefaults.standard.object(forKey: Self.uploadScopeMemoriesKey) == nil
                ? true : UserDefaults.standard.bool(forKey: Self.uploadScopeMemoriesKey),
            agents: UserDefaults.standard.object(forKey: Self.uploadScopeAgentsKey) == nil
                ? true : UserDefaults.standard.bool(forKey: Self.uploadScopeAgentsKey),
            configs: UserDefaults.standard.object(forKey: Self.uploadScopeConfigsKey) == nil
                ? true : UserDefaults.standard.bool(forKey: Self.uploadScopeConfigsKey),
            sessions: UserDefaults.standard.object(forKey: Self.uploadScopeSessionsKey) == nil
                ? false : UserDefaults.standard.bool(forKey: Self.uploadScopeSessionsKey)
        )
        loadFromDisk()

        if observeRemoteAccount {
            RemoteAccessController.shared.$signedIn
                .removeDuplicates()
                .receive(on: RunLoop.main)
                .sink { [weak self] signedIn in
                    guard let self, signedIn, self.autoSyncEnabled,
                          self.isFeatureEnabled() else { return }
                    Task { await self.syncWithCloud() }
                }
                .store(in: &cancellables)
        }
    }

    // MARK: - Persistence

    private static func defaultStorageURL() -> URL {
        let fm = FileManager.default
        let base = (try? fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.adeck.mac", isDirectory: true)
            .appendingPathComponent("personal-ai-vault", isDirectory: true)
            .appendingPathComponent("vault-state.json", isDirectory: false)
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL),
              let state = try? JSONDecoder().decode(PersistedVaultState.self, from: data) else {
            agents = VaultAgentProfile.builtInDefaults
            return
        }
        syncCursor = state.syncCursor
        lastSyncedAt = state.lastSyncedAt
        agents = state.agents.isEmpty ? VaultAgentProfile.builtInDefaults : state.agents
        memories = state.memories
        configs = state.configs
        sessions = state.sessions
    }

    func persistToDisk() {
        let state = PersistedVaultState(
            schemaVersion: 1,
            syncCursor: syncCursor,
            lastSyncedAt: lastSyncedAt,
            agents: agents,
            memories: memories,
            configs: configs,
            sessions: sessions
        )
        let url = storageURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(state)
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
        } catch {
            Self.logger.error("Failed to persist vault state: \(error.localizedDescription)")
        }
    }

    // MARK: - Memories CRUD

    @discardableResult
    func upsertMemory(_ item: VaultMemoryItem) -> VaultMemoryItem {
        var updated = item
        updated.updatedAt = VaultDateCodec.nowISO()
        if updated.sourceDevice == nil {
            updated.sourceDevice = RemoteAccessController.shared.authenticatedVaultContext?.deviceName
                ?? Host.current().localizedName
        }
        if let idx = memories.firstIndex(where: { $0.id == updated.id }) {
            memories[idx] = updated
        } else {
            memories.insert(updated, at: 0)
        }
        persistToDisk()
        scheduleAutoSync()
        return updated
    }

    func approveMemory(id: String) {
        guard let idx = memories.firstIndex(where: { $0.id == id }) else { return }
        memories[idx].status = .active
        memories[idx].updatedAt = VaultDateCodec.nowISO()
        persistToDisk()
        scheduleAutoSync()
    }

    func togglePinMemory(id: String) {
        guard let idx = memories.firstIndex(where: { $0.id == id }) else { return }
        memories[idx].pinned.toggle()
        memories[idx].updatedAt = VaultDateCodec.nowISO()
        persistToDisk()
        scheduleAutoSync()
    }

    func archiveMemory(id: String) {
        guard let idx = memories.firstIndex(where: { $0.id == id }) else { return }
        memories[idx].status = .archived
        memories[idx].updatedAt = VaultDateCodec.nowISO()
        persistToDisk()
        scheduleAutoSync()
    }

    func deleteMemory(id: String) {
        guard let idx = memories.firstIndex(where: { $0.id == id }) else { return }
        let now = VaultDateCodec.nowISO()
        memories[idx].deletedAt = now
        memories[idx].updatedAt = now
        persistToDisk()
        scheduleAutoSync()
    }

    // MARK: - Logical Agents CRUD

    @discardableResult
    func upsertAgent(_ profile: VaultAgentProfile) -> VaultAgentProfile {
        var updated = profile
        updated.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        updated.updatedAt = VaultDateCodec.nowISO()
        updated.deletedAt = nil
        if let idx = agents.firstIndex(where: { $0.id == updated.id || $0.name == updated.name }) {
            updated.id = agents[idx].id
            updated.createdAt = agents[idx].createdAt
            agents[idx] = updated
        } else {
            agents.append(updated)
        }
        persistToDisk()
        scheduleAutoSync()
        return updated
    }

    func deleteAgent(id: String) {
        guard let idx = agents.firstIndex(where: { $0.id == id }),
              agents[idx].name != "assistant" else { return }
        let now = VaultDateCodec.nowISO()
        agents[idx].deletedAt = now
        agents[idx].updatedAt = now
        persistToDisk()
        scheduleAutoSync()
    }

    // MARK: - Portable Config Assets CRUD

    @discardableResult
    func upsertConfig(_ asset: VaultConfigAsset) -> VaultConfigAsset {
        var updated = asset
        if redactSecrets, case .object(let redacted) = VaultSecretRedactor.redact(.object(asset.payload)) {
            updated.payload = redacted
            updated.secretRedacted = true
        }
        updated.updatedAt = VaultDateCodec.nowISO()
        updated.deletedAt = nil
        if let idx = configs.firstIndex(where: {
            $0.id == updated.id || ($0.kind == updated.kind && $0.slug == updated.slug)
        }) {
            updated.id = configs[idx].id
            updated.createdAt = configs[idx].createdAt
            configs[idx] = updated
        } else {
            configs.insert(updated, at: 0)
        }
        persistToDisk()
        scheduleAutoSync()
        return updated
    }

    func toggleConfigEnabled(id: String) {
        guard let idx = configs.firstIndex(where: { $0.id == id }) else { return }
        configs[idx].enabled.toggle()
        configs[idx].updatedAt = VaultDateCodec.nowISO()
        persistToDisk()
        scheduleAutoSync()
    }

    func deleteConfig(id: String) {
        guard let idx = configs.firstIndex(where: { $0.id == id }) else { return }
        let now = VaultDateCodec.nowISO()
        configs[idx].deletedAt = now
        configs[idx].updatedAt = now
        persistToDisk()
        scheduleAutoSync()
    }

    // MARK: - Interactions Archive CRUD & Memory Distillation

    @discardableResult
    func archiveSession(_ session: VaultInteractionSession) -> VaultInteractionSession {
        var updated = session
        updated.updatedAt = VaultDateCodec.nowISO()
        updated.deletedAt = nil
        if let idx = sessions.firstIndex(where: {
            $0.id == updated.id || ($0.externalID != nil && $0.externalID == updated.externalID)
        }) {
            updated.id = sessions[idx].id
            sessions[idx] = updated
        } else {
            sessions.insert(updated, at: 0)
        }
        persistToDisk()
        scheduleAutoSync()
        return updated
    }

    func toggleStarSession(id: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].starred.toggle()
        sessions[idx].updatedAt = VaultDateCodec.nowISO()
        persistToDisk()
        scheduleAutoSync()
    }

    func deleteSession(id: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let now = VaultDateCodec.nowISO()
        sessions[idx].deletedAt = now
        sessions[idx].updatedAt = now
        persistToDisk()
        scheduleAutoSync()
    }

    /// Captures local Adeck AdeckDaemon conversations into the portable Interactions archive.
    @discardableResult
    func captureLocalAdeckDaemonSessions() -> Int {
        let device = RemoteAccessController.shared.authenticatedVaultContext?.deviceName
            ?? Host.current().localizedName ?? "Mac"
        var captured = 0
        for summary in AdeckDaemonStore.shared.sessions.prefix(20) {
            let title = (summary.title?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? summary.preview
                ?? String(localized: "Bot Session")
            let item = VaultInteractionSession(
                id: "bot:\(summary.id)",
                externalID: summary.id,
                sourceAgent: "adeck-daemon",
                sourceDevice: device,
                channelKind: "mac_client",
                workspacePath: "",
                title: String(title.prefix(120)),
                summary: summary.preview ?? "",
                starred: summary.pinned,
                messageCount: 0,
                startedAt: summary.createdAt ?? VaultDateCodec.nowISO(),
                updatedAt: summary.updatedAt ?? VaultDateCodec.nowISO()
            )
            archiveSession(item)
            captured += 1
        }
        if captured > 0 {
            flashBanner(String(localized: "Captured \(captured) local sessions into Adeck Cloud."))
        }
        return captured
    }

    /// Distills a proposed candidate memory from a selected interaction session into the Review Inbox.
    @discardableResult
    func proposeMemoryFromSession(_ session: VaultInteractionSession) -> VaultMemoryItem {
        let excerpt: String
        if let msgs = session.messages, !msgs.isEmpty {
            excerpt = msgs
                .suffix(4)
                .map { "[\($0.role)] \($0.content.prefix(220))" }
                .joined(separator: "\n")
        } else if !session.summary.isEmpty {
            excerpt = session.summary
        } else {
            excerpt = session.title
        }
        let candidate = VaultMemoryItem(
            scope: "global",
            layer: .experience,
            status: .proposed,
            summary: String(session.title.prefix(120)),
            content: excerpt,
            tags: [session.sourceAgent],
            sourceAgent: session.sourceAgent,
            sourceDevice: session.sourceDevice.isEmpty ? nil : session.sourceDevice,
            sourceSessionID: session.id,
            trustScore: 0.85,
            pinned: false
        )
        let saved = upsertMemory(candidate)
        flashBanner(String(localized: "Added suggested memory to Pending Review."))
        return saved
    }

    // MARK: - Local AI Config Discovery (Claude / Codex / Skills)

    func scanLocalAIAssets() -> [DiscoveredLocalAsset] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var found: [DiscoveredLocalAsset] = []

        let ruleCandidates: [(slug: String, title: String, url: URL)] = [
            ("claude-global-rules", "Claude Global Instructions (CLAUDE.md)", home.appendingPathComponent(".claude/CLAUDE.md")),
            ("codex-global-rules", "Codex Global Instructions (AGENTS.md)", home.appendingPathComponent(".codex/AGENTS.md")),
            ("gemini-global-rules", "Gemini Global Instructions (GEMINI.md)", home.appendingPathComponent(".gemini/GEMINI.md")),
        ]

        for entry in ruleCandidates {
            if let text = try? String(contentsOf: entry.url, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                found.append(DiscoveredLocalAsset(
                    id: "rule:\(entry.slug)",
                    kind: .rule,
                    slug: entry.slug,
                    title: entry.title,
                    sourcePath: entry.url.path,
                    description: String(trimmed.prefix(140)),
                    payload: [
                        "markdown": .string(String(trimmed.prefix(16_000))),
                        "source_path": .string(entry.url.path),
                    ]
                ))
            }
        }

        let skillsDir = home.appendingPathComponent(".agents/skills", isDirectory: true)
        if let subdirs = try? fm.contentsOfDirectory(at: skillsDir, includingPropertiesForKeys: nil) {
            for dir in subdirs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).prefix(40) {
                let skillFile = dir.appendingPathComponent("SKILL.md")
                guard fm.fileExists(atPath: skillFile.path) else { continue }
                let slug = dir.lastPathComponent
                let preview = (try? String(contentsOf: skillFile, encoding: .utf8))?
                    .split(separator: "\n")
                    .prefix(8)
                    .joined(separator: "\n") ?? ""
                found.append(DiscoveredLocalAsset(
                    id: "skill:\(slug)",
                    kind: .skill,
                    slug: slug,
                    title: slug,
                    sourcePath: skillFile.path,
                    description: String(preview.prefix(140)),
                    payload: [
                        "source_path": .string(skillFile.path),
                        "preview": .string(String(preview.prefix(1200))),
                    ]
                ))
            }
        }

        return found
    }

    func importDiscoveredAsset(_ item: DiscoveredLocalAsset) {
        let asset = VaultConfigAsset(
            kind: item.kind,
            slug: item.slug,
            title: item.title,
            description: item.description,
            payload: item.payload,
            secretRedacted: true,
            enabled: true
        )
        upsertConfig(asset)
        flashBanner(String(localized: "Saved “\(item.title)” to Adeck Cloud."))
    }

    // MARK: - Universal Local + Cloud Search

    func searchLocal(query: String) -> VaultSearchResponse {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else {
            return VaultSearchResponse(query: "", memories: [], configs: [], sessions: [])
        }
        let memMatches = activeMemories.filter {
            $0.summary.lowercased().contains(q)
                || $0.content.lowercased().contains(q)
                || $0.layer.rawValue.contains(q)
                || $0.tags.contains(where: { $0.lowercased().contains(q) })
        }
        let cfgMatches = activeConfigs.filter {
            $0.title.lowercased().contains(q)
                || $0.slug.lowercased().contains(q)
                || $0.description.lowercased().contains(q)
                || $0.primaryBodyText.lowercased().contains(q)
        }
        let sessMatches = activeSessions.filter {
            $0.title.lowercased().contains(q)
                || $0.summary.lowercased().contains(q)
                || $0.workspacePath.lowercased().contains(q)
                || $0.sourceAgent.lowercased().contains(q)
                || ($0.messages?.contains(where: { $0.content.lowercased().contains(q) }) ?? false)
        }
        return VaultSearchResponse(
            query: query,
            memories: memMatches,
            configs: cfgMatches,
            sessions: sessMatches
        )
    }

    // MARK: - Cloud Delta Sync (`/api/vault/sync`)

    private func scheduleAutoSync() {
        guard autoSyncEnabled, isCloudSignedIn, isFeatureEnabled() else { return }
        debouncedSyncTask?.cancel()
        debouncedSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            await self.syncWithCloud()
        }
    }

    /// Builds the outgoing cloud delta payload strictly filtered by `uploadScope`.
    /// When the local `adeck-daemon` is reachable, session uploads are owned
    /// exclusively by `adeck-daemon` (strictly filtered by `project_whitelist`)
    /// so macOS and remote Linux hosts share one canonical uploader.
    func buildOutgoingSyncChanges() -> [String: Any] {
        let shouldPushSessionsDirectly = !daemonReachable && uploadScope.sessions && !uploadScope.projectWhitelist.isEmpty
        return [
            "agents": uploadScope.agents ? agents.map { $0.toSyncDictionary() } : [],
            "memories": uploadScope.memories ? memories.map { $0.toSyncDictionary() } : [],
            "configs": uploadScope.configs ? configs.map { $0.toSyncDictionary() } : [],
            "sessions": shouldPushSessionsDirectly ? sessions.prefix(50).map { $0.toSyncDictionary() } : [],
        ]
    }

    func syncWithCloud(forceDaemonUpload: Bool = false) async {
        guard isFeatureEnabled(), !isSyncing else { return }
        isSyncing = true
        lastSyncError = nil
        defer { isSyncing = false }

        // Ensure `adeck-daemon` owns the whitelisted project session upload pipeline.
        if daemonReachable {
            if daemonCloudStatus?.configured != true,
               let ctx = RemoteAccessController.shared.authenticatedVaultContext {
                if let linked = try? await daemonClient.configureCloud(
                    serverURL: ctx.serverURL,
                    username: ctx.username,
                    token: ctx.token,
                    deviceName: ctx.deviceName,
                    autoSyncEnabled: autoSyncEnabled,
                    uploadScope: uploadScope
                ) {
                    applyDaemonCloudStatusSnapshot(linked)
                }
            }
            if daemonCloudStatus?.configured == true {
                do {
                    try await daemonClient.triggerCloudSync(force: forceDaemonUpload)
                    await refreshCloudProjects(force: false)
                } catch {
                    lastSyncError = error.localizedDescription
                    Self.logger.error("Daemon cloud vault sync failed: \(error.localizedDescription)")
                }
            }
        }

        guard let ctx = RemoteAccessController.shared.authenticatedVaultContext else {
            if daemonCloudStatus?.configured != true {
                lastSyncError = String(localized: "Sign in to your Adeck account in Settings → Account to enable Cloud Sync.")
            }
            return
        }

        do {
            let syncBody: [String: Any] = [
                "device_id": ctx.deviceID,
                "device_name": ctx.deviceName,
                "platform": "macos",
                "since_revision": syncCursor,
                "changes": buildOutgoingSyncChanges(),
            ]

            let response: VaultDeltaSyncResponse = try await ctx.api.request(
                "vault/sync",
                method: "POST",
                body: syncBody
            )

            mergeRemoteDeltas(response.deltas)
            syncCursor = max(syncCursor, response.serverRevision)
            lastSyncedAt = VaultDateCodec.nowISO()
            persistToDisk()

            if let overview: VaultOverview = try? await ctx.api.request("vault/overview") {
                syncedDevices = overview.devices
            }
            flashBanner(String(localized: "Synced with Adeck Cloud (rev \(syncCursor))."))
        } catch {
            lastSyncError = error.localizedDescription
            Self.logger.error("Cloud vault sync failed: \(error.localizedDescription)")
        }
    }

    func fetchSessionDetailFromCloud(sessionID: String) async {
        guard let ctx = RemoteAccessController.shared.authenticatedVaultContext else { return }
        do {
            let detail: VaultInteractionSession = try await ctx.api.request("vault/sessions/\(sessionID)")
            if let idx = sessions.firstIndex(where: { $0.id == detail.id }) {
                sessions[idx] = detail
            } else {
                sessions.insert(detail, at: 0)
            }
            persistToDisk()
        } catch {
            Self.logger.debug("Session detail fetch skipped: \(error.localizedDescription)")
        }
    }

    func mergeRemoteDeltas(_ deltas: VaultDeltaChanges) {
        for remoteAgent in deltas.agents {
            if let idx = agents.firstIndex(where: { $0.id == remoteAgent.id || $0.name == remoteAgent.name }) {
                if remoteAgent.updatedAt >= agents[idx].updatedAt {
                    agents[idx] = remoteAgent
                }
            } else {
                agents.append(remoteAgent)
            }
        }
        for remoteMemory in deltas.memories {
            if let idx = memories.firstIndex(where: { $0.id == remoteMemory.id }) {
                if remoteMemory.updatedAt >= memories[idx].updatedAt {
                    memories[idx] = remoteMemory
                }
            } else {
                memories.insert(remoteMemory, at: 0)
            }
        }
        for remoteConfig in deltas.configs {
            if let idx = configs.firstIndex(where: {
                $0.id == remoteConfig.id || ($0.kind == remoteConfig.kind && $0.slug == remoteConfig.slug)
            }) {
                if remoteConfig.updatedAt >= configs[idx].updatedAt {
                    configs[idx] = remoteConfig
                }
            } else {
                configs.insert(remoteConfig, at: 0)
            }
        }
        for remoteSession in deltas.sessions {
            if let idx = sessions.firstIndex(where: { $0.id == remoteSession.id }) {
                if remoteSession.updatedAt >= sessions[idx].updatedAt {
                    let preservedMessages = remoteSession.messages ?? sessions[idx].messages
                    var merged = remoteSession
                    merged.messages = preservedMessages
                    sessions[idx] = merged
                }
            } else {
                sessions.insert(remoteSession, at: 0)
            }
        }
    }

    // MARK: - Local AdeckDaemon Daemon Bridge

    func refreshLocalDaemon() async {
        do {
            let health = try await daemonClient.fetchHealth()
            daemonHealth = health
            daemonReachable = health.ok
            async let targetsTask = daemonClient.fetchTargets()
            async let channelsTask = daemonClient.fetchChannels()
            async let cloudTask = daemonClient.fetchCloudStatus()
            daemonTargets = (try? await targetsTask) ?? []
            daemonChannels = (try? await channelsTask) ?? []
            if let status = try? await cloudTask {
                applyDaemonCloudStatusSnapshot(status)
            }
        } catch {
            daemonReachable = false
            daemonHealth = nil
        }
    }

    func refreshCloudProjects(force: Bool = false) async {
        guard !isLoadingProjects else { return }
        isLoadingProjects = true
        defer { isLoadingProjects = false }
        do {
            let env = try await daemonClient.fetchCloudProjects(refresh: force)
            applyDaemonCloudStatusSnapshot(env.cloud)
            daemonProjects = env.projects
        } catch {
            Self.logger.debug("Cloud project catalog refresh skipped: \(error.localizedDescription)")
        }
    }

    /// Toggles a project directory in `adeck-daemon`'s canonical Cloud Vault upload whitelist.
    func setProjectWhitelisted(_ projectPath: String, whitelisted: Bool) async {
        let trimmed = projectPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isUpdatingWhitelist = true
        defer { isUpdatingWhitelist = false }
        do {
            // Ensure cloud credentials are linked into adeck-daemon before editing whitelist.
            if daemonCloudStatus?.configured != true,
               let ctx = RemoteAccessController.shared.authenticatedVaultContext {
                let linked = try await daemonClient.configureCloud(
                    serverURL: ctx.serverURL,
                    username: ctx.username,
                    token: ctx.token,
                    deviceName: ctx.deviceName,
                    autoSyncEnabled: autoSyncEnabled,
                    uploadScope: uploadScope
                )
                applyDaemonCloudStatusSnapshot(linked)
            }
            let env = try await daemonClient.updateCloudWhitelist(
                add: whitelisted ? [trimmed] : [],
                remove: whitelisted ? [] : [trimmed],
                autoEnableSessions: whitelisted,
                triggerSync: whitelisted
            )
            applyDaemonCloudStatusSnapshot(env.cloud)
            daemonProjects = env.projects
            lastSyncError = nil
        } catch {
            lastSyncError = error.localizedDescription
            Self.logger.error("Failed to update cloud project whitelist: \(error.localizedDescription)")
        }
    }

    func clearProjectWhitelist() async {
        isUpdatingWhitelist = true
        defer { isUpdatingWhitelist = false }
        do {
            let env = try await daemonClient.updateCloudWhitelist(
                replace: [],
                autoEnableSessions: false,
                triggerSync: false
            )
            applyDaemonCloudStatusSnapshot(env.cloud)
            daemonProjects = env.projects
        } catch {
            lastSyncError = error.localizedDescription
        }
    }

    func performDaemonTargetAction(id: String, action: String, body: [String: Any] = [:]) async {
        do {
            try await daemonClient.performTargetAction(id: id, action: action, body: body)
            flashBanner(String(localized: "Target action “\(action)” completed."))
            await refreshLocalDaemon()
        } catch {
            lastSyncError = error.localizedDescription
        }
    }

    /// Hands off the already signed-in Adeck Cloud token to the local `adeck-daemon` daemon
    /// so the user never has to log in twice.
    func linkCloudAccountToLocalDaemon() async {
        guard let ctx = RemoteAccessController.shared.authenticatedVaultContext else {
            lastSyncError = String(localized: "Sign in to your Adeck account first.")
            return
        }
        do {
            daemonCloudStatus = try await daemonClient.configureCloud(
                serverURL: ctx.serverURL,
                username: ctx.username,
                token: ctx.token,
                deviceName: ctx.deviceName,
                autoSyncEnabled: autoSyncEnabled,
                uploadScope: uploadScope
            )
            try? await daemonClient.triggerCloudSync()
            await refreshLocalDaemon()
            flashBanner(String(localized: "Linked Adeck Cloud to local Adeck Daemon."))
        } catch {
            lastSyncError = error.localizedDescription
        }
    }

    // MARK: - Portable JSON Export / Import

    func exportPortableBundleData() throws -> Data {
        let bundle = VaultPortableBundle(
            schemaVersion: 1,
            exportedAt: VaultDateCodec.nowISO(),
            agents: activeAgents,
            memories: activeMemories,
            configs: activeConfigs,
            sessions: activeSessions
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(bundle)
    }

    func importPortableBundleData(_ data: Data) throws -> Int {
        let bundle = try JSONDecoder().decode(VaultPortableBundle.self, from: data)
        mergeRemoteDeltas(VaultDeltaChanges(
            agents: bundle.agents,
            memories: bundle.memories,
            configs: bundle.configs,
            sessions: bundle.sessions
        ))
        persistToDisk()
        scheduleAutoSync()
        let total = bundle.agents.count + bundle.memories.count + bundle.configs.count + bundle.sessions.count
        flashBanner(String(localized: "Imported \(total) Adeck Cloud items."))
        return total
    }

    func flashBanner(_ message: String) {
        statusBanner = message
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            if self?.statusBanner == message {
                self?.statusBanner = nil
            }
        }
    }
}

#endif
