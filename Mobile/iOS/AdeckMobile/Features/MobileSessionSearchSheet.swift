import SwiftUI

/// Full-screen native iOS global session search sheet covering live Running Agents,
/// Bots, and Historical Agent sessions with scope pills, inline short directory beside
/// title, and highlighted match snippets.
struct MobileSessionSearchSheet: View {
    @ObservedObject var store: MobileStore
    let deviceID: String?
    let onSelectResult: (RemoteUnifiedSessionSearchEntry, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @FocusState private var isSearchFocused: Bool

    @State private var query = ""
    @State private var scope: MobileSessionSearchScope = .all
    @State private var response: RemoteUnifiedSessionSearchResponse?
    @State private var isRemoteSearching = false
    @State private var searchTask: Task<Void, Never>?

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var effectiveResponse: RemoteUnifiedSessionSearchResponse {
        if let response {
            return response
        }
        return makeLocalFallback(for: trimmedQuery)
    }

    private var visibleEntries: [RemoteUnifiedSessionSearchEntry] {
        effectiveResponse.items(for: scope)
    }

    private var groupedBuckets: [(bucket: String, title: String, entries: [RemoteUnifiedSessionSearchEntry])] {
        let items = visibleEntries
        var running: [RemoteUnifiedSessionSearchEntry] = []
        var bots: [RemoteUnifiedSessionSearchEntry] = []
        var history: [RemoteUnifiedSessionSearchEntry] = []
        for entry in items {
            switch entry.bucket {
            case "running": running.append(entry)
            case "bot": bots.append(entry)
            default: history.append(entry)
            }
        }
        var groups: [(String, String, [RemoteUnifiedSessionSearchEntry])] = []
        if !running.isEmpty {
            groups.append(("running", String(localized: "Running Agents"), running))
        }
        if !bots.isEmpty {
            groups.append(("bot", String(localized: "Bots"), bots))
        }
        if !history.isEmpty {
            groups.append(("history", String(localized: "History"), history))
        }
        return groups
    }

    var body: some View {
        VStack(spacing: 0) {
            searchHeader
            scopeStrip
            Rectangle().fill(Theme.hairline).frame(height: 1)
            resultsContent
        }
        .background(Theme.bg.ignoresSafeArea())
        .onAppear {
            response = makeLocalFallback(for: "")
            isSearchFocused = true
            triggerSearch(immediate: true)
        }
        .onDisappear {
            searchTask?.cancel()
            searchTask = nil
        }
        .onChange(of: query) { _, _ in
            // Immediately update from local cache on frame 0, then upgrade with remote E2EE FTS.
            response = makeLocalFallback(for: trimmedQuery)
            triggerSearch(immediate: false)
        }
    }

    private var searchHeader: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Theme.textTertiary)

                TextField(
                    String(localized: "Search running agents, Bots & sessions…"),
                    text: $query
                )
                .font(.system(size: 15))
                .foregroundStyle(Theme.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($isSearchFocused)
                .onSubmit {
                    if let first = visibleEntries.first {
                        select(first)
                    }
                }

                if isRemoteSearching {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(Theme.accent)
                } else if !query.isEmpty {
                    Button {
                        query = ""
                        MobileHaptics.light()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(Theme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .background(Theme.surfaceRaised)
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(isSearchFocused ? Theme.accent.opacity(0.45) : Theme.border, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            Button(String(localized: "Cancel")) {
                dismiss()
            }
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(Theme.accentForeground)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var scopeStrip: some View {
        let counts = effectiveResponse.bucketCounts
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                scopeChip(.all, count: counts.total, showsLiveDot: false)
                scopeChip(.running, count: counts.running, showsLiveDot: true)
                scopeChip(.bot, count: counts.bot, showsLiveDot: false)
                scopeChip(.history, count: counts.history, showsLiveDot: false)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
        }
    }

    private func scopeChip(
        _ target: MobileSessionSearchScope,
        count: Int,
        showsLiveDot: Bool
    ) -> some View {
        let isActive = scope == target
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                scope = target
            }
            MobileHaptics.selection()
        } label: {
            HStack(spacing: 5) {
                if showsLiveDot {
                    Circle()
                        .fill(Theme.success)
                        .frame(width: 6, height: 6)
                }
                Text(target.localizedTitle)
                    .font(.system(size: 13, weight: isActive ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .opacity(0.78)
            }
            .foregroundStyle(isActive ? Theme.accentForeground : Theme.textSecondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(isActive ? Theme.accent.opacity(0.16) : Theme.surfaceRaised)
            .overlay(
                Capsule()
                    .stroke(isActive ? Theme.accent.opacity(0.45) : Theme.border, lineWidth: 1)
            )
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var resultsContent: some View {
        let groups = groupedBuckets
        if groups.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 30))
                    .foregroundStyle(Theme.textTertiary)
                Text(
                    trimmedQuery.isEmpty
                        ? String(localized: "No sessions yet")
                        : String(localized: "No matching sessions")
                )
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
                if !trimmedQuery.isEmpty {
                    Text(String(localized: "Try another keyword or switch scope."))
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textTertiary)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(groups, id: \.bucket) { group in
                        VStack(alignment: .leading, spacing: 7) {
                            HStack(spacing: 6) {
                                if group.bucket == "running" {
                                    Circle()
                                        .fill(Theme.success)
                                        .frame(width: 6, height: 6)
                                }
                                Text(group.title.uppercased())
                                    .font(.system(size: 11, weight: .semibold))
                                    .tracking(0.4)
                                    .foregroundStyle(Theme.textTertiary)
                                Spacer()
                                Text("\(group.entries.count)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .padding(.horizontal, 4)

                            ForEach(group.entries, id: \.uniqueKey) { entry in
                                MobileSessionSearchResultCard(
                                    entry: entry,
                                    query: trimmedQuery,
                                    onTap: { select(entry) }
                                )
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
        }
    }

    private func select(_ entry: RemoteUnifiedSessionSearchEntry) {
        MobileHaptics.selection()
        let activeQuery = trimmedQuery
        dismiss()
        onSelectResult(entry, activeQuery)
    }

    private func makeLocalFallback(for q: String) -> RemoteUnifiedSessionSearchResponse {
        let archived = deviceID.map { store.agents.archivedSessions(for: $0) } ?? []
        return MobileSearchHighlighter.localFallbackSearch(
            query: q,
            deviceID: deviceID,
            liveAgents: store.agents.agents,
            botSessions: store.bots.sessions,
            botProfiles: store.bots.botProfiles,
            archivedSessions: archived
        )
    }

    private func triggerSearch(immediate: Bool) {
        searchTask?.cancel()
        guard let deviceID,
              let api = store.api,
              store.deviceChannel.supportsEncryptedChannel(deviceID: deviceID) else {
            isRemoteSearching = false
            return
        }
        let targetQuery = trimmedQuery
        searchTask = Task {
            if !immediate && !targetQuery.isEmpty {
                try? await Task.sleep(for: .milliseconds(180))
            }
            guard !Task.isCancelled else { return }
            isRemoteSearching = true
            defer { isRemoteSearching = false }
            do {
                if let remote = try await api.searchUnifiedSessions(
                    deviceID: deviceID,
                    query: targetQuery,
                    scope: "all",
                    limit: 50
                ) {
                    guard !Task.isCancelled, trimmedQuery == targetQuery else { return }
                    response = remote
                }
            } catch {
                // Keep instant local fallback silently when remote daemon lacks `sessions.search`.
            }
        }
    }
}

private struct MobileSessionSearchResultCard: View {
    let entry: RemoteUnifiedSessionSearchEntry
    let query: String
    let onTap: () -> Void

    private var hasQuery: Bool { !query.isEmpty }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 9) {
                    identityBadge

                    // Line 1: Highlighted title + inline short directory / Bot name
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(MobileSearchHighlighter.highlightedAttributedString(
                            entry.title,
                            query: query,
                            baseColor: Theme.textPrimary
                        ))
                        .font(.system(size: 14.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)

                        if !entry.inlineTagLabel.isEmpty {
                            Text(entry.inlineTagLabel)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(Theme.textTertiary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if hasQuery && entry.total_hits > 0 {
                        Text("\(entry.total_hits)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Theme.accentForeground)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Theme.accent.opacity(0.15))
                            .overlay(
                                Capsule().stroke(Theme.accent.opacity(0.35), lineWidth: 0.75)
                            )
                            .clipShape(Capsule())
                    } else {
                        Text(Self.relativeTime(entry.lastModifiedDate))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Theme.textTertiary)
                            .fixedSize()
                    }
                }

                if let snippet = entry.snippets.first, !snippet.excerpt.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Text(snippet.roleBadgeTitle)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(roleForeground(snippet.role))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(roleBackground(snippet.role))
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .fixedSize()

                        Text(MobileSearchHighlighter.highlightedAttributedString(
                            snippet.excerpt,
                            query: hasQuery ? query : "",
                            baseColor: Theme.textSecondary
                        ))
                        .font(snippet.isMonospacedCode
                            ? .system(size: 12, design: .monospaced)
                            : .system(size: 13))
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .background(Theme.bg.opacity(0.55))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Theme.surfaceRaised)
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(Theme.border, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var identityBadge: some View {
        VStack(spacing: 2) {
            ZStack {
                if entry.kind == "bot" {
                    BotIcon(size: 16, style: .branded)
                } else {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Theme.accent.opacity(0.14))
                        .overlay(
                            Image(systemName: entry.isTerminalMode ? "terminal" : "sparkles")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Theme.accentForeground)
                        )
                }
            }
            .frame(width: 22, height: 22)
            .overlay(alignment: .bottomLeading) {
                if entry.isAttention {
                    Circle()
                        .fill(Theme.attention)
                        .frame(width: 7, height: 7)
                        .overlay(Circle().stroke(Theme.surfaceRaised, lineWidth: 1.5))
                        .offset(x: -2, y: 2)
                }
            }

            if entry.isWorking {
                HStack(spacing: 2) {
                    ForEach(0..<3, id: \.self) { idx in
                        Circle()
                            .fill(Theme.success.opacity(idx == 1 ? 0.95 : 0.45))
                            .frame(width: 2.8, height: 2.8)
                    }
                }
            }
        }
        .frame(width: 24, height: 26)
    }

    private func roleForeground(_ role: String) -> Color {
        switch role.lowercased() {
        case "user", "bot": return Theme.accentForeground
        case "tool": return Theme.warning
        case "diff": return Theme.success
        default: return Theme.textSecondary
        }
    }

    private func roleBackground(_ role: String) -> Color {
        switch role.lowercased() {
        case "user", "bot": return Theme.accent.opacity(0.14)
        case "tool": return Theme.warning.opacity(0.14)
        case "diff": return Theme.success.opacity(0.14)
        default: return Theme.textTertiary.opacity(0.12)
        }
    }

    private static func relativeTime(_ date: Date) -> String {
        let delta = max(0, Int(Date().timeIntervalSince(date)))
        if delta < 60 { return String(localized: "now") }
        if delta < 3600 { return "\(delta / 60)m" }
        if delta < 86400 { return "\(delta / 3600)h" }
        return "\(delta / 86400)d"
    }
}
