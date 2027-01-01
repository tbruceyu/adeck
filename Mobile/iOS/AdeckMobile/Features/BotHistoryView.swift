import SwiftUI

/// Sidebar cluster grouping a Bot profile with its prioritized visible sessions.
struct CodexBotSidebarCluster: Identifiable, Equatable, Sendable {
    let profile: RemoteBotProfile
    let allSessions: [BotConversationSummary]
    let visibleSessions: [BotConversationSummary]
    let hiddenCount: Int
    let runningCount: Int
    let hasAttention: Bool

    var id: String { profile.id }
}

/// Pure grouping, prioritization, and search helper for the unified sidebar Bots section.
enum CodexBotSidebarGrouper {
    static let defaultMaxVisiblePerBot = 3

    private static let builtInRank: [String: Int] = [
        "assistant": 0,
        "coder": 1,
        "devops": 2,
    ]

    static func build(
        profiles: [RemoteBotProfile],
        sessions: [BotConversationSummary],
        activeSnapshot: BotConversationSnapshot? = nil,
        selectedConversationID: String? = nil,
        searchQuery: String = "",
        maxVisiblePerBot: Int = defaultMaxVisiblePerBot
    ) -> [CodexBotSidebarCluster] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearching = !query.isEmpty

        // Merge configured enabled profiles with any bot IDs present only in sessions.
        var profileByID: [String: RemoteBotProfile] = [:]
        var orderedProfiles: [RemoteBotProfile] = []
        for profile in profiles where profile.enabled {
            let key = profile.id
            if profileByID[key] == nil {
                profileByID[key] = profile
                orderedProfiles.append(profile)
            }
        }
        for session in sessions {
            let botID = session.effectiveBotID
            if profileByID[botID] == nil {
                let fallback = RemoteBotProfile(id: botID, name: botID, title: botID)
                profileByID[botID] = fallback
                orderedProfiles.append(fallback)
            }
        }
        orderedProfiles.sort { lhs, rhs in
            let lRank = builtInRank[lhs.id.lowercased()] ?? 100
            let rRank = builtInRank[rhs.id.lowercased()] ?? 100
            if lRank != rRank { return lRank < rRank }
            let order = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.id < rhs.id
        }

        // Partition sessions by owning Bot ID.
        var sessionsByBot: [String: [BotConversationSummary]] = [:]
        for session in sessions {
            sessionsByBot[session.effectiveBotID, default: []].append(session)
        }

        let liveSnapshotConvID = activeSnapshot?.conversation.id
        let liveSnapshotBotID = activeSnapshot?.conversation.effectiveBotID
        let liveSnapshotRunning = activeSnapshot?.isRunning == true
        let liveSnapshotNeedsAttention = activeSnapshot?.activeRun?.state == .awaitingConfiguration
            || activeSnapshot?.activeRun?.state == .blocked

        var clusters: [CodexBotSidebarCluster] = []
        clusters.reserveCapacity(orderedProfiles.count)

        for profile in orderedProfiles {
            let rawSessions = sessionsByBot[profile.id] ?? []
            let sorted = sortSessions(
                rawSessions,
                liveRunningConversationID: liveSnapshotRunning ? liveSnapshotConvID : nil
            )

            let profileMatches = !isSearching || matchesProfile(profile, query: query)
            let filteredSessions: [BotConversationSummary] = if !isSearching || profileMatches {
                sorted
            } else {
                sorted.filter { matchesSession($0, query: query) }
            }

            if isSearching && !profileMatches && filteredSessions.isEmpty {
                continue
            }

            let limit = isSearching ? filteredSessions.count : max(1, maxVisiblePerBot)
            let visible = pickVisibleSessions(
                from: filteredSessions,
                limit: limit,
                selectedConversationID: selectedConversationID
            )
            let hidden = max(0, filteredSessions.count - visible.count)

            var runningIDs = Set<String>()
            var hasAttention = false
            for session in sorted {
                let state = session.active_run_state
                if session.isLiveRunning || state?.isActive == true {
                    runningIDs.insert(session.id)
                }
                if state == .awaitingConfiguration || state == .blocked || state == .partial {
                    hasAttention = true
                }
            }
            if liveSnapshotBotID == profile.id {
                if liveSnapshotRunning, let convID = liveSnapshotConvID {
                    runningIDs.insert(convID)
                }
                if liveSnapshotNeedsAttention {
                    hasAttention = true
                }
            }

            clusters.append(CodexBotSidebarCluster(
                profile: profile,
                allSessions: filteredSessions,
                visibleSessions: visible,
                hiddenCount: hidden,
                runningCount: runningIDs.count,
                hasAttention: hasAttention
            ))
        }

        return clusters
    }

    static func sortSessions(
        _ sessions: [BotConversationSummary],
        liveRunningConversationID: String? = nil
    ) -> [BotConversationSummary] {
        let keyed = sessions.map { session in
            let isRunning = session.isLiveRunning
                || session.active_run_state?.isActive == true
                || (liveRunningConversationID != nil && session.id == liveRunningConversationID)
            let pinDate = session.pinned_at.flatMap { RemoteAgent.parseISO8601Date($0) } ?? .distantPast
            let activityDate = (session.updated_at ?? session.created_at)
                .flatMap { RemoteAgent.parseISO8601Date($0) } ?? .distantPast
            return (session: session, isRunning: isRunning, pinDate: pinDate, activityDate: activityDate)
        }
        return keyed.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            if lhs.session.pinned != rhs.session.pinned { return lhs.session.pinned }
            if lhs.session.pinned && rhs.session.pinned && lhs.pinDate != rhs.pinDate {
                return lhs.pinDate > rhs.pinDate
            }
            if lhs.activityDate != rhs.activityDate {
                return lhs.activityDate > rhs.activityDate
            }
            return lhs.session.id < rhs.session.id
        }.map(\.session)
    }

    private static func pickVisibleSessions(
        from sorted: [BotConversationSummary],
        limit: Int,
        selectedConversationID: String?
    ) -> [BotConversationSummary] {
        guard sorted.count > limit else { return sorted }
        var slice = Array(sorted.prefix(limit))
        if let selectedConversationID,
           !slice.contains(where: { $0.id == selectedConversationID }),
           let selected = sorted.first(where: { $0.id == selectedConversationID }) {
            if !slice.isEmpty {
                slice[slice.count - 1] = selected
            }
        }
        return slice
    }

    private static func matchesProfile(_ profile: RemoteBotProfile, query: String) -> Bool {
        profile.displayName.localizedCaseInsensitiveContains(query)
            || profile.id.localizedCaseInsensitiveContains(query)
            || (profile.name?.localizedCaseInsensitiveContains(query) == true)
            || (profile.description?.localizedCaseInsensitiveContains(query) == true)
    }

    private static func matchesSession(_ session: BotConversationSummary, query: String) -> Bool {
        (session.title?.localizedCaseInsensitiveContains(query) == true)
            || (session.preview?.localizedCaseInsensitiveContains(query) == true)
            || session.effectiveBotID.localizedCaseInsensitiveContains(query)
    }
}

/// Full searchable, Bot-filterable Bot session history page pushed from the
/// sidebar Bots header, `+N earlier sessions…`, or the inline Bot canvas top bar.
struct BotHistoryView: View {
    @ObservedObject var store: MobileStore
    @ObservedObject private var bots: MobileBotObserver
    let device: RemoteDevice
    let initialBotID: String?
    let onOpenSession: (BotConversationSummary) -> Void
    let onCreateSession: (String) -> Void

    @State private var filterBotID: String?
    @State private var searchQuery = ""
    @State private var renamingSession: BotConversationSummary?
    @State private var renameDraft = ""
    @State private var deletingSession: BotConversationSummary?

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    init(
        store: MobileStore,
        device: RemoteDevice,
        initialBotID: String? = nil,
        onOpenSession: @escaping (BotConversationSummary) -> Void,
        onCreateSession: @escaping (String) -> Void
    ) {
        self.store = store
        self.bots = store.bots
        self.device = device
        self.initialBotID = initialBotID
        self.onOpenSession = onOpenSession
        self.onCreateSession = onCreateSession
        _filterBotID = State(initialValue: initialBotID)
    }

    private var filteredSessions: [BotConversationSummary] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let scoped = bots.sessions.filter { session in
            if let filterBotID, session.effectiveBotID != filterBotID {
                return false
            }
            guard !query.isEmpty else { return true }
            let profileName = profile(for: session.effectiveBotID).displayName
            return (session.title?.localizedCaseInsensitiveContains(query) == true)
                || (session.preview?.localizedCaseInsensitiveContains(query) == true)
                || profileName.localizedCaseInsensitiveContains(query)
                || session.effectiveBotID.localizedCaseInsensitiveContains(query)
        }
        return CodexBotSidebarGrouper.sortSessions(
            scoped,
            liveRunningConversationID: bots.snapshot?.isRunning == true ? bots.snapshot?.conversation.id : nil
        )
    }

    private func profile(for botID: String) -> RemoteBotProfile {
        bots.botProfiles.first(where: { $0.id == botID })
            ?? RemoteBotProfile(id: botID, name: botID, title: botID)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Search & Bot filter bar
            VStack(spacing: 10) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textTertiary)
                    TextField("Filter sessions…", text: $searchQuery)
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.textPrimary)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(Theme.surfaceRaised.opacity(0.85))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 16)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        filterPill(
                            title: String(localized: "All Bots"),
                            isSelected: filterBotID == nil,
                            accent: Theme.accent
                        ) {
                            filterBotID = nil
                            MobileHaptics.selection()
                        }

                        ForEach(bots.botProfiles) { bot in
                            filterPill(
                                title: bot.displayName,
                                isSelected: filterBotID == bot.id,
                                accent: BotVisualStyle.accentColor(for: bot.id),
                                botProfile: bot
                            ) {
                                filterBotID = (filterBotID == bot.id) ? nil : bot.id
                                MobileHaptics.selection()
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            .padding(.top, 10)
            .padding(.bottom, 12)

            Rectangle().fill(Theme.hairline).frame(height: 1)

            if let error = bots.error {
                ErrorBannerView(
                    message: error,
                    onRetry: { bots.refresh() },
                    onDismiss: { bots.dismissError() }
                )
                .padding(.horizontal, 16)
                .padding(.top, 10)
            }

            if filteredSessions.isEmpty {
                ContentUnavailableView(
                    searchQuery.isEmpty
                        ? String(localized: "No sessions yet")
                        : String(localized: "No matching threads"),
                    systemImage: searchQuery.isEmpty ? "clock.arrow.circlepath" : "magnifyingglass",
                    description: Text(
                        searchQuery.isEmpty
                            ? String(localized: "Start a new conversation with a Bot.")
                            : String(localized: "Try a different keyword or Bot filter.")
                    )
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filteredSessions) { session in
                            historyRow(session)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle("Bot Sessions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    bots.refresh()
                    Task { await bots.refreshBotProfiles() }
                    MobileHaptics.light()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel(Text("Refresh"))

                Button {
                    let targetBotID = filterBotID ?? bots.selectedBotID
                    onCreateSession(targetBotID)
                    MobileHaptics.light()
                } label: {
                    if bots.creatingSession {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "square.and.pencil")
                    }
                }
                .disabled(bots.creatingSession || bots.availability != .available)
                .accessibilityLabel(Text("New Session"))
            }
        }
        .task {
            await bots.refreshBotProfiles()
            if bots.sessions.isEmpty && !bots.loading {
                bots.refresh()
            }
        }
        .alert(
            String(localized: "Rename Session"),
            isPresented: Binding(
                get: { renamingSession != nil },
                set: { if !$0 { renamingSession = nil } }
            )
        ) {
            TextField(String(localized: "Session Name"), text: $renameDraft)
            Button(String(localized: "Cancel"), role: .cancel) {
                renamingSession = nil
            }
            Button(String(localized: "Save")) {
                if let target = renamingSession {
                    let nextTitle = renameDraft
                    renamingSession = nil
                    Task { await bots.renameSession(target.id, title: nextTitle) }
                }
            }
        } message: {
            Text("Enter a new name for this Bot session. Leave empty to reset.")
        }
        .alert(
            String(localized: "Delete Session?"),
            isPresented: Binding(
                get: { deletingSession != nil },
                set: { if !$0 { deletingSession = nil } }
            )
        ) {
            Button(String(localized: "Cancel"), role: .cancel) {
                deletingSession = nil
            }
            Button(String(localized: "Delete"), role: .destructive) {
                if let target = deletingSession {
                    deletingSession = nil
                    Task { await bots.deleteSession(target.id) }
                }
            }
        } message: {
            Text("This permanently deletes the session's conversation history.")
        }
    }

    private func filterPill(
        title: String,
        isSelected: Bool,
        accent: Color,
        botProfile: RemoteBotProfile? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let botProfile {
                    BotAvatarBadge(profile: botProfile, size: 16, ringColor: Theme.bg)
                }
                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(isSelected ? accent.opacity(0.16) : Theme.surfaceRaised)
            .clipShape(Capsule())
            .overlay(
                Capsule().stroke(
                    isSelected ? accent.opacity(0.45) : Theme.border,
                    lineWidth: 1
                )
            )
        }
        .buttonStyle(.plain)
    }

    private func historyRow(_ session: BotConversationSummary) -> some View {
        let owner = profile(for: session.effectiveBotID)
        let isSelected = session.id == (bots.selectedConversationID ?? bots.snapshot?.conversation.id)
        let isMutating = bots.mutatingSessionIDs.contains(session.id)
        let isRunning = session.isLiveRunning
            || session.active_run_state?.isActive == true
            || (bots.snapshot?.isRunning == true && bots.snapshot?.conversation.id == session.id)
        let hasAttention = session.active_run_state == .awaitingConfiguration
            || session.active_run_state == .blocked
            || session.active_run_state == .partial

        return HStack(alignment: .top, spacing: 10) {
            Button {
                onOpenSession(session)
                MobileHaptics.selection()
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    BotAvatarBadge(
                        profile: owner,
                        size: 28,
                        isRunning: isRunning,
                        hasAttention: hasAttention,
                        ringColor: Theme.surface
                    )
                    .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            if session.pinned {
                                Image(systemName: "pin.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Theme.accent)
                            }
                            Text(session.hasExplicitTitle ? (session.title ?? "") : String(localized: "New Session"))
                                .font(.system(size: 14, weight: session.hasExplicitTitle ? .semibold : .medium))
                                .foregroundStyle(session.hasExplicitTitle ? Theme.textPrimary : Theme.textTertiary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if isMutating || isRunning {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(Theme.accent)
                            } else if let relative = formattedDate(session.updated_at ?? session.created_at) {
                                Text(relative)
                                    .font(.system(size: 11))
                                    .foregroundStyle(Theme.textTertiary)
                            }
                        }

                        if let preview = session.preview, !preview.isEmpty {
                            Text(preview)
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(2)
                        }

                        HStack(spacing: 6) {
                            Text(owner.displayName)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(BotVisualStyle.accentColor(for: owner.id))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    BotVisualStyle.accentColor(for: owner.id).opacity(0.12),
                                    in: Capsule()
                                )
                            if session.message_count > 0 {
                                Text(String(localized: "\(session.message_count) msgs"))
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Theme.textTertiary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                sessionMenuItems(for: session)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .disabled(isMutating)
            .accessibilityLabel(Text("Session Actions"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            isSelected ? Theme.accent.opacity(0.12) : Theme.surface,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isSelected ? Theme.accent.opacity(0.35) : Theme.border, lineWidth: 1)
        )
        .contextMenu {
            sessionMenuItems(for: session)
        }
    }

    @ViewBuilder
    private func sessionMenuItems(for session: BotConversationSummary) -> some View {
        Button {
            Task { await bots.togglePinSession(session) }
        } label: {
            Label(
                session.pinned ? String(localized: "Unpin") : String(localized: "Pin"),
                systemImage: session.pinned ? "pin.slash" : "pin"
            )
        }
        Button {
            renameDraft = session.title ?? ""
            renamingSession = session
        } label: {
            Label("Rename", systemImage: "pencil")
        }
        Divider()
        Button(role: .destructive) {
            deletingSession = session
        } label: {
            Label("Delete", systemImage: "trash")
        }
        .disabled(session.isLiveRunning)
    }

    private func formattedDate(_ isoString: String?) -> String? {
        guard let isoString,
              let date = RemoteAgent.parseISO8601Date(isoString) else {
            return nil
        }
        let now = Date()
        if date >= now || now.timeIntervalSince(date) < 5 {
            return String(localized: "Just now")
        }
        return Self.relativeFormatter.localizedString(for: date, relativeTo: now)
    }
}
