import AppKit
import AdeckHUD
import Combine
import SwiftUI

enum AgentSessionHistoryFilter {
    static let minimumPageSize = 30
    static let pageIncrement = 50

    static func records(
        from records: [AgentSessionHistoryRecord],
        agentID: String?,
        directoryPath: String?,
        matchingIDs: Set<String>?,
        excludingIDs: Set<String> = [],
        limit: Int
    ) -> [AgentSessionHistoryRecord] {
        let filtered = records.filter { item in
            !item.record.isRunning
                && !item.isBotExecutionRecord
                && !excludingIDs.contains(item.record.id)
                && (agentID == nil || item.record.source.id == agentID)
                && (directoryPath == nil || CwdMatch.matches(recorded: item.directoryPath, target: directoryPath!))
                && (matchingIDs == nil || matchingIDs?.contains(item.id) == true)
        }
        return Array(filtered.prefix(max(minimumPageSize, limit)))
    }

    static func initialLimit(for height: CGFloat) -> Int {
        max(minimumPageSize, Int(ceil(height / 62)))
    }
}

@MainActor
final class AgentSessionHistoryModel: ObservableObject {
    @Published private(set) var records: [AgentSessionHistoryRecord] = []
    @Published private(set) var isLoading = false
    @Published private(set) var didLoad = false
    @Published private(set) var matchingIDs: Set<String>?
    @Published private(set) var isSearching = false
    @Published private(set) var showsSearchSpinner = false
    @Published private(set) var searchError: String?

    @Published var scope: UnifiedSessionSearchScope = .all {
        didSet {
            guard scope != oldValue else { return }
            reconcileUnifiedSelection()
        }
    }
    @Published var searchOptions = AgentSessionSearchOptions() {
        didSet {
            guard searchOptions != oldValue else { return }
            scheduleSearch(preservingResults: true, isBackgroundRefresh: false, immediate: true)
        }
    }
    @Published private(set) var allUnifiedItems: [UnifiedSessionSearchItem] = []
    @Published private(set) var runningItems: [UnifiedSessionSearchItem] = []
    @Published private(set) var botItems: [UnifiedSessionSearchItem] = []
    @Published var selectedUnifiedID: String?

    @Published var selectedAgentID: String? {
        didSet {
            guard selectedAgentID != oldValue else { return }
            resetPage()
        }
    }
    @Published var selectedDirectoryPath: String? {
        didSet {
            guard selectedDirectoryPath != oldValue else { return }
            resetPage()
        }
    }
    @Published var searchQuery = "" {
        didSet {
            guard searchQuery != oldValue else { return }
            scheduleSearch(preservingResults: true, isBackgroundRefresh: false)
        }
    }
    @Published private(set) var visibleLimit = AgentSessionHistoryFilter.minimumPageSize
    @Published var selection = AgentHistorySelectionState()
    @Published private(set) var liveSessionIDs: Set<String> = []

    private var loadTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var searchSpinnerTask: Task<Void, Never>?
    private var searchGeneration = 0
    private var customTitleObserver: NSObjectProtocol?
    private var sessionStateObserver: NSObjectProtocol?
    private var hooksStateObserver: NSObjectProtocol?
    private var botSessionsCancellable: AnyCancellable?

    init() {
        customTitleObserver = NotificationCenter.default.addObserver(
            forName: AgentSessionCustomTitleStore.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.applyCustomTitles()
            }
        }
        sessionStateObserver = NotificationCenter.default.addObserver(
            forName: .agentSessionStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshLiveSnapshots()
            }
        }
        hooksStateObserver = NotificationCenter.default.addObserver(
            forName: AgentHooksSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshLiveSnapshots()
                self.load()
            }
        }
        botSessionsCancellable = AdeckDaemonStore.shared.$sessions
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshBotSnapshots()
            }
    }

    var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasActiveQuery: Bool {
        !trimmedSearchQuery.isEmpty
    }

    var activeSearchPattern: AgentSessionSearchPattern? {
        guard hasActiveQuery else { return nil }
        return try? AgentSessionSearchPattern(query: trimmedSearchQuery, options: searchOptions)
    }

    var agentOptions: [AgentSource] {
        var seen = Set<String>()
        var sources: [AgentSource] = []
        for item in runningItems {
            if let rec = item.agentRecord, seen.insert(rec.source.id).inserted {
                sources.append(rec.source)
            }
        }
        for item in records {
            if seen.insert(item.record.source.id).inserted {
                sources.append(item.record.source)
            }
        }
        return sources.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    var directoryOptions: [String] {
        var seen = Set<String>()
        var dirs: [String] = []
        for item in runningItems where !item.directoryPath.isEmpty {
            if seen.insert(item.directoryPath).inserted {
                dirs.append(item.directoryPath)
            }
        }
        for item in records where !item.directoryPath.isEmpty {
            if seen.insert(item.directoryPath).inserted {
                dirs.append(item.directoryPath)
            }
        }
        return dirs
    }

    var bucketCounts: (total: Int, running: Int, bot: Int, history: Int) {
        var running = 0
        var bot = 0
        var history = 0
        for item in allUnifiedItems {
            switch item.bucket {
            case .running: running += 1
            case .bot: bot += 1
            case .history: history += 1
            }
        }
        return (running + bot + history, running, bot, history)
    }

    var displayedUnifiedItems: [UnifiedSessionSearchItem] {
        switch scope {
        case .all:
            return allUnifiedItems
        case .running:
            return allUnifiedItems.filter { $0.bucket == .running }
        case .bot:
            return allUnifiedItems.filter { $0.bucket == .bot }
        case .history:
            return allUnifiedItems.filter { $0.bucket == .history }
        }
    }

    var groupedUnifiedSections: [(bucket: UnifiedSessionBucket, items: [UnifiedSessionSearchItem])] {
        let items = displayedUnifiedItems
        var running: [UnifiedSessionSearchItem] = []
        var bots: [UnifiedSessionSearchItem] = []
        var history: [UnifiedSessionSearchItem] = []
        for item in items {
            switch item.bucket {
            case .running: running.append(item)
            case .bot: bots.append(item)
            case .history: history.append(item)
            }
        }
        var sections: [(UnifiedSessionBucket, [UnifiedSessionSearchItem])] = []
        if !running.isEmpty { sections.append((.running, running)) }
        if !bots.isEmpty { sections.append((.bot, bots)) }
        if !history.isEmpty {
            sections.append((.history, Array(history.prefix(max(visibleLimit, AgentSessionHistoryFilter.minimumPageSize)))))
        }
        return sections
    }

    var hasMoreUnifiedHistory: Bool {
        let historyTotal = displayedUnifiedItems.reduce(0) { $0 + ($1.bucket == .history ? 1 : 0) }
        return historyTotal > max(visibleLimit, AgentSessionHistoryFilter.minimumPageSize)
    }

    var selectedUnifiedItem: UnifiedSessionSearchItem? {
        let displayed = displayedUnifiedItems
        if let id = selectedUnifiedID, let found = displayed.first(where: { $0.id == id }) {
            return found
        }
        return displayed.first
    }

    var filteredCount: Int {
        displayedUnifiedItems.count
    }

    var visibleRecords: [AgentSessionHistoryRecord] {
        filteredRecords(limit: visibleLimit)
    }

    var allFilteredRecords: [AgentSessionHistoryRecord] {
        filteredRecords(limit: .max)
    }

    var filteredRecordIDs: [String] {
        allFilteredRecords.map(\.id)
    }

    var selectedHistoryRecords: [AgentSessionHistoryRecord] {
        allFilteredRecords.filter { selection.selectedIDs.contains($0.id) }
    }

    var hasMore: Bool {
        visibleRecords.count < allFilteredRecords.count
    }

    func historyRecord(for item: UnifiedSessionSearchItem) -> AgentSessionHistoryRecord? {
        guard item.bucket == .history, let rec = item.agentRecord else { return nil }
        return records.first(where: { $0.record.id == rec.id && $0.record.source.id == rec.source.id })
            ?? AgentSessionHistoryRecord(record: rec, directoryPath: item.directoryPath)
    }

    func moveUnifiedSelection(_ delta: Int) {
        let flat = groupedUnifiedSections.flatMap(\.items)
        guard !flat.isEmpty else {
            selectedUnifiedID = nil
            return
        }
        guard let currentID = selectedUnifiedID,
              let idx = flat.firstIndex(where: { $0.id == currentID }) else {
            selectedUnifiedID = delta >= 0 ? flat.first?.id : flat.last?.id
            return
        }
        let next = min(max(idx + delta, 0), flat.count - 1)
        selectedUnifiedID = flat[next].id
    }

    func cycleScope(reverse: Bool = false) {
        scope = scope.next(reverse: reverse)
    }

    deinit {
        if let customTitleObserver {
            NotificationCenter.default.removeObserver(customTitleObserver)
        }
        if let sessionStateObserver {
            NotificationCenter.default.removeObserver(sessionStateObserver)
        }
        if let hooksStateObserver {
            NotificationCenter.default.removeObserver(hooksStateObserver)
        }
        botSessionsCancellable?.cancel()
        loadTask?.cancel()
        searchTask?.cancel()
        searchSpinnerTask?.cancel()
    }

    private func pruneSelectionIfNeeded(validIDs: Set<String>) {
        let needsPrune = selection.selectedIDs.contains(where: { !validIDs.contains($0) })
            || (selection.anchorID != nil && !validIDs.contains(selection.anchorID!))
        if needsPrune {
            selection.prune(keeping: validIDs)
        }
    }

    private func reconcileUnifiedSelection() {
        let displayed = displayedUnifiedItems
        if let currentID = selectedUnifiedID,
           displayed.contains(where: { $0.id == currentID }) {
            return
        }
        selectedUnifiedID = displayed.first?.id
    }

    private func refreshLiveSnapshots() {
        let collected = UnifiedSessionCollector.liveRunningAgentItems()
        let updatedIDs = collected.activeSessionIDs.union(AdeckHUDManager.shared.liveSessionIDs())
        let endedSessionIDs = liveSessionIDs.subtracting(updatedIDs)
        let changed = (runningItems != collected.items) || (liveSessionIDs != updatedIDs)
        runningItems = collected.items
        liveSessionIDs = updatedIDs
        if changed {
            pruneSelectionIfNeeded(validIDs: Set(allFilteredRecords.map(\.id)))
            scheduleSearch(preservingResults: true, isBackgroundRefresh: true)
        }
        if didLoad, !endedSessionIDs.isEmpty {
            load()
        }
    }

    private func refreshBotSnapshots() {
        let updatedBots = UnifiedSessionCollector.botSessionItems()
        guard botItems != updatedBots else { return }
        botItems = updatedBots
        scheduleSearch(preservingResults: true, isBackgroundRefresh: true)
    }

    func applyCustomTitles(store: AgentSessionCustomTitleStore = .shared) {
        let updated = records.map { item in
            AgentSessionHistoryRecord(
                record: store.applyingCustomTitle(to: item.record),
                directoryPath: item.directoryPath
            )
        }
        let collected = UnifiedSessionCollector.liveRunningAgentItems()
        var didChange = false
        if runningItems != collected.items {
            runningItems = collected.items
            didChange = true
        }
        if records != updated {
            records = updated
            didChange = true
        }
        if didChange {
            scheduleSearch(preservingResults: true, isBackgroundRefresh: true)
        }
    }

    func load() {
        AdeckDaemonStore.shared.preloadLocalSessionsIfNeeded()
        let collected = UnifiedSessionCollector.liveRunningAgentItems()
        runningItems = collected.items
        botItems = UnifiedSessionCollector.botSessionItems()
        let activeIDs = collected.activeSessionIDs.union(AdeckHUDManager.shared.liveSessionIDs())
        liveSessionIDs = activeIDs

        guard loadTask == nil else {
            scheduleSearch(preservingResults: true, isBackgroundRefresh: true)
            return
        }
        if !didLoad {
            let cached = AgentSessionScanner.cachedSessionHistory()
            if !cached.isEmpty {
                self.records = AgentSessionRunning.applyingLiveFlags(
                    cached.map(\.record)
                ).enumerated().compactMap { index, record in
                    guard !record.isRunning, !activeIDs.contains(record.id) else { return nil }
                    let item = AgentSessionHistoryRecord(
                        record: record,
                        directoryPath: cached[index].directoryPath
                    )
                    return item.isBotExecutionRecord ? nil : item
                }
                self.didLoad = true
            }
            scheduleSearch(preservingResults: true, isBackgroundRefresh: true, immediate: true)
        }
        isLoading = records.isEmpty && runningItems.isEmpty && botItems.isEmpty
        let worker = Task.detached(priority: .utility) {
            AgentSessionScanner.sessionHistory()
        }
        loadTask = Task { [weak self] in
            let scanned = await worker.value
            guard !Task.isCancelled, let self else { return }
            let latestLive = UnifiedSessionCollector.liveRunningAgentItems()
            self.runningItems = latestLive.items
            self.botItems = UnifiedSessionCollector.botSessionItems()
            let refreshedActiveIDs = latestLive.activeSessionIDs.union(AdeckHUDManager.shared.liveSessionIDs())
            if self.liveSessionIDs != refreshedActiveIDs {
                self.liveSessionIDs = refreshedActiveIDs
            }
            let resolved: [AgentSessionHistoryRecord] = AgentSessionRunning.applyingLiveFlags(
                scanned.map(\.record)
            ).enumerated().compactMap { index, record in
                guard !record.isRunning, !refreshedActiveIDs.contains(record.id) else { return nil }
                let item = AgentSessionHistoryRecord(
                    record: record,
                    directoryPath: scanned[index].directoryPath
                )
                return item.isBotExecutionRecord ? nil : item
            }
            if self.records != resolved || self.allUnifiedItems.isEmpty {
                self.records = resolved
                self.pruneSelectionIfNeeded(validIDs: Set(self.records.map(\.id)))
                self.scheduleSearch(preservingResults: true, isBackgroundRefresh: true, immediate: true)
            }
            if self.isLoading { self.isLoading = false }
            if !self.didLoad { self.didLoad = true }
            self.loadTask = nil
        }
    }

    func updateViewportHeight(_ height: CGFloat) {
        visibleLimit = max(visibleLimit, AgentSessionHistoryFilter.initialLimit(for: height))
    }

    func loadNextPageIfNeeded(current item: AgentSessionHistoryRecord) {
        guard hasMore, visibleRecords.last?.id == item.id else { return }
        visibleLimit += AgentSessionHistoryFilter.pageIncrement
    }

    func loadMoreUnifiedHistory() {
        visibleLimit += AgentSessionHistoryFilter.pageIncrement
    }

    func removeRecord(id: String) {
        records.removeAll { $0.id == id }
        matchingIDs?.remove(id)
        allUnifiedItems.removeAll { $0.id == "history:\(id)" }
        selection.prune(keeping: Set(records.map(\.id)))
        reconcileUnifiedSelection()
    }

    func removeRecords(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        records.removeAll { ids.contains($0.id) }
        matchingIDs?.subtract(ids)
        allUnifiedItems.removeAll { item in
            guard item.id.hasPrefix("history:") else { return false }
            return ids.contains(String(item.id.dropFirst("history:".count)))
        }
        selection.prune(keeping: Set(records.map(\.id)))
        reconcileUnifiedSelection()
    }

    func beginSelection(selecting id: String) {
        selection.beginSelection(selecting: id)
    }

    func toggleSelection(_ id: String, extendRange: Bool = false) {
        selection.toggle(id, orderedIDs: filteredRecordIDs, extendRange: extendRange)
    }

    func toggleSelectAll() {
        selection.toggleSelectAll(visibleIDs: filteredRecordIDs)
    }

    func invertSelection() {
        selection.invertSelection(visibleIDs: filteredRecordIDs)
    }

    func exitSelectionMode() {
        selection.exit()
    }

    private func filteredRecords(limit: Int) -> [AgentSessionHistoryRecord] {
        let query = trimmedSearchQuery
        return AgentSessionHistoryFilter.records(
            from: records,
            agentID: selectedAgentID,
            directoryPath: selectedDirectoryPath,
            matchingIDs: query.isEmpty ? nil : matchingIDs,
            excludingIDs: liveSessionIDs,
            limit: limit
        )
    }

    private func resetPage() {
        visibleLimit = AgentSessionHistoryFilter.minimumPageSize
        scheduleSearch(preservingResults: true, isBackgroundRefresh: false, immediate: true)
    }

    private func scheduleSearch(
        preservingResults: Bool = true,
        isBackgroundRefresh: Bool = false,
        immediate: Bool = false
    ) {
        searchTask?.cancel()
        searchTask = nil
        searchSpinnerTask?.cancel()
        searchSpinnerTask = nil
        searchGeneration += 1
        let generation = searchGeneration
        let query = trimmedSearchQuery
        let options = searchOptions

        if !query.isEmpty {
            do {
                _ = try AgentSessionSearchPattern(query: query, options: options)
                if searchError != nil { searchError = nil }
            } catch {
                if isSearching { isSearching = false }
                if showsSearchSpinner { showsSearchSpinner = false }
                let message = String(localized: "Invalid regular expression")
                if searchError != message { searchError = message }
                return
            }
        } else if searchError != nil {
            searchError = nil
        }

        if !preservingResults {
            matchingIDs = query.isEmpty ? nil : []
        }

        let isSilentRefresh = isBackgroundRefresh && !allUnifiedItems.isEmpty
        if !query.isEmpty && !isSilentRefresh {
            if !isSearching { isSearching = true }
            searchSpinnerTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(320))
                guard !Task.isCancelled,
                      let self,
                      self.searchGeneration == generation,
                      self.searchTask != nil else { return }
                if !self.showsSearchSpinner {
                    self.showsSearchSpinner = true
                }
            }
        } else {
            if isSearching { isSearching = false }
            if showsSearchSpinner { showsSearchSpinner = false }
        }

        let runningSnapshot = runningItems
        let botSnapshot = botItems
        let historySnapshot = records
        let excludingSnapshot = liveSessionIDs
        let agentFilter = selectedAgentID
        let dirFilter = selectedDirectoryPath
        let debounceMs = immediate ? 0 : (isBackgroundRefresh ? 60 : (query.isEmpty ? 0 : 140))

        searchTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            guard !Task.isCancelled else { return }

            let items = await UnifiedSessionSearchEngine.search(
                query: query,
                options: options,
                scope: .all,
                agentFilterID: agentFilter,
                directoryFilterPath: dirFilter,
                runningItems: runningSnapshot,
                botItems: botSnapshot,
                historyRecords: historySnapshot,
                excludingLiveSessionIDs: excludingSnapshot
            )

            guard !Task.isCancelled,
                  let self,
                  self.searchGeneration == generation else { return }
            self.searchSpinnerTask?.cancel()
            self.searchSpinnerTask = nil
            if self.allUnifiedItems != items {
                self.allUnifiedItems = items
                if !isBackgroundRefresh {
                    self.visibleLimit = AgentSessionHistoryFilter.minimumPageSize
                }
            }
            if query.isEmpty {
                if self.matchingIDs != nil { self.matchingIDs = nil }
            } else {
                let matchedHistoryIDs = Set(items.compactMap { item -> String? in
                    guard item.bucket == .history, item.id.hasPrefix("history:") else { return nil }
                    return String(item.id.dropFirst("history:".count))
                })
                if self.matchingIDs != matchedHistoryIDs {
                    self.matchingIDs = matchedHistoryIDs
                }
            }
            self.reconcileUnifiedSelection()
            if self.isSearching { self.isSearching = false }
            if self.showsSearchSpinner { self.showsSearchSpinner = false }
            self.searchTask = nil
        }
    }
}

@MainActor
final class AgentSessionHistoryWindowController: NSWindowController, NSWindowDelegate {
    static let shared = AgentSessionHistoryWindowController()

    private init() {
        let window = EscapeClosableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        super.init(window: window)
        window.title = String(localized: "Session History")
        window.identifier = .init(rawValue: "dev.adeck.mac.sessionHistory")
        window.minSize = NSSize(width: 680, height: 520)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        IsolatedPreviewHost.applyChrome(to: window)
        window.contentView = NSHostingView(rootView: AgentSessionHistoryView())
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present(over anchor: NSWindow? = nil) {
        if EmbeddedToolTabManager.shared.openAgentSessionHistory(over: anchor) {
            return
        }
        presentInFloatingWindow()
    }

    func presentInFloatingWindow() {
        guard let window else { return }
        IsolatedPreviewHost.applyChrome(to: window)
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }
}

struct AgentSessionHistoryView: View {
    @StateObject private var model = AgentSessionHistoryModel()
    @State private var confirmBatchDelete = false
    @State private var pendingDeleteHistoryItem: AgentSessionHistoryRecord?
    @State private var actionFeedback: String?
    @State private var feedbackTask: Task<Void, Never>?
    @State private var searchFocusTrigger = 0
    @FocusState private var isSearchFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            filters
            Divider()
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear { model.load() }
        .background {
            Button("") {
                if model.selection.isActive {
                    model.exitSelectionMode()
                }
                searchFocusTrigger &+= 1
            }
            .keyboardShortcut("f", modifiers: .command)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
        .onKeyPress(.downArrow) {
            guard !model.selection.isActive else { return .ignored }
            model.moveUnifiedSelection(1)
            return .handled
        }
        .onKeyPress(.upArrow) {
            guard !model.selection.isActive else { return .ignored }
            model.moveUnifiedSelection(-1)
            return .handled
        }
        .onKeyPress(keys: [.return]) { press in
            guard !model.selection.isActive, let selected = model.selectedUnifiedItem else {
                return .ignored
            }
            if press.modifiers.contains(.command) {
                UnifiedSessionJumpRouter.performSecondaryAction(item: selected)
            } else {
                openVisual(item: selected, snippet: nil)
            }
            return .handled
        }
        .onDisappear {
            feedbackTask?.cancel()
            feedbackTask = nil
        }
        .onExitCommand {
            if model.selection.isActive {
                withAnimation(.easeInOut(duration: 0.14)) {
                    model.exitSelectionMode()
                }
            } else if !model.searchQuery.isEmpty {
                model.searchQuery = ""
            }
        }
        .confirmationDialog(
            "Delete this session transcript?",
            isPresented: Binding(
                get: { pendingDeleteHistoryItem != nil },
                set: { if !$0 { pendingDeleteHistoryItem = nil } }
            )
        ) {
            Button("Delete Transcript", role: .destructive) {
                if let item = pendingDeleteHistoryItem {
                    _ = AgentHistoryBatchOperations.deleteTranscripts(for: [item.record])
                    AgentSessionCustomTitleStore.shared.removeTitle(for: item.record)
                    AgentSessionLaunchProfileStore.shared.removeProfile(for: item.record)
                    model.removeRecord(id: item.id)
                    pendingDeleteHistoryItem = nil
                }
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteHistoryItem = nil
            }
        } message: {
            Text("This removes the underlying transcript file on disk. This cannot be undone.")
        }
        .confirmationDialog(
            String(
                format: String(localized: "Delete %lld session transcripts?"),
                Int64(model.selectedHistoryRecords.filter {
                    AgentHistoryBatchOperations.canDeleteSession($0.record)
                        && !AgentSessionActions.isActiveSession($0.record)
                }.count)
            ),
            isPresented: $confirmBatchDelete
        ) {
            Button("Delete Selected", role: .destructive) {
                let items = model.selectedHistoryRecords.filter {
                    AgentHistoryBatchOperations.canDeleteSession($0.record)
                        && !AgentSessionActions.isActiveSession($0.record)
                }
                let deletedRecordIDs = AgentHistoryBatchOperations.deleteTranscripts(
                    for: items.map(\.record)
                )
                for item in items where deletedRecordIDs.contains(item.record.id) {
                    AgentSessionCustomTitleStore.shared.removeTitle(for: item.record)
                    AgentSessionLaunchProfileStore.shared.removeProfile(for: item.record)
                }
                let deletedItemIDs = Set(
                    items
                        .filter { deletedRecordIDs.contains($0.record.id) }
                        .map(\.id)
                )
                model.removeRecords(ids: deletedItemIDs)
                if model.allFilteredRecords.isEmpty || model.selectedHistoryRecords.isEmpty {
                    model.exitSelectionMode()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the underlying transcript files on disk. This cannot be undone.")
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2.5) {
                Text("Session History")
                    .font(.system(size: 16, weight: .semibold))
                Text("Search running agents, Bots, and historical sessions across directories.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                model.load()
            } label: {
                if model.isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .keyboardShortcut("r", modifiers: .command)
            .disabled(model.isLoading)
            .help(String(localized: "Refresh (⌘R)"))

            Button {
                TokenUsageWindowController.shared.present()
            } label: {
                Label(String(localized: "Token Usage"), systemImage: "chart.bar.xaxis")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var filters: some View {
        let counts = model.bucketCounts
        return VStack(spacing: 8) {
            if model.selection.isActive {
                selectionActionBar
            } else {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .onTapGesture {
                            isSearchFieldFocused = true
                        }
                    TextField(
                        String(localized: "Search running agents, Bots, prompts, and responses…"),
                        text: $model.searchQuery
                    )
                    .textFieldStyle(.plain)
                    .focused($isSearchFieldFocused)
                    .autoFocusOnAppear($isSearchFieldFocused, trigger: searchFocusTrigger)
                    .onSubmit {
                        if let selected = model.selectedUnifiedItem {
                            openVisual(item: selected, snippet: nil)
                        }
                    }

                    if model.showsSearchSpinner {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.75)
                    } else if !model.searchQuery.isEmpty {
                        Button {
                            model.searchQuery = ""
                            searchFocusTrigger &+= 1
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.tertiary)
                                .frame(width: 16, height: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Clear Search")
                    }

                    Divider()
                        .frame(height: 14)
                        .opacity(0.6)

                    HStack(spacing: 2) {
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
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.055))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .stroke(
                            model.searchError != nil
                                ? Color.red.opacity(0.65)
                                : (isSearchFieldFocused
                                    ? AdeckHighlight.accent.opacity(0.65)
                                    : Color.primary.opacity(0.08)),
                            lineWidth: 1
                        )
                )

                if let error = model.searchError {
                    Text(error)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            HStack(spacing: 8) {
                UnifiedSessionScopeBar(
                    scope: $model.scope,
                    totalCount: counts.total,
                    runningCount: counts.running,
                    botCount: counts.bot,
                    historyCount: counts.history
                )

                compactFilterMenu(
                    value: model.selectedAgentID.flatMap { selected in
                        model.agentOptions.first { $0.id == selected }?.displayName
                    } ?? String(localized: "All Agents"),
                    maxWidth: 136
                ) {
                    Button("All Agents") { model.selectedAgentID = nil }
                    Divider()
                    ForEach(model.agentOptions) { agent in
                        Button(agent.displayName) { model.selectedAgentID = agent.id }
                    }
                }

                compactFilterMenu(
                    value: model.selectedDirectoryPath.map {
                        UnifiedSessionSearchItem.shortDirectoryLabel(for: $0)
                    } ?? String(localized: "All Directories"),
                    maxWidth: 160
                ) {
                    Button("All Directories") { model.selectedDirectoryPath = nil }
                    Divider()
                    ForEach(model.directoryOptions, id: \.self) { directory in
                        Button(Self.displayPath(directory)) {
                            model.selectedDirectoryPath = directory
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var selectionActionBar: some View {
        let visibleIDs = model.filteredRecordIDs
        let selectedItems = model.selectedHistoryRecords
        let selectedRecords = selectedItems.map(\.record)
        let resumable = AgentHistoryBatchOperations.resumableItems(
            selectedItems.map { item in
                (
                    record: item.record,
                    workingDirectory: item.directoryExists && !item.directoryPath.isEmpty
                        ? item.directoryPath
                        : nil
                )
            }
        )
        let hasDeletableSessions = selectedRecords.contains {
            AgentHistoryBatchOperations.canDeleteSession($0)
                && !AgentSessionActions.isActiveSession($0)
        }
        let hasCandidateFiles = selectedRecords.contains {
            !$0.isRemote && AgentHistoryBatchOperations.candidateFilePath(for: $0.transcriptPath) != nil
        }

        return AgentHistorySelectionActionBar(
            selectedCount: selectedItems.count,
            totalCount: visibleIDs.count,
            allSelected: model.selection.allSelected(in: visibleIDs),
            feedbackText: actionFeedback,
            barHeight: 32,
            isActionEnabled: { action in
                switch action {
                case .delete:
                    return hasDeletableSessions
                case .exportMarkdown:
                    return !selectedRecords.isEmpty
                case .copySessionIDs:
                    return !selectedRecords.isEmpty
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
                _ = AgentHistoryBatchOperations.resumeSessions(
                    selectedItems.map { item in
                        (
                            record: item.record,
                            workingDirectory: item.directoryExists && !item.directoryPath.isEmpty
                                ? item.directoryPath
                                : nil
                        )
                    },
                    target: target
                )
            },
            onExit: {
                withAnimation(.easeInOut(duration: 0.14)) {
                    model.exitSelectionMode()
                }
            }
        )
    }

    private func performBatchAction(_ action: AgentHistoryBatchAction) {
        let selectedItems = model.selectedHistoryRecords
        let selectedRecords = selectedItems.map(\.record)
        switch action {
        case .delete:
            guard selectedRecords.contains(where: {
                AgentHistoryBatchOperations.canDeleteSession($0)
                    && !AgentSessionActions.isActiveSession($0)
            }) else { return }
            confirmBatchDelete = true
        case .exportMarkdown:
            guard !selectedRecords.isEmpty else { return }
            AgentHistoryBatchOperations.exportMarkdown(for: selectedRecords) { exported in
                if exported {
                    showFeedback(String(localized: "Exported"))
                }
            }
        case .copySessionIDs:
            if AgentHistoryBatchOperations.copySessionIDs(for: selectedRecords) > 0 {
                showFeedback(String(localized: "Copied"))
            }
        case .revealInFinder:
            _ = AgentHistoryBatchOperations.revealInFinder(for: selectedRecords)
        case .invertSelection:
            model.invertSelection()
        case .copyTranscriptPaths:
            if AgentHistoryBatchOperations.copyTranscriptPaths(for: selectedRecords) > 0 {
                showFeedback(String(localized: "Copied"))
            }
        case .resumeInTerminals:
            _ = AgentHistoryBatchOperations.resumeSessions(
                selectedItems.map { item in
                    (
                        record: item.record,
                        workingDirectory: item.directoryExists && !item.directoryPath.isEmpty
                            ? item.directoryPath
                            : nil
                    )
                },
                target: .newTerminal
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

    private func compactFilterMenu<Content: View>(
        value: String,
        maxWidth: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        Menu(content: content) {
            HStack(spacing: 4) {
                Text(value)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.055))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.primary.opacity(0.09), lineWidth: 0.75)
            )
        }
        .menuStyle(.borderlessButton)
        .frame(maxWidth: maxWidth)
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private var content: some View {
        if model.isLoading && model.allUnifiedItems.isEmpty {
            centeredState(icon: nil, title: "Loading session history…")
        } else if model.isSearching && model.displayedUnifiedItems.isEmpty {
            centeredState(icon: nil, title: "Searching session content…")
        } else if model.displayedUnifiedItems.isEmpty {
            centeredState(
                icon: "bubble.left.and.bubble.right",
                title: model.hasActiveQuery ? "No matching sessions" : "No agent history"
            )
        } else {
            GeometryReader { proxy in
                let isSplitLayout = proxy.size.width >= 760
                if isSplitLayout {
                    HStack(spacing: 0) {
                        unifiedSessionList(isSplitLayout: true)
                            .frame(width: min(max(proxy.size.width * 0.44, 320), 440))
                        Divider()
                        UnifiedSessionMatchPreviewPane(
                            item: model.selectedUnifiedItem,
                            searchPattern: model.activeSearchPattern,
                            hasQuery: model.hasActiveQuery,
                            onOpenMatch: { item, snippet in
                                openVisual(item: item, snippet: snippet)
                            }
                        )
                    }
                    .onAppear { model.updateViewportHeight(proxy.size.height) }
                    .onChange(of: proxy.size.height) { _, height in
                        model.updateViewportHeight(height)
                    }
                } else {
                    unifiedSessionList(isSplitLayout: false)
                        .onAppear { model.updateViewportHeight(proxy.size.height) }
                        .onChange(of: proxy.size.height) { _, height in
                            model.updateViewportHeight(height)
                        }
                }
            }
        }
    }

    private func unifiedSessionList(isSplitLayout: Bool) -> some View {
        let sections = model.groupedUnifiedSections
        let showSectionHeaders = model.scope == .all || sections.count > 1
        let pattern = model.activeSearchPattern

        return ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(sections, id: \.bucket) { section in
                        if showSectionHeaders {
                            HStack(spacing: 6) {
                                if section.bucket == .running {
                                    Circle()
                                        .fill(TabRailAdaptiveColor.runningGreenColor)
                                        .frame(width: 5.5, height: 5.5)
                                }
                                Text(section.bucket.sectionTitle.uppercased())
                                    .font(.system(size: 10, weight: .semibold))
                                    .tracking(0.45)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(section.items.count)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.top, 8)
                            .padding(.bottom, 3)
                        }

                        ForEach(section.items) { item in
                            let historyRec = model.historyRecord(for: item)
                            let isBatchSelected = historyRec.map { model.selection.selectedIDs.contains($0.id) } ?? false
                            UnifiedSessionCompactRowView(
                                item: item,
                                searchPattern: pattern,
                                hasQuery: model.hasActiveQuery,
                                isSelected: model.selectedUnifiedItem?.id == item.id,
                                isSelectionMode: model.selection.isActive && historyRec != nil,
                                isBatchSelected: isBatchSelected,
                                onSelect: {
                                    if model.selection.isActive, let historyRec {
                                        let extendRange = NSEvent.modifierFlags.contains(.shift)
                                        model.toggleSelection(historyRec.id, extendRange: extendRange)
                                    } else {
                                        model.selectedUnifiedID = item.id
                                        if !isSplitLayout {
                                            openVisual(item: item, snippet: nil)
                                        }
                                    }
                                },
                                onDoubleTap: {
                                    if !model.selection.isActive {
                                        openVisual(item: item, snippet: nil)
                                    }
                                }
                            )
                            .id(item.id)
                            .lazyAppKitContextMenu { buildContextMenu(for: item) }
                        }
                    }

                    if model.hasMoreUnifiedHistory {
                        Button {
                            model.loadMoreUnifiedHistory()
                        } label: {
                            Text(String(localized: "Show More"))
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 7)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.primary.opacity(0.04))
                                )
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 6)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .onChange(of: model.selectedUnifiedID) { _, newID in
                guard let newID else { return }
                withAnimation(.easeInOut(duration: 0.1)) {
                    scrollProxy.scrollTo(newID)
                }
            }
        }
    }

    private func openVisual(item: UnifiedSessionSearchItem, snippet: UnifiedSessionMatchSnippet?) {
        UnifiedSessionJumpRouter.openVisual(
            item: item,
            snippet: snippet,
            query: model.trimmedSearchQuery,
            options: model.searchOptions,
            anchorWindow: NSApp.currentEvent?.window ?? NSApp.keyWindow
        )
    }

    @MainActor
    private func buildContextMenu(for item: UnifiedSessionSearchItem) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        switch item.payload {
        case .bot(let summary, _, _):
            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Open in Bots"),
                symbol: "sparkles"
            ) {
                openVisual(item: item, snippet: nil)
            })
            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Copy Session ID"),
                symbol: "doc.on.doc"
            ) {
                AgentSessionActions.copySessionID(summary.id)
            })
            if let cwd = item.workingDirectoryIfExisting, !cwd.isEmpty {
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Copy Working Directory"),
                    symbol: "folder.badge.gearshape"
                ) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cwd, forType: .string)
                })
            }
            return menu

        case .agent(let record, let directoryExists, let surfaceID, _, _):
            let workingDirectory = directoryExists && !item.directoryPath.isEmpty ? item.directoryPath : nil
            let liveSurface = AgentSessionActions.liveSurface(
                agentID: record.source.id,
                sessionID: record.id,
                liveSurfaceID: surfaceID ?? record.boundLiveSurfaceID
            )
            let isCurrentlyActive = liveSurface != nil || item.bucket == .running || record.isSyntheticSessionID
            let supportsRemoteOrLocal = !record.isRemote || record.remoteEndpoint != nil
            let canResume = AgentResumeCommand.command(agentID: record.source.id, sessionID: record.id) != nil
            let canFork = AgentResumeCommand.forkCommand(agentID: record.source.id, sessionID: record.id) != nil

            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Open Visual View"),
                symbol: "sparkles"
            ) {
                openVisual(item: item, snippet: nil)
            })

            if liveSurface != nil {
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "View in Terminal"),
                    symbol: "terminal"
                ) {
                    _ = AgentSessionActions.focusLiveSessionInTerminal(
                        agentID: record.source.id,
                        sessionID: record.id,
                        liveSurfaceID: surfaceID ?? record.boundLiveSurfaceID
                    )
                })
            }
            menu.addItem(.separator())

            if let historyRec = model.historyRecord(for: item) {
                let isBatchSelected = model.selection.selectedIDs.contains(historyRec.id)
                if model.selection.isActive {
                    menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                        title: isBatchSelected
                            ? String(localized: "Deselect")
                            : String(localized: "Select"),
                        symbol: isBatchSelected ? "circle" : "checkmark.circle.fill"
                    ) {
                        model.toggleSelection(historyRec.id, extendRange: false)
                    })
                    menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                        title: String(localized: "Exit Selection"),
                        symbol: "xmark.circle"
                    ) {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            model.exitSelectionMode()
                        }
                    })
                } else {
                    menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                        title: String(localized: "Select"),
                        symbol: "checkmark.circle"
                    ) {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            model.beginSelection(selecting: historyRec.id)
                        }
                    })
                }
                menu.addItem(.separator())
            }

            if !isCurrentlyActive && canResume && supportsRemoteOrLocal {
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                submenu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Resume in New Terminal"),
                    symbol: "plus.square.on.square"
                ) {
                    AgentSessionActions.resumeSession(record, workingDirectory: workingDirectory, target: .newTerminal)
                })
                submenu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Visual Resume"),
                    symbol: "sparkles"
                ) {
                    AgentSessionActions.resumeSession(record, workingDirectory: workingDirectory, target: .visual)
                })
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeSubmenuItem(
                    title: String(localized: "Resume"),
                    symbol: "arrow.counterclockwise",
                    submenu: submenu
                ))
            }

            if canFork && supportsRemoteOrLocal {
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                submenu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Fork in New Terminal"),
                    symbol: "plus.square.on.square"
                ) {
                    AgentSessionActions.forkSession(record, workingDirectory: workingDirectory, target: .newTerminal)
                })
                submenu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Visual Fork"),
                    symbol: "sparkles"
                ) {
                    AgentSessionActions.forkSession(record, workingDirectory: workingDirectory, target: .visual)
                })
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeSubmenuItem(
                    title: String(localized: "Fork Session"),
                    symbol: "arrow.triangle.branch",
                    submenu: submenu
                ))
            }

            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Rename..."),
                symbol: "pencil"
            ) {
                AgentSessionRenameAlert.prompt(
                    for: record,
                    anchorWindow: AgentSessionHistoryWindowController.shared.window
                )
            })

            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Export as Markdown…"),
                symbol: "square.and.arrow.up"
            ) {
                AgentHistoryBatchOperations.exportMarkdown(for: [record]) { _ in }
            })

            if !record.isRemote,
               AgentHistoryBatchOperations.candidateFilePath(for: record.transcriptPath) != nil {
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Reveal Transcript in Finder"),
                    symbol: "folder"
                ) {
                    if let transcriptURL = AgentHistoryBatchOperations.resolvedFileURL(for: record.transcriptPath) {
                        NSWorkspace.shared.activateFileViewerSelecting([transcriptURL])
                    }
                })
            }

            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Copy Session ID"),
                symbol: "doc.on.doc"
            ) {
                AgentSessionActions.copySessionID(record.id)
            })

            if canResume {
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Copy Resume Command"),
                    symbol: "terminal"
                ) {
                    AgentSessionActions.copyResumeCommand(for: record)
                })
            }

            if let cwd = workingDirectory, !cwd.isEmpty {
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Copy Working Directory"),
                    symbol: "folder.badge.gearshape"
                ) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cwd, forType: .string)
                })
                if !record.isRemote && directoryExists {
                    menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                        title: String(localized: "Reveal Directory in Finder"),
                        symbol: "folder"
                    ) {
                        if FileManager.default.fileExists(atPath: cwd) {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: cwd)])
                        }
                    })
                }
            }

            if !isCurrentlyActive,
               let historyRec = model.historyRecord(for: item),
               AgentHistoryBatchOperations.canDeleteSession(record) {
                menu.addItem(.separator())
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Delete Transcript"),
                    symbol: "trash"
                ) {
                    pendingDeleteHistoryItem = historyRec
                })
            }

            return menu
        }
    }

    private func centeredState(icon: String?, title: LocalizedStringKey) -> some View {
        VStack(spacing: 10) {
            Spacer()
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
            Text(title).font(.headline).foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static func displayPath(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        return (path as NSString).abbreviatingWithTildeInPath
    }
}
