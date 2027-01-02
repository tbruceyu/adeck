import AppKit
import AdeckHUD
import AdeckCore
import SwiftUI
import UniformTypeIdentifiers

enum CurrentAgentResolver {
    static func displayName(for source: String?) -> String {
        guard let source else { return "" }
        return AgentSessionRecord.source(forSessionSource: source).displayName
    }

    /// Preserve the exact history record (provider identity + transcript path)
    /// while applying the live hook state that belongs to this terminal pane.
    /// Pathless records bound to a live terminal surface (`liveSurfaceID != nil`)
    /// remain clickable so the user can open the visual Agent composer right away;
    /// unbound pathless records still wait for their matching transcript.
    static func displayRecord(
        live: AgentSessionRecord,
        recorded: AgentSessionRecord?
    ) -> AgentSessionRecord? {
        guard let recorded else {
            return (live.transcriptPath.isEmpty && live.boundLiveSurfaceID == nil) ? nil : live
        }
        guard recorded.id == live.id, recorded.source == live.source else {
            return (live.transcriptPath.isEmpty && live.boundLiveSurfaceID == nil) ? nil : live
        }
        let recordedBaseTitle = recorded.defaultTitle ?? recorded.title
        let recordedBaseIsSummary = recorded.defaultTitleIsSummary ?? recorded.titleIsSummary
        return AgentSessionRecord(
            id: recorded.id,
            source: recorded.source,
            title: live.titleIsSummary || recordedBaseTitle.isEmpty
                ? live.title
                : recordedBaseTitle,
            transcriptPath: recorded.transcriptPath.isEmpty
                ? live.transcriptPath
                : recorded.transcriptPath,
            lastModified: max(recorded.lastModified, live.lastModified),
            isRunning: live.isRunning,
            titleIsSummary: live.titleIsSummary || recordedBaseIsSummary,
            isRemote: live.isRemote || recorded.isRemote,
            remoteEndpoint: live.remoteEndpoint ?? recorded.remoteEndpoint,
            liveSurfaceID: live.liveSurfaceID ?? recorded.liveSurfaceID
        )
    }

    /// Resolves the Current Session card for a live foreground Agent CLI before
    /// its first post-launch hook fires:
    /// 1. Explicit resumed session (`--resume <id>`, `resume <id>`, or Adeck
    ///    `restoredAgentSession` metadata): immediately surfaces that session's
    ///    transcript/history record bound to the live terminal surface.
    /// 2. Latest-session resume (`--continue`, `-c`, `resume --last`,
    ///    `--resume latest`): surfaces the most recent session for this Agent
    ///    in the current workspace.
    /// 3. Directly-launched fresh/empty Agent: returns a clickable pending live
    ///    surface record so the user can open the visual Agent view immediately.
    static func resolveForegroundFallbackRecord(
        source: AgentSource,
        surfaceID: String?,
        extractedInvocation: AgentLaunchFlagsExtractor.ExtractedAgentInvocation?,
        restoredAgentID: String?,
        restoredSessionID: String?,
        restoredTitle: String?,
        directorySessions: [AgentSessionRecord],
        cachedSessionLookup: (AgentSource, String) -> AgentSessionRecord? = { _, _ in nil }
    ) -> (record: AgentSessionRecord?, needsDiskLookup: Bool) {
        let canonicalSource = AgentResumeCommand.canonicalAgentID(source.id)

        let invocationMatches = extractedInvocation.map {
            AgentResumeCommand.canonicalAgentID($0.agentID) == canonicalSource
        } ?? false

        let explicitResumedID: String? = {
            if invocationMatches,
               let argvID = extractedInvocation?.sessionIDFromArgv?.trimmingCharacters(in: .whitespacesAndNewlines),
               !argvID.isEmpty {
                return argvID
            }
            if let restoredAgentID,
               AgentResumeCommand.canonicalAgentID(restoredAgentID) == canonicalSource,
               let restoredSessionID = restoredSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !restoredSessionID.isEmpty {
                return restoredSessionID
            }
            return nil
        }()

        if let resumedID = explicitResumedID {
            let trimmedTitle = restoredTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let placeholderTitle = (trimmedTitle?.isEmpty == false)
                ? trimmedTitle!
                : String(resumedID.prefix(8))
            let placeholder = AgentSessionRecord(
                id: resumedID,
                source: source,
                title: placeholderTitle,
                transcriptPath: "",
                lastModified: Date(),
                isRunning: false,
                titleIsSummary: false,
                liveSurfaceID: surfaceID
            )
            let matched = directorySessions.first(where: { $0.id == resumedID && $0.source == source })
                ?? cachedSessionLookup(source, resumedID)
            let resolved = displayRecord(live: placeholder, recorded: matched)
            let needsLookup = (resolved?.transcriptPath.isEmpty ?? true)
            return (resolved, needsLookup)
        }

        if invocationMatches, extractedInvocation?.resumesLatestSession == true {
            if let latest = directorySessions
                .filter({ $0.source == source })
                .max(by: { $0.lastModified < $1.lastModified }) {
                return (latest.withLiveSurfaceID(surfaceID, isRunning: false), false)
            }
            guard let surfaceID, !surfaceID.isEmpty else {
                return (nil, false)
            }
            return (AgentSessionRecord.pendingLiveSurface(source: source, surfaceID: surfaceID), true)
        }

        guard let surfaceID, !surfaceID.isEmpty else {
            return (nil, false)
        }
        return (AgentSessionRecord.pendingLiveSurface(source: source, surfaceID: surfaceID), false)
    }
}

// MARK: - In-memory directory snapshot cache

/// Bounded LRU in-memory snapshot cache of directory-scoped Agent sidebar data
/// (`sessions`, row previews, subagent counts, and sub-projects) so opening a
/// new tab in an already-loaded workspace paints immediately on frame 0 without
/// flashing a loading spinner or shifting the sidebar layout.
@MainActor
final class AgentHistoryDirectorySnapshotCache {
    static let shared = AgentHistoryDirectorySnapshotCache()

    struct Key: Hashable {
        let canonicalPath: String
        let filterEmptySessions: Bool
    }

    struct Snapshot {
        var sessions: [AgentSessionRecord]
        var rowPreviews: [String: AgentSessionRowPreview]
        var rowTurnCounts: [String: Int]
        var metadataLoadedMtimes: [String: TimeInterval]
        var subProjects: [WorkspaceProject]
        var didScan: Bool
    }

    private let maxEntries: Int
    private var entries: [Key: Snapshot] = [:]
    private var accessOrder: [Key] = []

    init(maxEntries: Int = 16) {
        self.maxEntries = max(1, maxEntries)
    }

    func snapshot(for directoryURL: URL, filterEmptySessions: Bool) -> Snapshot? {
        let key = Key(
            canonicalPath: ProjectSidebarKey.canonicalLocalPath(for: directoryURL),
            filterEmptySessions: filterEmptySessions
        )
        guard let value = entries[key] else { return nil }
        touch(key)
        return value
    }

    func store(_ snapshot: Snapshot, for directoryURL: URL, filterEmptySessions: Bool) {
        let key = Key(
            canonicalPath: ProjectSidebarKey.canonicalLocalPath(for: directoryURL),
            filterEmptySessions: filterEmptySessions
        )
        entries[key] = snapshot
        touch(key)
        evictIfNeeded()
    }

    func updateSubProjects(_ subProjects: [WorkspaceProject], for directoryURL: URL) {
        let canonical = ProjectSidebarKey.canonicalLocalPath(for: directoryURL)
        for filterFlag in [true, false] {
            let key = Key(canonicalPath: canonical, filterEmptySessions: filterFlag)
            if var existing = entries[key] {
                existing.subProjects = subProjects
                entries[key] = existing
            }
        }
    }

    func removeSessions(ids: Set<String>, for directoryURL: URL) {
        guard !ids.isEmpty else { return }
        let canonical = ProjectSidebarKey.canonicalLocalPath(for: directoryURL)
        for filterFlag in [true, false] {
            let key = Key(canonicalPath: canonical, filterEmptySessions: filterFlag)
            guard var existing = entries[key] else { continue }
            existing.sessions.removeAll { ids.contains($0.id) }
            for id in ids {
                existing.rowPreviews.removeValue(forKey: id)
                existing.rowTurnCounts.removeValue(forKey: id)
                existing.metadataLoadedMtimes.removeValue(forKey: id)
            }
            entries[key] = existing
        }
    }

    func removeSessionsAcrossAllDirectories(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        for key in Array(entries.keys) {
            guard var existing = entries[key] else { continue }
            existing.sessions.removeAll { ids.contains($0.id) }
            for id in ids {
                existing.rowPreviews.removeValue(forKey: id)
                existing.rowTurnCounts.removeValue(forKey: id)
                existing.metadataLoadedMtimes.removeValue(forKey: id)
            }
            entries[key] = existing
        }
    }

    func removeAll() {
        entries.removeAll()
        accessOrder.removeAll()
    }

    private func touch(_ key: Key) {
        if let idx = accessOrder.firstIndex(of: key) {
            accessOrder.remove(at: idx)
        }
        accessOrder.append(key)
    }

    private func evictIfNeeded() {
        while accessOrder.count > maxEntries {
            let oldest = accessOrder.removeFirst()
            entries.removeValue(forKey: oldest)
        }
    }
}

// MARK: - Sidebar model

/// Isolated observable state for the high-frequency live "Current Session"
/// summary card so streaming hook ticks (`currentTool`, `status`,
/// `lastActivity`, `assistantPreview`) only invalidate the top summary card
/// and never re-evaluate the History Session search bar or scroll list.
@MainActor
final class AgentHistoryCurrentSessionState: ObservableObject {
    @Published var currentAgentName: String = ""
    @Published var currentAgentSourceID: String = ""
    @Published var currentAgent: AgentSessionRecord?
    @Published var currentAgentLiveSummary: AgentLiveSessionSummary?
    @Published var isResolvingCurrentAgent = false
}

/// Backs the "Agent" tab's current-terminal summary and lazily loaded history.
@MainActor
final class AgentHistorySidebarModel: ObservableObject {
    enum SearchTriggerReason {
        case userQueryEdit
        case userOptionToggle
        case backgroundRefresh
    }

    private struct SearchRecordSignature: Equatable {
        let id: String
        let sourceID: String
        let title: String
        let lastModified: Date
        let transcriptPath: String
        let isRemote: Bool
    }

    private struct SearchInputSignature: Equatable {
        let query: String
        let options: AgentSessionSearchOptions
        let records: [SearchRecordSignature]
    }

    typealias SearchRunner = @Sendable (
        _ query: String,
        _ options: AgentSessionSearchOptions,
        _ records: [AgentSessionRecord],
        _ cachedDocuments: [String: AgentHistorySearch.Document]
    ) -> AgentHistorySearch.Result?

    /// High-frequency live Current Session state observed only by
    /// `AgentHistoryCurrentSessionSection`.
    let currentSessionState = AgentHistoryCurrentSessionState()

    @Published private(set) var directoryPath: String = ""
    @Published private(set) var remoteEndpoint: RemoteWorkspaceEndpoint?
    @Published private(set) var isRemoteBridgeInjected: Bool = false
    @Published private(set) var remoteInstalledAgentCLIs: [String] = []
    @Published private(set) var isInjectingRemoteBridge: Bool = false
    @Published private(set) var isUninstallingRemoteBridge: Bool = false
    @Published private(set) var remoteBridgeStatusMessage: String?
    @Published private(set) var remoteBridgeError: String?

    /// The Remote Agent Bridge prompt card should only appear after the user
    /// has logged into a remote host and at least one supported agent CLI is
    /// detected on that machine.
    var shouldShowRemoteBridgePrompt: Bool {
        remoteEndpoint != nil && !isRemoteBridgeInjected && !remoteInstalledAgentCLIs.isEmpty
    }
    @Published private(set) var subProjects: [WorkspaceProject] = []
    private(set) var currentAgentName: String {
        get { currentSessionState.currentAgentName }
        set {
            guard currentSessionState.currentAgentName != newValue else { return }
            currentSessionState.currentAgentName = newValue
        }
    }
    private(set) var currentAgentSourceID: String {
        get { currentSessionState.currentAgentSourceID }
        set {
            guard currentSessionState.currentAgentSourceID != newValue else { return }
            currentSessionState.currentAgentSourceID = newValue
        }
    }
    private(set) var currentAgent: AgentSessionRecord? {
        get { currentSessionState.currentAgent }
        set {
            let previousID = currentSessionState.currentAgent?.id
            guard currentSessionState.currentAgent != newValue else { return }
            currentSessionState.currentAgent = newValue
            if previousID != newValue?.id {
                reconcileHistorySessions(triggerSearchIfNeeded: true)
            }
        }
    }
    private(set) var currentAgentLiveSummary: AgentLiveSessionSummary? {
        get { currentSessionState.currentAgentLiveSummary }
        set {
            guard currentSessionState.currentAgentLiveSummary != newValue else { return }
            currentSessionState.currentAgentLiveSummary = newValue
        }
    }
    private(set) var isResolvingCurrentAgent: Bool {
        get { currentSessionState.isResolvingCurrentAgent }
        set {
            guard currentSessionState.isResolvingCurrentAgent != newValue else { return }
            currentSessionState.isResolvingCurrentAgent = newValue
        }
    }
    /// All scanned sessions in the current directory (including live sessions).
    /// Kept non-`@Published` so disk mtime updates on a running agent never
    /// invalidate the History Session list or active search UI; views observe
    /// `historySessions` instead.
    private(set) var sessions: [AgentSessionRecord] = []
    /// Active live session IDs (keys only) used to exclude running sessions
    /// from `historySessions` without reacting to per-tick tool/status changes.
    private(set) var liveSessionIDs: Set<String> = []
    /// Historical (non-running) sessions eligible for the "History Session" list.
    @Published private(set) var historySessions: [AgentSessionRecord] = []
    /// Monotonic revision bumped whenever `historySessions` mutates (add, swap,
    /// reorder, or `lastModified` change) so visible row previews and turn counts
    /// refresh even when `historySessions.count` stays unchanged.
    @Published private(set) var historyMetadataRevision: UInt64 = 0
    @Published private(set) var rowPreviews: [String: AgentSessionRowPreview] = [:]
    @Published private(set) var rowTurnCounts: [String: Int] = [:]
    @Published private(set) var didScan = false
    @Published var searchQuery = "" {
        didSet {
            guard searchQuery != oldValue else { return }
            scheduleSearch(reason: .userQueryEdit)
        }
    }
    @Published var searchOptions = AgentSessionSearchOptions() {
        didSet {
            guard searchOptions != oldValue else { return }
            scheduleSearch(reason: .userOptionToggle)
        }
    }
    @Published private(set) var matchingSessionIDs: Set<String> = []
    @Published private(set) var searchSnippets: [String: UnifiedSessionMatchSnippet] = [:]
    @Published private(set) var searchHitCounts: [String: Int] = [:]
    /// True once at least one search has resolved for the active search session.
    /// Keeps prior results visible (stale-while-revalidate) while subsequent
    /// edits or background refreshes run.
    @Published private(set) var hasResolvedSearchResults = false
    @Published private(set) var isSearching = false
    /// Delayed inline spinner indicator shown only when a user-initiated search
    /// exceeds the fast-completion grace window; never set on background refreshes.
    @Published private(set) var showsSearchSpinner = false
    @Published private(set) var searchError: String?
    @Published var selection = AgentHistorySelectionState()

    private(set) var directoryURL: URL?
    private var target: WorkspaceTarget?
    private var scanTask: Task<Void, Never>?
    private var cacheWarmTask: Task<Void, Never>?
    private var metadataTask: Task<Void, Never>?
    private var capturedLaunchProfileSignature: String?
    private var metadataLoadedMtimes: [String: TimeInterval] = [:]
    private var scanPending = false
    private var scanBypassCachePending = false
    private var searchTask: Task<Void, Never>?
    private var searchSpinnerTask: Task<Void, Never>?
    private var inFlightSearchSignature: SearchInputSignature?
    private var completedSearchSignature: SearchInputSignature?
    private var currentAgentTask: Task<Void, Never>?
    private var currentAgentRetryTask: Task<Void, Never>?
    private var remoteAgentProbeTask: Task<Void, Never>?
    private var remoteAgentProbeRetryTask: Task<Void, Never>?
    private var remoteAgentProbeKey: String?
    private var remoteAgentProbeCache: [String: [String]] = [:]
    private let remoteAgentCLIProber: @Sendable (RemoteWorkspaceEndpoint) -> [String]?
    private let remoteControlSocketChecker: @Sendable (String?) -> Bool
    private let directorySnapshotCache: AgentHistoryDirectorySnapshotCache
    private let searchRunner: SearchRunner
    private let preloadsSearchMetadata: Bool
    private let searchDebounceNanoseconds: UInt64
    private let searchSpinnerDelayNanoseconds: UInt64
    private var currentAgentLookupKey: String?
    private var currentAgentResolvedKey: String?
    private var currentAgentRetryKey: String?
    private var scanGeneration = 0
    private var activeSummaryOwners: Set<String> = []
    private var activeScanOwners: Set<String> = []
    var isSummaryVisible: Bool { !activeSummaryOwners.isEmpty }
    var isVisible: Bool { !activeScanOwners.isEmpty }
    private var eventObservers: [NSObjectProtocol] = []
    private lazy var currentAgentCoalescer = AdeckCore.BoundedEventCoalescer(
        throttle: .milliseconds(100),
        maximumLatency: .milliseconds(500)
    ) { [weak self] in self?.refreshCurrentAgent() }
    private lazy var scanCoalescer = AdeckCore.BoundedEventCoalescer(
        throttle: .milliseconds(300),
        maximumLatency: .milliseconds(1_500)
    ) { [weak self] in self?.performScan() }
    /// Slower coalescer for high-frequency live agent state notifications so
    /// streaming hook ticks update in-memory live summaries immediately via
    /// `currentAgentCoalescer` without hammering full filesystem scans.
    private lazy var passiveScanCoalescer = AdeckCore.BoundedEventCoalescer(
        throttle: .milliseconds(2_000),
        maximumLatency: .milliseconds(6_000)
    ) { [weak self] in self?.performScan() }
    var resolveFocusedSurface: (() -> Ghostty.SurfaceView?)?
    private var surfaceId: String?
    private weak var surface: Ghostty.SurfaceView?
    var anchorWindow: NSWindow? { surface?.window }
    private var isWindowOnScreen: Bool {
        guard let window = surface?.window else { return false }
        return window.occlusionState.contains(.visible) && !window.isMiniaturized
    }
    /// True when attached to a visible, non-miniaturized, currently selected
    /// tab window, or when no window is bound (e.g. headless unit tests).
    /// Also returns true during synchronous `TabGroupChromeCoordinator` tab
    /// reparenting right before AppKit delivers `occlusionState = .visible`.
    private var isAttachedWindowVisible: Bool {
        guard let window = surface?.window else { return true }
        guard !window.isMiniaturized else { return false }
        let isActiveChromeWindow = TabGroupChromeCoordinatorRegistry.shared
            .existingCoordinator(for: window)?.activeWindow === window
        if isActiveChromeWindow {
            return true
        }
        guard window.occlusionState.contains(.visible) else {
            return false
        }
        if let selected = window.tabGroup?.selectedWindow, selected !== window {
            return false
        }
        return true
    }
    private var filterEmptySessions = AgentHistorySettings.filterEmptySessionsDefault
    private var searchDocuments: [String: AgentHistorySearch.Document] = [:]
    private var subProjectsWatcher: WorkspaceSubProjectsWatcher?
    private var pendingWatcherInstallTask: Task<Void, Never>?
    private var subProjectsTask: Task<Void, Never>?

    nonisolated static func excludingRunningSessions(
        _ records: [AgentSessionRecord],
        liveSessionIDs: Set<String>,
        currentAgentID: String?,
        directoryPath: String? = nil
    ) -> [AgentSessionRecord] {
        records.filter { record in
            !record.isRunning
                && !liveSessionIDs.contains(record.id)
                && record.id != currentAgentID
                && !record.isBotExecutionRecord(inDirectory: directoryPath)
        }
    }

    var hasSearchQuery: Bool {
        !trimmedSearchQuery.isEmpty
    }

    var filteredSessions: [AgentSessionRecord] {
        let base = historySessions
        guard hasSearchQuery, searchError == nil else { return base }
        // Keep the current list mounted while the very first search debounces
        // so typing the first character never flashes a blank empty list.
        guard hasResolvedSearchResults else { return base }
        return base.filter { matchingSessionIDs.contains($0.id) }
    }

    var visibleSessionIDs: [String] {
        filteredSessions.map(\.id)
    }

    var selectedRecords: [AgentSessionRecord] {
        filteredSessions.filter { selection.selectedIDs.contains($0.id) }
    }

    func beginSelection(selecting id: String) {
        selection.beginSelection(selecting: id)
    }

    func toggleSelection(_ id: String, extendRange: Bool = false) {
        selection.toggle(id, orderedIDs: visibleSessionIDs, extendRange: extendRange)
    }

    func toggleSelectAll() {
        selection.toggleSelectAll(visibleIDs: visibleSessionIDs)
    }

    func invertSelection() {
        selection.invertSelection(visibleIDs: visibleSessionIDs)
    }

    func toggleGroupSelection(_ groupIDs: [String]) {
        selection.toggleGroup(groupIDs: groupIDs)
    }

    func exitSelectionMode() {
        selection.exit()
    }

    func removeSessions(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        if let current = currentAgent, ids.contains(current.id) {
            currentSessionState.currentAgent = nil
            currentSessionState.currentAgentLiveSummary = nil
        }
        sessions.removeAll { ids.contains($0.id) }
        if !matchingSessionIDs.isDisjoint(with: ids) {
            matchingSessionIDs.subtract(ids)
        }
        for id in ids {
            searchSnippets.removeValue(forKey: id)
            searchHitCounts.removeValue(forKey: id)
        }
        var updatedPreviews = rowPreviews
        var updatedCounts = rowTurnCounts
        for id in ids {
            searchDocuments.removeValue(forKey: id)
            updatedPreviews.removeValue(forKey: id)
            updatedCounts.removeValue(forKey: id)
            metadataLoadedMtimes.removeValue(forKey: id)
        }
        if updatedPreviews != rowPreviews {
            rowPreviews = updatedPreviews
        }
        if updatedCounts != rowTurnCounts {
            rowTurnCounts = updatedCounts
        }
        _ = reconcileHistorySessions(triggerSearchIfNeeded: false)
        if hasResolvedSearchResults, hasSearchQuery, searchError == nil {
            completedSearchSignature = makeSearchSignature(
                query: trimmedSearchQuery,
                options: searchOptions,
                records: historySessions
            )
        }
        directorySnapshotCache.removeSessionsAcrossAllDirectories(ids: ids)
    }

    init(
        remoteAgentCLIProber: @escaping @Sendable (RemoteWorkspaceEndpoint) -> [String]? = {
            RemoteWorkspaceFS.detectInstalledAgentCLIs(endpoint: $0)
        },
        remoteControlSocketChecker: @escaping @Sendable (String?) -> Bool = {
            SSHControlSessionStore.hasLiveControlSocket($0)
        },
        directorySnapshotCache: AgentHistoryDirectorySnapshotCache = .shared,
        defaults: UserDefaults = .standard,
        searchRunner: SearchRunner? = nil,
        searchDebounceNanoseconds: UInt64 = 150_000_000,
        searchSpinnerDelayNanoseconds: UInt64 = 200_000_000
    ) {
        self.remoteAgentCLIProber = remoteAgentCLIProber
        self.remoteControlSocketChecker = remoteControlSocketChecker
        self.directorySnapshotCache = directorySnapshotCache
        self.preloadsSearchMetadata = (searchRunner == nil)
        self.searchRunner = searchRunner ?? { query, options, records, cachedDocuments in
            AgentHistorySearch.search(
                query: query,
                options: options,
                records: records,
                cachedDocuments: cachedDocuments
            )
        }
        self.searchDebounceNanoseconds = searchDebounceNanoseconds
        self.searchSpinnerDelayNanoseconds = searchSpinnerDelayNanoseconds
        if let stored = defaults.object(forKey: AgentHistorySettings.filterEmptySessionsKey) as? Bool {
            self.filterEmptySessions = stored
        }
    }

    deinit {
        for observer in eventObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        currentAgentTask?.cancel()
        currentAgentRetryTask?.cancel()
        remoteAgentProbeTask?.cancel()
        remoteAgentProbeRetryTask?.cancel()
        scanTask?.cancel()
        cacheWarmTask?.cancel()
        metadataTask?.cancel()
        searchTask?.cancel()
        searchSpinnerTask?.cancel()
        subProjectsTask?.cancel()
        let watcher = subProjectsWatcher
        Task { @MainActor in
            watcher?.stop()
        }
    }

    func setSurface(_ surface: Ghostty.SurfaceView?) {
        let surfaceId = surface?.id.uuidString
        guard self.surfaceId != surfaceId || self.surface !== surface else { return }
        cancelCurrentAgentLookup()
        self.surfaceId = surfaceId
        self.surface = surface
        currentAgent = nil
        currentAgentLiveSummary = nil
        refreshCurrentAgent()
    }

    /// Atomically updates both the bound terminal surface and target directory
    /// in one pass. Avoids tearing down the history list or running redundant
    /// `refreshCurrentAgent()` lookups when switching between tabs in the same
    /// project directory.
    func retarget(surface newSurface: Ghostty.SurfaceView?, target newTarget: WorkspaceTarget?) {
        let nextSurfaceID = newSurface?.id.uuidString
        let surfaceChanged = self.surfaceId != nextSurfaceID || self.surface !== newSurface
        let sameTarget = newTarget == target && !directoryPath.isEmpty

        if sameTarget {
            guard surfaceChanged else { return }
            cancelCurrentAgentLookup()
            self.surfaceId = nextSurfaceID
            self.surface = newSurface
            currentAgent = nil
            currentAgentLiveSummary = nil
            if isSummaryVisible, isAttachedWindowVisible {
                currentAgentCoalescer.request()
            }
            return
        }

        self.surfaceId = nextSurfaceID
        self.surface = newSurface
        setTarget(newTarget)
    }

    /// Current-agent lookup uses in-memory hook state plus one foreground-PID
    /// path lookup. Unlike history loading it performs no port or transcript scan.
    func startSummaryUpdates(owner: String = "default") {
        let wasVisible = isSummaryVisible
        activeSummaryOwners.insert(owner)
        guard !wasVisible else { return }
        installEventObservers()
        scheduleSubProjectsWatcherInstall()
        reloadSubProjects()
        if remoteEndpoint != nil {
            refreshRemoteBridgeState()
        }
        currentAgentCoalescer.request()
    }

    func stopSummaryUpdates(owner: String = "default") {
        activeSummaryOwners.remove(owner)
        guard !isSummaryVisible else { return }
        removeEventObservers()
        pendingWatcherInstallTask?.cancel()
        pendingWatcherInstallTask = nil
        subProjectsWatcher?.stop()
        subProjectsWatcher = nil
        subProjectsTask?.cancel()
        subProjectsTask = nil
        currentAgentCoalescer.cancel()
        scanCoalescer.cancel()
        passiveScanCoalescer.cancel()
        cancelCurrentAgentLookup()
        cancelRemoteAgentProbe()
    }

    /// The directory (local or remote SSH) to scope agent sessions to. Fed by
    /// the sidebar's live workspace observer so it tracks the focused terminal
    /// and `cd` immediately.
    func setTarget(_ newTarget: WorkspaceTarget?) {
        // Ignore no-op updates so we don't cancel an in-flight scan and flicker.
        if newTarget == target && !directoryPath.isEmpty { return }
        let previousHostKey = remoteEndpoint?.hostKey
        cancelScan()
        target = newTarget
        directoryURL = newTarget?.localURL
        remoteEndpoint = newTarget?.remoteEndpoint
        directoryPath = Self.displayPath(for: newTarget)
        remoteBridgeStatusMessage = nil
        remoteBridgeError = nil
        if previousHostKey != newTarget?.remoteEndpoint?.hostKey {
            remoteInstalledAgentCLIs = []
            cancelRemoteAgentProbe()
        }
        refreshRemoteBridgeState()
        subProjectsTask?.cancel()
        subProjectsTask = nil
        pendingWatcherInstallTask?.cancel()
        pendingWatcherInstallTask = nil
        subProjectsWatcher?.stop()
        subProjectsWatcher = nil
        cacheWarmTask?.cancel()
        cacheWarmTask = nil
        metadataTask?.cancel()
        metadataTask = nil
        cancelCurrentAgentLookup()
        currentSessionState.currentAgent = nil
        currentSessionState.currentAgentLiveSummary = nil
        if let localURL = directoryURL,
           let cached = directorySnapshotCache.snapshot(
               for: localURL,
               filterEmptySessions: filterEmptySessions
           ) {
            applyCachedDirectorySnapshot(cached)
        } else {
            subProjects = []
            rowPreviews = [:]
            rowTurnCounts = [:]
            metadataLoadedMtimes = [:]
            sessions = []
            liveSessionIDs = []
            if didScan { didScan = false }
            if isVisible, isAttachedWindowVisible, let localPath = directoryURL?.path, !localPath.isEmpty {
                warmCachedSessionsInBackground(for: localPath)
            }
        }
        if isSummaryVisible {
            scheduleSubProjectsWatcherInstall()
        }
        reloadSubProjects()
        cancelSearchTasks()
        completedSearchSignature = nil
        searchDocuments = [:]
        if !matchingSessionIDs.isEmpty { matchingSessionIDs = [] }
        if !searchSnippets.isEmpty { searchSnippets = [:] }
        if !searchHitCounts.isEmpty { searchHitCounts = [:] }
        if hasResolvedSearchResults { hasResolvedSearchResults = false }
        if isSearching { isSearching = false }
        if showsSearchSpinner { showsSearchSpinner = false }
        if searchError != nil { searchError = nil }
        if selection.isActive || !selection.selectedIDs.isEmpty || selection.anchorID != nil {
            selection.exit()
        }
        _ = reconcileHistorySessions(triggerSearchIfNeeded: false, pruneSelection: false)
        if hasSearchQuery, !historySessions.isEmpty {
            scheduleSearch(reason: .backgroundRefresh)
        }
        if isSummaryVisible, isAttachedWindowVisible {
            currentAgentCoalescer.request()
        }
        // On an explicit tab/directory switch, kick off scanning immediately
        // instead of waiting through the 300ms event-burst coalescer.
        requestScan(immediate: true)
    }

    /// Convenience wrapper for local-directory callers and tests.
    func setDirectory(_ url: URL?) {
        setTarget(url.map(WorkspaceTarget.local))
    }

    private func scheduleSubProjectsWatcherInstall() {
        pendingWatcherInstallTask?.cancel()
        pendingWatcherInstallTask = nil
        subProjectsWatcher?.stop()
        subProjectsWatcher = nil
        guard let directoryURL else { return }
        let expectedPath = directoryURL.standardizedFileURL.path
        pendingWatcherInstallTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled,
                  let self,
                  self.isSummaryVisible,
                  let currentURL = self.directoryURL,
                  currentURL.standardizedFileURL.path == expectedPath else { return }
            self.pendingWatcherInstallTask = nil
            self.installSubProjectsWatcher()
        }
    }

    private func installSubProjectsWatcher() {
        subProjectsWatcher?.stop()
        subProjectsWatcher = nil
        guard let directoryURL else { return }
        subProjectsWatcher = WorkspaceSubProjectsWatcher(rootURL: directoryURL) { [weak self] in
            self?.reloadSubProjects()
        }
    }

    func reloadSubProjects() {
        subProjectsTask?.cancel()
        guard let directoryURL else {
            subProjects = []
            return
        }
        let targetURL = directoryURL.standardizedFileURL
        subProjectsTask = Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) {
                WorkspaceProjectConfig.load(for: targetURL).subProjects
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.directoryURL?.standardizedFileURL == targetURL else { return }
            if self.subProjects != loaded {
                self.subProjects = loaded
            }
            self.directorySnapshotCache.updateSubProjects(loaded, for: targetURL)
        }
    }

    private func applyCachedDirectorySnapshot(
        _ snapshot: AgentHistoryDirectorySnapshotCache.Snapshot
    ) {
        let store = AgentSessionCustomTitleStore.shared
        let hooksEnabled = AgentHooksSettings.shared.isEnabled
        let liveIDs = hooksEnabled ? AdeckHUDManager.shared.liveSessionIDs() : []
        let resolvedSessions = snapshot.sessions.compactMap { raw -> AgentSessionRecord? in
            let titled = store.applyingCustomTitle(to: raw)
            guard !titled.isBotExecutionRecord(inDirectory: directoryURL?.path) else {
                return nil
            }
            let isRunning = hooksEnabled ? liveIDs.contains(titled.id) : false
            guard titled.isRunning != isRunning else { return titled }
            return AgentSessionRecord(
                id: titled.id,
                source: titled.source,
                title: titled.title,
                transcriptPath: titled.transcriptPath,
                lastModified: titled.lastModified,
                isRunning: isRunning,
                titleIsSummary: titled.titleIsSummary,
                isRemote: titled.isRemote,
                remoteEndpoint: titled.remoteEndpoint,
                defaultTitle: titled.defaultTitle,
                defaultTitleIsSummary: titled.defaultTitleIsSummary
            )
        }
        self.liveSessionIDs = liveIDs
        self.subProjects = snapshot.subProjects
        self.rowPreviews = snapshot.rowPreviews
        self.rowTurnCounts = snapshot.rowTurnCounts
        self.metadataLoadedMtimes = snapshot.metadataLoadedMtimes
        self.sessions = resolvedSessions
        self.didScan = snapshot.didScan
    }

    private func persistDirectorySnapshotIfLocal() {
        guard remoteEndpoint == nil, let directoryURL, didScan else { return }
        directorySnapshotCache.store(
            .init(
                sessions: sessions,
                rowPreviews: rowPreviews,
                rowTurnCounts: rowTurnCounts,
                metadataLoadedMtimes: metadataLoadedMtimes,
                subProjects: subProjects,
                didScan: didScan
            ),
            for: directoryURL,
            filterEmptySessions: filterEmptySessions
        )
    }

    /// Loads cached SQLite catalog rows and top-page row metadata off the main
    /// thread so expanding "History Session" paints immediately without any
    /// synchronous DB/JSONL work or per-row task storm on the main thread.
    private func warmCachedSessionsInBackground(for localPath: String, initialMetadataLimit: Int = 25) {
        cacheWarmTask?.cancel()
        let filterEmpty = filterEmptySessions
        let expectedPath = localPath
        let worker = Task.detached(priority: .utility) {
            () -> ([AgentSessionRecord], [String: AgentSessionRowPreview], [String: Int], [String: TimeInterval]) in
            let cached = AgentSessionScanner.cachedSessions(
                cwd: expectedPath,
                filterEmptySessions: filterEmpty
            )
            guard !Task.isCancelled, !cached.isEmpty else {
                return (cached, [:], [:], [:])
            }
            var previews: [String: AgentSessionRowPreview] = [:]
            var counts: [String: Int] = [:]
            var mtimes: [String: TimeInterval] = [:]
            for record in cached.prefix(initialMetadataLimit) {
                guard !Task.isCancelled else { break }
                if !record.isRemote, !record.transcriptPath.isEmpty {
                    let count = AgentSessionTurnCache.quickCount(for: record)
                    if count > 0 {
                        counts[record.id] = count
                    }
                    let preview = AgentSessionPreviewCache.shared.preview(for: record)
                    if !preview.isEmpty {
                        previews[record.id] = preview
                    }
                    if !preview.isEmpty || count > 0 {
                        mtimes[record.id] = record.lastModified.timeIntervalSince1970
                    }
                }
            }
            return (cached, previews, counts, mtimes)
        }
        cacheWarmTask = Task { [weak self] in
            let (cached, previews, counts, mtimes) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled,
                  let self,
                  self.directoryURL?.path == expectedPath else { return }
            self.cacheWarmTask = nil
            guard self.sessions.isEmpty, !cached.isEmpty else { return }
            let resolvedCached = await AgentSessionRunning.applyingLiveFlagsAsync(cached)
            guard !Task.isCancelled,
                  self.directoryURL?.path == expectedPath,
                  self.sessions.isEmpty else { return }
            self.liveSessionIDs = AgentHooksSettings.shared.isEnabled
                ? AdeckHUDManager.shared.liveSessionIDs()
                : []
            self.mergeRowMetadata(previews: previews, counts: counts, mtimes: mtimes)
            self.sessions = resolvedCached
            self.applyHistoryRecordToCurrentAgent(resolvedCached)
            if !self.didScan {
                self.didScan = true
            }
            _ = self.reconcileHistorySessions(triggerSearchIfNeeded: true)
            self.persistDirectorySnapshotIfLocal()
        }
    }

    private func mergeRowMetadata(
        previews: [String: AgentSessionRowPreview],
        counts: [String: Int],
        mtimes: [String: TimeInterval]
    ) {
        if !previews.isEmpty {
            var nextPreviews = rowPreviews
            nextPreviews.merge(previews) { _, new in new }
            if nextPreviews != rowPreviews {
                rowPreviews = nextPreviews
            }
        }
        if !counts.isEmpty {
            var nextCounts = rowTurnCounts
            nextCounts.merge(counts) { _, new in new }
            if nextCounts != rowTurnCounts {
                rowTurnCounts = nextCounts
            }
        }
        if !mtimes.isEmpty {
            metadataLoadedMtimes.merge(mtimes) { _, new in new }
        }
    }

    /// Batch-loads preview text and conversation turn counts for the currently
    /// visible history rows in a single background task and a single main-actor
    /// publish.
    func ensureMetadataLoaded(for records: [AgentSessionRecord]) {
        let missing = records.filter { record in
            guard !record.isRemote, !record.transcriptPath.isEmpty else { return false }
            let mtime = record.lastModified.timeIntervalSince1970
            guard let loaded = metadataLoadedMtimes[record.id] else { return true }
            return abs(loaded - mtime) >= 0.001
        }
        guard !missing.isEmpty else { return }

        metadataTask?.cancel()
        let expectedPath = directoryURL?.path
        let worker = Task.detached(priority: .utility) {
            () -> ([String: AgentSessionRowPreview], [String: Int], [String: TimeInterval]) in
            var previews: [String: AgentSessionRowPreview] = [:]
            var counts: [String: Int] = [:]
            var mtimes: [String: TimeInterval] = [:]
            for record in missing {
                guard !Task.isCancelled else { break }
                let count = AgentSessionTurnCache.quickCount(for: record)
                if count > 0 {
                    counts[record.id] = count
                }
                let preview = AgentSessionPreviewCache.shared.preview(for: record)
                if !preview.isEmpty {
                    previews[record.id] = preview
                }
                if !preview.isEmpty || count > 0 {
                    mtimes[record.id] = record.lastModified.timeIntervalSince1970
                }
            }
            return (previews, counts, mtimes)
        }
        metadataTask = Task { [weak self] in
            let (previews, counts, mtimes) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled,
                  let self,
                  self.directoryURL?.path == expectedPath else { return }
            self.metadataTask = nil
            self.mergeRowMetadata(previews: previews, counts: counts, mtimes: mtimes)
            self.persistDirectorySnapshotIfLocal()
        }
    }

    /// Enables event-driven transcript scans only while history is visible.
    func startScanning(owner: String = "default") {
        let wasVisible = isVisible
        activeScanOwners.insert(owner)
        guard !wasVisible else { return }
        requestScan()
        if hasSearchQuery { scheduleSearch(reason: .backgroundRefresh) }
    }

    func stopScanning(owner: String = "default") {
        activeScanOwners.remove(owner)
        guard !isVisible else { return }
        scanCoalescer.cancel()
        passiveScanCoalescer.cancel()
        cancelScan()
        cacheWarmTask?.cancel()
        cacheWarmTask = nil
        metadataTask?.cancel()
        metadataTask = nil
        cancelSearchTasks()
        if isSearching {
            isSearching = false
        }
        if showsSearchSpinner {
            showsSearchSpinner = false
        }
        if searchError != nil {
            searchError = nil
        }
        if selection.isActive || !selection.selectedIDs.isEmpty || selection.anchorID != nil {
            selection.exit()
        }
    }

    func setFilterEmptySessions(_ enabled: Bool) {
        guard filterEmptySessions != enabled else { return }
        filterEmptySessions = enabled
        cancelScan()
        requestScan()
    }

    func applyCustomTitles(store: AgentSessionCustomTitleStore = .shared) {
        let updatedSessions = sessions.map { store.applyingCustomTitle(to: $0) }
        if sessions != updatedSessions {
            sessions = updatedSessions
            _ = reconcileHistorySessions(triggerSearchIfNeeded: true)
            persistDirectorySnapshotIfLocal()
        }
        if let currentAgent {
            let updatedCurrent = store.applyingCustomTitle(to: currentAgent)
            if self.currentAgent != updatedCurrent {
                self.currentAgent = updatedCurrent
            }
        }
    }

    func refresh() {
        requestScan(bypassCache: true)
    }

    private func requestScan(
        passive: Bool = false,
        bypassCache: Bool = false,
        immediate: Bool = false
    ) {
        guard isVisible, isAttachedWindowVisible else { return }
        if bypassCache {
            scanBypassCachePending = true
        }
        if immediate {
            passiveScanCoalescer.cancel()
            scanCoalescer.cancel()
            performScan()
        } else if passive {
            passiveScanCoalescer.request()
        } else {
            passiveScanCoalescer.cancel()
            scanCoalescer.request()
        }
    }

    private func performScan() {
        guard isVisible, isAttachedWindowVisible else { return }
        guard scanTask == nil else {
            scanPending = true
            return
        }
        let bypassCache = scanBypassCachePending
        scanBypassCachePending = false
        let cwd = directoryURL?.path
        let endpoint = remoteEndpoint
        if endpoint != nil && (!AgentHooksSettings.shared.isEnabled || !isRemoteBridgeInjected) {
            sessions = []
            _ = reconcileHistorySessions(triggerSearchIfNeeded: false)
            if didScan { didScan = false }
            return
        }
        let filterEmptySessions = filterEmptySessions
        if endpoint == nil, sessions.isEmpty, let cwd, !cwd.isEmpty {
            warmCachedSessionsInBackground(for: cwd)
        }
        scanGeneration += 1
        let generation = scanGeneration
        let worker = Task.detached(priority: .utility) { () -> [AgentSessionRecord] in
            guard !Task.isCancelled else { return [] }
            if let endpoint {
                guard endpoint.hasLiveControlSocket else { return [] }
                let entries = RemoteWorkspaceFS.listAgentSessions(
                    cwd: endpoint.remotePath,
                    endpoint: endpoint
                )
                return entries.compactMap { entry -> AgentSessionRecord? in
                    let record = AgentSessionRecord(
                        id: entry.sessionID,
                        source: AgentSessionRecord.source(forSessionSource: entry.sourceID),
                        title: entry.title,
                        transcriptPath: entry.transcriptPath,
                        lastModified: entry.lastModified,
                        isRunning: false,
                        titleIsSummary: entry.titleIsSummary,
                        isRemote: true,
                        remoteEndpoint: endpoint
                    )
                    return record.isBotExecutionRecord(inDirectory: endpoint.remotePath) ? nil : record
                }
            }
            guard let cwd, !cwd.isEmpty else { return [] }
            return AgentSessionScanner.allSessions(
                cwd: cwd,
                filterEmptySessions: filterEmptySessions,
                bypassCache: bypassCache
            )
        }
        scanTask = Task { [weak self] in
            let records = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled,
                  let self,
                  self.isVisible,
                  self.scanGeneration == generation else { return }
            // Overlay live AdeckHUD status off the main thread for transcript reads
            // so post-turn JSONL inspection never stalls scrolling.
            let resolved = await AgentSessionRunning.applyingLiveFlagsAsync(records)
            guard !Task.isCancelled,
                  self.isVisible,
                  self.scanGeneration == generation else { return }
            let updatedLiveIDs = AgentHooksSettings.shared.isEnabled
                ? AdeckHUDManager.shared.liveSessionIDs()
                : []
            self.applyScannedSessions(resolved, liveIDs: updatedLiveIDs)
            if !self.didScan {
                self.didScan = true
            }
            self.persistDirectorySnapshotIfLocal()
            self.scanTask = nil
            if self.scanPending {
                self.scanPending = false
                self.performScan()
            }
        }
    }

    /// Reconciles scanned sessions and active live session IDs into the
    /// published `historySessions` list without notifying observers or
    /// re-running search when only running sessions changed.
    func applyScannedSessions(
        _ resolved: [AgentSessionRecord],
        liveIDs updatedLiveIDs: Set<String>
    ) {
        let sessionsChanged = sessions != resolved
        let liveIDsChanged = liveSessionIDs != updatedLiveIDs
        if liveIDsChanged {
            liveSessionIDs = updatedLiveIDs
        }
        if sessionsChanged {
            sessions = resolved
            applyHistoryRecordToCurrentAgent(resolved)
        }
        if sessionsChanged || liveIDsChanged {
            _ = reconcileHistorySessions(triggerSearchIfNeeded: true)
        }
    }

    /// Updates only the set of currently live session IDs (ignoring high-frequency
    /// tool/status/preview ticks on already-live sessions).
    func applyLiveSessionIDs(_ updatedLiveIDs: Set<String>) {
        guard liveSessionIDs != updatedLiveIDs else { return }
        liveSessionIDs = updatedLiveIDs
        _ = reconcileHistorySessions(triggerSearchIfNeeded: true)
    }

    @discardableResult
    private func reconcileHistorySessions(
        triggerSearchIfNeeded: Bool,
        pruneSelection: Bool = true
    ) -> Bool {
        let nextHistory = Self.excludingRunningSessions(
            sessions,
            liveSessionIDs: liveSessionIDs,
            currentAgentID: currentAgent?.id,
            directoryPath: directoryURL?.path ?? remoteEndpoint?.remotePath
        )
        let changed = historySessions != nextHistory
        if changed {
            historySessions = nextHistory
            historyMetadataRevision &+= 1
        }
        if pruneSelection {
            let validIDs = Set(nextHistory.map(\.id))
            let needsPrune = selection.selectedIDs.contains(where: { !validIDs.contains($0) })
                || (selection.anchorID != nil && !validIDs.contains(selection.anchorID!))
            if needsPrune {
                selection.prune(keeping: validIDs)
            }
        }
        if triggerSearchIfNeeded && changed && hasSearchQuery {
            scheduleSearch(reason: .backgroundRefresh)
        }
        return changed
    }

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func makeSearchSignature(
        query: String,
        options: AgentSessionSearchOptions,
        records: [AgentSessionRecord]
    ) -> SearchInputSignature {
        SearchInputSignature(
            query: query,
            options: options,
            records: records.map {
                SearchRecordSignature(
                    id: $0.id,
                    sourceID: $0.source.id,
                    title: $0.title,
                    lastModified: $0.lastModified,
                    transcriptPath: $0.transcriptPath,
                    isRemote: $0.isRemote
                )
            }
        )
    }

    private func cancelSearchTasks() {
        searchTask?.cancel()
        searchTask = nil
        searchSpinnerTask?.cancel()
        searchSpinnerTask = nil
        inFlightSearchSignature = nil
    }

    private func scheduleSearch(reason: SearchTriggerReason) {
        let query = trimmedSearchQuery
        guard !query.isEmpty else {
            cancelSearchTasks()
            completedSearchSignature = nil
            if !matchingSessionIDs.isEmpty { matchingSessionIDs = [] }
            if !searchSnippets.isEmpty { searchSnippets = [:] }
            if !searchHitCounts.isEmpty { searchHitCounts = [:] }
            if hasResolvedSearchResults { hasResolvedSearchResults = false }
            if isSearching { isSearching = false }
            if showsSearchSpinner { showsSearchSpinner = false }
            if searchError != nil { searchError = nil }
            return
        }
        do {
            _ = try AgentSessionSearchPattern(query: query, options: searchOptions)
            if searchError != nil { searchError = nil }
        } catch {
            cancelSearchTasks()
            completedSearchSignature = nil
            if isSearching { isSearching = false }
            if showsSearchSpinner { showsSearchSpinner = false }
            let message = String(localized: "Invalid regular expression")
            if searchError != message { searchError = message }
            return
        }

        let records = historySessions
        guard !records.isEmpty else {
            cancelSearchTasks()
            completedSearchSignature = nil
            if !matchingSessionIDs.isEmpty { matchingSessionIDs = [] }
            if hasResolvedSearchResults { hasResolvedSearchResults = false }
            if isSearching { isSearching = false }
            if showsSearchSpinner { showsSearchSpinner = false }
            return
        }

        let options = searchOptions
        let signature = makeSearchSignature(query: query, options: options, records: records)

        // Skip redundant work if this exact input is already resolved or in flight.
        if inFlightSearchSignature == signature, searchTask != nil {
            return
        }
        if completedSearchSignature == signature, searchTask == nil {
            if !hasResolvedSearchResults { hasResolvedSearchResults = true }
            if isSearching { isSearching = false }
            if showsSearchSpinner { showsSearchSpinner = false }
            return
        }

        cancelSearchTasks()
        inFlightSearchSignature = signature

        let isSilentBackgroundRefresh = (reason == .backgroundRefresh && hasResolvedSearchResults)
        if !isSilentBackgroundRefresh {
            if !isSearching { isSearching = true }
        } else {
            if isSearching { isSearching = false }
            if showsSearchSpinner { showsSearchSpinner = false }
        }

        let debounceNs: UInt64 = switch reason {
        case .userQueryEdit:
            searchDebounceNanoseconds
        case .userOptionToggle:
            0
        case .backgroundRefresh:
            min(searchDebounceNanoseconds, 60_000_000)
        }

        if !isSilentBackgroundRefresh {
            let spinnerDelayNs = debounceNs + searchSpinnerDelayNanoseconds
            searchSpinnerTask = Task { [weak self] in
                if spinnerDelayNs > 0 {
                    try? await Task.sleep(nanoseconds: spinnerDelayNs)
                }
                guard !Task.isCancelled,
                      let self,
                      self.inFlightSearchSignature == signature,
                      self.searchTask != nil else { return }
                if !self.showsSearchSpinner {
                    self.showsSearchSpinner = true
                }
            }
        }

        let cachedDocuments = searchDocuments
        let runner = searchRunner
        let shouldPreloadMetadata = preloadsSearchMetadata
        let loadedMetadataMtimes = metadataLoadedMtimes
        let metadataPreloadLimit = AgentHistoryPanel.initialPageSize

        searchTask = Task { [weak self] in
            if debounceNs > 0 {
                try? await Task.sleep(nanoseconds: debounceNs)
            }
            guard !Task.isCancelled else { return }

            let worker = Task.detached(priority: .utility) {
                () -> (
                    AgentHistorySearch.Result?,
                    [String: AgentSessionRowPreview],
                    [String: Int],
                    [String: TimeInterval],
                    [String: UnifiedSessionMatchSnippet],
                    [String: Int]
                ) in
                guard let result = runner(query, options, records, cachedDocuments) else {
                    return (nil, [:], [:], [:], [:], [:])
                }
                var snippetsByID: [String: UnifiedSessionMatchSnippet] = [:]
                var hitCountsByID: [String: Int] = [:]
                if let pattern = try? AgentSessionSearchPattern(query: query, options: options) {
                    let indexDB = AdeckIndexDatabase.shared
                    var extractedCount = 0
                    for record in records where result.matchingSessionIDs.contains(record.id) {
                        guard !Task.isCancelled, extractedCount < metadataPreloadLimit else { break }
                        extractedCount += 1
                        let titleHits = pattern.ranges(in: record.title).count
                        let bodyText: String?
                        if let doc = result.documents[record.id] {
                            bodyText = doc.text
                        } else if !record.isRemote {
                            bodyText = indexDB.loadSearchDoc(
                                docKey: AgentHistorySearch.docKey(for: record),
                                mtime: record.lastModified.timeIntervalSince1970
                            )
                        } else {
                            bodyText = nil
                        }
                        if let bodyText, !bodyText.isEmpty {
                            let extracted = UnifiedSearchHighlighter.extractSnippets(
                                fromBodyText: bodyText,
                                pattern: pattern,
                                maxSnippets: 1
                            )
                            if let first = extracted.snippets.first {
                                snippetsByID[record.id] = first
                            }
                            hitCountsByID[record.id] = titleHits + extracted.totalHits
                        } else if titleHits > 0 {
                            hitCountsByID[record.id] = titleHits
                        }
                    }
                }
                guard shouldPreloadMetadata, !Task.isCancelled else {
                    return (result, [:], [:], [:], snippetsByID, hitCountsByID)
                }
                var previews: [String: AgentSessionRowPreview] = [:]
                var counts: [String: Int] = [:]
                var mtimes: [String: TimeInterval] = [:]
                var preloaded = 0
                for record in records where result.matchingSessionIDs.contains(record.id) {
                    guard !Task.isCancelled, preloaded < metadataPreloadLimit else { break }
                    preloaded += 1
                    guard !record.isRemote, !record.transcriptPath.isEmpty else { continue }
                    let mtime = record.lastModified.timeIntervalSince1970
                    if let loaded = loadedMetadataMtimes[record.id], abs(loaded - mtime) < 0.001 {
                        continue
                    }
                    let preview = AgentSessionPreviewCache.shared.preview(for: record)
                    if !preview.isEmpty {
                        previews[record.id] = preview
                    }
                    let count = AgentSessionTurnCache.quickCount(for: record)
                    if count > 0 {
                        counts[record.id] = count
                    }
                    mtimes[record.id] = mtime
                }
                return (result, previews, counts, mtimes, snippetsByID, hitCountsByID)
            }
            let (result, previews, counts, mtimes, snippetsByID, hitCountsByID) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard !Task.isCancelled,
                  let result,
                  let self,
                  self.inFlightSearchSignature == signature,
                  self.trimmedSearchQuery == query,
                  self.searchOptions == options else { return }

            self.searchSpinnerTask?.cancel()
            self.searchSpinnerTask = nil
            self.searchTask = nil
            self.inFlightSearchSignature = nil
            self.completedSearchSignature = signature
            self.searchDocuments = result.documents
            self.mergeRowMetadata(previews: previews, counts: counts, mtimes: mtimes)
            if self.matchingSessionIDs != result.matchingSessionIDs {
                self.matchingSessionIDs = result.matchingSessionIDs
            }
            if self.searchSnippets != snippetsByID {
                self.searchSnippets = snippetsByID
            }
            if self.searchHitCounts != hitCountsByID {
                self.searchHitCounts = hitCountsByID
            }
            if !self.hasResolvedSearchResults {
                self.hasResolvedSearchResults = true
            }
            if self.isSearching {
                self.isSearching = false
            }
            if self.showsSearchSpinner {
                self.showsSearchSpinner = false
            }
        }
    }

    private func cancelScan() {
        scanGeneration += 1
        scanTask?.cancel()
        scanTask = nil
        scanPending = false
        scanBypassCachePending = false
    }

    private func refreshCurrentAgent() {
        guard isSummaryVisible, isAttachedWindowVisible else { return }
        guard AgentHooksSettings.shared.isEnabled else {
            clearCurrentAgentForHooksDisabled()
            return
        }
        // Query AppKit's actual first responder whenever a relevant event arrives.
        // This repairs a missed SwiftUI focus update without scanning sessions,
        // processes, or terminals outside the current split tree.
        if let focusedSurface = resolveFocusedSurface?(), focusedSurface !== surface {
            setSurface(focusedSurface)
            return
        }

        refreshRemoteBridgeState()
        if remoteEndpoint != nil && !isRemoteBridgeInjected {
            // Do not activate any remote Agent monitoring until the bridge is injected.
            if !currentAgentName.isEmpty { currentAgentName = "" }
            if !currentAgentSourceID.isEmpty { currentAgentSourceID = "" }
            if currentAgent != nil { currentAgent = nil }
            if currentAgentLiveSummary != nil { currentAgentLiveSummary = nil }
            cancelCurrentAgentLookup()
            return
        }

        let updatedLiveIDs = AdeckHUDManager.shared.liveSessionIDs()
        applyLiveSessionIDs(updatedLiveIDs)

        let hookMatch = surfaceId
            .flatMap { AdeckHUDManager.shared.session(forSurfaceId: $0) }
        let foregroundPID = surface?.surfaceModel?.foregroundPID
        let foregroundExecutablePath = surface?.surfaceModel?.foregroundExecutablePath
        let hookPGID: Int32? = {
            guard hookMatch?.session.isRemote != true,
                  let pid = hookMatch?.session.cliPid, pid > 0 else { return nil }
            let pgid = getpgid(pid)
            return pgid > 0 ? pgid : nil
        }()

        let hookMatchesForeground: Bool
        let resolvedSource: String?
        if let hookMatch, hookMatch.session.isRemote {
            let inLocalShell = foregroundExecutablePath.map(CLIProcessResolver.isInteractiveShell) ?? false
            hookMatchesForeground = (foregroundPID ?? 0) > 0 && !inLocalShell
            resolvedSource = hookMatchesForeground ? hookMatch.session.source : nil
        } else {
            let resolution = CLIProcessResolver.currentAgentResolution(
                activeHookSource: hookMatch?.session.source,
                activeHookPID: hookMatch?.session.cliPid,
                activeHookPGID: hookPGID,
                foregroundPID: foregroundPID,
                foregroundExecutablePath: foregroundExecutablePath
            )
            hookMatchesForeground = resolution?.hookSessionMatchesForeground == true
            resolvedSource = resolution?.source
        }

        let name = CurrentAgentResolver.displayName(for: resolvedSource)
        if currentAgentName != name {
            currentAgentName = name
        }
        let sourceID = resolvedSource.map { AgentSessionRecord.source(forSessionSource: $0).id } ?? ""
        if currentAgentSourceID != sourceID {
            currentAgentSourceID = sourceID
        }

        // A hook supplies title/transcript details only after its tracked CLI
        // process group is confirmed as this pane's foreground process. When a
        // supported Agent CLI is already running in the foreground before its
        // first hook arrives (restored/resumed or freshly launched empty Agent),
        // resolve its resumed session or expose a clickable live surface card.
        guard hookMatchesForeground, let hookMatch else {
            currentAgentLiveSummary = nil
            guard let resolvedSource else {
                currentAgent = nil
                cancelCurrentAgentLookup()
                return
            }

            let source = AgentSessionRecord.source(forSessionSource: resolvedSource)
            let isLocal = remoteEndpoint == nil
            let fgPID = foregroundPID ?? 0
            let currentSurfaceID = surfaceId
            if let currentSurfaceID,
               AdeckHUDManager.shared.isSurfaceConversationCleared(currentSurfaceID) {
                cancelCurrentAgentLookup()
                let pending = AgentSessionRecord.pendingLiveSurface(
                    source: source,
                    surfaceID: currentSurfaceID
                )
                currentAgent = AgentSessionCustomTitleStore.shared.applyingCustomTitle(to: pending)
                return
            }
            let hudRestored = currentSurfaceID.flatMap { AdeckHUDManager.shared.restoredSession(forSurfaceId: $0) }
            let surfaceRestored = surface?.restoredAgentSession
            let restoredAgentID = surfaceRestored?.agentID ?? hudRestored?.source
            let restoredSessionID = surfaceRestored?.sessionID ?? hudRestored?.sessionId
            let restoredTitle = surface?.title
            let directorySessionsSnapshot = sessions
            let expectedCwd = directoryURL?.path
            let expectedSource = resolvedSource

            // Extract foreground process identities and launch flags off the main
            // thread so sysctl + AdeckDaemon IPC never block terminal input.
            cancelCurrentAgentLookup()
            currentAgentTask = Task { [weak self] in
                let fallback = await Task.detached(priority: .utility) {
                    let foregroundProcesses: [Ghostty.Surface.ProcessIdentity] = {
                        guard isLocal, fgPID > 0 else { return [] }
                        return Ghostty.Surface.processIdentitiesByGroup([fgPID])[fgPID] ?? []
                    }()
                    let extracted = AgentLaunchFlagsExtractor.extract(from: foregroundProcesses)
                    return CurrentAgentResolver.resolveForegroundFallbackRecord(
                        source: source,
                        surfaceID: currentSurfaceID,
                        extractedInvocation: extracted,
                        restoredAgentID: restoredAgentID,
                        restoredSessionID: restoredSessionID,
                        restoredTitle: restoredTitle,
                        directorySessions: directorySessionsSnapshot,
                        cachedSessionLookup: { src, sid in
                            AgentSessionScanner.cachedSession(source: src, sessionID: sid)
                        }
                    )
                }.value
                guard !Task.isCancelled,
                      let self,
                      self.surfaceId == currentSurfaceID,
                      self.currentAgentSourceID == source.id else { return }
                self.currentAgent = fallback.record.map {
                    AgentSessionCustomTitleStore.shared.applyingCustomTitle(to: $0)
                }
                if fallback.needsDiskLookup, let resolvedRecord = fallback.record {
                    if resolvedRecord.isPendingLiveSurface {
                        self.resolveLatestCurrentAgentRecord(
                            source: source,
                            surfaceID: currentSurfaceID,
                            cwd: expectedCwd
                        )
                    } else {
                        self.resolveCurrentAgentRecord(resolvedRecord, cwd: expectedCwd)
                    }
                }
                if SessionOwnershipPolicy.allowsHeuristicBinding(source: expectedSource) {
                    AdeckHUDManager.shared.requestDiscoveryScanIfNeeded()
                }
            }
            return
        }

        let liveSummary = AgentLiveSessionSummary(session: hookMatch.session)
        if currentAgentLiveSummary != liveSummary {
            currentAgentLiveSummary = liveSummary
        }

        let effectiveRemoteEndpoint: RemoteWorkspaceEndpoint?
        if hookMatch.session.isRemote {
            var baseEndpoint = remoteEndpoint
                ?? WorkspaceTargetResolver.resolve(for: surface)?.remoteEndpoint
            if let hookCwd = hookMatch.session.cwd?.trimmingCharacters(in: .whitespacesAndNewlines),
               !hookCwd.isEmpty, hookCwd != "~" {
                if let current = baseEndpoint {
                    let updated = current.withPath(hookCwd)
                    baseEndpoint = updated
                    if remoteEndpoint == nil || remoteEndpoint?.remotePath == "~" || remoteEndpoint?.remotePath.isEmpty == true {
                        remoteEndpoint = updated
                        target = .remote(updated)
                        directoryPath = Self.displayPath(for: .remote(updated))
                        requestScan()
                    }
                } else if directoryPath.isEmpty || directoryPath == "—" {
                    if let host = hookMatch.session.remoteDisplayName, !host.isEmpty {
                        directoryPath = "\(RemoteWorkspaceEndpoint.formatHostLabel(host)):\(hookCwd)"
                    } else {
                        directoryPath = hookCwd
                    }
                }
            }
            effectiveRemoteEndpoint = baseEndpoint
        } else {
            effectiveRemoteEndpoint = nil
        }

        let liveRecord = AgentSessionRecord(
            hookSession: hookMatch.session,
            sessionId: hookMatch.sessionId,
            remoteEndpoint: effectiveRemoteEndpoint,
            liveSurfaceID: surfaceId
        )
        if liveRecord.isSyntheticOSC7501 {
            // Preserve a real resolved foreground session for this same source
            // rather than overwriting it with a pathless synthetic OSC 7501 key.
            if let existing = currentAgent,
               existing.source == liveRecord.source,
               !existing.isSyntheticSessionID {
                currentAgent = existing.withLiveSurfaceID(surfaceId, isRunning: liveRecord.isRunning)
                return
            }
            currentAgent = AgentSessionCustomTitleStore.shared.applyingCustomTitle(to: liveRecord)
            return
        }
        let recorded = currentAgent.flatMap { current in
            current.id == liveRecord.id && !current.transcriptPath.isEmpty ? current : nil
        } ?? sessions.first { $0.id == liveRecord.id && $0.source == liveRecord.source }
        currentAgent = CurrentAgentResolver.displayRecord(live: liveRecord, recorded: recorded)
            .map { AgentSessionCustomTitleStore.shared.applyingCustomTitle(to: $0) }
        captureLiveLaunchProfileIfNeeded(
            liveRecord: liveRecord,
            hookSession: hookMatch.session,
            surface: surface
        )
        if !liveRecord.isRemote {
            resolveCurrentAgentRecord(liveRecord, cwd: hookMatch.session.cwd ?? directoryURL?.path)
        }
    }

    private func captureLiveLaunchProfileIfNeeded(
        liveRecord: AgentSessionRecord,
        hookSession: SessionSnapshot,
        surface: Ghostty.SurfaceView?
    ) {
        guard !liveRecord.isSyntheticSessionID else { return }
        let surfaceID = surface?.id.uuidString ?? ""
        let sig = "\(surfaceID)|\(liveRecord.source.id)|\(liveRecord.id)|\(hookSession.permissionMode ?? "")|\(hookSession.isYoloMode == true)"
        guard capturedLaunchProfileSignature != sig else { return }
        capturedLaunchProfileSignature = sig

        let fgPID = surface?.surfaceModel?.foregroundPID ?? 0
        let cliPid = hookSession.cliPid
        let hookPerm = hookSession.permissionMode
        let hookYolo = hookSession.isYoloMode
        let liveViewport = surface?.visibleContentsSnapshot()
        let restored = surface?.restoredAgentSession
        let agentID = liveRecord.source.id
        let sessionID = liveRecord.id
        let isRemote = liveRecord.isRemote
        let remoteHostKey: String? = isRemote
            ? (liveRecord.remoteEndpoint?.hostKey ?? liveRecord.remoteEndpoint?.displayHost ?? hookSession.remoteHostName ?? "remote")
            : nil

        Task.detached(priority: .utility) {
            let canonical = AgentResumeCommand.canonicalAgentID(agentID)
            var foregroundProcesses: [Ghostty.Surface.ProcessIdentity] = []
            if !isRemote, fgPID > 0 {
                foregroundProcesses = Ghostty.Surface.processIdentitiesByGroup([fgPID])[fgPID] ?? []
            }
            var extracted = AgentLaunchFlagsExtractor.extract(from: foregroundProcesses)
            if extracted == nil, !isRemote, let cliPid, cliPid > 0,
               let proc = Ghostty.Surface.processIdentity(forPID: Int(cliPid)) {
                extracted = AgentLaunchFlagsExtractor.extract(from: [proc])
            }
            let resolvedPerm = AgentLaunchFlagsExtractor.resolveLivePermissionMode(
                hookPermissionMode: hookPerm,
                hookIsYoloMode: hookYolo,
                liveViewport: liveViewport,
                argvPermissionMode: extracted?.permissionMode ?? restored?.permissionMode
            )
            let baseArgs = extracted?.safeArguments ?? restored?.launchArguments ?? []
            let mergedArgs = AgentLaunchFlagsExtractor.mergingPermissionMode(
                resolvedPerm.permissionMode,
                forAgentID: canonical,
                into: baseArgs,
                overrideExisting: resolvedPerm.isLiveOverride
            )
            let effectivePerm: String? = {
                if canonical == "agy",
                   mergedArgs.contains("--dangerously-skip-permissions"),
                   resolvedPerm.permissionMode == AgentLivePermissionMode.defaultMode.rawValue {
                    return AgentLivePermissionMode.fullAccess.rawValue
                }
                return resolvedPerm.permissionMode
            }()
            let executable = extracted?.executableOverride ?? restored?.executableOverride
            await MainActor.run {
                AgentSessionLaunchProfileStore.shared.save(
                    agentID: canonical,
                    sessionID: sessionID,
                    permissionMode: effectivePerm,
                    launchArguments: mergedArgs,
                    executableOverride: executable,
                    remoteHostKey: remoteHostKey,
                    mergeWithExisting: true
                )
            }
        }
    }

    private func resolveCurrentAgentRecord(
        _ liveRecord: AgentSessionRecord,
        cwd: String?,
        isRetry: Bool = false
    ) {
        guard let cwd, !cwd.isEmpty else { return }
        let lookupKey = "\(liveRecord.source.id):\(liveRecord.id):\(cwd)"
        guard currentAgentResolvedKey != lookupKey,
              currentAgentLookupKey != lookupKey,
              isRetry || currentAgentRetryKey != lookupKey else { return }

        currentAgentTask?.cancel()
        currentAgentLookupKey = lookupKey
        isResolvingCurrentAgent = true
        let source = liveRecord.source
        let sessionID = liveRecord.id
        // DB-first lookup: resolve immediately from Adeck's catalog when the
        // session's transcript path is already known, avoiding an external scan.
        if let cached = AgentSessionScanner.cachedSession(source: source, sessionID: sessionID),
           !cached.transcriptPath.isEmpty {
            currentAgentResolvedKey = lookupKey
            currentAgentRetryKey = nil
            currentAgentRetryTask?.cancel()
            currentAgentRetryTask = nil
            currentAgentLookupKey = nil
            isResolvingCurrentAgent = false
            currentAgent = CurrentAgentResolver.displayRecord(
                live: liveRecord,
                recorded: cached
            ).map { AgentSessionCustomTitleStore.shared.applyingCustomTitle(to: $0) }
            return
        }
        let worker = Task.detached(priority: .utility) {
            AgentSessionScanner.sessions(source: source, cwd: cwd, limit: 100)
                .first { $0.id == sessionID }
        }
        currentAgentTask = Task { [weak self] in
            let recorded = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self, self.currentAgentLookupKey == lookupKey else { return }
            self.currentAgentLookupKey = nil
            self.currentAgentTask = nil
            self.isResolvingCurrentAgent = false

            guard let recorded else {
                guard !isRetry else { return }
                // A just-created rollout can appear shortly after SessionStart.
                // Perform one bounded retry rather than recurring lookups.
                self.scheduleCurrentAgentRetry(liveRecord, cwd: cwd, key: lookupKey)
                return
            }
            self.currentAgentResolvedKey = lookupKey
            self.currentAgentRetryKey = nil
            self.currentAgentRetryTask?.cancel()
            self.currentAgentRetryTask = nil
            self.currentAgent = CurrentAgentResolver.displayRecord(
                live: liveRecord,
                recorded: recorded
            ).map { AgentSessionCustomTitleStore.shared.applyingCustomTitle(to: $0) }
        }
    }

    /// Resolves the latest workspace session in the background when the user
    /// runs `--continue` / `resume --last` before the sidebar's History section
    /// has been scanned (for example when History is collapsed).
    private func resolveLatestCurrentAgentRecord(
        source: AgentSource,
        surfaceID: String?,
        cwd: String?
    ) {
        guard let cwd, !cwd.isEmpty else { return }
        let lookupKey = "latest:\(source.id):\(cwd)"
        guard currentAgentResolvedKey != lookupKey,
              currentAgentLookupKey != lookupKey else { return }

        currentAgentTask?.cancel()
        currentAgentLookupKey = lookupKey
        isResolvingCurrentAgent = true
        let filterEmpty = filterEmptySessions
        let worker = Task.detached(priority: .utility) { () -> AgentSessionRecord? in
            let cached = AgentSessionScanner.cachedSessions(
                cwd: cwd,
                filterEmptySessions: filterEmpty
            )
            if let latestCached = cached
                .filter({ $0.source == source })
                .max(by: { $0.lastModified < $1.lastModified }) {
                return latestCached
            }
            return AgentSessionScanner.sessions(source: source, cwd: cwd, limit: 25)
                .max(by: { $0.lastModified < $1.lastModified })
        }
        currentAgentTask = Task { [weak self] in
            let latest = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, let self, self.currentAgentLookupKey == lookupKey else { return }
            self.currentAgentLookupKey = nil
            self.currentAgentTask = nil
            self.isResolvingCurrentAgent = false
            self.currentAgentResolvedKey = lookupKey

            guard let latest,
                  self.currentAgent?.isPendingLiveSurface == true,
                  self.currentAgent?.source == source else { return }
            let bound = latest.withLiveSurfaceID(surfaceID, isRunning: false)
            self.currentAgent = AgentSessionCustomTitleStore.shared.applyingCustomTitle(to: bound)
        }
    }

    private func scheduleCurrentAgentRetry(
        _ liveRecord: AgentSessionRecord,
        cwd: String,
        key: String
    ) {
        guard currentAgentRetryKey != key else { return }
        currentAgentRetryKey = key
        currentAgentRetryTask?.cancel()
        currentAgentRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled,
                  let self,
                  self.isSummaryVisible,
                  self.currentAgentRetryKey == key else { return }
            self.currentAgentRetryTask = nil
            self.resolveCurrentAgentRecord(liveRecord, cwd: cwd, isRetry: true)
        }
    }

    private func applyHistoryRecordToCurrentAgent(_ records: [AgentSessionRecord]) {
        guard let currentAgent else { return }
        if currentAgent.isPendingLiveSurface {
            // Re-run fallback resolution once the initial workspace scan lands
            // so `--continue` / `resume --last` picks up the latest session.
            currentAgentCoalescer.request()
            return
        }
        guard let recorded = records.first(where: {
            $0.id == currentAgent.id && $0.source == currentAgent.source
        }) else { return }
        self.currentAgent = CurrentAgentResolver.displayRecord(
            live: currentAgent,
            recorded: recorded
        ).map { AgentSessionCustomTitleStore.shared.applyingCustomTitle(to: $0) }
    }

    private func cancelCurrentAgentLookup() {
        currentAgentTask?.cancel()
        currentAgentTask = nil
        currentAgentRetryTask?.cancel()
        currentAgentRetryTask = nil
        currentAgentLookupKey = nil
        currentAgentResolvedKey = nil
        currentAgentRetryKey = nil
        isResolvingCurrentAgent = false
    }

    private func clearCurrentAgentForHooksDisabled() {
        cancelCurrentAgentLookup()
        if !currentAgentName.isEmpty { currentAgentName = "" }
        if !currentAgentSourceID.isEmpty { currentAgentSourceID = "" }
        if currentAgent != nil { currentSessionState.currentAgent = nil }
        if currentAgentLiveSummary != nil { currentSessionState.currentAgentLiveSummary = nil }
        let liveIDsCleared = !liveSessionIDs.isEmpty
        if liveIDsCleared { liveSessionIDs = [] }
        if remoteEndpoint != nil {
            cancelScan()
            sessions = []
            if didScan { didScan = false }
            _ = reconcileHistorySessions(triggerSearchIfNeeded: false, pruneSelection: false)
            if selection.isActive || !selection.selectedIDs.isEmpty || selection.anchorID != nil {
                selection.exit()
            }
        } else {
            var clearedRunningFlags = false
            if sessions.contains(where: \.isRunning) {
                sessions = sessions.map { record in
                    guard record.isRunning else { return record }
                    return AgentSessionRecord(
                        id: record.id,
                        source: record.source,
                        title: record.title,
                        transcriptPath: record.transcriptPath,
                        lastModified: record.lastModified,
                        isRunning: false,
                        titleIsSummary: record.titleIsSummary,
                        isRemote: record.isRemote,
                        remoteEndpoint: record.remoteEndpoint,
                        defaultTitle: record.defaultTitle,
                        defaultTitleIsSummary: record.defaultTitleIsSummary
                    )
                }
                clearedRunningFlags = true
            }
            _ = reconcileHistorySessions(triggerSearchIfNeeded: true)
            if clearedRunningFlags || liveIDsCleared {
                persistDirectorySnapshotIfLocal()
            }
        }
    }

    private func installEventObservers() {
        guard eventObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            AgentHooksSettings.didChangeNotification,
            .agentSessionStateDidChange,
            .agentTranscriptStoreDidChange,
            AgentSessionCustomTitleStore.didChangeNotification,
            AdeckHUDManager.remoteBridgeStateDidChangeNotification,
            RemoteSSHChannelBroker.channelStateDidChangeNotification,
            .ghosttyCommandDidFinish,
            .ghosttySurfaceDidBecomeFocused,
            .ghosttySurfaceWorkingDirectory,
            NSWindow.didBecomeMainNotification,
            NSApplication.didBecomeActiveNotification,
        ]
        eventObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if note.name == AgentHooksSettings.didChangeNotification {
                        if AgentHooksSettings.shared.isEnabled {
                            guard self.isSummaryVisible, self.isAttachedWindowVisible else { return }
                            self.currentAgentCoalescer.request()
                            self.requestScan(bypassCache: true)
                        } else {
                            self.clearCurrentAgentForHooksDisabled()
                            if self.remoteEndpoint == nil,
                               self.isVisible,
                               self.isAttachedWindowVisible {
                                self.requestScan(bypassCache: true)
                            }
                        }
                        return
                    }
                    if note.name == .agentTranscriptStoreDidChange,
                       let deletedIDs = note.userInfo?[
                        AgentHistoryBatchOperations.deletedSessionIDsUserInfoKey
                       ] as? Set<String>,
                       !deletedIDs.isEmpty {
                        // Prune deleted transcripts from memory across every tab
                        // (including inactive or collapsed sidebars) without
                        // triggering background disk scans.
                        self.removeSessions(ids: deletedIDs)
                        if !self.isSummaryVisible || !self.isAttachedWindowVisible || !self.isVisible {
                            return
                        }
                    }
                    guard self.isSummaryVisible,
                          self.isAttachedWindowVisible else { return }
                    if note.name == AgentSessionCustomTitleStore.didChangeNotification {
                        self.applyCustomTitles()
                        return
                    }
                    if note.name == AdeckHUDManager.remoteBridgeStateDidChangeNotification {
                        self.refreshRemoteBridgeState()
                        self.currentAgentCoalescer.request()
                        self.requestScan(bypassCache: true)
                        return
                    }
                    if note.name == RemoteSSHChannelBroker.channelStateDidChangeNotification {
                        guard let endpoint = self.remoteEndpoint else { return }
                        if let sid = note.userInfo?["surfaceId"] as? String,
                           sid != endpoint.surfaceId {
                            return
                        }
                        self.refreshRemoteBridgeState()
                        if self.isRemoteBridgeInjected {
                            self.currentAgentCoalescer.request()
                            self.requestScan(bypassCache: true)
                        }
                        return
                    }
                    guard self.shouldHandle(note) else { return }
                    if self.remoteEndpoint != nil {
                        self.refreshRemoteBridgeState()
                    }
                    self.currentAgentCoalescer.request()
                    switch note.name {
                    case .agentSessionStateDidChange, .agentTranscriptStoreDidChange:
                        // High-frequency hook ticks and transcript FSEvents update
                        // live summaries immediately via currentAgentCoalescer;
                        // coalesce disk scans gently and let mtime caches skip
                        // unchanged files instead of forcing bypassCache storms.
                        self.requestScan(passive: true)
                    case .ghosttyCommandDidFinish:
                        // Plain shell commands (e.g. `ls`) do not write Agent
                        // transcripts; only run a gentle passive scan when an
                        // Agent session was active on this pane.
                        if self.currentAgent != nil || !self.currentAgentSourceID.isEmpty || self.remoteEndpoint != nil {
                            self.requestScan(passive: true)
                        }
                    default:
                        self.requestScan()
                    }
                }
            }
        }
    }

    private func shouldHandle(_ notification: Notification) -> Bool {
        switch notification.name {
        case .agentTranscriptStoreDidChange:
            return isVisible
        case .agentSessionStateDidChange:
            if isVisible { return true }
            guard let surfaceId,
                  let affected = notification.userInfo?[
                    Notification.Name.agentSessionSurfaceIDsKey
                  ] as? [String] else { return false }
            return affected.contains(surfaceId)
        case .ghosttyCommandDidFinish:
            return (notification.object as? Ghostty.SurfaceView) === surface
        case .ghosttySurfaceWorkingDirectory:
            guard let surfaceId,
                  notification.userInfo?[Notification.Name.SurfaceIDKey] as? String
                      == surfaceId else { return false }
            // Ignore transient OSC 7 updates emitted by child scripts or
            // subshells when the terminal's own root shell directory is unchanged.
            if remoteEndpoint == nil,
               let surface,
               let currentDir = directoryURL?.path,
               let resolvedDir = WorkspaceTargetResolver.localDirectoryPath(
                   for: surface,
                   preferredLogical: currentDir
               ),
               resolvedDir == currentDir {
                return false
            }
            return true
        case .ghosttySurfaceDidBecomeFocused:
            guard let focused = notification.object as? Ghostty.SurfaceView else { return false }
            return focused.window === surface?.window
        case NSWindow.didBecomeMainNotification:
            guard let window = notification.object as? NSWindow else { return false }
            return window === surface?.window
        case NSApplication.didBecomeActiveNotification:
            return isWindowOnScreen
        default:
            return false
        }
    }

    private func removeEventObservers() {
        let center = NotificationCenter.default
        for observer in eventObservers { center.removeObserver(observer) }
        eventObservers = []
    }

    func refreshRemoteBridgeState() {
        guard let endpoint = remoteEndpoint else {
            if isRemoteBridgeInjected { isRemoteBridgeInjected = false }
            if !remoteInstalledAgentCLIs.isEmpty { remoteInstalledAgentCLIs = [] }
            cancelRemoteAgentProbe()
            return
        }
        let meta = SSHControlSessionStore.load(forSurfaceId: endpoint.surfaceId)
        let injected = AdeckHUDManager.shared.hasEnhancedHooksInstalled(
            matchingIdentifiers: [
                endpoint.displayHost,
                endpoint.hostKey,
                endpoint.sshTarget,
                meta?.alias,
                meta?.hostname,
            ]
        )
        if isRemoteBridgeInjected != injected {
            isRemoteBridgeInjected = injected
            if !injected {
                sessions = []
                if didScan { didScan = false }
                currentSessionState.currentAgent = nil
                currentSessionState.currentAgentLiveSummary = nil
                currentAgentName = ""
                currentAgentSourceID = ""
                cancelCurrentAgentLookup()
                _ = reconcileHistorySessions(triggerSearchIfNeeded: false)
            }
        }
        if injected {
            cancelRemoteAgentProbe()
            return
        }
        probeRemoteInstalledAgentCLIsIfNeeded(for: endpoint, metadata: meta)
    }

    private func cancelRemoteAgentProbe() {
        remoteAgentProbeTask?.cancel()
        remoteAgentProbeTask = nil
        remoteAgentProbeRetryTask?.cancel()
        remoteAgentProbeRetryTask = nil
        remoteAgentProbeKey = nil
    }

    private func probeRemoteInstalledAgentCLIsIfNeeded(
        for endpoint: RemoteWorkspaceEndpoint,
        metadata: SSHSessionMetadata?
    ) {
        let controlPath = metadata?.controlPath ?? endpoint.resolvedControlSocketPath
        let hasLiveControl = controlPath.map { remoteControlSocketChecker($0) } ?? false
        let hasLiveRPC = RemoteSSHChannelBroker.shared.hasLiveChannel(forSurfaceId: endpoint.surfaceId)
        guard hasLiveControl || hasLiveRPC else {
            // Not logged into an authenticated remote SSH session yet (or a
            // non-interactive SSH transport such as `git@git.example.com`).
            if !remoteInstalledAgentCLIs.isEmpty {
                remoteInstalledAgentCLIs = []
            }
            scheduleRemoteAgentProbeRetryIfPendingLogin(for: endpoint)
            return
        }

        remoteAgentProbeRetryTask?.cancel()
        remoteAgentProbeRetryTask = nil

        let transportKey = hasLiveRPC ? "rpc:\(endpoint.surfaceId)" : (controlPath ?? "")
        let cacheKey = "\(endpoint.hostKey)|\(transportKey)"
        if let cached = remoteAgentProbeCache[cacheKey] {
            if remoteInstalledAgentCLIs != cached {
                remoteInstalledAgentCLIs = cached
            }
            return
        }
        if remoteAgentProbeKey == cacheKey, remoteAgentProbeTask != nil {
            return
        }

        remoteAgentProbeTask?.cancel()
        remoteAgentProbeKey = cacheKey
        let probeEndpoint = RemoteWorkspaceEndpoint(
            surfaceId: endpoint.surfaceId,
            hostKey: endpoint.hostKey,
            displayHost: endpoint.displayHost,
            sshTarget: metadata?.sshTarget ?? endpoint.sshTarget,
            port: metadata?.port ?? endpoint.port,
            controlSocketPath: controlPath,
            remotePath: endpoint.remotePath
        )
        let prober = remoteAgentCLIProber
        remoteAgentProbeTask = Task { @MainActor [weak self] in
            let detected = await Task.detached(priority: .utility) {
                prober(probeEndpoint)
            }.value
            guard !Task.isCancelled, let self else { return }
            defer {
                if self.remoteAgentProbeKey == cacheKey {
                    self.remoteAgentProbeTask = nil
                    self.remoteAgentProbeKey = nil
                }
            }
            guard self.remoteEndpoint?.hostKey == endpoint.hostKey else { return }
            guard let detected else {
                self.remoteInstalledAgentCLIs = []
                return
            }
            self.remoteAgentProbeCache[cacheKey] = detected
            self.remoteInstalledAgentCLIs = detected
        }
    }

    private func scheduleRemoteAgentProbeRetryIfPendingLogin(for endpoint: RemoteWorkspaceEndpoint) {
        guard remoteAgentProbeRetryTask == nil else { return }
        let expectedHostKey = endpoint.hostKey
        let expectedSurfaceId = endpoint.surfaceId
        remoteAgentProbeRetryTask = Task { @MainActor [weak self] in
            // Re-check with backoff while the user finishes interactive SSH login
            // (including password/2FA/SSO prompts) so the bridge prompt appears
            // shortly after the ControlMaster socket becomes live.
            for delay in [1, 2, 3, 5, 8, 12, 20, 30] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                guard let current = self.remoteEndpoint,
                      current.hostKey == expectedHostKey,
                      current.surfaceId == expectedSurfaceId,
                      !self.isRemoteBridgeInjected else {
                    self.remoteAgentProbeRetryTask = nil
                    return
                }
                if RemoteSSHNetworkGuard.shared.shouldPauseRemotePolling {
                    continue
                }
                let meta = SSHControlSessionStore.load(forSurfaceId: current.surfaceId)
                let controlPath = meta?.controlPath ?? current.resolvedControlSocketPath
                let hasLiveControl = controlPath.map { self.remoteControlSocketChecker($0) } ?? false
                let hasLiveRPC = RemoteSSHChannelBroker.shared.hasLiveChannel(forSurfaceId: current.surfaceId)
                if hasLiveControl || hasLiveRPC {
                    self.remoteAgentProbeRetryTask = nil
                    self.probeRemoteInstalledAgentCLIsIfNeeded(for: current, metadata: meta)
                    return
                }
            }
            self?.remoteAgentProbeRetryTask = nil
        }
    }

    func injectRemoteBridge() {
        guard let endpoint = remoteEndpoint,
              !isInjectingRemoteBridge,
              !isUninstallingRemoteBridge else { return }
        let meta = SSHControlSessionStore.load(forSurfaceId: endpoint.surfaceId)
        let liveControlPath: String?
        if let path = meta?.controlPath ?? endpoint.resolvedControlSocketPath,
           SSHControlSessionStore.hasLiveControlSocket(path) {
            liveControlPath = path
        } else {
            liveControlPath = nil
        }

        let alias = meta?.alias ?? endpoint.displayHost
        let hostKey = meta?.hostKey ?? endpoint.hostKey
        let user = meta?.user ?? ""
        let hostname = meta?.hostname ?? endpoint.sshTarget
        let port = meta?.port ?? endpoint.port

        isInjectingRemoteBridge = true
        remoteBridgeError = nil
        remoteBridgeStatusMessage = nil

        Task { @MainActor [weak self] in
            let result = await AdeckHUDManager.shared.enableEnhancedHooksOverControlSocket(
                alias: alias,
                hostKey: hostKey,
                user: user,
                hostname: hostname,
                port: port,
                controlSocketPath: liveControlPath
            )
            guard let self else { return }
            self.isInjectingRemoteBridge = false
            self.refreshRemoteBridgeState()
            if result.ok {
                self.remoteBridgeError = nil
                self.remoteBridgeStatusMessage = String(localized: "Remote bridge injected. Agent monitoring is now active.")
                self.currentAgentCoalescer.request()
                self.requestScan()
            } else {
                self.remoteBridgeError = result.message
            }
        }
    }

    func uninstallRemoteBridge() {
        guard let endpoint = remoteEndpoint,
              !isInjectingRemoteBridge,
              !isUninstallingRemoteBridge else { return }
        let meta = SSHControlSessionStore.load(forSurfaceId: endpoint.surfaceId)
        let liveControlPath: String?
        if let path = meta?.controlPath ?? endpoint.resolvedControlSocketPath,
           SSHControlSessionStore.hasLiveControlSocket(path) {
            liveControlPath = path
        } else {
            liveControlPath = nil
        }
        let identifiers: [String?] = [
            endpoint.displayHost,
            endpoint.hostKey,
            endpoint.sshTarget,
            meta?.alias,
            meta?.hostname,
        ]

        isUninstallingRemoteBridge = true
        remoteBridgeError = nil
        remoteBridgeStatusMessage = nil

        Task { @MainActor [weak self] in
            let result = await AdeckHUDManager.shared.uninstallEnhancedHooks(
                matchingIdentifiers: identifiers,
                controlSocketPath: liveControlPath
            )
            guard let self else { return }
            self.isUninstallingRemoteBridge = false
            self.refreshRemoteBridgeState()
            if !result.ok {
                self.remoteBridgeError = result.message
            }
        }
    }

    static func displayPath(for target: WorkspaceTarget?) -> String {
        switch target {
        case .local(let url):
            let path = url.path(percentEncoded: false)
            return (path as NSString).abbreviatingWithTildeInPath
        case .remote(let endpoint):
            let path = endpoint.remotePath.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectivePath = path.isEmpty ? "~" : path
            let hostLabel = endpoint.formattedHostLabel
            if hostLabel.isEmpty {
                return effectivePath
            }
            return "\(hostLabel):\(effectivePath)"
        case nil:
            return "—"
        }
    }
}

enum AgentHistorySearch {
    struct Document: Sendable {
        let lastModified: Date
        let text: String
    }

    struct Result: Sendable {
        let documents: [String: Document]
        let matchingSessionIDs: Set<String>
    }

    static func docKey(for record: AgentSessionRecord) -> String {
        "\(record.source.id):\(record.id)"
    }

    static func supportsTrigramFTS(query: String, options: AgentSessionSearchOptions) -> Bool {
        guard !options.matchCase,
              !options.matchWholeWord,
              !options.useRegularExpression,
              query.unicodeScalars.count >= 3 else {
            return false
        }
        // SQLite trigram folds ASCII case only; defer accented cased Unicode letters
        // to Swift's localizedCaseInsensitive matcher for exact parity.
        return query.allSatisfy { $0.isASCII || (!$0.isUppercase && !$0.isLowercase) }
    }

    static func search(
        query: String,
        options: AgentSessionSearchOptions,
        records: [AgentSessionRecord],
        cachedDocuments: [String: Document],
        indexDatabase: AdeckIndexDatabase = .shared
    ) -> Result? {
        guard let pattern = try? AgentSessionSearchPattern(
            query: query,
            options: options
        ) else { return nil }

        let storedMtimes = indexDatabase.loadSearchDocMtimes()
        var freshLocalKeys = Set<String>()
        for record in records where !record.isRemote {
            if let cached = cachedDocuments[record.id],
               cached.lastModified == record.lastModified {
                continue
            }
            let key = docKey(for: record)
            if let stored = storedMtimes[key],
               abs(stored - record.lastModified.timeIntervalSince1970) < 0.001 {
                freshLocalKeys.insert(key)
            }
        }

        let ftsMatches: Set<String>? = if supportsTrigramFTS(query: query, options: options) {
            indexDatabase.ftsMatchDocKeys(query: query, among: freshLocalKeys)
        } else {
            nil
        }

        var documents: [String: Document] = [:]
        var matchingSessionIDs: Set<String> = []
        var pendingWrites: [AdeckIndexDatabase.SearchDocRow] = []

        for record in records {
            guard !Task.isCancelled else { return nil }

            if let cached = cachedDocuments[record.id],
               cached.lastModified == record.lastModified {
                documents[record.id] = cached
                if pattern.matches(record.title) || pattern.matches(cached.text) {
                    matchingSessionIDs.insert(record.id)
                }
                continue
            }

            if record.isRemote {
                // Never read remote transcript paths on the local macOS filesystem.
                let document = Document(
                    lastModified: record.lastModified,
                    text: "\(record.title)\n\(record.id)"
                )
                documents[record.id] = document
                if pattern.matches(record.title) || pattern.matches(document.text) {
                    matchingSessionIDs.insert(record.id)
                }
                continue
            }

            let key = docKey(for: record)
            if freshLocalKeys.contains(key) {
                if let ftsMatches {
                    if pattern.matches(record.title) || ftsMatches.contains(key) {
                        matchingSessionIDs.insert(record.id)
                    }
                    continue
                }
                if let persistedBody = indexDatabase.loadSearchDoc(
                    docKey: key,
                    mtime: record.lastModified.timeIntervalSince1970
                ) {
                    let document = Document(
                        lastModified: record.lastModified,
                        text: persistedBody
                    )
                    documents[record.id] = document
                    if pattern.matches(record.title) || pattern.matches(persistedBody) {
                        matchingSessionIDs.insert(record.id)
                    }
                    continue
                }
            }

            let messages = AgentSessionScanner.conversation(for: record)
            AgentSessionContentCache.shared.record(
                hasConversation: AgentSessionContent.hasConversation(messages),
                for: record,
                indexDatabase: indexDatabase
            )
            let body = AgentConversationSearch.document(for: messages)
            let document = Document(
                lastModified: record.lastModified,
                text: body
            )
            documents[record.id] = document
            pendingWrites.append(AdeckIndexDatabase.SearchDocRow(
                docKey: key,
                mtime: record.lastModified.timeIntervalSince1970,
                bodyText: body
            ))
            if pattern.matches(record.title) || pattern.matches(body) {
                matchingSessionIDs.insert(record.id)
            }
        }

        if !pendingWrites.isEmpty {
            indexDatabase.upsertSearchDocs(pendingWrites)
        }

        return Result(
            documents: documents,
            matchingSessionIDs: matchingSessionIDs
        )
    }

}

// MARK: - Views

/// The "Agent" tab: agent session history for the current directory, grouped by
/// day and sorted newest-first. Each row opens the full conversation on tap.
struct AgentHistoryPanel: View {
    @ObservedObject var model: AgentHistorySidebarModel
    @ObservedObject private var hooksSettings = AgentHooksSettings.shared
    @AppStorage(AgentHistorySettings.filterEmptySessionsKey)
    private var filterEmptySessions = AgentHistorySettings.filterEmptySessionsDefault
    @State private var historyExpanded = true
    @State private var isSearchVisible = false
    @State private var searchFocusTrigger = 0
    @FocusState private var isSearchFieldFocused: Bool
    @State private var displayLimit = AgentHistoryPanel.initialPageSize
    @State private var subProjectsExpanded = true
    @State private var confirmBatchDelete = false
    @State private var actionFeedback: String?
    @State private var feedbackTask: Task<Void, Never>?
    @State private var isViewportVisible = false

    static let initialPageSize = 25
    private static let pageIncrement = 40

    /// Buckets the currently displayed page of sessions by calendar day, newest-first.
    private func groupedDays(for records: [AgentSessionRecord]) -> [(day: Date, sessions: [AgentSessionRecord])] {
        let calendar = Calendar.current
        let buckets = Dictionary(grouping: records) { record in
            calendar.startOfDay(for: record.lastModified)
        }
        return buckets
            .map {
                (
                    day: $0.key,
                    sessions: $0.value.sorted {
                        $0.lastModified != $1.lastModified
                            ? $0.lastModified > $1.lastModified
                            : $0.id < $1.id
                    }
                )
            }
            .sorted { $0.day > $1.day }
    }

    private var shouldShowHistorySection: Bool {
        model.remoteEndpoint == nil || (hooksSettings.isEnabled && model.isRemoteBridgeInjected)
    }

    private var showsSearchBar: Bool {
        isSearchVisible || model.hasSearchQuery
    }

    private var isSearchButtonActive: Bool {
        historyExpanded && showsSearchBar && !model.selection.isActive
    }

    private func focusSearchField() {
        searchFocusTrigger &+= 1
    }

    private func toggleSearch() {
        if !historyExpanded {
            historyExpanded = true
            if model.selection.isActive {
                model.exitSelectionMode()
            }
            isSearchVisible = true
            focusSearchField()
        } else if showsSearchBar && !model.selection.isActive {
            dismissSearch()
        } else {
            if model.selection.isActive {
                model.exitSelectionMode()
            }
            isSearchVisible = true
            focusSearchField()
        }
    }

    private func dismissSearch() {
        if model.hasSearchQuery {
            model.searchQuery = ""
        }
        isSearchVisible = false
        isSearchFieldFocused = false
    }

    var body: some View {
        VStack(spacing: 0) {
            summarySection
            if shouldShowHistorySection {
                Divider()
                historyHeader

                if historyExpanded {
                    if model.selection.isActive {
                        Divider()
                        selectionActionBar
                    } else if showsSearchBar {
                        Divider()
                        searchBar
                    }
                    Divider()
                    historyContent
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(
            AgentHistoryVisibilityObserver(
                model: model,
                historyExpanded: historyExpanded,
                filterEmptySessions: filterEmptySessions
            ) { visible in
                isViewportVisible = visible
                if visible, historyExpanded {
                    model.ensureMetadataLoaded(for: Array(model.filteredSessions.prefix(displayLimit)))
                }
            }
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
        )
        .onAppear {
            model.setFilterEmptySessions(filterEmptySessions)
        }
        .onDisappear {
            feedbackTask?.cancel()
            feedbackTask = nil
            isViewportVisible = false
        }
        .onChange(of: historyExpanded) { _, expanded in
            if expanded {
                displayLimit = Self.initialPageSize
                model.setFilterEmptySessions(filterEmptySessions)
                if isViewportVisible {
                    model.ensureMetadataLoaded(for: Array(model.filteredSessions.prefix(Self.initialPageSize)))
                }
            } else {
                isSearchFieldFocused = false
                if !model.hasSearchQuery {
                    isSearchVisible = false
                }
            }
        }
        .onChange(of: model.directoryPath) { _, _ in
            displayLimit = Self.initialPageSize
        }
        .onChange(of: model.historyMetadataRevision) { _, _ in
            if isViewportVisible, historyExpanded {
                model.ensureMetadataLoaded(for: Array(model.filteredSessions.prefix(displayLimit)))
            }
        }
        .onChange(of: model.matchingSessionIDs) { _, _ in
            if isViewportVisible, historyExpanded {
                model.ensureMetadataLoaded(for: Array(model.filteredSessions.prefix(displayLimit)))
            }
        }
        .onChange(of: displayLimit) { _, newLimit in
            if isViewportVisible, historyExpanded {
                model.ensureMetadataLoaded(for: Array(model.filteredSessions.prefix(newLimit)))
            }
        }
        .onChange(of: filterEmptySessions) { _, enabled in
            model.setFilterEmptySessions(enabled)
        }
        .onExitCommand {
            if model.selection.isActive {
                withAnimation(.easeInOut(duration: 0.14)) {
                    model.exitSelectionMode()
                }
            } else if showsSearchBar {
                dismissSearch()
            }
        }
        .confirmationDialog(
            String(
                format: String(localized: "Delete %lld session transcripts?"),
                Int64(model.selectedRecords.filter {
                    AgentHistoryBatchOperations.canDeleteSession($0)
                        && !AgentSessionActions.isActiveSession($0)
                }.count)
            ),
            isPresented: $confirmBatchDelete
        ) {
            Button("Delete Selected", role: .destructive) {
                let records = model.selectedRecords.filter {
                    AgentHistoryBatchOperations.canDeleteSession($0)
                        && !AgentSessionActions.isActiveSession($0)
                }
                let deletedIDs = AgentHistoryBatchOperations.deleteTranscripts(for: records)
                for record in records where deletedIDs.contains(record.id) {
                    AgentSessionCustomTitleStore.shared.removeTitle(for: record)
                    AgentSessionLaunchProfileStore.shared.removeProfile(for: record)
                }
                model.removeSessions(ids: deletedIDs)
                if model.filteredSessions.isEmpty || model.selectedRecords.isEmpty {
                    model.exitSelectionMode()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the underlying transcript files on disk. This cannot be undone.")
        }
    }

    private var allWorkspaceProjects: [WorkspaceProject] {
        var result: [WorkspaceProject] = []
        if let directoryURL = model.directoryURL {
            let normalized = directoryURL.standardizedFileURL
            let name = normalized.lastPathComponent.isEmpty
                ? WorkspaceProject.trimmedPath(for: normalized)
                : normalized.lastPathComponent
            result.append(WorkspaceProject(
                id: "primary",
                name: name,
                url: normalized,
                configuredPath: nil,
                isPrimary: true,
                exists: WorkspaceProjectActions.directoryExists(at: normalized)
            ))
        }
        result.append(contentsOf: model.subProjects)
        return result
    }

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                if let directoryURL = model.directoryURL {
                    let normalized = directoryURL.standardizedFileURL
                    let displayName = normalized.lastPathComponent.isEmpty
                        ? WorkspaceProject.trimmedPath(for: normalized)
                        : normalized.lastPathComponent
                    summaryRow("Current directory", value: model.directoryPath)
                        .contentShape(Rectangle())
                        .lazyAppKitContextMenu {
                            WorkspaceProjectAppKitMenuBuilder.makeProjectMenu(
                                target: WorkspaceProjectMenuTarget(
                                    url: normalized,
                                    displayName: displayName,
                                    gitContext: .init(additionalProjects: allWorkspaceProjects),
                                    anchorWindow: model.anchorWindow,
                                    subProjectAdd: WorkspaceSubProjectAddContext(
                                        workspaceRootURL: normalized,
                                        onAdded: { _ in
                                            subProjectsExpanded = true
                                            model.reloadSubProjects()
                                        }
                                    )
                                )
                            )
                        }
                } else if let remote = model.remoteEndpoint {
                    summaryRow("Current directory", value: model.directoryPath)
                        .contentShape(Rectangle())
                        .contextMenu {
                            Button("Copy Path") {
                                let pasteboard = NSPasteboard.general
                                pasteboard.clearContents()
                                pasteboard.setString(remote.remotePath, forType: .string)
                            }
                        }
                    if hooksSettings.isEnabled {
                        if model.isRemoteBridgeInjected {
                            remoteBridgeActiveRow(remote)
                        } else if model.shouldShowRemoteBridgePrompt {
                            remoteBridgePromptCard(remote)
                        }
                    }
                } else {
                    summaryRow("Current directory", value: model.directoryPath)
                }
                if model.directoryURL != nil {
                    subProjectsRow
                }
            }
            if !hooksSettings.isEnabled {
                localHooksDisabledCard
                    .padding(.top, 12)
            } else if model.remoteEndpoint == nil || model.isRemoteBridgeInjected {
                AgentHistoryCurrentSessionSection(
                    state: model.currentSessionState,
                    directoryURL: model.directoryURL,
                    anchorWindow: model.anchorWindow,
                    onDeleted: { id in
                        model.removeSessions(ids: [id])
                    }
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var localHooksDisabledCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Image(systemName: "bolt.horizontal.circle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AdeckHighlight.foreground)
                Text("Enable Hooks")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
            }

            Text("Enable Agent Hooks to view live Agent status and receive completion notifications.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let error = hooksSettings.lastError, !error.isEmpty {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            Button {
                AdeckHUDManager.shared.showAgentHooksOnboarding()
            } label: {
                HStack(spacing: 6) {
                    if hooksSettings.isApplying {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                        Text("Enabling…")
                            .font(.system(size: 11.5, weight: .medium))
                    } else {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Enable Hooks")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(hooksSettings.isApplying)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func remoteBridgePromptCard(_ remote: RemoteWorkspaceEndpoint) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "bolt.horizontal.circle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AdeckHighlight.foreground)
                Text("Remote Agent Bridge")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
            }

            Text(
                String(
                    format: String(
                        localized: "Inject the bridge onto %@ to enable Agent monitoring, status notifications, and session history. Without injection, all Agent monitoring is disabled."
                    ),
                    remote.formattedHostLabel
                )
            )
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

            if let error = model.remoteBridgeError, !error.isEmpty {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            Button {
                model.injectRemoteBridge()
            } label: {
                HStack(spacing: 6) {
                    if model.isInjectingRemoteBridge {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                        Text("Injecting…")
                            .font(.system(size: 11.5, weight: .medium))
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                        Text(model.remoteBridgeError == nil ? "Inject Bridge" : "Retry")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(model.isInjectingRemoteBridge)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func remoteBridgeActiveRow(_ remote: RemoteWorkspaceEndpoint) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color.green)
                    .frame(width: 6, height: 6)
                Text("Bridge Active")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if model.isInjectingRemoteBridge || model.isUninstallingRemoteBridge {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                    Text(model.isUninstallingRemoteBridge ? "Removing…" : "Injecting…")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                } else {
                    Menu {
                        Button("Reinstall Bridge") {
                            model.injectRemoteBridge()
                        }
                        Divider()
                        Button("Remove Bridge", role: .destructive) {
                            model.uninstallRemoteBridge()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 20)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.035))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.primary.opacity(0.06), lineWidth: 1)
            )

            if let error = model.remoteBridgeError, !error.isEmpty {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let status = model.remoteBridgeStatusMessage, !status.isEmpty {
                Text(status)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func promptAddSubProject() {
        guard let rootURL = model.directoryURL else { return }
        WorkspaceSubProjectAddPanel.prompt(
            WorkspaceSubProjectAddContext(
                workspaceRootURL: rootURL,
                onAdded: { _ in
                    subProjectsExpanded = true
                    model.reloadSubProjects()
                }
            ),
            anchorWindow: model.anchorWindow
        )
    }

    private var subProjectsRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Button {
                    if model.subProjects.isEmpty {
                        promptAddSubProject()
                    } else {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            subProjectsExpanded.toggle()
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        if !model.subProjects.isEmpty {
                            Image(systemName: subProjectsExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 10)
                        }
                        Text("Sub Projects")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        if !model.subProjects.isEmpty {
                            Text("\(model.subProjects.count)")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    promptAddSubProject()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(String(localized: "Add Sub Project..."))
                .accessibilityLabel(String(localized: "Add Sub Project..."))
            }

            if subProjectsExpanded && !model.subProjects.isEmpty {
                let list = VStack(alignment: .leading, spacing: 5) {
                    ForEach(model.subProjects) { project in
                        AgentSidebarSubProjectRow(
                            project: project,
                            workspaceRootURL: model.directoryURL,
                            allWorkspaceProjects: allWorkspaceProjects,
                            anchorWindow: model.anchorWindow,
                            onChanged: { model.reloadSubProjects() }
                        )
                    }
                }
                if model.subProjects.count > 4 {
                    ScrollView(.vertical) {
                        list
                    }
                    .frame(maxHeight: 168)
                } else {
                    list
                }
            }
        }
    }

    private func summaryRow(_ title: LocalizedStringKey, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            // Avoid `.textSelection(.enabled)` here so right-clicking the path
            // text opens the parent project `.contextMenu` instead of AppKit's
            // default text editing menu.
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
        }
    }

    private var historyHeader: some View {
        HStack(spacing: 4) {
            Button {
                historyExpanded.toggle()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: historyExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text("History Session")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 0)
                    if historyExpanded, model.didScan {
                        Text("\(model.filteredSessions.count)")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                toggleSearch()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isSearchButtonActive ? Color.primary : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isSearchButtonActive ? Color.primary.opacity(0.1) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Search sessions"))
            .accessibilityLabel(String(localized: "Search sessions"))
            .accessibilityIdentifier("agent-sidebar-search-button")
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .contentShape(Rectangle())
        .contextMenu {
            Button(String(localized: "Search sessions")) {
                if !isSearchButtonActive {
                    toggleSearch()
                } else {
                    focusSearchField()
                }
            }
            Button(String(localized: "Refresh")) {
                model.refresh()
            }
            Divider()
            Button(historyExpanded ? String(localized: "Collapse") : String(localized: "Expand")) {
                historyExpanded.toggle()
            }
        }
    }

    @ViewBuilder
    private var historyContent: some View {
        let allFiltered = model.filteredSessions
        if allFiltered.isEmpty {
            if model.hasSearchQuery, model.searchError == nil {
                if model.isSearching && !model.hasResolvedSearchResults {
                    searchingState
                } else {
                    noSearchResultsState
                }
            } else {
                emptyState
            }
        } else {
            let displayed = Array(allFiltered.prefix(displayLimit))
            let remainingCount = max(0, allFiltered.count - displayed.count)
            let dayGroups = groupedDays(for: displayed)

            // Avoid SwiftUI `List` and `LazyVStack` here: on macOS `List`
            // aggressively reuses cells causing flicker, and `LazyVStack` hosting
            // AppKit ProgressView subagent loaders can trigger an infinite
            // `AllItemsPhaseMutation` layout loop on macOS 26. Paginating the
            // plain `VStack` keeps expansion instant while remaining layout-safe.
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(dayGroups, id: \.day) { group in
                        dayHeader(group.day, sessions: group.sessions)
                        ForEach(group.sessions) { record in
                            AgentSessionRow(
                                record: record,
                                showsSource: false,
                                directory: model.directoryURL,
                                anchorWindow: model.anchorWindow,
                                liveSummary: nil,
                                enableHoverHighlight: false,
                                initialSearchQuery: model.searchQuery,
                                initialSearchOptions: model.searchOptions,
                                matchedSnippet: model.hasSearchQuery ? model.searchSnippets[record.id] : nil,
                                matchedHitCount: model.hasSearchQuery ? (model.searchHitCounts[record.id] ?? 0) : 0,
                                preloadedPreview: model.rowPreviews[record.id],
                                preloadedTurnCount: model.rowTurnCounts[record.id],
                                skipsPerRowMetadataLoad: true,
                                isSelectionMode: model.selection.isActive,
                                isSelected: model.selection.selectedIDs.contains(record.id),
                                onEnterSelectionMode: {
                                    withAnimation(.easeInOut(duration: 0.14)) {
                                        model.beginSelection(selecting: record.id)
                                    }
                                },
                                onToggleSelection: { extendRange in
                                    model.toggleSelection(record.id, extendRange: extendRange)
                                },
                                onExitSelectionMode: {
                                    withAnimation(.easeInOut(duration: 0.14)) {
                                        model.exitSelectionMode()
                                    }
                                },
                                onDeleted: {
                                    model.removeSessions(ids: [record.id])
                                }
                            )
                            .padding(EdgeInsets(top: 2, leading: 4, bottom: 2, trailing: 4))
                        }
                    }

                    if remainingCount > 0 {
                        Button {
                            displayLimit += Self.pageIncrement
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "chevron.down.circle")
                                    .font(.system(size: 11, weight: .medium))
                                Text(
                                    String(
                                        format: String(localized: "Show More (%lld remaining)"),
                                        Int64(remainingCount)
                                    )
                                )
                                .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(0.04))
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 8)
                        .padding(.top, 6)
                        .padding(.bottom, 4)
                        .contextMenu {
                            Button(String(localized: "Show All")) {
                                displayLimit = allFiltered.count
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var searchBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .onTapGesture {
                        isSearchFieldFocused = true
                    }

                TextField("Search sessions", text: $model.searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .focused($isSearchFieldFocused)
                    .autoFocusOnAppear(
                        $isSearchFieldFocused,
                        enabled: searchFocusTrigger > 0,
                        reassertOnReappear: false,
                        trigger: searchFocusTrigger
                    )
                    .onExitCommand {
                        dismissSearch()
                    }

                AgentSearchOptionButton(
                    label: "Aa",
                    tooltip: "Match Case",
                    isEnabled: $model.searchOptions.matchCase
                )
                AgentSearchOptionButton(
                    label: "ab",
                    tooltip: "Match Whole Word",
                    showsWholeWordBracket: true,
                    isEnabled: $model.searchOptions.matchWholeWord
                )
                AgentSearchOptionButton(
                    label: ".*",
                    tooltip: "Use Regular Expression",
                    isEnabled: $model.searchOptions.useRegularExpression
                )

                // Keep the trailing button permanently mounted at a fixed size
                // so searching never structurally swaps sibling controls next
                // to the focused TextField or shifts horizontal layout.
                Button {
                    if model.hasSearchQuery {
                        model.searchQuery = ""
                        isSearchFieldFocused = true
                    } else {
                        dismissSearch()
                    }
                } label: {
                    Image(systemName: model.hasSearchQuery ? "xmark.circle.fill" : "xmark")
                        .font(.system(size: model.hasSearchQuery ? 11 : 10, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .opacity(model.showsSearchSpinner ? 0 : 1)
                        .frame(width: 16, height: 16)
                        .overlay {
                            if model.showsSearchSpinner {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.75)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(model.hasSearchQuery ? String(localized: "Clear Search") : String(localized: "Close Search"))
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(
                        model.searchError == nil
                            ? (isSearchFieldFocused
                                ? AdeckHighlight.accent.opacity(0.65)
                                : Color.primary.opacity(0.08))
                            : Color.red.opacity(0.8),
                        lineWidth: 1
                    )
            )

            if let searchError = model.searchError {
                Text(searchError)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
    }

    private var selectionActionBar: some View {
        let visibleIDs = model.visibleSessionIDs
        let selected = model.selectedRecords
        let workingDirectory = model.directoryURL?.path
        let resumable = AgentHistoryBatchOperations.resumableItems(
            selected.map { (record: $0, workingDirectory: $0.isRemote ? $0.remoteEndpoint?.remotePath : workingDirectory) }
        )
        let hasDeletableSessions = selected.contains {
            AgentHistoryBatchOperations.canDeleteSession($0)
                && !AgentSessionActions.isActiveSession($0)
        }
        let hasCandidateFiles = selected.contains {
            !$0.isRemote && AgentHistoryBatchOperations.candidateFilePath(for: $0.transcriptPath) != nil
        }

        return AgentHistorySelectionActionBar(
            selectedCount: selected.count,
            totalCount: visibleIDs.count,
            allSelected: model.selection.allSelected(in: visibleIDs),
            feedbackText: actionFeedback,
            isActionEnabled: { action in
                switch action {
                case .delete:
                    return hasDeletableSessions
                case .exportMarkdown:
                    return !selected.isEmpty
                case .copySessionIDs:
                    return !selected.isEmpty
                case .revealInFinder:
                    return hasCandidateFiles
                case .invertSelection:
                    return !visibleIDs.isEmpty
                case .copyTranscriptPaths:
                    return hasCandidateFiles
                case .resumeInTerminals:
                    return !resumable.isEmpty
                        && resumable.count <= AgentHistoryBatchOperations.maxBatchResumeCount
                }
            },
            onToggleSelectAll: {
                model.toggleSelectAll()
            },
            onAction: { action in
                performBatchAction(action)
            },
            onResumeAction: { target in
                let items = selected.map {
                    (record: $0, workingDirectory: $0.isRemote ? $0.remoteEndpoint?.remotePath : workingDirectory)
                }
                _ = AgentHistoryBatchOperations.resumeSessions(
                    items,
                    target: target,
                    anchorWindow: model.anchorWindow
                )
            },
            onExit: {
                withAnimation(.easeInOut(duration: 0.14)) {
                    model.exitSelectionMode()
                }
            }
        )
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
    }

    private func performBatchAction(_ action: AgentHistoryBatchAction) {
        let selected = model.selectedRecords
        switch action {
        case .delete:
            guard selected.contains(where: {
                AgentHistoryBatchOperations.canDeleteSession($0)
                    && !AgentSessionActions.isActiveSession($0)
            }) else { return }
            confirmBatchDelete = true
        case .exportMarkdown:
            guard !selected.isEmpty else { return }
            AgentHistoryBatchOperations.exportMarkdown(for: selected) { exported in
                if exported {
                    showFeedback(String(localized: "Exported"))
                }
            }
        case .copySessionIDs:
            if AgentHistoryBatchOperations.copySessionIDs(for: selected) > 0 {
                showFeedback(String(localized: "Copied"))
            }
        case .revealInFinder:
            _ = AgentHistoryBatchOperations.revealInFinder(for: selected)
        case .invertSelection:
            model.invertSelection()
        case .copyTranscriptPaths:
            if AgentHistoryBatchOperations.copyTranscriptPaths(for: selected) > 0 {
                showFeedback(String(localized: "Copied"))
            }
        case .resumeInTerminals:
            let workingDirectory = model.directoryURL?.path
            _ = AgentHistoryBatchOperations.resumeSessions(
                selected.map {
                    (record: $0, workingDirectory: $0.isRemote ? $0.remoteEndpoint?.remotePath : workingDirectory)
                },
                target: .newTerminal,
                anchorWindow: model.anchorWindow
            )
        }
    }

    private func showFeedback(_ text: String) {
        feedbackTask?.cancel()
        withAnimation(.easeInOut(duration: 0.14)) {
            actionFeedback = text
        }
        feedbackTask = Task {
            try? await Task.sleep(for: .seconds(1.6))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.14)) {
                    actionFeedback = nil
                }
            }
        }
    }

    private func dayHeader(_ day: Date, sessions: [AgentSessionRecord]) -> some View {
        let groupIDs = sessions.map(\.id)
        let allGroupSelected = !groupIDs.isEmpty
            && groupIDs.allSatisfy { model.selection.selectedIDs.contains($0) }
        let someGroupSelected = !allGroupSelected
            && groupIDs.contains { model.selection.selectedIDs.contains($0) }

        return HStack(spacing: 6) {
            if model.selection.isActive {
                Button {
                    model.toggleGroupSelection(groupIDs)
                } label: {
                    Image(
                        systemName: allGroupSelected
                            ? "checkmark.circle.fill"
                            : (someGroupSelected ? "minus.circle.fill" : "circle")
                    )
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(
                        (allGroupSelected || someGroupSelected)
                            ? AdeckHighlight.foreground
                            : Color.secondary.opacity(0.65)
                    )
                }
                .buttonStyle(.plain)
                .help(
                    allGroupSelected
                        ? String(localized: "Deselect day")
                        : String(localized: "Select day")
                )
            }
            Text(AgentHistoryDate.dayLabel(for: day))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("\(sessions.count)")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        // A solid color instead of `.regularMaterial`: the blur material is
        // expensive to composite for a pinned header during scroll.
        .background(Color(nsColor: .controlBackgroundColor))
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            if !model.didScan {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: "sparkles")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                Text("No agent history")
                    .font(.headline)
                Text("No Claude Code, Codex, Cursor, Gemini, Antigravity, OpenCode, or TraeCli sessions were found in this directory.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var searchingState: some View {
        VStack(spacing: 8) {
            Spacer()
            ProgressView().controlSize(.small)
            Text("Searching session content…")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var noSearchResultsState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(.system(size: 25, weight: .light))
                .foregroundStyle(.secondary)
            Text("No matching sessions")
                .font(.headline)
            Text("Try another keyword.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct AgentHistoryCurrentSessionSection: View {
    @ObservedObject var state: AgentHistoryCurrentSessionState
    let directoryURL: URL?
    let anchorWindow: NSWindow?
    let onDeleted: (String) -> Void

    var body: some View {
        if state.currentAgent != nil || !state.currentAgentName.isEmpty {
            let hostController = (anchorWindow?.windowController as? BaseTerminalController)
                ?? ((NSApp.currentEvent?.window ?? NSApp.keyWindow)?.windowController as? BaseTerminalController)
            let activeSurfaceUUID: UUID? = state.currentAgent?.boundLiveSurfaceID.flatMap(UUID.init(uuidString:))
                ?? hostController?.focusedSurface?.id
            let isShowingVisualSession = hostController?.isShowingVisualSession(forSurfaceID: activeSurfaceUUID) == true

            VStack(alignment: .leading, spacing: 6) {
                WindowCommandKeyActiveContainer { isCommandActive in
                    HStack(spacing: 6) {
                        Text("Current Session")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if isCommandActive,
                           let toggleMode = hostController?.visualAgentTitlebarToggleMode,
                           toggleMode != .hidden {
                            HStack(spacing: 4) {
                                Text(
                                    toggleMode == .canSwitchToTerminal
                                        ? String(localized: "Terminal")
                                        : String(localized: "Visual Agent")
                                )
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(AdeckHighlight.foreground)
                                .lineLimit(1)
                                CommandShortcutKeycapBadge(
                                    shortcut: "⇧⌘E",
                                    style: .accent,
                                    compact: true
                                )
                            }
                        }
                    }
                }
                if let record = state.currentAgent {
                    AgentSessionRow(
                        record: record,
                        showsSource: false,
                        directory: directoryURL,
                        anchorWindow: anchorWindow,
                        liveSummary: state.currentAgentLiveSummary,
                        isActiveSession: true,
                        isHighlightedCard: true,
                        onOpen: { targetRecord, scrollToTurnID in
                            let window = anchorWindow ?? NSApp.currentEvent?.window ?? NSApp.keyWindow
                            if let controller = window?.windowController as? BaseTerminalController {
                                let explicitSurfaceID = targetRecord.boundLiveSurfaceID.flatMap(UUID.init(uuidString:))
                                    ?? controller.focusedSurface?.id
                                controller.presentVisualAgentSession(
                                    record: targetRecord,
                                    workingDirectory: targetRecord.isRemote ? nil : directoryURL?.path,
                                    initialScrollToTurnID: scrollToTurnID,
                                    targetSurfaceID: explicitSurfaceID
                                )
                            } else {
                                AgentSessionDetailWindowController.present(
                                    record: targetRecord,
                                    workingDirectory: targetRecord.isRemote ? nil : directoryURL?.path,
                                    initialScrollToTurnID: scrollToTurnID,
                                    over: window
                                )
                            }
                        },
                        onViewInTerminal: isShowingVisualSession ? {
                            let targetSurface = activeSurfaceUUID.flatMap { targetID in
                                hostController?.surfaceTree.first(where: { $0.id == targetID })
                            }
                            hostController?.showTerminalCanvas(focusing: targetSurface)
                        } : nil,
                        onDeleted: {
                            onDeleted(record.id)
                        }
                    )
                    .accessibilityIdentifier("agent-sidebar-current-card")
                } else {
                    HStack(spacing: 8) {
                        if !state.currentAgentSourceID.isEmpty {
                            AgentBrandIcon(
                                source: state.currentAgentSourceID,
                                size: 16,
                                isRunning: true
                            )
                        }
                        Text(state.currentAgentName)
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        if state.isResolvingCurrentAgent {
                            ProgressView().controlSize(.mini)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.045))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                    )
                }
            }
            .padding(.top, 12)
        }
    }
}

private enum AgentHistoryDate {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd EEE"
        return f
    }()

    /// Localized relative labels for recent days, otherwise an absolute date.
    static func dayLabel(for day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return String(localized: "Today") }
        if calendar.isDateInYesterday(day) { return String(localized: "Yesterday") }
        return formatter.string(from: day)
    }
}

// MARK: - Multi-selection state & batch actions

/// Value-type multi-selection model shared by the sidebar history list and
/// the standalone Session History window.
struct AgentHistorySelectionState: Equatable, Sendable {
    var isActive = false
    var selectedIDs: Set<String> = []
    var anchorID: String?

    mutating func beginSelection(selecting id: String) {
        isActive = true
        selectedIDs.insert(id)
        anchorID = id
    }

    mutating func exit() {
        isActive = false
        selectedIDs.removeAll()
        anchorID = nil
    }

    mutating func toggle(_ id: String, orderedIDs: [String], extendRange: Bool) {
        if extendRange,
           let anchorID,
           let startIndex = orderedIDs.firstIndex(of: anchorID),
           let endIndex = orderedIDs.firstIndex(of: id) {
            let lower = min(startIndex, endIndex)
            let upper = max(startIndex, endIndex)
            for idx in lower...upper {
                selectedIDs.insert(orderedIDs[idx])
            }
            return
        }

        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
        anchorID = id
    }

    mutating func toggleSelectAll(visibleIDs: [String]) {
        guard !visibleIDs.isEmpty else { return }
        if allSelected(in: visibleIDs) {
            for id in visibleIDs {
                selectedIDs.remove(id)
            }
        } else {
            for id in visibleIDs {
                selectedIDs.insert(id)
            }
        }
    }

    mutating func invertSelection(visibleIDs: [String]) {
        for id in visibleIDs {
            if selectedIDs.contains(id) {
                selectedIDs.remove(id)
            } else {
                selectedIDs.insert(id)
            }
        }
    }

    mutating func toggleGroup(groupIDs: [String]) {
        guard !groupIDs.isEmpty else { return }
        if groupIDs.allSatisfy({ selectedIDs.contains($0) }) {
            for id in groupIDs {
                selectedIDs.remove(id)
            }
        } else {
            for id in groupIDs {
                selectedIDs.insert(id)
            }
        }
    }

    mutating func prune(keeping validIDs: Set<String>) {
        selectedIDs.formIntersection(validIDs)
        if let anchorID, !validIDs.contains(anchorID) {
            self.anchorID = nil
        }
    }

    func selectedCount(in visibleIDs: [String]) -> Int {
        visibleIDs.reduce(into: 0) { count, id in
            if selectedIDs.contains(id) { count += 1 }
        }
    }

    func allSelected(in visibleIDs: [String]) -> Bool {
        !visibleIDs.isEmpty && visibleIDs.allSatisfy { selectedIDs.contains($0) }
    }
}

/// Ordered priority list of batch actions exposed in the Agent History
/// selection bar (inline when space permits, overflowing into `"..."`).
enum AgentHistoryBatchAction: String, CaseIterable, Identifiable, Equatable, Sendable {
    case delete
    case exportMarkdown
    case copySessionIDs
    case revealInFinder
    case invertSelection
    case copyTranscriptPaths
    case resumeInTerminals

    var id: String { rawValue }

    var isDestructive: Bool {
        self == .delete
    }

    var systemImage: String {
        switch self {
        case .delete: return "trash"
        case .exportMarkdown: return "square.and.arrow.up"
        case .copySessionIDs: return "doc.on.doc"
        case .revealInFinder: return "folder"
        case .invertSelection: return "arrow.triangle.2.circlepath"
        case .copyTranscriptPaths: return "link"
        case .resumeInTerminals: return "terminal"
        }
    }

    var shortTitle: String {
        switch self {
        case .delete: return String(localized: "Delete")
        case .exportMarkdown: return String(localized: "Export")
        case .copySessionIDs: return String(localized: "Copy IDs")
        case .revealInFinder: return String(localized: "Reveal")
        case .invertSelection: return String(localized: "Invert")
        case .copyTranscriptPaths: return String(localized: "Copy Paths")
        case .resumeInTerminals: return String(localized: "Resume")
        }
    }

    var menuTitle: String {
        switch self {
        case .delete: return String(localized: "Delete Selected")
        case .exportMarkdown: return String(localized: "Export as Markdown…")
        case .copySessionIDs: return String(localized: "Copy Session IDs")
        case .revealInFinder: return String(localized: "Reveal in Finder")
        case .invertSelection: return String(localized: "Invert Selection")
        case .copyTranscriptPaths: return String(localized: "Copy Transcript Paths")
        case .resumeInTerminals: return String(localized: "Resume in Terminals")
        }
    }

    func estimatedInlineWidth(compactIconOnly: Bool) -> CGFloat {
        if compactIconOnly && self == .delete {
            return 28
        }
        switch self {
        case .delete: return 66
        case .exportMarkdown: return 68
        case .copySessionIDs: return 78
        case .revealInFinder: return 72
        case .invertSelection: return 66
        case .copyTranscriptPaths: return 92
        case .resumeInTerminals: return 76
        }
    }
}

/// Computes which batch actions fit inline in the top action bar and which
/// overflow into the `"..."` More menu based on the live measured bar width.
struct AgentHistoryBatchBarLayout: Equatable, Sendable {
    let showsSelectAllTitle: Bool
    let usesCompactIconButtons: Bool
    let inlineActions: [AgentHistoryBatchAction]
    let overflowActions: [AgentHistoryBatchAction]

    static func resolve(
        availableWidth: CGFloat,
        actions: [AgentHistoryBatchAction] = AgentHistoryBatchAction.allCases
    ) -> AgentHistoryBatchBarLayout {
        let width = max(0, availableWidth)
        let showsSelectAllTitle = width >= 220
        let usesCompactIconButtons = width < 238

        let selectAllChromeWidth: CGFloat = showsSelectAllTitle ? 104 : 52
        let doneChromeWidth: CGFloat = 28
        let moreChromeWidth: CGFloat = 30
        let horizontalBuffer: CGFloat = 16
        let itemGap: CGFloat = 4

        let baseFixed = selectAllChromeWidth + doneChromeWidth + horizontalBuffer

        var inline: [AgentHistoryBatchAction] = []
        var overflow: [AgentHistoryBatchAction] = []
        var usedActionWidth: CGFloat = 0

        for (index, action) in actions.enumerated() {
            if !overflow.isEmpty {
                overflow.append(action)
                continue
            }
            let actionWidth = action.estimatedInlineWidth(compactIconOnly: usesCompactIconButtons)
            let gap = inline.isEmpty ? 0 : itemGap
            let hasRemainingAfter = index < actions.count - 1
            let reservedMore = hasRemainingAfter ? moreChromeWidth : 0

            if baseFixed + usedActionWidth + gap + actionWidth + reservedMore <= width {
                inline.append(action)
                usedActionWidth += gap + actionWidth
            } else {
                overflow.append(action)
            }
        }

        return AgentHistoryBatchBarLayout(
            showsSelectAllTitle: showsSelectAllTitle,
            usesCompactIconButtons: usesCompactIconButtons,
            inlineActions: inline,
            overflowActions: overflow
        )
    }
}

enum AgentHistoryBatchOperations {
    static let maxBatchResumeCount = 5
    static let deletedSessionIDsUserInfoKey = "deletedSessionIDs"

    /// Returns true when a session can be deleted from Adeck's local history
    /// (standalone file deletion and/or local + AdeckDaemon tombstone).
    static func canDeleteSession(_ record: AgentSessionRecord) -> Bool {
        !record.isRemote
            && !record.isSyntheticSessionID
            && !record.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Pure path-string extraction for SwiftUI view/contextMenu evaluation so
    /// row rendering never runs synchronous `fileExists`/`stat` calls on the
    /// main thread. Actual existence is verified on click via `resolvedFileURL`.
    static func candidateFilePath(for transcriptPath: String) -> String? {
        let trimmed = transcriptPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let filePath = trimmed.split(separator: "#", maxSplits: 1).first.map(String.init) ?? trimmed
        return filePath.isEmpty ? nil : filePath
    }

    /// Pure check for whether a transcript path represents a standalone
    /// deletable file/directory (excluding synthetic `#`-fragment paths such
    /// as OpenCode's shared SQLite database).
    static func hasDeletableTranscriptPath(_ transcriptPath: String) -> Bool {
        let trimmed = transcriptPath.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.contains("#")
    }

    /// Resolve a real filesystem URL for a record's transcriptPath, stripping
    /// synthetic row fragments (such as OpenCode's `<dbPath>#<sessionId>`) for
    /// read-only actions like Reveal in Finder.
    static func resolvedFileURL(for transcriptPath: String) -> URL? {
        guard let filePath = candidateFilePath(for: transcriptPath),
              FileManager.default.fileExists(atPath: filePath) else { return nil }
        return URL(fileURLWithPath: filePath)
    }

    static func fileURLs(for records: [AgentSessionRecord]) -> [URL] {
        var seen = Set<String>()
        var urls: [URL] = []
        for record in records {
            guard let url = resolvedFileURL(for: record.transcriptPath),
                  seen.insert(url.path).inserted else { continue }
            urls.append(url)
        }
        return urls
    }

    /// Only delete standalone per-session transcript files/directories.
    /// Explicitly exclude synthetic `#`-fragment paths (e.g. OpenCode's shared
    /// SQLite database) so batch delete never removes a shared database file.
    static func deletablePaths(for records: [AgentSessionRecord]) -> [String] {
        records.compactMap { record in
            let path = record.transcriptPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty, !path.contains("#") else { return nil }
            return path
        }
    }

    @MainActor
    static func deleteTranscripts(for records: [AgentSessionRecord]) -> Set<String> {
        var deletedIDs = Set<String>()
        var deletedCatalogKeys: [(sourceID: String, sessionID: String)] = []
        var deletedPaths: [String] = []
        var adeckDaemonDeleteItems: [(agent: String, sessionID: String, transcriptPath: String)] = []
        let fm = FileManager.default
        for record in records {
            guard !record.isRemote else { continue }
            let path = record.transcriptPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if !path.isEmpty, !path.contains("#") {
                var removedOrMissing = !fm.fileExists(atPath: path)
                if !removedOrMissing, (try? fm.removeItem(atPath: path)) != nil {
                    removedOrMissing = true
                }
                guard removedOrMissing else { continue }
                // Antigravity stores sibling `transcript.jsonl` and `transcript_full.jsonl`
                // logs; remove both regardless of which one is referenced.
                let companionName: String? = switch (path as NSString).lastPathComponent {
                case "transcript.jsonl": "transcript_full.jsonl"
                case "transcript_full.jsonl": "transcript.jsonl"
                default: nil
                }
                if let companionName {
                    let companionPath = ((path as NSString).deletingLastPathComponent as NSString)
                        .appendingPathComponent(companionName)
                    if fm.fileExists(atPath: companionPath) {
                        try? fm.removeItem(atPath: companionPath)
                    }
                    deletedPaths.append(companionPath)
                }
                deletedPaths.append(path)
            }
            // Also tombstone summary-only or shared-SQLite sessions (e.g.
            // Antigravity rows backed by `conversation_summaries.db` or
            // OpenCode rows backed by `opencode.db#<id>`) without touching
            // external CLI databases.
            deletedIDs.insert(record.id)
            deletedCatalogKeys.append((sourceID: record.source.id, sessionID: record.id))
            adeckDaemonDeleteItems.append((
                agent: record.source.id,
                sessionID: record.id,
                transcriptPath: path
            ))
        }
        if !deletedIDs.isEmpty {
            AdeckIndexDatabase.shared.deleteCatalogSessions(
                deletedCatalogKeys,
                transcriptPaths: deletedPaths
            )
            AgentHistoryDirectorySnapshotCache.shared.removeSessionsAcrossAllDirectories(ids: deletedIDs)
            AgentSessionScanner.invalidateScanCache()
            AdeckDaemonAgentClient.deleteSessions(adeckDaemonDeleteItems)
            NotificationCenter.default.post(
                name: .agentTranscriptStoreDidChange,
                object: nil,
                userInfo: [deletedSessionIDsUserInfoKey: deletedIDs]
            )
        }
        return deletedIDs
    }

    @MainActor
    @discardableResult
    static func copySessionIDs(for records: [AgentSessionRecord]) -> Int {
        let ids = records.map(\.id).filter { !$0.isEmpty }
        guard !ids.isEmpty else { return 0 }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(ids.joined(separator: "\n"), forType: .string)
        return ids.count
    }

    @MainActor
    @discardableResult
    static func copyTranscriptPaths(for records: [AgentSessionRecord]) -> Int {
        let paths = fileURLs(for: records).map(\.path)
        guard !paths.isEmpty else { return 0 }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(paths.joined(separator: "\n"), forType: .string)
        return paths.count
    }

    @MainActor
    @discardableResult
    static func revealInFinder(for records: [AgentSessionRecord]) -> Int {
        let urls = fileURLs(for: records)
        guard !urls.isEmpty else { return 0 }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
        return urls.count
    }

    @MainActor
    static func resumableItems(
        _ items: [(record: AgentSessionRecord, workingDirectory: String?)],
        excludingActive: Bool = true,
        isActive: (AgentSessionRecord) -> Bool = AgentSessionActions.isActiveSession
    ) -> [(record: AgentSessionRecord, workingDirectory: String?)] {
        items.filter { item in
            guard !item.record.isSyntheticSessionID else { return false }
            if excludingActive && isActive(item.record) { return false }
            guard !item.record.isRemote || item.record.remoteEndpoint != nil else { return false }
            return AgentResumeCommand.command(
                agentID: item.record.source.id,
                sessionID: item.record.id
            ) != nil
        }
    }

    @MainActor
    @discardableResult
    static func resumeSessions(
        _ items: [(record: AgentSessionRecord, workingDirectory: String?)],
        target: AgentSessionLaunchTarget = .newTerminal,
        anchorWindow: NSWindow? = nil
    ) -> Int {
        let resolvedTarget: AgentSessionLaunchTarget = (target == .visual) ? .visual : .newTerminal
        let targets = Array(resumableItems(items, excludingActive: true).prefix(maxBatchResumeCount))
        for item in targets {
            AgentSessionActions.resumeSession(
                item.record,
                workingDirectory: item.workingDirectory,
                target: resolvedTarget,
                anchorWindow: anchorWindow
            )
        }
        return targets.count
    }

    static func suggestedExportFilename(
        for records: [AgentSessionRecord],
        exportedAt: Date = Date()
    ) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "yyyy-MM-dd"
        let datePart = dateFormatter.string(from: exportedAt)

        guard records.count == 1, let single = records.first else {
            return "agent-sessions-\(datePart).md"
        }
        let rawBase = single.title.isEmpty ? single.shortID : single.title
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.controlCharacters).union(.newlines)
        let cleanedScalars = rawBase.unicodeScalars.map { invalid.contains($0) ? " " : String($0) }.joined()
        let collapsed = cleanedScalars
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let truncated = String(collapsed.prefix(60)).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let base = truncated.isEmpty ? single.shortID : truncated
        return "\(base)-\(datePart).md"
    }

    static func formatMarkdown(
        for records: [AgentSessionRecord],
        conversations: [String: [ConversationMessage]],
        exportedAt: Date = Date()
    ) -> String {
        let timestampFormatter = ISO8601DateFormatter()
        timestampFormatter.formatOptions = [.withInternetDateTime]

        var lines: [String] = []

        if records.count == 1, let record = records.first {
            let heading = record.title.isEmpty ? record.shortID : record.title
            lines.append("# \(heading)")
            lines.append("")
            lines.append("- Agent: \(record.source.displayName)")
            lines.append("- Session ID: `\(record.id)`")
            lines.append("- Last Updated: \(timestampFormatter.string(from: record.lastModified))")
            lines.append("- Exported: \(timestampFormatter.string(from: exportedAt))")
            lines.append("")
            lines.append("---")
            lines.append("")

            let messages = conversations[record.id] ?? []
            for message in messages {
                let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                lines.append(message.isUser ? "### User" : "### Assistant")
                lines.append("")
                lines.append(text)
                lines.append("")
            }
            return lines.joined(separator: "\n")
        }

        lines.append("# Agent Sessions Export")
        lines.append("")
        lines.append("- Exported: \(timestampFormatter.string(from: exportedAt))")
        lines.append("- Sessions: \(records.count)")
        lines.append("")

        for (index, record) in records.enumerated() {
            let heading = record.title.isEmpty ? record.shortID : record.title
            lines.append("---")
            lines.append("")
            lines.append("## \(index + 1). \(heading)")
            lines.append("")
            lines.append("- Agent: \(record.source.displayName)")
            lines.append("- Session ID: `\(record.id)`")
            lines.append("- Last Updated: \(timestampFormatter.string(from: record.lastModified))")
            lines.append("")

            let messages = conversations[record.id] ?? []
            for message in messages {
                let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                lines.append(message.isUser ? "### User" : "### Assistant")
                lines.append("")
                lines.append(text)
                lines.append("")
            }
        }

        return lines.joined(separator: "\n")
    }

    @MainActor
    static func exportMarkdown(
        for records: [AgentSessionRecord],
        completion: @escaping @MainActor (Bool) -> Void
    ) {
        guard !records.isEmpty else {
            completion(false)
            return
        }

        let panel = NSSavePanel()
        panel.title = records.count == 1
            ? String(localized: "Export Agent Session")
            : String(
                format: String(localized: "Export %lld Agent Sessions"),
                Int64(records.count)
            )
        panel.nameFieldStringValue = suggestedExportFilename(for: records)
        if let mdType = UTType(filenameExtension: "md") {
            panel.allowedContentTypes = [mdType, .plainText]
        } else {
            panel.allowedContentTypes = [.plainText]
        }
        panel.canCreateDirectories = true

        let finishWithURL: (URL?) -> Void = { url in
            guard let url else {
                completion(false)
                return
            }
            Task.detached(priority: .userInitiated) {
                var conversations: [String: [ConversationMessage]] = [:]
                for record in records {
                    conversations[record.id] = AgentSessionScanner.conversation(for: record)
                }
                let markdown = Self.formatMarkdown(for: records, conversations: conversations)
                let ok = (try? Data(markdown.utf8).write(to: url, options: .atomic)) != nil
                await MainActor.run {
                    completion(ok)
                }
            }
        }

        if let hostWindow = NSApp.keyWindow {
            panel.beginSheetModal(for: hostWindow) { response in
                finishWithURL(response == .OK ? panel.url : nil)
            }
        } else {
            let response = panel.runModal()
            finishWithURL(response == .OK ? panel.url : nil)
        }
    }
}

/// Top selection toolbar that replaces the search bar during multi-select.
/// Dynamically promotes high-priority actions inline when width allows and
/// moves remaining actions into the `"..."` More menu without clipping.
struct AgentHistorySelectionActionBar: View {
    let selectedCount: Int
    let totalCount: Int
    let allSelected: Bool
    var feedbackText: String? = nil
    var barHeight: CGFloat = 28
    let isActionEnabled: (AgentHistoryBatchAction) -> Bool
    let onToggleSelectAll: () -> Void
    let onAction: (AgentHistoryBatchAction) -> Void
    var onResumeAction: ((AgentSessionLaunchTarget) -> Void)? = nil
    let onExit: () -> Void

    @State private var measuredWidth: CGFloat = 264

    private var layout: AgentHistoryBatchBarLayout {
        AgentHistoryBatchBarLayout.resolve(availableWidth: measuredWidth)
    }

    var body: some View {
        HStack(spacing: 4) {
            selectAllButton

            countBadge

            if let feedbackText, !feedbackText.isEmpty, measuredWidth >= 300 {
                Text(feedbackText)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(AdeckHighlight.foreground)
                    .lineLimit(1)
                    .transition(.opacity)
            }

            Spacer(minLength: 4)

            ForEach(layout.inlineActions) { action in
                inlineActionButton(action)
            }

            if !layout.overflowActions.isEmpty {
                overflowMenuButton
            }

            Button(action: onExit) {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Exit Selection"))
            .accessibilityLabel(String(localized: "Exit Selection"))
        }
        .padding(.horizontal, 7)
        .frame(height: barHeight)
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        updateMeasuredWidth(proxy.size.width)
                    }
                    .onChange(of: proxy.size.width) { _, newWidth in
                        updateMeasuredWidth(newWidth)
                    }
            }
        )
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.055))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(AdeckHighlight.accent.opacity(0.28), lineWidth: 1)
        )
    }

    private func updateMeasuredWidth(_ width: CGFloat) {
        guard width > 0, abs(width - measuredWidth) > 1 else { return }
        measuredWidth = width
    }

    private var selectAllButton: some View {
        let iconName: String = allSelected
            ? "checkmark.circle.fill"
            : (selectedCount > 0 ? "minus.circle.fill" : "circle")
        let labelText = allSelected
            ? String(localized: "Deselect All")
            : String(localized: "Select All")

        return Button(action: onToggleSelectAll) {
            HStack(spacing: 4) {
                Image(systemName: iconName)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(
                        (allSelected || selectedCount > 0) ? AdeckHighlight.foreground : Color.secondary
                    )
                if layout.showsSelectAllTitle {
                    Text(String(localized: "Select All"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 4)
            .frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(totalCount == 0)
        .help(labelText)
        .accessibilityLabel(labelText)
    }

    private var countBadge: some View {
        Text(verbatim: "\(selectedCount)")
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(selectedCount > 0 ? AdeckHighlight.foreground : Color.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                Capsule().fill(
                    selectedCount > 0
                        ? AdeckHighlight.accent.opacity(0.14)
                        : Color.primary.opacity(0.06)
                )
            )
            .help(String(format: String(localized: "%lld selected"), Int64(selectedCount)))
    }

    @ViewBuilder
    private func inlineActionButton(_ action: AgentHistoryBatchAction) -> some View {
        let enabled = isActionEnabled(action)
        let compactIconOnly = layout.usesCompactIconButtons && action == .delete

        if action == .resumeInTerminals {
            Menu {
                Button {
                    if let onResumeAction {
                        onResumeAction(.newTerminal)
                    } else {
                        onAction(.resumeInTerminals)
                    }
                } label: {
                    Label(String(localized: "Resume in Terminals"), systemImage: "terminal")
                }
                Button {
                    onResumeAction?(.visual)
                } label: {
                    Label(String(localized: "Visual Resume"), systemImage: "sparkles")
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: action.systemImage)
                        .font(.system(size: 10.5, weight: .medium))
                    Text(action.shortTitle)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(!enabled ? Color.secondary.opacity(0.45) : Color.primary)
                .padding(.horizontal, 7)
                .frame(height: 21)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(!enabled ? Color.clear : Color.primary.opacity(0.065))
                )
                .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!enabled)
            .help(String(localized: "Resume"))
            .accessibilityLabel(String(localized: "Resume"))
        } else {
            Button {
                onAction(action)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: action.systemImage)
                        .font(.system(size: 10.5, weight: .medium))
                    if !compactIconOnly {
                        Text(action.shortTitle)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(
                    !enabled
                        ? Color.secondary.opacity(0.45)
                        : (action.isDestructive ? Color.red : Color.primary)
                )
                .padding(.horizontal, compactIconOnly ? 5 : 7)
                .frame(height: 21)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(
                            !enabled
                                ? Color.clear
                                : (action.isDestructive
                                    ? Color.red.opacity(0.12)
                                    : Color.primary.opacity(0.065))
                        )
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .help(action.menuTitle)
            .accessibilityLabel(action.menuTitle)
        }
    }

    private var overflowMenuButton: some View {
        Menu {
            ForEach(layout.overflowActions) { action in
                if action.isDestructive {
                    Divider()
                    Button(role: .destructive) {
                        onAction(action)
                    } label: {
                        Label(action.menuTitle, systemImage: action.systemImage)
                    }
                    .disabled(!isActionEnabled(action))
                } else if action == .resumeInTerminals {
                    Menu {
                        Button {
                            if let onResumeAction {
                                onResumeAction(.newTerminal)
                            } else {
                                onAction(.resumeInTerminals)
                            }
                        } label: {
                            Label(String(localized: "Resume in Terminals"), systemImage: "terminal")
                        }
                        Button {
                            onResumeAction?(.visual)
                        } label: {
                            Label(String(localized: "Visual Resume"), systemImage: "sparkles")
                        }
                    } label: {
                        Label(String(localized: "Resume"), systemImage: "arrow.counterclockwise")
                    }
                    .disabled(!isActionEnabled(action))
                } else {
                    Button {
                        onAction(action)
                    } label: {
                        Label(action.menuTitle, systemImage: action.systemImage)
                    }
                    .disabled(!isActionEnabled(action))
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(0.065))
                )
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "More Actions"))
        .accessibilityLabel(String(localized: "More Actions"))
    }
}

/// Pauses `AgentHistorySidebarModel` observers and background transcript scans
/// whenever the hosting tab/window is occluded, miniaturized, or hidden in an
/// inactive tab of a native `NSWindowTabGroup`. Without this gate, every
/// background tab stays subscribed to global agent notifications and launches
/// redundant concurrent disk scans.
struct AgentHistoryVisibilityObserver: NSViewRepresentable {
    let model: AgentHistorySidebarModel
    let historyExpanded: Bool
    let filterEmptySessions: Bool
    let onVisibilityChange: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.configure(
            model: model,
            historyExpanded: historyExpanded,
            filterEmptySessions: filterEmptySessions,
            onVisibilityChange: onVisibilityChange
        )
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.configure(
            model: model,
            historyExpanded: historyExpanded,
            filterEmptySessions: filterEmptySessions,
            onVisibilityChange: onVisibilityChange
        )
    }

    static func dismantleNSView(_ nsView: ObserverView, coordinator: ()) {
        nsView.tearDown()
    }

    final class ObserverView: NSView {
        private weak var model: AgentHistorySidebarModel?
        private weak var observedWindow: NSWindow?
        private var windowObservers: [NSObjectProtocol] = []
        private var pendingWindowVisibilityUpdate: DispatchWorkItem?
        private var historyExpanded = false
        private var filterEmptySessions = AgentHistorySettings.filterEmptySessionsDefault
        private var onVisibilityChange: ((Bool) -> Void)?
        private var activeSummaryOwnerID: String?
        private var activeScanOwnerID: String?
        private var hasConfiguredOnce = false

        deinit {
            removeWindowObservers()
            if let model, activeSummaryOwnerID != nil || activeScanOwnerID != nil {
                let scanOwnerID = activeScanOwnerID
                let summaryOwnerID = activeSummaryOwnerID
                Task { @MainActor [weak model] in
                    if let scanOwnerID {
                        model?.stopScanning(owner: scanOwnerID)
                    }
                    if let summaryOwnerID {
                        model?.stopSummaryUpdates(owner: summaryOwnerID)
                    }
                }
            }
        }

        func configure(
            model nextModel: AgentHistorySidebarModel,
            historyExpanded: Bool,
            filterEmptySessions: Bool,
            onVisibilityChange: @escaping (Bool) -> Void
        ) {
            let modelChanged = model !== nextModel
            let stateChanged = !hasConfiguredOnce
                || modelChanged
                || self.historyExpanded != historyExpanded
                || self.filterEmptySessions != filterEmptySessions
            if modelChanged {
                detachModelAsynchronously()
                model = nextModel
            }
            self.historyExpanded = historyExpanded
            self.filterEmptySessions = filterEmptySessions
            self.onVisibilityChange = onVisibilityChange
            hasConfiguredOnce = true
            guard stateChanged else { return }
            // Defer model start/stop out of SwiftUI's makeNSView/updateNSView
            // graph pass so @Published mutations never re-enter GraphHost.
            scheduleVisibilityUpdate()
        }

        func tearDown() {
            pendingWindowVisibilityUpdate?.cancel()
            pendingWindowVisibilityUpdate = nil
            removeWindowObservers()
            // Never mutate @Published properties on the model synchronously inside
            // dismantleNSView: NSHostingView.deinit runs dismantleNSView while
            // GraphHost.invalidate() holds exclusive access to the graph, so any
            // synchronous objectWillChange.send() aborts with a Swift exclusivity
            // violation in GraphHost.asyncTransaction.
            detachModelAsynchronously()
            model = nil
            onVisibilityChange = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            rebindWindowObservers()
            // Coalesce across synchronous reparenting so switching tabs in a
            // shared TabGroupChromeCoordinator does not tear down and restart
            // watchers/scans on the transient nil window.
            scheduleVisibilityUpdate()
        }

        override func viewDidHide() {
            super.viewDidHide()
            scheduleVisibilityUpdate()
        }

        override func viewDidUnhide() {
            super.viewDidUnhide()
            scheduleVisibilityUpdate()
        }

        private func scheduleVisibilityUpdate() {
            pendingWindowVisibilityUpdate?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingWindowVisibilityUpdate = nil
                self.updateVisibility()
            }
            pendingWindowVisibilityUpdate = work
            DispatchQueue.main.async(execute: work)
        }

        private func detachModelAsynchronously() {
            let modelToStop = model
            let scanOwnerID = activeScanOwnerID
            let summaryOwnerID = activeSummaryOwnerID
            activeScanOwnerID = nil
            activeSummaryOwnerID = nil
            guard let modelToStop, scanOwnerID != nil || summaryOwnerID != nil else { return }
            DispatchQueue.main.async { [weak modelToStop] in
                if let scanOwnerID {
                    modelToStop?.stopScanning(owner: scanOwnerID)
                }
                if let summaryOwnerID {
                    modelToStop?.stopSummaryUpdates(owner: summaryOwnerID)
                }
            }
        }

        private func stopModelIfActive() {
            if let scanOwnerID = activeScanOwnerID {
                activeScanOwnerID = nil
                model?.stopScanning(owner: scanOwnerID)
            }
            if let summaryOwnerID = activeSummaryOwnerID {
                activeSummaryOwnerID = nil
                model?.stopSummaryUpdates(owner: summaryOwnerID)
            }
        }

        private func updateVisibility() {
            let visible: Bool
            if let window {
                let isActiveChromeWindow = TabGroupChromeCoordinatorRegistry.shared
                    .existingCoordinator(for: window)?.activeWindow === window
                visible = (window.occlusionState.contains(.visible) || isActiveChromeWindow)
                    && !window.isMiniaturized
                    && !isHiddenOrHasHiddenAncestor
            } else {
                visible = false
            }

            let wasVisible = activeSummaryOwnerID != nil
            if visible {
                if activeSummaryOwnerID == nil {
                    let ownerID = "agentHistorySummary:\(UUID().uuidString)"
                    activeSummaryOwnerID = ownerID
                    model?.setFilterEmptySessions(filterEmptySessions)
                    model?.startSummaryUpdates(owner: ownerID)
                }
                if historyExpanded, activeScanOwnerID == nil {
                    let ownerID = "agentHistoryScan:\(UUID().uuidString)"
                    activeScanOwnerID = ownerID
                    model?.setFilterEmptySessions(filterEmptySessions)
                    model?.startScanning(owner: ownerID)
                } else if !historyExpanded, let scanOwnerID = activeScanOwnerID {
                    activeScanOwnerID = nil
                    model?.stopScanning(owner: scanOwnerID)
                }
            } else {
                stopModelIfActive()
            }

            if visible != wasVisible {
                let callback = onVisibilityChange
                DispatchQueue.main.async {
                    callback?(visible)
                }
            }
        }

        private func rebindWindowObservers() {
            guard observedWindow !== window else { return }
            removeWindowObservers()
            observedWindow = window
            guard let window else { return }
            let names: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
            ]
            for name in names {
                windowObservers.append(
                    NotificationCenter.default.addObserver(
                        forName: name,
                        object: window,
                        queue: .main
                    ) { [weak self] _ in
                        self?.scheduleVisibilityUpdate()
                    }
                )
            }
        }

        private func removeWindowObservers() {
            for observer in windowObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            windowObservers.removeAll()
            observedWindow = nil
        }
    }
}

/// Interactive card for a single configured Sub Project in the Agent sidebar,
/// exposing hover quick actions (Open Terminal in New Tab / Remove) alongside
/// the full right-click project context menu.
private struct AgentSidebarSubProjectRow: View {
    let project: WorkspaceProject
    let workspaceRootURL: URL?
    let allWorkspaceProjects: [WorkspaceProject]
    let anchorWindow: NSWindow?
    let onChanged: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: project.exists ? "folder" : "exclamationmark.triangle")
                    .font(.system(size: 10.5))
                    .foregroundStyle(project.exists ? Color.secondary : Color.orange)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 1.5) {
                    HStack(spacing: 5) {
                        Text(project.name)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if !project.exists {
                            Text("Missing")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(Capsule().fill(Color.orange.opacity(0.14)))
                        }
                        Spacer(minLength: 0)
                    }
                    // Avoid `.textSelection(.enabled)` here: on macOS SwiftUI attaches
                    // an AppKit text view that intercepts right-click with the default
                    // editing menu instead of the row's project `.contextMenu`.
                    // Match left-rail Tab path rules: compact trailing components with
                    // single-line tail ellipsis (`...`) so cards never wrap onto two lines.
                    Text(TerminalWindowTitleFormatter.shortenedPath(project.displayPath))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(project.displayPath)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if isHovered {
                HStack(spacing: 2) {
                    if project.exists {
                        SubProjectQuickActionButton(
                            systemImage: "terminal",
                            fontSize: 11,
                            helpText: String(localized: "Open Terminal in New Tab"),
                            hoverForeground: AdeckHighlight.foreground,
                            hoverBackground: AdeckHighlight.softFill
                        ) {
                            WorkspaceProjectActions.openDirectory(
                                project.url,
                                action: .newTab,
                                anchorWindow: anchorWindow
                            )
                        }
                    }

                    if let rootURL = workspaceRootURL {
                        SubProjectQuickActionButton(
                            systemImage: "minus.circle",
                            fontSize: 10.5,
                            helpText: String(localized: "Remove Sub Project"),
                            hoverForeground: .red,
                            hoverBackground: Color.red.opacity(0.12)
                        ) {
                            WorkspaceSubProjectRemoveAlert.prompt(
                                WorkspaceSubProjectRemoveContext(
                                    project: project,
                                    workspaceRootURL: rootURL,
                                    onRemoved: onChanged
                                ),
                                anchorWindow: anchorWindow
                            )
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(isHovered ? 0.075 : 0.04))
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .help(project.path)
        .lazyAppKitContextMenu {
            WorkspaceProjectAppKitMenuBuilder.makeProjectMenu(
                target: WorkspaceProjectMenuTarget(
                    project: project,
                    gitContext: .init(additionalProjects: allWorkspaceProjects),
                    anchorWindow: anchorWindow,
                    subProjectRename: workspaceRootURL.map { rootURL in
                        WorkspaceSubProjectRenameContext(
                            project: project,
                            workspaceRootURL: rootURL,
                            onRenamed: onChanged
                        )
                    },
                    subProjectRemove: workspaceRootURL.map { rootURL in
                        WorkspaceSubProjectRemoveContext(
                            project: project,
                            workspaceRootURL: rootURL,
                            onRemoved: onChanged
                        )
                    }
                )
            )
        }
    }
}

private struct SubProjectQuickActionButton: View {
    let systemImage: String
    let fontSize: CGFloat
    let helpText: String
    let hoverForeground: Color
    let hoverBackground: Color
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: fontSize, weight: .medium))
                .foregroundStyle(isHovered ? hoverForeground : .secondary)
                .frame(width: 22, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isHovered ? hoverBackground : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
        .accessibilityLabel(helpText)
    }
}
