import SwiftUI
import UIKit

/// Shared sidebar display preferences persisted across iOS views (Home top-right
/// menu and left sidebar Agents section menu).
enum CodexSidebarPreferences {
    static let hideHistoricalSessionsKey = "adeck.mobile.sidebar.hideHistoricalSessions"
}

/// One session row inside a unified project directory in the iOS left sidebar.
enum CodexSidebarSessionItem: Identifiable, Equatable, Sendable {
    case live(RemoteAgent)
    case history(SavedAgentSessionRecord)

    var id: String {
        switch self {
        case .live(let agent):
            return "live::\(agent.id)"
        case .history(let record):
            return "history::\(record.id)"
        }
    }

    var agent: RemoteAgent {
        switch self {
        case .live(let agent):
            return agent
        case .history(let record):
            return record.agent
        }
    }

    var isLive: Bool {
        if case .live = self { return true }
        return false
    }

    var isHistory: Bool { !isLive }

    var isExecuting: Bool {
        switch self {
        case .live(let agent):
            return agent.status.isActive
        case .history:
            return false
        }
    }

    var promptOrderDate: Date {
        agent.promptOrderDate
    }

    var lastSeenDate: Date {
        switch self {
        case .live(let agent):
            return agent.promptOrderDate
        case .history(let record):
            return max(record.agent.promptOrderDate, record.lastSeenLiveAt)
        }
    }

    var effectivePromptSubmittedAt: String {
        agent.effectivePromptSubmittedAt
    }
}

/// Unified workspace directory combining current live sessions and historical
/// sessions under one folder in the iOS left sidebar.
struct CodexUnifiedDirectoryGroup: Identifiable, Equatable, Sendable {
    let id: String
    let cwd: String?
    let name: String
    let visibleItems: [CodexSidebarSessionItem]
    let allHistoryRecords: [SavedAgentSessionRecord]
    let totalVisibleCandidateCount: Int
    let liveCount: Int

    var hiddenCount: Int {
        max(0, totalVisibleCandidateCount - visibleItems.count)
    }

    var hasActiveThread: Bool {
        visibleItems.contains { $0.isExecuting }
    }

    var hasAttentionThread: Bool {
        visibleItems.contains { $0.isLive && $0.agent.status.needsAttention }
    }
}

/// Pure, testable grouper merging current live sessions and historical sessions
/// into unified project directories with per-directory limits and run-lifetime
/// retention for executing sessions.
enum CodexUnifiedDirectoryGrouper {
    static let generalGroupID = "__general__"
    static let defaultVisiblePerDirectory = 5

    static func matchesRunPinned(
        _ agent: RemoteAgent,
        tokens: Set<String>
    ) -> Bool {
        guard !tokens.isEmpty else { return false }
        if tokens.contains(agent.session_id) || tokens.contains(agent.id) {
            return true
        }
        let stable = agent.stableIdentityTokens
        return !stable.isEmpty && !stable.isDisjoint(with: tokens)
    }

    static func group(
        liveAgents: [RemoteAgent],
        archivedRecords: [SavedAgentSessionRecord],
        runPinnedTokens: Set<String>,
        hideHistory: Bool,
        searchQuery: String,
        normalVisibleLimit: Int = defaultVisiblePerDirectory
    ) -> [CodexUnifiedDirectoryGroup] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !query.isEmpty

        let nonBotLive = liveAgents.filter { !$0.isBotExecutionRecord }
        let nonBotArchived = deduplicateArchived(
            archivedRecords.filter { !$0.agent.isBotExecutionRecord },
            againstLive: nonBotLive
        )

        // Track full historical records per directory (unaffected by hideHistory
        // or the 5-item cap) so tapping the directory history icon always sees all.
        var historyByDir: [String: (cwd: String?, records: [SavedAgentSessionRecord])] = [:]
        for record in nonBotArchived {
            let normalizedCwd = normalizePath(record.agent.cwd)
            let key = normalizedCwd ?? generalGroupID
            var entry = historyByDir[key] ?? (cwd: normalizedCwd, records: [])
            entry.records.append(record)
            historyByDir[key] = entry
        }

        struct Candidate {
            let item: CodexSidebarSessionItem
            let isPinnedExecuting: Bool
            let sortDate: Date
            let lastSeenDate: Date
            let rawPromptAt: String
        }

        var buckets: [String: (cwd: String?, items: [Candidate])] = [:]

        func matchesQuery(_ agent: RemoteAgent) -> Bool {
            guard isSearching else { return true }
            return agent.title.localizedCaseInsensitiveContains(query)
                || agent.taskSummary.localizedCaseInsensitiveContains(query)
                || agent.display_name.localizedCaseInsensitiveContains(query)
                || agent.workspaceName.localizedCaseInsensitiveContains(query)
                || (agent.cwd?.localizedCaseInsensitiveContains(query) == true)
                || (agent.remoteHostLabel?.localizedCaseInsensitiveContains(query) == true)
                || agent.session_id.localizedCaseInsensitiveContains(query)
        }

        for agent in nonBotLive {
            guard matchesQuery(agent) else { continue }
            let normalizedCwd = normalizePath(agent.cwd)
            let key = normalizedCwd ?? generalGroupID
            let pinned = agent.status.isActive || matchesRunPinned(agent, tokens: runPinnedTokens)
            var entry = buckets[key] ?? (cwd: normalizedCwd, items: [])
            entry.items.append(Candidate(
                item: .live(agent),
                isPinnedExecuting: pinned,
                sortDate: agent.promptOrderDate,
                lastSeenDate: agent.promptOrderDate,
                rawPromptAt: agent.effectivePromptSubmittedAt
            ))
            buckets[key] = entry
        }

        for record in nonBotArchived {
            let pinned = matchesRunPinned(record.agent, tokens: runPinnedTokens)
            if hideHistory && !pinned {
                continue
            }
            guard matchesQuery(record.agent) else { continue }
            let normalizedCwd = normalizePath(record.agent.cwd)
            let key = normalizedCwd ?? generalGroupID
            var entry = buckets[key] ?? (cwd: normalizedCwd, items: [])
            entry.items.append(Candidate(
                item: .history(record),
                isPinnedExecuting: pinned,
                sortDate: record.agent.promptOrderDate,
                lastSeenDate: record.lastSeenLiveAt,
                rawPromptAt: record.agent.effectivePromptSubmittedAt
            ))
            buckets[key] = entry
        }

        let concretePaths = Array(Set(
            buckets.values.compactMap(\.cwd) + historyByDir.values.compactMap(\.cwd)
        ))
        let disambiguatedNames = disambiguateLabels(for: concretePaths)

        let keyedGroups = buckets.map { key, value -> (group: CodexUnifiedDirectoryGroup, latestDate: Date, hasLive: Bool) in
            // Canonical ordering inside a directory:
            //   1. Current/live sessions first (stable prompt-time order so running<->idle never jumps)
            //   2. Historical sessions underneath in muted gray (newest first)
            let sortedCandidates = value.items.sorted { lhs, rhs in
                if lhs.item.isLive != rhs.item.isLive {
                    return lhs.item.isLive
                }
                if lhs.sortDate != rhs.sortDate {
                    return lhs.sortDate > rhs.sortDate
                }
                if lhs.lastSeenDate != rhs.lastSeenDate {
                    return lhs.lastSeenDate > rhs.lastSeenDate
                }
                if lhs.rawPromptAt != rhs.rawPromptAt {
                    return lhs.rawPromptAt > rhs.rawPromptAt
                }
                return lhs.item.agent.id < rhs.item.agent.id
            }

            let visibleItems: [CodexSidebarSessionItem]
            if isSearching {
                visibleItems = sortedCandidates.map(\.item)
            } else {
                // Rule: Executing / run-pinned sessions have NO upper limit and
                // never disappear during the current run. Non-pinned sessions
                // fill the remaining slots up to `normalVisibleLimit` (5).
                let pinnedCount = sortedCandidates.reduce(0) { $0 + ($1.isPinnedExecuting ? 1 : 0) }
                let regularBudget = max(0, max(0, normalVisibleLimit) - pinnedCount)
                var regularTaken = 0
                var selected: [CodexSidebarSessionItem] = []
                selected.reserveCapacity(min(sortedCandidates.count, max(pinnedCount, normalVisibleLimit)))

                for candidate in sortedCandidates {
                    if candidate.isPinnedExecuting {
                        selected.append(candidate.item)
                    } else if regularTaken < regularBudget {
                        selected.append(candidate.item)
                        regularTaken += 1
                    }
                }
                visibleItems = selected
            }

            let allDirHistory = sortArchivedNewestFirst(historyByDir[key]?.records ?? [])
            let name: String = if let cwd = value.cwd {
                disambiguatedNames[cwd] ?? leafName(for: cwd)
            } else {
                String(localized: "General")
            }
            let liveCount = sortedCandidates.reduce(0) { $0 + ($1.item.isLive ? 1 : 0) }
            let latestDate = sortedCandidates.map(\.sortDate).max()
                ?? sortedCandidates.map(\.lastSeenDate).max()
                ?? .distantPast

            let group = CodexUnifiedDirectoryGroup(
                id: key,
                cwd: value.cwd,
                name: name,
                visibleItems: visibleItems,
                allHistoryRecords: allDirHistory,
                totalVisibleCandidateCount: sortedCandidates.count,
                liveCount: liveCount
            )
            return (group: group, latestDate: latestDate, hasLive: liveCount > 0)
        }

        return keyedGroups.sorted { lhs, rhs in
            if lhs.latestDate != rhs.latestDate {
                return lhs.latestDate > rhs.latestDate
            }
            if lhs.hasLive != rhs.hasLive {
                return lhs.hasLive
            }
            let nameOrder = lhs.group.name.localizedCaseInsensitiveCompare(rhs.group.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.group.id < rhs.group.id
        }.map(\.group)
    }

    static func sortArchivedNewestFirst(
        _ records: [SavedAgentSessionRecord]
    ) -> [SavedAgentSessionRecord] {
        records.map { record in
            (record: record, date: record.agent.promptOrderDate, raw: record.agent.effectivePromptSubmittedAt)
        }.sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date > rhs.date }
            if lhs.record.lastSeenLiveAt != rhs.record.lastSeenLiveAt {
                return lhs.record.lastSeenLiveAt > rhs.record.lastSeenLiveAt
            }
            if lhs.raw != rhs.raw { return lhs.raw > rhs.raw }
            return lhs.record.agent.id < rhs.record.agent.id
        }.map(\.record)
    }

    static func normalizePath(_ path: String?) -> String? {
        guard var trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    private static func deduplicateArchived(
        _ records: [SavedAgentSessionRecord],
        againstLive liveAgents: [RemoteAgent]
    ) -> [SavedAgentSessionRecord] {
        let liveSessionIDs = Set(liveAgents.map(\.session_id))
        let liveAgentIDs = Set(liveAgents.map(\.id))
        var liveStableTokens = Set<String>()
        for live in liveAgents {
            liveStableTokens.formUnion(live.stableIdentityTokens)
        }

        var result: [SavedAgentSessionRecord] = []
        var seenSessionIDs = Set<String>()
        var seenStableTokens = Set<String>()

        for record in sortArchivedNewestFirst(records) {
            if liveSessionIDs.contains(record.sessionID) || liveAgentIDs.contains(record.agent.id) {
                continue
            }
            let tokens = record.agent.stableIdentityTokens
            if !tokens.isEmpty && !liveStableTokens.isDisjoint(with: tokens) {
                continue
            }
            if liveAgents.contains(where: { $0.representsSameLogicalSession(as: record.agent) }) {
                continue
            }
            if !seenSessionIDs.insert(record.sessionID).inserted {
                continue
            }
            if !tokens.isEmpty && !seenStableTokens.isDisjoint(with: tokens) {
                continue
            }
            seenStableTokens.formUnion(tokens)
            result.append(record)
        }
        return result
    }

    private static func leafName(for path: String) -> String {
        let leaf = URL(fileURLWithPath: path).lastPathComponent
        return leaf.isEmpty ? path : leaf
    }

    private static func disambiguateLabels(for paths: [String]) -> [String: String] {
        var leafCounts: [String: Int] = [:]
        for path in paths {
            leafCounts[leafName(for: path).lowercased(), default: 0] += 1
        }
        var result: [String: String] = [:]
        for path in paths {
            let leaf = leafName(for: path)
            if (leafCounts[leaf.lowercased()] ?? 0) <= 1 {
                result[path] = leaf
            } else {
                let parent = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent
                result[path] = (!parent.isEmpty && parent != "/") ? "\(leaf) · \(parent)" : leaf
            }
        }
        return result
    }
}

// MARK: - Directory All-History Sheet

/// Unified full-history sheet opened from the history icon beside a directory
/// name in the left sidebar. Displays all locally cached/synced historical
/// sessions immediately (works offline too) and merges remote on-disk sessions
/// when the host is online.
struct CodexDirectoryHistorySheet: View {
    @ObservedObject var store: MobileStore
    @ObservedObject private var observer: MobileAgentObserver

    let deviceID: String
    let cwd: String?
    let directoryName: String
    let onSelectSavedSession: (SavedAgentSessionRecord) -> Void
    let onResumeSavedSession: (SavedAgentSessionRecord) -> Void
    let onDeleteSavedSession: (SavedAgentSessionRecord) -> Void
    let onRemoteLaunchStarted: () -> Void
    let onRemoteLaunchFailed: () -> Void
    let onRemoteResumed: () -> Void
    let onSelectRemoteForCompose: ((RemoteHistoricalSessionItem) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var searchQuery = ""
    @State private var selectedAgentFilter: String?
    @State private var remoteItems: [RemoteHistoricalSessionItem] = []
    @State private var isLoadingRemote = false
    @State private var actionError: String?
    @State private var resumingID: String?
    @State private var reloadToken = 0

    init(
        store: MobileStore,
        deviceID: String,
        cwd: String?,
        directoryName: String,
        onSelectSavedSession: @escaping (SavedAgentSessionRecord) -> Void,
        onResumeSavedSession: @escaping (SavedAgentSessionRecord) -> Void,
        onDeleteSavedSession: @escaping (SavedAgentSessionRecord) -> Void,
        onRemoteLaunchStarted: @escaping () -> Void,
        onRemoteLaunchFailed: @escaping () -> Void,
        onRemoteResumed: @escaping () -> Void,
        onSelectRemoteForCompose: ((RemoteHistoricalSessionItem) -> Void)? = nil
    ) {
        self.store = store
        self.observer = store.agents
        self.deviceID = deviceID
        self.cwd = CodexUnifiedDirectoryGrouper.normalizePath(cwd)
        self.directoryName = directoryName
        self.onSelectSavedSession = onSelectSavedSession
        self.onResumeSavedSession = onResumeSavedSession
        self.onDeleteSavedSession = onDeleteSavedSession
        self.onRemoteLaunchStarted = onRemoteLaunchStarted
        self.onRemoteLaunchFailed = onRemoteLaunchFailed
        self.onRemoteResumed = onRemoteResumed
        self.onSelectRemoteForCompose = onSelectRemoteForCompose
    }

    private enum RowEntry: Identifiable {
        case saved(SavedAgentSessionRecord)
        case remote(RemoteHistoricalSessionItem)

        var id: String {
            switch self {
            case .saved(let record): return "saved::\(record.id)"
            case .remote(let item): return "remote::\(item.id)"
            }
        }

        var title: String {
            switch self {
            case .saved(let record): return codexDisplayTitle(for: record.agent)
            case .remote(let item): return item.displayTitle
            }
        }

        var agentDisplayName: String {
            switch self {
            case .saved(let record): return record.agent.display_name
            case .remote(let item): return item.agentDisplayName
            }
        }

        var sourceKey: String {
            switch self {
            case .saved(let record): return record.agent.source.lowercased()
            case .remote(let item): return item.agentID.lowercased()
            }
        }

        var sessionID: String {
            switch self {
            case .saved(let record): return record.sessionID
            case .remote(let item): return item.session.id
            }
        }

        var sortDate: Date {
            switch self {
            case .saved(let record):
                return max(record.agent.promptOrderDate, record.lastSeenLiveAt)
            case .remote(let item):
                return RemoteAgent.parseISO8601Date(item.session.last_modified) ?? .distantPast
            }
        }

        var lastActivityISO: String {
            switch self {
            case .saved(let record): return record.agent.last_activity
            case .remote(let item): return item.session.last_modified
            }
        }
    }

    private var device: RemoteDevice? {
        store.devices.first { $0.id == deviceID }
    }

    private var isHostOnline: Bool {
        device?.online == true
    }

    private var catalog: RemoteAgentCatalog {
        observer.catalogs[deviceID] ?? .empty
    }

    private var resumableAgents: [RemoteAgentCatalogAgent] {
        catalog.agents.filter { RemoteAgent.supportsSessionResume(agentID: $0.id) }
    }

    private var localDirectoryRecords: [SavedAgentSessionRecord] {
        let targetDir = cwd
        let combined = observer.archivedSessions(for: deviceID) + observer.runPinnedFallbackRecords(for: deviceID)
        var seen = Set<String>()
        let filtered = combined.filter { record in
            guard !record.agent.isBotExecutionRecord else { return false }
            guard CodexUnifiedDirectoryGrouper.normalizePath(record.agent.cwd) == targetDir else {
                return false
            }
            return seen.insert(record.sessionID).inserted
        }
        return CodexUnifiedDirectoryGrouper.sortArchivedNewestFirst(filtered)
    }

    private var mergedEntries: [RowEntry] {
        let saved = localDirectoryRecords
        var knownSessionIDs = Set(saved.map(\.sessionID))
        for record in saved {
            knownSessionIDs.formUnion(record.agent.stableIdentityTokens)
        }
        for live in observer.agents where live.device_id == deviceID {
            knownSessionIDs.insert(live.session_id)
            knownSessionIDs.formUnion(live.stableIdentityTokens)
        }

        var entries: [RowEntry] = saved.map { .saved($0) }
        for item in remoteItems {
            let sid = item.session.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sid.isEmpty, !knownSessionIDs.contains(sid) else { continue }
            knownSessionIDs.insert(sid)
            entries.append(.remote(item))
        }
        return entries.sorted { lhs, rhs in
            if lhs.sortDate != rhs.sortDate { return lhs.sortDate > rhs.sortDate }
            return lhs.id < rhs.id
        }
    }

    private var availableAgentFilters: [(key: String, label: String)] {
        var seen = Set<String>()
        var result: [(String, String)] = []
        for entry in mergedEntries {
            if seen.insert(entry.sourceKey).inserted {
                result.append((entry.sourceKey, entry.agentDisplayName))
            }
        }
        return result.sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }

    private var filteredEntries: [RowEntry] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return mergedEntries.filter { entry in
            if let filter = selectedAgentFilter, entry.sourceKey != filter {
                return false
            }
            guard !query.isEmpty else { return true }
            return entry.title.localizedCaseInsensitiveContains(query)
                || entry.agentDisplayName.localizedCaseInsensitiveContains(query)
                || entry.sessionID.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        let referenceNow = Date()
        let filters = availableAgentFilters
        let entries = filteredEntries

        NavigationStack {
            VStack(spacing: 0) {
                if filters.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            filterPill(key: nil, title: String(localized: "All Agents"))
                            ForEach(filters, id: \.key) { pair in
                                filterPill(key: pair.key, title: pair.label)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                    Rectangle().fill(Theme.hairline).frame(height: 1)
                }

                if let actionError {
                    ErrorBannerView(message: actionError, onDismiss: { self.actionError = nil })
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                }

                if entries.isEmpty && isLoadingRemote {
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(Theme.textSecondary)
                        Text("Loading historical sessions…")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if entries.isEmpty {
                    if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ContentUnavailableView(
                            "No historical sessions found",
                            systemImage: "clock.arrow.circlepath",
                            description: Text("Previous closed sessions for this project will appear here.")
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ContentUnavailableView.search(text: searchQuery)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    List {
                        Section {
                            ForEach(entries) { entry in
                                rowView(for: entry, referenceNow: referenceNow)
                                    .listRowBackground(Theme.surface)
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Text(cwd ?? directoryName)
                                    .font(.system(size: 11, design: .monospaced))
                                    .textCase(nil)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                                Spacer(minLength: 4)
                                if isLoadingRemote {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .tint(Theme.textTertiary)
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                    .refreshable {
                        if isHostOnline {
                            observer.syncHistoryIndex(deviceID: deviceID, force: true)
                        }
                        await loadRemoteSessions()
                    }
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(Text(directoryName))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchQuery, prompt: Text("Search historical sessions…"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Close")) { dismiss() }
                }
                if isHostOnline {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            observer.syncHistoryIndex(deviceID: deviceID, force: true)
                            reloadToken += 1
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(isLoadingRemote)
                        .accessibilityLabel(Text("Refresh History"))
                    }
                }
            }
            .task(id: "\(deviceID)::\(cwd ?? "")::\(reloadToken)") {
                await loadRemoteSessions()
            }
        }
    }

    private func filterPill(key: String?, title: String) -> some View {
        let selected = selectedAgentFilter == key
        return Button {
            selectedAgentFilter = key
            MobileHaptics.selection()
        } label: {
            Text(title)
                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                .foregroundStyle(selected ? .white : Theme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    selected ? Theme.accent : Theme.surfaceRaised.opacity(0.85),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func rowView(for entry: RowEntry, referenceNow: Date) -> some View {
        switch entry {
        case .saved(let record):
            savedRow(record, referenceNow: referenceNow)
        case .remote(let item):
            remoteRow(item, referenceNow: referenceNow)
        }
    }

    private func savedRow(_ record: SavedAgentSessionRecord, referenceNow: Date) -> some View {
        let agent = record.agent
        return HStack(alignment: .center, spacing: 10) {
            Button {
                onSelectSavedSession(record)
                dismiss()
                MobileHaptics.selection()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: record.hasCachedDetail ? "doc.text" : "clock")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 16, height: 16)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: codexDisplayTitle(for: agent))
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(2)

                        HStack(spacing: 5) {
                            Text(agent.display_name)
                                .fontWeight(.medium)
                                .foregroundStyle(Theme.textSecondary)
                            if let rel = Self.relativeTimeString(from: agent.last_activity, relativeTo: referenceNow) {
                                Text("·")
                                Text(rel)
                            }
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHostOnline, agent.supportsRemoteResume {
                Button {
                    onResumeSavedSession(record)
                    dismiss()
                    MobileHaptics.light()
                } label: {
                    Label("Resume", systemImage: "play.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5.5)
                        .background(Theme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button {
                onSelectSavedSession(record)
                dismiss()
            } label: {
                Label("Open History", systemImage: "doc.text")
            }
            if isHostOnline, agent.supportsRemoteResume {
                Button {
                    onResumeSavedSession(record)
                    dismiss()
                } label: {
                    Label("Resume Session", systemImage: "play.fill")
                }
            }
            Button {
                UIPasteboard.general.string = record.sessionID
                MobileHaptics.light()
            } label: {
                Label("Copy Session ID", systemImage: "doc.on.doc")
            }
            Divider()
            Button(role: .destructive) {
                onDeleteSavedSession(record)
                MobileHaptics.medium()
            } label: {
                Label("Delete Saved Session", systemImage: "trash")
            }
        }
    }

    private func remoteRow(_ item: RemoteHistoricalSessionItem, referenceNow: Date) -> some View {
        let isResuming = resumingID == item.id
        return HStack(alignment: .center, spacing: 10) {
            Image(systemName: "clock")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 16, height: 16)

            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.displayTitle)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)

                HStack(spacing: 5) {
                    Text(item.agentDisplayName)
                        .fontWeight(.medium)
                        .foregroundStyle(Theme.textSecondary)
                    if let rel = Self.relativeTimeString(from: item.session.last_modified, relativeTo: referenceNow) {
                        Text("·")
                        Text(rel)
                    }
                    Text("·")
                    Text(verbatim: item.shortSessionID)
                        .font(.system(size: 10.5, design: .monospaced))
                }
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                Task { await resumeRemoteItem(item) }
            } label: {
                Group {
                    if isResuming {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                            .frame(minWidth: 52)
                    } else {
                        Label("Resume", systemImage: "play.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5.5)
                .background(Theme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(resumingID != nil)
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button {
                Task { await resumeRemoteItem(item) }
            } label: {
                Label("Resume Now", systemImage: "play.fill")
            }
            if let onSelectRemoteForCompose {
                Button {
                    onSelectRemoteForCompose(item)
                    dismiss()
                } label: {
                    Label("Resume with Prompt…", systemImage: "text.bubble")
                }
            }
            Button {
                UIPasteboard.general.string = item.session.id
                MobileHaptics.light()
            } label: {
                Label("Copy Session ID", systemImage: "doc.on.doc")
            }
        }
    }

    private func loadRemoteSessions() async {
        guard isHostOnline, let targetCwd = cwd, !targetCwd.isEmpty, !resumableAgents.isEmpty else {
            return
        }
        isLoadingRemote = true
        defer { isLoadingRemote = false }

        let targetDevice = deviceID
        let agentObserver = observer
        let targets = resumableAgents

        let tasks: [Task<[RemoteHistoricalSessionItem], Never>] = targets.map { agent in
            let agentID = agent.id
            let displayName = agent.display_name
            return Task { @MainActor in
                do {
                    let list = try await agentObserver.sessions(
                        deviceID: targetDevice,
                        agentID: agentID,
                        cwd: targetCwd
                    )
                    return list.map {
                        RemoteHistoricalSessionItem(
                            agentID: agentID,
                            agentDisplayName: displayName,
                            cwd: targetCwd,
                            session: $0
                        )
                    }
                } catch {
                    return []
                }
            }
        }

        var collected: [RemoteHistoricalSessionItem] = []
        for task in tasks {
            if Task.isCancelled {
                tasks.forEach { $0.cancel() }
                return
            }
            collected.append(contentsOf: await task.value)
        }
        remoteItems = RemoteHistoricalSessionItem.sortNewestFirst(collected)
    }

    private func resumeRemoteItem(_ item: RemoteHistoricalSessionItem) async {
        guard resumingID == nil else { return }
        resumingID = item.id
        actionError = nil
        onRemoteLaunchStarted()
        do {
            try await observer.launch(
                deviceID: deviceID,
                agentID: item.agentID,
                modelID: "",
                cwd: item.cwd,
                task: "",
                mode: "default",
                resumeSessionID: item.session.id,
                reasoningEffort: nil,
                allowEmptyTask: true
            )
            MobileHaptics.success()
            onRemoteResumed()
            dismiss()
        } catch {
            onRemoteLaunchFailed()
            actionError = error.localizedDescription
            MobileHaptics.error()
        }
        resumingID = nil
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    private static func relativeTimeString(from iso: String, relativeTo now: Date) -> String? {
        guard let date = RemoteAgent.parseISO8601Date(iso),
              date.timeIntervalSince1970 > 946_684_800 else {
            return nil
        }
        return relativeFormatter.localizedString(for: date, relativeTo: now)
    }
}
