#if os(macOS)
import AdeckHUD
import AppKit
import SwiftUI

/// Reusable workspace directory picker popover backed by the canonical
/// `VisualAgentDirectoryRankCache` + `VisualAgentSessionLauncher.immediateCandidateDirectories`
/// ranking rule (Agent session counts descending, followed by open tabs and recent history),
/// with live search, keyboard navigation, disambiguated labels, context menus, and a
/// fallback "Choose Folder…" `NSOpenPanel` trigger.
struct RecommendedWorkspaceDirectoryPopover: View {
    /// Currently selected absolute directory path, or `""` when inheriting a default.
    let selectedPath: String
    /// Optional top row allowing users to reset back to an inherited/global default
    /// (e.g. "Global Default" or "Inherit Bot Default"). Omit when `nil`.
    var inheritedDefaultTitle: String?
    var inheritedDefaultSubtitle: String?
    /// Called with a normalized directory path, or `""` when the inherited default row is selected.
    let onSelect: (String) -> Void
    /// Called when the user chooses "Choose Folder…" to open an `NSOpenPanel`.
    let onChooseFolder: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var searchQuery = ""
    @State private var rankedAgentDirectories: [AgentCommonProjectDirectory] = []
    @State private var candidateDirectories: [VisualAgentDirectoryCandidate] = []
    @State private var highlightedIndex = 0
    @State private var hoveredPath: String?
    @State private var hoveredInheritedDefault = false
    @State private var isRefreshing = false
    @State private var refreshToken = 0
    @State private var forceRefresh = false
    @State private var focusTrigger = 0
    @FocusState private var isSearchFocused: Bool

    private var trimmedSelectedPath: String {
        selectedPath.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var selectedCanonicalKey: String? {
        guard !trimmedSelectedPath.isEmpty else { return nil }
        return VisualAgentDirectoryCandidate.canonicalKey(for: trimmedSelectedPath)
    }

    private var candidateDisplayLabels: [String: String] {
        VisualAgentDirectoryCandidate.disambiguatedLabels(for: candidateDirectories)
    }

    private var hasRankedSessionDirectories: Bool {
        candidateDirectories.contains { $0.sessionCount > 0 }
    }

    private var showsInheritedDefaultRow: Bool {
        guard let title = inheritedDefaultTitle, !title.isEmpty else { return false }
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return true }
        if title.lowercased().contains(query) { return true }
        if let subtitle = inheritedDefaultSubtitle, subtitle.lowercased().contains(query) {
            return true
        }
        return false
    }

    private var filteredCandidates: [VisualAgentDirectoryCandidate] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return candidateDirectories }
        let labels = candidateDisplayLabels
        return candidateDirectories.filter { candidate in
            candidate.displayName.lowercased().contains(query)
                || (labels[candidate.path]?.lowercased().contains(query) ?? false)
                || candidate.path.lowercased().contains(query)
                || candidate.abbreviatedPath().lowercased().contains(query)
        }
    }

    var body: some View {
        let filtered = filteredCandidates
        let labels = candidateDisplayLabels

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField(String(localized: "Filter workspaces…"), text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($isSearchFocused)
                    .autoFocusOnAppear($isSearchFocused, trigger: focusTrigger)
                    .onChange(of: searchQuery) { _, _ in
                        highlightedIndex = 0
                    }
                    .onSubmit {
                        selectHighlightedCandidate()
                    }
                    .onKeyPress(.downArrow) {
                        if !filtered.isEmpty {
                            highlightedIndex = min(highlightedIndex + 1, filtered.count - 1)
                        }
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        if !filtered.isEmpty {
                            highlightedIndex = max(highlightedIndex - 1, 0)
                        }
                        return .handled
                    }

                if isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.65)
                }

                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                        highlightedIndex = 0
                        isSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )

            HStack(spacing: 6) {
                Text(
                    hasRankedSessionDirectories
                        ? String(localized: "Sorted by Agent sessions")
                        : String(localized: "Workspace")
                )
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    forceRefresh = true
                    refreshToken &+= 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRefreshing)
                .help(String(localized: "Refresh workspaces"))
                .accessibilityLabel(String(localized: "Refresh workspaces"))
            }
            .padding(.horizontal, 4)

            if showsInheritedDefaultRow, let defaultTitle = inheritedDefaultTitle {
                inheritedDefaultRow(title: defaultTitle, subtitle: inheritedDefaultSubtitle)
            }

            if filtered.isEmpty && !showsInheritedDefaultRow {
                Text(String(localized: "No matching workspaces"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
            } else if !filtered.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, candidate in
                                candidateRow(
                                    candidate,
                                    label: labels[candidate.path] ?? candidate.displayName,
                                    isHighlighted: index == highlightedIndex
                                )
                                .id(candidate.id)
                            }
                        }
                    }
                    .frame(maxHeight: 320)
                    .onChange(of: highlightedIndex) { _, newIndex in
                        guard filtered.indices.contains(newIndex) else { return }
                        proxy.scrollTo(filtered[newIndex].id)
                    }
                }
            }

            Divider()

            Button {
                onChooseFolder()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 11.5, weight: .medium))
                    Text(String(localized: "Choose Folder…"))
                        .font(.system(size: 12, weight: .medium))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .frame(width: 380)
        .onAppear {
            rankedAgentDirectories = VisualAgentDirectoryRankCache.shared.directories
            rebuildCandidates()
            focusTrigger &+= 1
            if !VisualAgentDirectoryRankCache.shared.hasFreshLiveSnapshot {
                forceRefresh = false
                refreshToken &+= 1
            }
        }
        .task(id: refreshToken) {
            await loadRankedCandidates(force: forceRefresh)
        }
    }

    private func inheritedDefaultRow(title: String, subtitle: String?) -> some View {
        let isCurrent = trimmedSelectedPath.isEmpty
        return Button {
            onSelect("")
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11))
                    .foregroundStyle(isCurrent ? AdeckHighlight.foreground(for: colorScheme) : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: isCurrent ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 8)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isCurrent
                            ? AdeckHighlight.softFill(for: colorScheme)
                            : (hoveredInheritedDefault ? Color.primary.opacity(0.07) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredInheritedDefault = hovering
        }
    }

    private func candidateRow(
        _ candidate: VisualAgentDirectoryCandidate,
        label: String,
        isHighlighted: Bool
    ) -> some View {
        let isCurrent = selectedCanonicalKey == candidate.canonicalKey
        let isHovered = hoveredPath == candidate.path

        return Button {
            selectCandidate(candidate.path)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isCurrent ? "folder.fill" : "folder")
                    .font(.system(size: 11))
                    .foregroundStyle(isCurrent ? AdeckHighlight.foreground(for: colorScheme) : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(label)
                        .font(.system(size: 12, weight: isCurrent ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(candidate.abbreviatedPath())
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if candidate.sessionCount > 0 {
                    Text(sessionCountLabel(candidate.sessionCount))
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(isCurrent ? AdeckHighlight.foreground(for: colorScheme) : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(
                                isCurrent
                                    ? AdeckHighlight.softFill(for: colorScheme)
                                    : Color.primary.opacity(0.06)
                            )
                        )
                        .lineLimit(1)
                }
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isCurrent
                            ? AdeckHighlight.softFill(for: colorScheme)
                            : ((isHovered || isHighlighted) ? Color.primary.opacity(0.07) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(candidate.path)
        .onHover { hovering in
            hoveredPath = hovering
                ? candidate.path
                : (hoveredPath == candidate.path ? nil : hoveredPath)
        }
        .contextMenu {
            Button(String(localized: "Select Workspace")) {
                selectCandidate(candidate.path)
            }
            Divider()
            Button(String(localized: "Copy Path")) {
                WorkspaceProjectActions.copyPath(candidate.path)
            }
            Button(String(localized: "Reveal in Finder")) {
                WorkspaceProjectActions.revealInFinder(candidate.url)
            }
        }
    }

    private func sessionCountLabel(_ count: Int) -> String {
        if count == 1 {
            return String(localized: "1 session")
        }
        return String(format: String(localized: "%lld sessions"), Int64(count))
    }

    private func rebuildCandidates() {
        let seedDirectory = trimmedSelectedPath.isEmpty
            ? VisualAgentSessionLauncher.defaultWorkingDirectory()
            : trimmedSelectedPath
        candidateDirectories = VisualAgentSessionLauncher.immediateCandidateDirectories(
            currentDirectory: seedDirectory,
            rankedAgentDirectories: rankedAgentDirectories
        )
        let maxIndex = max(0, filteredCandidates.count - 1)
        if highlightedIndex > maxIndex {
            highlightedIndex = maxIndex
        }
    }

    private func loadRankedCandidates(force: Bool) async {
        if !force, rankedAgentDirectories.isEmpty {
            let cached = await VisualAgentDirectoryRankCache.shared.loadCachedIfNeeded()
            guard !Task.isCancelled else { return }
            if !cached.isEmpty {
                rankedAgentDirectories = cached
                rebuildCandidates()
            }
        }

        if force || !VisualAgentDirectoryRankCache.shared.hasFreshLiveSnapshot {
            isRefreshing = true
            defer {
                isRefreshing = false
                forceRefresh = false
            }
            let fresh = await VisualAgentDirectoryRankCache.shared.refreshFromProviders(force: force)
            guard !Task.isCancelled else { return }
            if fresh != rankedAgentDirectories {
                rankedAgentDirectories = fresh
                rebuildCandidates()
            }
        }
    }

    private func selectHighlightedCandidate() {
        let filtered = filteredCandidates
        guard !filtered.isEmpty else { return }
        let index = filtered.indices.contains(highlightedIndex) ? highlightedIndex : 0
        selectCandidate(filtered[index].path)
    }

    private func selectCandidate(_ path: String) {
        let normalized = VisualAgentDirectoryCandidate.normalizedPath(path)
        ALDirectoryHistory.record(normalized)
        onSelect(normalized)
    }
}
#endif
