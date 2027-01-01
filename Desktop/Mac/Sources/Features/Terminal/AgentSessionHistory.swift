import AppKit
import AdeckHUD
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
                self?.refreshLiveSessionIDs()
            }
        }
        hooksStateObserver = NotificationCenter.default.addObserver(
            forName: AgentHooksSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshLiveSessionIDs()
                self.load()
            }
        }
    }

    var agentOptions: [AgentSource] {
        var seen = Set<String>()
        return records.compactMap { item in
            seen.insert(item.record.source.id).inserted ? item.record.source : nil
        }.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    var directoryOptions: [String] {
        var seen = Set<String>()
        return records.compactMap { item in
            seen.insert(item.directoryPath).inserted ? item.directoryPath : nil
        }
    }

    var filteredCount: Int {
        filteredRecords(limit: .max).count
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
        visibleRecords.count < filteredCount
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

    private func refreshLiveSessionIDs() {
        let updated = AdeckHUDManager.shared.liveSessionIDs()
        guard liveSessionIDs != updated else { return }
        let endedSessionIDs = liveSessionIDs.subtracting(updated)
        liveSessionIDs = updated
        pruneSelectionIfNeeded(validIDs: Set(allFilteredRecords.map(\.id)))
        if didLoad, !endedSessionIDs.isEmpty {
            load()
        }
    }

    func applyCustomTitles(store: AgentSessionCustomTitleStore = .shared) {
        let updated = records.map { item in
            AgentSessionHistoryRecord(
                record: store.applyingCustomTitle(to: item.record),
                directoryPath: item.directoryPath
            )
        }
        if records != updated {
            records = updated
            if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                scheduleSearch(preservingResults: true, isBackgroundRefresh: true)
            }
        }
    }

    func load() {
        guard loadTask == nil else { return }
        if !didLoad {
            let cached = AgentSessionScanner.cachedSessionHistory()
            if !cached.isEmpty {
                let activeIDs = AdeckHUDManager.shared.liveSessionIDs()
                self.liveSessionIDs = activeIDs
                self.records = AgentSessionRunning.applyingLiveFlags(
                    cached.map(\.record)
                ).enumerated().compactMap { index, record in
                    guard !record.isRunning, !activeIDs.contains(record.id) else { return nil }
                    return AgentSessionHistoryRecord(
                        record: record,
                        directoryPath: cached[index].directoryPath
                    )
                }
                self.didLoad = true
                if !self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.scheduleSearch(preservingResults: true, isBackgroundRefresh: true)
                }
            }
        }
        isLoading = records.isEmpty
        let worker = Task.detached(priority: .utility) {
            AgentSessionScanner.sessionHistory()
        }
        loadTask = Task { [weak self] in
            let records = await worker.value
            guard !Task.isCancelled, let self else { return }
            let activeIDs = AdeckHUDManager.shared.liveSessionIDs()
            if self.liveSessionIDs != activeIDs {
                self.liveSessionIDs = activeIDs
            }
            let resolved: [AgentSessionHistoryRecord] = AgentSessionRunning.applyingLiveFlags(
                records.map(\.record)
            ).enumerated().compactMap { index, record in
                guard !record.isRunning, !activeIDs.contains(record.id) else { return nil }
                return AgentSessionHistoryRecord(
                    record: record,
                    directoryPath: records[index].directoryPath
                )
            }
            if self.records != resolved {
                self.records = resolved
                self.pruneSelectionIfNeeded(validIDs: Set(self.records.map(\.id)))
                if !self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.scheduleSearch(preservingResults: true, isBackgroundRefresh: true)
                }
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

    func removeRecord(id: String) {
        records.removeAll { $0.id == id }
        matchingIDs?.remove(id)
        selection.prune(keeping: Set(records.map(\.id)))
    }

    func removeRecords(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        records.removeAll { ids.contains($0.id) }
        matchingIDs?.subtract(ids)
        selection.prune(keeping: Set(records.map(\.id)))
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
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return AgentSessionHistoryFilter.records(
            from: records,
            agentID: selectedAgentID,
            directoryPath: selectedDirectoryPath,
            // Keep existing rows mounted while the initial query debounces
            // (`matchingIDs == nil`) so typing never flashes an empty spinner.
            matchingIDs: query.isEmpty ? nil : matchingIDs,
            excludingIDs: liveSessionIDs,
            limit: limit
        )
    }

    private func resetPage() {
        visibleLimit = AgentSessionHistoryFilter.minimumPageSize
        scheduleSearch(preservingResults: true, isBackgroundRefresh: false)
    }

    private func scheduleSearch(
        preservingResults: Bool = true,
        isBackgroundRefresh: Bool = false
    ) {
        searchTask?.cancel()
        searchTask = nil
        searchSpinnerTask?.cancel()
        searchSpinnerTask = nil
        searchGeneration += 1
        let generation = searchGeneration
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            if matchingIDs != nil { matchingIDs = nil }
            if isSearching { isSearching = false }
            if showsSearchSpinner { showsSearchSpinner = false }
            return
        }

        if !preservingResults {
            matchingIDs = []
        }
        let isSilentRefresh = isBackgroundRefresh && matchingIDs != nil
        if !isSilentRefresh {
            if !isSearching { isSearching = true }
            searchSpinnerTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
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

        let candidates = records.filter { item in
            (selectedAgentID == nil || item.record.source.id == selectedAgentID)
                && (selectedDirectoryPath == nil || item.directoryPath == selectedDirectoryPath)
        }
        let debounceMs = isBackgroundRefresh ? 60 : 150
        searchTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .utility) { () -> Set<String>? in
                let indexDB = AdeckIndexDatabase.shared
                let storedMtimes = indexDB.loadSearchDocMtimes()
                var freshKeys = Set<String>()
                for item in candidates where !item.record.isRemote {
                    let key = AgentHistorySearch.docKey(for: item.record)
                    if let stored = storedMtimes[key],
                       abs(stored - item.record.lastModified.timeIntervalSince1970) < 0.001 {
                        freshKeys.insert(key)
                    }
                }

                let ftsMatches: Set<String>? = if AgentHistorySearch.supportsTrigramFTS(
                    query: query,
                    options: AgentSessionSearchOptions()
                ) {
                    indexDB.ftsMatchDocKeys(query: query, among: freshKeys)
                } else {
                    nil
                }

                var matched = Set<String>()
                var pendingWrites: [AdeckIndexDatabase.SearchDocRow] = []
                for item in candidates {
                    guard !Task.isCancelled else { return nil }
                    let matches: Bool
                    if item.record.title.localizedCaseInsensitiveContains(query) {
                        matches = true
                    } else if item.record.isRemote {
                        matches = false
                    } else {
                        let key = AgentHistorySearch.docKey(for: item.record)
                        let mtime = item.record.lastModified.timeIntervalSince1970
                        if freshKeys.contains(key), let ftsMatches {
                            matches = ftsMatches.contains(key)
                        } else if freshKeys.contains(key),
                                  let persistedBody = indexDB.loadSearchDoc(docKey: key, mtime: mtime) {
                            matches = persistedBody.localizedCaseInsensitiveContains(query)
                        } else {
                            let messages = AgentSessionScanner.conversation(for: item.record)
                            AgentSessionContentCache.shared.record(
                                hasConversation: AgentSessionContent.hasConversation(messages),
                                for: item.record,
                                indexDatabase: indexDB
                            )
                            let body = AgentConversationSearch.document(for: messages)
                            pendingWrites.append(AdeckIndexDatabase.SearchDocRow(
                                docKey: key,
                                mtime: mtime,
                                bodyText: body
                            ))
                            if pendingWrites.count >= 32 {
                                indexDB.upsertSearchDocs(pendingWrites)
                                pendingWrites.removeAll(keepingCapacity: true)
                            }
                            matches = body.localizedCaseInsensitiveContains(query)
                        }
                    }
                    guard !Task.isCancelled else { return nil }
                    if matches {
                        matched.insert(item.id)
                    }
                }
                if !pendingWrites.isEmpty {
                    indexDB.upsertSearchDocs(pendingWrites)
                }
                return matched
            }
            let matched = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled,
                  let matched,
                  let self,
                  self.searchGeneration == generation else { return }
            self.searchSpinnerTask?.cancel()
            self.searchSpinnerTask = nil
            if self.matchingIDs != matched {
                self.matchingIDs = matched
                if !isBackgroundRefresh {
                    self.visibleLimit = AgentSessionHistoryFilter.minimumPageSize
                }
            }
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
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 720),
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
        .onDisappear {
            feedbackTask?.cancel()
            feedbackTask = nil
        }
        .onExitCommand {
            if model.selection.isActive {
                withAnimation(.easeInOut(duration: 0.14)) {
                    model.exitSelectionMode()
                }
            }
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
            VStack(alignment: .leading, spacing: 3) {
                Text("Session History")
                    .font(.system(size: 17, weight: .semibold))
                Text("Browse agent sessions across all directories.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.didLoad {
                Text("\(model.filteredCount) sessions")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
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
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var filters: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                filterMenu(
                    title: "Agent",
                    value: model.selectedAgentID.flatMap { selected in
                        model.agentOptions.first { $0.id == selected }?.displayName
                    } ?? String(localized: "All Agents"),
                    minimumWidth: 180
                ) {
                    Button("All Agents") { model.selectedAgentID = nil }
                    Divider()
                    ForEach(model.agentOptions) { agent in
                        Button(agent.displayName) { model.selectedAgentID = agent.id }
                    }
                }

                filterMenu(
                    title: "Directory",
                    value: model.selectedDirectoryPath.map(Self.displayPath)
                        ?? String(localized: "All Directories"),
                    minimumWidth: 360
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

            if model.selection.isActive {
                selectionActionBar
            } else {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .onTapGesture {
                            isSearchFieldFocused = true
                        }
                    TextField("Search questions and responses", text: $model.searchQuery)
                        .textFieldStyle(.plain)
                        .focused($isSearchFieldFocused)
                        .autoFocusOnAppear($isSearchFieldFocused, trigger: searchFocusTrigger)
                    Button {
                        model.searchQuery = ""
                        searchFocusTrigger &+= 1
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                            .opacity(model.showsSearchSpinner || model.searchQuery.isEmpty ? 0 : 1)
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
                    .disabled(model.searchQuery.isEmpty)
                    .help("Clear Search")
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
                            isSearchFieldFocused
                                ? AdeckHighlight.accent.opacity(0.65)
                                : Color.primary.opacity(0.08),
                            lineWidth: 1
                        )
                )
            }
        }
        .padding(12)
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

    private func filterMenu<Content: View>(
        title: LocalizedStringKey,
        value: String,
        minimumWidth: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Menu(content: content) {
                HStack {
                    Text(value).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                }
                .padding(.horizontal, 10)
                .frame(minWidth: minimumWidth, maxWidth: .infinity, minHeight: 30, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.055))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }
            .menuStyle(.borderlessButton)
            .frame(minWidth: minimumWidth, maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var content: some View {
        if model.isLoading {
            centeredState(icon: nil, title: "Loading session history…")
        } else if model.isSearching && model.matchingIDs == nil && model.visibleRecords.isEmpty {
            centeredState(icon: nil, title: "Searching session content…")
        } else if model.visibleRecords.isEmpty {
            centeredState(
                icon: "bubble.left.and.bubble.right",
                title: model.searchQuery.isEmpty ? "No agent history" : "No matching sessions"
            )
        } else {
            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        LazyVStack(spacing: 6) {
                            ForEach(model.visibleRecords) { item in
                                AgentSessionHistoryRow(
                                    item: item,
                                    isSelectionMode: model.selection.isActive,
                                    isSelected: model.selection.selectedIDs.contains(item.id),
                                    onEnterSelectionMode: {
                                        withAnimation(.easeInOut(duration: 0.14)) {
                                            model.beginSelection(selecting: item.id)
                                        }
                                    },
                                    onToggleSelection: { extendRange in
                                        model.toggleSelection(item.id, extendRange: extendRange)
                                    },
                                    onExitSelectionMode: {
                                        withAnimation(.easeInOut(duration: 0.14)) {
                                            model.exitSelectionMode()
                                        }
                                    },
                                    onDeleted: {
                                        model.removeRecord(id: item.id)
                                    }
                                )
                                .onAppear { model.loadNextPageIfNeeded(current: item) }
                            }
                        }
                        // Keep ProgressView outside LazyVStack to avoid macOS 26
                        // LazyLayoutViewCache AllItemsPhaseMutation hangs.
                        if model.hasMore {
                            ProgressView().controlSize(.small).padding(.vertical, 10)
                        }
                    }
                    .padding(12)
                }
                .onAppear { model.updateViewportHeight(proxy.size.height) }
                .onChange(of: proxy.size.height) { _, height in
                    model.updateViewportHeight(height)
                }
            }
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

private struct AgentSessionHistoryRow: View {
    let item: AgentSessionHistoryRecord
    var isSelectionMode = false
    var isSelected = false
    var onEnterSelectionMode: (() -> Void)?
    var onToggleSelection: ((Bool) -> Void)?
    var onExitSelectionMode: (() -> Void)?
    let onDeleted: () -> Void
    @State private var hovering = false
    @State private var confirmDelete = false

    private var workingDirectory: String? {
        item.directoryExists && !item.directoryPath.isEmpty ? item.directoryPath : nil
    }

    private var canResume: Bool {
        AgentResumeCommand.command(
            agentID: item.record.source.id,
            sessionID: item.record.id
        ) != nil
    }

    private var canFork: Bool {
        AgentResumeCommand.forkCommand(
            agentID: item.record.source.id,
            sessionID: item.record.id
        ) != nil
    }

    var body: some View {
        Button {
            if isSelectionMode {
                let extendRange = NSEvent.modifierFlags.contains(.shift)
                onToggleSelection?(extendRange)
            } else {
                AgentSessionDetailWindowController.present(
                    record: item.record,
                    workingDirectory: workingDirectory,
                    over: NSApp.currentEvent?.window ?? NSApp.keyWindow
                )
            }
        } label: {
            HStack(spacing: 10) {
                if isSelectionMode {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(isSelected ? AdeckHighlight.foreground : Color.secondary.opacity(0.65))
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }

                AgentBrandIcon(
                    source: item.record.source.id,
                    size: 18,
                    fallbackColor: item.record.source.color,
                    isRunning: item.record.isRunning
                )

                VStack(alignment: .leading, spacing: 5) {
                    Text(item.record.title.isEmpty ? item.record.shortID : item.record.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 7) {
                        Text(item.record.source.displayName)
                            .foregroundStyle(item.record.source.color)
                        Text(Self.displayPath(item.directoryPath))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if !item.directoryExists {
                            Label("Missing", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                    }
                    .font(.system(size: 10.5))
                }

                Text(AgentRelativeTime.string(from: item.record.lastModified))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 68, alignment: .trailing)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        (isSelectionMode && isSelected)
                            ? AdeckHighlight.accent.opacity(0.11)
                            : (hovering ? Color.secondary.opacity(0.12) : Color.primary.opacity(0.035))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        (isSelectionMode && isSelected)
                            ? AdeckHighlight.accent.opacity(0.35)
                            : Color.primary.opacity(0.07),
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .lazyAppKitContextMenu { buildContextMenu() }
        .confirmationDialog(
            "Delete this session transcript?",
            isPresented: $confirmDelete
        ) {
            Button("Delete Transcript", role: .destructive) {
                _ = AgentHistoryBatchOperations.deleteTranscripts(for: [item.record])
                AgentSessionCustomTitleStore.shared.removeTitle(for: item.record)
                AgentSessionLaunchProfileStore.shared.removeProfile(for: item.record)
                onDeleted()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the underlying transcript file on disk. This cannot be undone.")
        }
    }

    @MainActor
    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let liveSurface = AgentSessionActions.activeSurface(for: item.record)
        let isCurrentlyActive = liveSurface != nil || item.record.isSyntheticSessionID
        let supportsRemoteOrLocal = !item.record.isRemote || item.record.remoteEndpoint != nil

        if liveSurface != nil {
            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "View in Terminal"),
                symbol: "terminal"
            ) {
                _ = AgentSessionActions.focusLiveSessionInTerminal(
                    agentID: item.record.source.id,
                    sessionID: item.record.id,
                    liveSurfaceID: item.record.boundLiveSurfaceID
                )
            })
            menu.addItem(.separator())
        }

        if let onEnterSelectionMode {
            if isSelectionMode {
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: isSelected
                        ? String(localized: "Deselect")
                        : String(localized: "Select"),
                    symbol: isSelected ? "circle" : "checkmark.circle.fill"
                ) {
                    onToggleSelection?(false)
                })
                if let onExitSelectionMode {
                    menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                        title: String(localized: "Exit Selection"),
                        symbol: "xmark.circle",
                        handler: onExitSelectionMode
                    ))
                }
            } else {
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Select"),
                    symbol: "checkmark.circle",
                    handler: onEnterSelectionMode
                ))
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
                AgentSessionActions.resumeSession(
                    item.record,
                    workingDirectory: workingDirectory,
                    target: .newTerminal
                )
            })
            submenu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Visual Resume"),
                symbol: "sparkles"
            ) {
                AgentSessionActions.resumeSession(
                    item.record,
                    workingDirectory: workingDirectory,
                    target: .visual
                )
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
                AgentSessionActions.forkSession(
                    item.record,
                    workingDirectory: workingDirectory,
                    target: .newTerminal
                )
            })
            submenu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Visual Fork"),
                symbol: "sparkles"
            ) {
                AgentSessionActions.forkSession(
                    item.record,
                    workingDirectory: workingDirectory,
                    target: .visual
                )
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
                for: item.record,
                anchorWindow: AgentSessionHistoryWindowController.shared.window
            )
        })

        menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
            title: String(localized: "Export as Markdown…"),
            symbol: "square.and.arrow.up"
        ) {
            AgentHistoryBatchOperations.exportMarkdown(for: [item.record]) { _ in }
        })

        if !item.record.isRemote,
           AgentHistoryBatchOperations.candidateFilePath(for: item.record.transcriptPath) != nil {
            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Reveal Transcript in Finder"),
                symbol: "folder"
            ) {
                if let transcriptURL = AgentHistoryBatchOperations.resolvedFileURL(for: item.record.transcriptPath) {
                    NSWorkspace.shared.activateFileViewerSelecting([transcriptURL])
                }
            })
        }

        menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
            title: String(localized: "Copy Session ID"),
            symbol: "doc.on.doc"
        ) {
            AgentSessionActions.copySessionID(item.record.id)
        })

        if canResume {
            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Copy Resume Command"),
                symbol: "terminal"
            ) {
                AgentSessionActions.copyResumeCommand(for: item.record)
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
            if !item.record.isRemote && item.directoryExists {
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

        if !isCurrentlyActive && AgentHistoryBatchOperations.canDeleteSession(item.record) {
            menu.addItem(.separator())
            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Delete Transcript"),
                symbol: "trash"
            ) {
                confirmDelete = true
            })
        }

        return menu
    }

    private static func displayPath(_ path: String) -> String {
        guard path.hasPrefix("/") else { return path }
        return (path as NSString).abbreviatingWithTildeInPath
    }
}
