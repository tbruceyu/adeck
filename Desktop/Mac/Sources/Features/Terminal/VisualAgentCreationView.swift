#if os(macOS)
import AppKit
import AdeckCore
import AdeckHUD
import SwiftUI

/// Full-page in-tab Visual Agent Creation Canvas presented before a CLI Agent is launched.
///
/// Mirrors the visual craft of `AgentSessionDetailView` + `AgentDrawerComposerView`:
/// users choose a workspace directory, CLI Agent, optional model / reasoning effort /
/// permission mode, and send their first prompt directly — transitioning seamlessly
/// in-place into the full-page live conversation view.
///
/// Because no Agent is bound yet, no `Terminal` button is shown and both `×` and `⌘W`
/// directly close the tab cleanly.
struct VisualAgentCreationView: View {
    let initialDraft: VisualAgentCreationDraft
    weak var anchorWindow: NSWindow?
    let onDirectoryChanged: (String) -> Void
    let onLaunch: (VisualAgentCreationDraft, String?) -> Void
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(VisualAgentSettings.streamingOutputEnabledKey)
    private var globalStreamingOutputEnabled = VisualAgentSettings.streamingOutputEnabledDefault
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared
    @ObservedObject private var gitBranches = GitBranchObserver.shared
    @StateObject private var composer = AgentComposerController()

    @State private var draft: VisualAgentCreationDraft
    @State private var draftText: String = ""
    @State private var installedAgents: [ALAgent] = []
    @State private var catalog = AgentLiveModelCatalogSnapshot.empty
    @State private var isLoadingCatalog = false
    @State private var isShowingDirectoryPopover = false
    @State private var directorySearchQuery = ""
    @State private var isShowingModelPopover = false
    @State private var modelSearchQuery = ""
    @State private var isShowingCustomModelInput = false
    @State private var customModelDraft = ""
    @State private var customModelFocusTrigger = 0
    @State private var directoryFocusTrigger = 0
    @State private var modelFocusTrigger = 0
    @State private var candidateDirectories: [VisualAgentDirectoryCandidate] = []
    @State private var rankedAgentDirectories: [AgentCommonProjectDirectory] = []
    @State private var currentWorkspaceCanonicalKey: String = ""
    @State private var isRefreshingDirectories = false
    @State private var directoryRefreshToken = 0
    @State private var directoryForceRefresh = false
    @State private var highlightedDirectoryIndex = 0
    @State private var hoveredDirectoryPath: String?
    @State private var hoveredQuickPickPath: String?
    @State private var hoveredAgentID: String?
    @State private var imageLightbox: ConversationImageLightboxState?
    @FocusState private var isDirectorySearchFocused: Bool
    @FocusState private var isModelSearchFocused: Bool
    @FocusState private var isCustomModelFocused: Bool

    private static let fullAccessAmber = Color(red: 0.90, green: 0.68, blue: 0.16)

    init(
        initialDraft: VisualAgentCreationDraft,
        anchorWindow: NSWindow? = nil,
        onDirectoryChanged: @escaping (String) -> Void,
        onLaunch: @escaping (VisualAgentCreationDraft, String?) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.initialDraft = initialDraft
        self.anchorWindow = anchorWindow
        self.onDirectoryChanged = onDirectoryChanged
        self.onLaunch = onLaunch
        self.onClose = onClose
        _draft = State(initialValue: initialDraft)
    }

    private var palette: CodexThreadPalette {
        CodexThreadPalette.forScheme(colorScheme)
    }

    private var selectedAgent: ALAgent {
        installedAgents.first(where: { $0.id == draft.selectedAgentID })
            ?? VisualAgentPreferences.catalogAgent(forAnyID: draft.selectedAgentID)
            ?? installedAgents.first
            ?? ALAgentCatalog.claude
    }

    private var selectedSourceID: String {
        VisualAgentPreferences.canonicalSource(for: selectedAgent).id
    }

    private var isSelectedAgentInstalled: Bool {
        installedAgents.contains(where: { $0.id == selectedAgent.id })
    }

    private var workspacePath: String {
        draft.normalizedWorkingDirectory
    }

    private var canonicalWorkspaceKey: String {
        currentWorkspaceCanonicalKey.isEmpty
            ? CwdMatch.normalize(workspacePath)
            : currentWorkspaceCanonicalKey
    }

    private var abbreviatedWorkspacePath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if workspacePath == home { return "~" }
        if workspacePath.hasPrefix(home + "/") {
            return "~/" + workspacePath.dropFirst(home.count + 1)
        }
        return workspacePath
    }

    private var activeWorkspaceSessionCount: Int {
        candidateDirectories.first(where: { isCurrentCandidate($0) })?.sessionCount ?? 0
    }

    private var candidateDisplayLabels: [String: String] {
        VisualAgentDirectoryCandidate.disambiguatedLabels(for: candidateDirectories)
    }

    private var quickPickDirectories: [VisualAgentDirectoryCandidate] {
        Array(candidateDirectories.prefix(6))
    }

    private var hasRankedSessionDirectories: Bool {
        candidateDirectories.contains(where: { $0.sessionCount > 0 })
    }

    private var workspaceGitBranch: String? {
        gitBranches.branchesByPath[workspacePath]
    }

    private var selectablePermissionModes: [AgentLivePermissionMode] {
        VisualAgentPreferences.selectablePermissionModes(for: selectedAgent)
    }

    private var availableEffortOptions: [ALAgentReasoningEffort] {
        let supported = selectedAgent.supportedReasoningEfforts
        guard !supported.isEmpty else { return [] }
        let explicitModel = draft.selectedModelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        if selectedAgent.kind == .cursor, explicitModel?.isEmpty != false {
            return []
        }
        let baseOptions = ALAgentReasoningEffort.allCases.filter { supported.contains($0) }
        let effectiveModelID = (explicitModel?.isEmpty == false) ? explicitModel : catalog.configuredModelID
        guard let effectiveModelID,
              let matched = catalog.matchingOption(for: effectiveModelID),
              let modelEfforts = matched.supportedEfforts else {
            return baseOptions
        }
        let allowed = Set(modelEfforts.map(\.rawValue))
        return baseOptions.filter { allowed.contains($0.rawValue) }
    }

    private var activeModelDisplayLabel: String {
        if let explicit = draft.selectedModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            if let matched = catalog.matchingOption(for: explicit) {
                return matched.displayName
            }
            if let staticMatch = selectedAgent.models.first(where: { $0.id == explicit }) {
                return staticMatch.displayName
            }
            return explicit
        }
        if let configured = catalog.configuredDisplayName, !configured.isEmpty {
            return "\(configured) · \(String(localized: "Default"))"
        }
        return String(localized: "Default model")
    }

    private var allModelOptions: [AgentLiveModelOption] {
        var options: [AgentLiveModelOption] = [
            AgentLiveModelOption(
                id: "",
                displayName: catalog.configuredDisplayName.map {
                    "\(String(localized: "Default")) (\($0))"
                } ?? String(localized: "Default (agent setting)"),
                subtitle: nil,
                group: .primary,
                supportedEfforts: nil
            ),
        ]
        var seen = Set<String>([""])
        for opt in catalog.options where opt.id.caseInsensitiveCompare("default") != .orderedSame {
            let key = opt.id.lowercased()
            if seen.insert(key).inserted {
                options.append(opt)
            }
        }
        for fallback in selectedAgent.models where !fallback.usesCLIDefault {
            let key = fallback.id.lowercased()
            if seen.insert(key).inserted {
                options.append(AgentLiveModelOption(
                    id: fallback.id,
                    displayName: fallback.displayName,
                    subtitle: nil,
                    group: .primary,
                    supportedEfforts: nil
                ))
            }
        }
        return options
    }

    private var filteredModelOptions: [AgentLiveModelOption] {
        let needle = modelSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return allModelOptions }
        return allModelOptions.filter {
            $0.displayName.lowercased().contains(needle)
                || $0.id.lowercased().contains(needle)
                || ($0.subtitle?.lowercased().contains(needle) ?? false)
        }
    }

    private var filteredCandidateDirectories: [VisualAgentDirectoryCandidate] {
        let needle = directorySearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return candidateDirectories }
        let labels = candidateDisplayLabels
        return candidateDirectories.filter { candidate in
            let label = (labels[candidate.path] ?? candidate.displayName).lowercased()
            return label.contains(needle)
                || candidate.displayName.lowercased().contains(needle)
                || candidate.path.lowercased().contains(needle)
                || candidate.abbreviatedPath().lowercased().contains(needle)
        }
    }

    private var hasPromptContent: Bool {
        composer.hasSubmittableContent(draftText: draftText)
    }

    private var composerPlaceholder: String {
        String(
            format: String(localized: "Message %@ to start… (@ files, ⌘V paste image)"),
            selectedAgent.displayName
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(palette.border).frame(height: 1)

            ScrollView(.vertical) {
                VStack(spacing: 22) {
                    Spacer(minLength: 20)

                    heroSection
                    workspaceCard
                    agentPickerSection

                    if !isSelectedAgentInstalled {
                        noAgentsInstalledNotice
                    }

                    Spacer(minLength: 20)
                }
                .frame(maxWidth: 660)
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvasBg)

            if isSelectedAgentInstalled {
                composerArea
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvasBg)
        .overlay {
            ConversationImageLightboxOverlay(
                state: $imageLightbox,
                onOpenInTab: { item in
                    if let url = item.fileURL {
                        AgentMarkdownHostActions.presentFilePreview(url)
                    }
                },
                onAnnotate: { item, _ in
                    if let matched = composer.attachments.first(where: { $0.id.uuidString == item.id }) {
                        composer.annotatingAttachment = matched
                    }
                }
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("visual-agent-creation-canvas")
        .onAppear {
            refreshInstalledAgents()
            rankedAgentDirectories = VisualAgentDirectoryRankCache.shared.directories
            rebuildCandidateDirectories()
            composer.focusInputTrigger &+= 1
        }
        .onChange(of: initialDraft) { _, updated in
            if updated.normalizedWorkingDirectory != draft.normalizedWorkingDirectory {
                draft.workingDirectory = updated.workingDirectory
                rebuildCandidateDirectories()
            }
        }
        .task(id: directoryRefreshToken) {
            await loadRankedCandidateDirectories(force: directoryForceRefresh)
        }
        .task(id: "\(selectedSourceID)|\(workspacePath)") {
            await loadModelCatalog()
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            AgentBrandIcon(
                source: selectedSourceID,
                size: 18
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "New Agent Session"))
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)

                HStack(spacing: 5) {
                    Text(selectedAgent.displayName)
                    Text(verbatim: "·")
                    Text(draft.workspaceDisplayName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: 11))
                .foregroundStyle(palette.textSecondary)
                .help(workspacePath)
            }

            Spacer(minLength: 8)

            // Unbound creation canvas intentionally omits the Terminal button;
            // clicking × closes the tab cleanly (matching Cmd+W).
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(palette.hoverBg.opacity(0.6))
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(
                ShortcutTooltipFormatter.tooltip(
                    String(localized: "Close Tab"),
                    ghosttyAction: "close_surface",
                    fallback: "⌘W"
                )
            )
            .commandShortcutOverlayBadge(
                ShortcutTooltipFormatter.shortcutDisplay(
                    forGhosttyAction: "close_surface",
                    fallback: "⌘W"
                ),
                style: .overlay,
                alignment: .bottom,
                compact: true,
                offset: CGSize(width: 0, height: 7)
            )
            .accessibilityLabel(String(localized: "Close Tab"))
            .accessibilityIdentifier("visual-agent-creation-close-button")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(palette.headerBg)
    }

    // MARK: - Hero & Configuration Sections

    private var heroSection: some View {
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.cardBg)
                    .frame(width: 52, height: 52)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(palette.border, lineWidth: 1)
                    )
                AgentBrandIcon(source: selectedSourceID, size: 28)
            }

            Text(
                String(
                    format: String(localized: "Start a session with %@"),
                    selectedAgent.displayName
                )
            )
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(palette.textPrimary)
            .multilineTextAlignment(.center)

            Text(
                globalStreamingOutputEnabled
                    ? String(localized: "Replies stream live in this tab — switching back to Terminal is disabled after launch.")
                    : String(localized: "The backing terminal stays hidden until you open it — with the exact same terminal experience.")
            )
            .font(.system(size: 12.5))
            .foregroundStyle(palette.textSecondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var workspaceCard: some View {
        let labels = candidateDisplayLabels
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(String(localized: "Workspace"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                Spacer(minLength: 0)
                if candidateDirectories.count > 1 {
                    Text(
                        String(
                            format: String(localized: "%lld workspaces"),
                            Int64(candidateDirectories.count)
                        )
                    )
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textDim)
                }
            }

            Button {
                rebuildCandidateDirectories()
                directorySearchQuery = ""
                highlightedDirectoryIndex = 0
                isShowingDirectoryPopover.toggle()
                if isShowingDirectoryPopover {
                    directoryFocusTrigger &+= 1
                    if !VisualAgentDirectoryRankCache.shared.hasFreshLiveSnapshot {
                        triggerDirectoryRefresh(force: false)
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(draft.workspaceDisplayName)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                            if let branch = workspaceGitBranch, !branch.isEmpty {
                                Text(branch)
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(
                                        Capsule().fill(AdeckHighlight.softFill(for: colorScheme))
                                    )
                                    .lineLimit(1)
                            }
                        }
                        Text(abbreviatedWorkspacePath)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 8)

                    if activeWorkspaceSessionCount > 0 {
                        Text(sessionCountLabel(activeWorkspaceSessionCount))
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(palette.textDim)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                Capsule().fill(palette.hoverBg.opacity(0.85))
                            )
                            .lineLimit(1)
                    }

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.cardBg)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(palette.border, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(workspacePath)
            .accessibilityIdentifier("visual-agent-workspace-picker")
            .contextMenu {
                Button(String(localized: "Choose Folder…")) {
                    chooseFolderViaPanel()
                }
                Divider()
                Button(String(localized: "Copy Path")) {
                    WorkspaceProjectActions.copyPath(workspacePath)
                }
                Button(String(localized: "Reveal in Finder")) {
                    WorkspaceProjectActions.revealInFinder(URL(fileURLWithPath: workspacePath))
                }
            }
            .popover(isPresented: $isShowingDirectoryPopover, arrowEdge: .bottom) {
                directoryPickerPopover
            }

            if quickPickDirectories.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(quickPickDirectories.enumerated()), id: \.element.id) { index, candidate in
                            quickPickDirectoryPill(
                                candidate,
                                label: labels[candidate.path] ?? candidate.displayName,
                                index: index
                            )
                        }
                    }
                    .padding(.vertical, 1)
                }
                .accessibilityIdentifier("visual-agent-workspace-quick-picks")
            }
        }
    }

    private func quickPickDirectoryPill(
        _ candidate: VisualAgentDirectoryCandidate,
        label: String,
        index: Int
    ) -> some View {
        let isCurrent = isCurrentCandidate(candidate)
        let isHovered = hoveredQuickPickPath == candidate.path
        let tooltip = candidate.sessionCount > 0
            ? "\(candidate.path) (\(sessionCountLabel(candidate.sessionCount)))"
            : candidate.path

        return Button {
            selectDirectory(candidate.path)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isCurrent ? "folder.fill" : "folder")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isCurrent ? AdeckHighlight.foreground(for: colorScheme) : palette.textDim)
                Text(label)
                    .font(.system(size: 11.5, weight: isCurrent ? .semibold : .medium))
                    .foregroundStyle(isCurrent ? palette.textPrimary : palette.textSecondary)
                    .lineLimit(1)
                if candidate.sessionCount > 0 {
                    Text("\(candidate.sessionCount)")
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(isCurrent ? AdeckHighlight.foreground(for: colorScheme) : palette.textDim)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        isCurrent
                            ? AdeckHighlight.softFill(for: colorScheme, prominent: true)
                            : (isHovered ? palette.hoverBg : palette.cardBg)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(
                        isCurrent ? AdeckHighlight.softBorder(for: colorScheme, prominent: true) : palette.border,
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tooltip)
        .onHover { hovering in
            hoveredQuickPickPath = hovering
                ? candidate.path
                : (hoveredQuickPickPath == candidate.path ? nil : hoveredQuickPickPath)
        }
        .contextMenu {
            Button(String(localized: "Select Workspace")) {
                selectDirectory(candidate.path)
            }
            Divider()
            Button(String(localized: "Copy Path")) {
                WorkspaceProjectActions.copyPath(candidate.path)
            }
            Button(String(localized: "Reveal in Finder")) {
                WorkspaceProjectActions.revealInFinder(candidate.url)
            }
        }
        .accessibilityIdentifier("visual-agent-workspace-quick-\(index)")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private var directoryPickerPopover: some View {
        let filtered = filteredCandidateDirectories
        let labels = candidateDisplayLabels

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField(String(localized: "Filter workspaces…"), text: $directorySearchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($isDirectorySearchFocused)
                    .autoFocusOnAppear($isDirectorySearchFocused, trigger: directoryFocusTrigger)
                    .onChange(of: directorySearchQuery) { _, _ in
                        highlightedDirectoryIndex = 0
                    }
                    .onSubmit {
                        selectHighlightedDirectory()
                    }
                    .onKeyPress(.downArrow) {
                        if !filtered.isEmpty {
                            highlightedDirectoryIndex = min(highlightedDirectoryIndex + 1, filtered.count - 1)
                        }
                        return .handled
                    }
                    .onKeyPress(.upArrow) {
                        if !filtered.isEmpty {
                            highlightedDirectoryIndex = max(highlightedDirectoryIndex - 1, 0)
                        }
                        return .handled
                    }

                if isRefreshingDirectories {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.65)
                }

                if !directorySearchQuery.isEmpty {
                    Button {
                        directorySearchQuery = ""
                        highlightedDirectoryIndex = 0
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
                    triggerDirectoryRefresh(force: true)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRefreshingDirectories)
                .help(String(localized: "Refresh workspaces"))
                .accessibilityLabel(String(localized: "Refresh workspaces"))
            }
            .padding(.horizontal, 4)

            if filtered.isEmpty {
                Text(String(localized: "No matching workspaces"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, candidate in
                                directoryPickerRow(
                                    candidate,
                                    label: labels[candidate.path] ?? candidate.displayName,
                                    isHighlighted: index == highlightedDirectoryIndex
                                )
                                .id(candidate.id)
                            }
                        }
                    }
                    .frame(maxHeight: 320)
                    .onChange(of: highlightedDirectoryIndex) { _, newIndex in
                        guard filtered.indices.contains(newIndex) else { return }
                        proxy.scrollTo(filtered[newIndex].id)
                    }
                }
            }

            Divider()

            Button {
                isShowingDirectoryPopover = false
                chooseFolderViaPanel()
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
    }

    private func directoryPickerRow(
        _ candidate: VisualAgentDirectoryCandidate,
        label: String,
        isHighlighted: Bool
    ) -> some View {
        let isCurrent = isCurrentCandidate(candidate)
        let isHovered = hoveredDirectoryPath == candidate.path

        return Button {
            selectDirectory(candidate.path)
            isShowingDirectoryPopover = false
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
            hoveredDirectoryPath = hovering
                ? candidate.path
                : (hoveredDirectoryPath == candidate.path ? nil : hoveredDirectoryPath)
        }
        .contextMenu {
            Button(String(localized: "Select Workspace")) {
                selectDirectory(candidate.path)
                isShowingDirectoryPopover = false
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

    private var agentPickerSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(String(localized: "Agent"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                Spacer(minLength: 0)
                if !installedAgents.isEmpty {
                    Text(
                        String(
                            format: String(localized: "%lld installed"),
                            Int64(installedAgents.count)
                        )
                    )
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textDim)
                }
            }

            if !installedAgents.isEmpty {
                let columns = [GridItem(.adaptive(minimum: 132, maximum: 200), spacing: 8)]
                LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                    ForEach(installedAgents) { agent in
                        agentOptionCard(agent)
                    }
                }
            }
        }
    }

    private func agentOptionCard(_ agent: ALAgent) -> some View {
        let sourceID = VisualAgentPreferences.canonicalSource(for: agent).id
        let isSelected = agent.id == selectedAgent.id
        let isHovered = hoveredAgentID == agent.id

        return Button {
            selectAgent(agent)
        } label: {
            HStack(spacing: 8) {
                AgentBrandIcon(source: sourceID, size: 16)
                Text(agent.displayName)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        isSelected
                            ? AdeckHighlight.softFill(for: colorScheme, prominent: true)
                            : (isHovered ? palette.hoverBg : palette.cardBg)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(
                        isSelected ? AdeckHighlight.softBorder(for: colorScheme, prominent: true) : palette.border,
                        lineWidth: isSelected ? 1.25 : 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredAgentID = hovering ? agent.id : (hoveredAgentID == agent.id ? nil : hoveredAgentID)
        }
        .accessibilityIdentifier("visual-agent-option-\(sourceID)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var noAgentsInstalledNotice: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 22))
                .foregroundStyle(.orange)
            Text(String(localized: "No CLI Agents Installed"))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
            Text(String(localized: "Install Claude Code, Codex, Cursor, TraeCli, Antigravity, Gemini CLI, or OpenCode to launch visual Agent sessions."))
                .font(.system(size: 12))
                .foregroundStyle(palette.textSecondary)
                .multilineTextAlignment(.center)
            Button(String(localized: "Refresh")) {
                refreshInstalledAgents()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(18)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    // MARK: - Bottom Composer

    private var composerArea: some View {
        AgentComposerBaseView(
            controller: composer,
            agentID: selectedSourceID,
            sessionID: "creation-\(selectedSourceID)",
            workingDirectory: workspacePath,
            placeholder: composerPlaceholder,
            palette: palette,
            outerBackground: palette.canvasBg,
            isInteractiveInputMounted: true,
            persistsDraft: false,
            autoFocusOnSessionChange: true,
            allowSlashCommands: false,
            skillPrefix: nil,
            onPreviewImages: { items, index in
                guard let next = ConversationImageLightboxState(items: items, currentIndex: index) else {
                    return
                }
                withAnimation(.easeOut(duration: 0.16)) {
                    imageLightbox = next
                }
            },
            draftText: $draftText,
            onSubmit: { _ in
                submitAndLaunch()
            },
            topContent: {
                if isShowingCustomModelInput {
                    customModelInputRow
                }
            },
            leadingControls: {
                modelPickerButton
                if !availableEffortOptions.isEmpty {
                    effortPickerMenu
                }
                if !selectablePermissionModes.isEmpty {
                    permissionModeMenu
                }
            },
            trailingControls: {
                Button {
                    submitAndLaunch()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(
                            hasPromptContent
                                ? (palette.isDark ? Color.black : Color.white)
                                : palette.textDim
                        )
                        .frame(width: 26, height: 26)
                        .background(
                            Circle().fill(
                                hasPromptContent
                                    ? (palette.isDark ? Color.white : Color.primary)
                                    : palette.hoverBg
                            )
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!hasPromptContent)
                .help(String(localized: "Start session and send (Enter)"))
                .accessibilityIdentifier("visual-agent-launch-button")
            }
        )
    }

    private var modelPickerButton: some View {
        Button {
            modelSearchQuery = ""
            isShowingModelPopover.toggle()
            modelFocusTrigger &+= 1
        } label: {
            HStack(spacing: 4) {
                if isLoadingCatalog {
                    ProgressView().controlSize(.mini).scaleEffect(0.65)
                }
                Text(activeModelDisplayLabel)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 170, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.textDim)
            }
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(palette.hoverBg.opacity(0.65))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(String(localized: "Select model"))
        .popover(isPresented: $isShowingModelPopover, arrowEdge: .top) {
            modelPickerPopover
        }
    }

    private var modelPickerPopover: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField(String(localized: "Search models…"), text: $modelSearchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($isModelSearchFocused)
                    .autoFocusOnAppear($isModelSearchFocused, trigger: modelFocusTrigger)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(filteredModelOptions) { option in
                        let currentID = draft.selectedModelID ?? ""
                        let isSelected = option.id == currentID
                        Button {
                            draft.selectedModelID = option.id.isEmpty ? nil : option.id
                            sanitizeEffortForCurrentModel()
                            isShowingModelPopover = false
                        } label: {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(option.displayName)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if let sub = option.subtitle, !sub.isEmpty {
                                        Text(sub)
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 8)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? AdeckHighlight.softFill(for: colorScheme) : Color.clear)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 220)

            Divider()

            Button {
                isShowingModelPopover = false
                customModelDraft = draft.selectedModelID ?? ""
                isShowingCustomModelInput = true
                customModelFocusTrigger &+= 1
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 11))
                    Text(String(localized: "Custom model…"))
                        .font(.system(size: 11.5, weight: .medium))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(10)
        .frame(width: 270)
    }

    private var customModelInputRow: some View {
        HStack(spacing: 6) {
            TextField(String(localized: "Enter model ID…"), text: $customModelDraft)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5, design: .monospaced))
                .focused($isCustomModelFocused)
                .autoFocusOnAppear($isCustomModelFocused, trigger: customModelFocusTrigger)
                .onSubmit { applyCustomModel() }

            Button(String(localized: "Apply")) {
                applyCustomModel()
            }
            .buttonStyle(.borderedProminent)
            .tint(AdeckHighlight.solidFill(for: colorScheme))
            .controlSize(.mini)

            Button {
                isShowingCustomModelInput = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.cardBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private var effortPickerMenu: some View {
        Menu {
            Button {
                draft.selectedEffort = nil
            } label: {
                if draft.selectedEffort == nil {
                    Label(String(localized: "Default"), systemImage: "checkmark")
                } else {
                    Text(String(localized: "Default"))
                }
            }
            Divider()
            ForEach(availableEffortOptions, id: \.rawValue) { effort in
                let label = effortDisplayTitle(effort)
                Button {
                    draft.selectedEffort = effort
                } label: {
                    if draft.selectedEffort == effort {
                        Label(label, systemImage: "checkmark")
                    } else {
                        Text(label)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.system(size: 10.5))
                Text(draft.selectedEffort.map(effortDisplayTitle) ?? String(localized: "Effort"))
                    .font(.system(size: 11, weight: .medium))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.textDim)
            }
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(palette.hoverBg.opacity(0.65))
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Reasoning effort"))
    }

    private var permissionModeMenu: some View {
        let mode = draft.selectedPermissionMode
        return Menu {
            ForEach(selectablePermissionModes) { option in
                Button {
                    draft.selectedPermissionMode = option
                } label: {
                    if option == mode {
                        Label(option.localizedTitle, systemImage: "checkmark")
                    } else {
                        Label(option.localizedTitle, systemImage: option.iconName)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: mode.iconName)
                    .font(.system(size: 10.5))
                Text(mode.localizedTitle)
                    .font(.system(size: 11, weight: .medium))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(mode.isWarningTint ? Self.fullAccessAmber.opacity(0.8) : palette.textDim)
            }
            .foregroundStyle(mode.isWarningTint ? Self.fullAccessAmber : palette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        mode.isWarningTint
                            ? Self.fullAccessAmber.opacity(0.14)
                            : palette.hoverBg.opacity(0.65)
                    )
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(String(localized: "Permission mode"))
    }

    // MARK: - Actions

    private func refreshInstalledAgents() {
        let detected = VisualAgentPreferences.installedAgents()
        installedAgents = detected
        if !detected.isEmpty, !detected.contains(where: { $0.id == draft.selectedAgentID }) {
            draft.selectedAgentID = VisualAgentPreferences.preferredAgentID(
                explicit: nil,
                installed: detected
            )
        }
    }

    private func selectAgent(_ agent: ALAgent) {
        guard draft.selectedAgentID != agent.id else { return }
        draft.selectedAgentID = agent.id
        draft.selectedModelID = nil
        draft.selectedEffort = nil
        if !VisualAgentPreferences.selectablePermissionModes(for: agent).contains(draft.selectedPermissionMode) {
            draft.selectedPermissionMode = .defaultMode
        }
        isShowingCustomModelInput = false
        VisualAgentPreferences.recordSelectedAgentID(agent.id)
    }

    private func isCurrentCandidate(_ candidate: VisualAgentDirectoryCandidate) -> Bool {
        candidate.canonicalKey == canonicalWorkspaceKey
    }

    private func sessionCountLabel(_ count: Int) -> String {
        if count == 1 {
            return String(localized: "1 session")
        }
        return String(format: String(localized: "%lld sessions"), Int64(count))
    }

    private func rebuildCandidateDirectories() {
        currentWorkspaceCanonicalKey = VisualAgentDirectoryCandidate.canonicalKey(for: workspacePath)
        candidateDirectories = VisualAgentSessionLauncher.immediateCandidateDirectories(
            currentDirectory: workspacePath,
            rankedAgentDirectories: rankedAgentDirectories
        )
        let maxIndex = max(0, filteredCandidateDirectories.count - 1)
        if highlightedDirectoryIndex > maxIndex {
            highlightedDirectoryIndex = maxIndex
        }
    }

    private func triggerDirectoryRefresh(force: Bool) {
        directoryForceRefresh = force
        directoryRefreshToken &+= 1
    }

    private func loadRankedCandidateDirectories(force: Bool) async {
        // Phase 1: Instant SQLite-backed catalog snapshot when memory cache is still empty.
        if !force, rankedAgentDirectories.isEmpty {
            let cached = await VisualAgentDirectoryRankCache.shared.loadCachedIfNeeded()
            guard !Task.isCancelled else { return }
            if !cached.isEmpty {
                rankedAgentDirectories = cached
                rebuildCandidateDirectories()
            }
        }

        // Phase 2: Coalesced background provider scan when cache is cold, stale, or forced.
        if force || !VisualAgentDirectoryRankCache.shared.hasFreshLiveSnapshot {
            isRefreshingDirectories = true
            defer {
                isRefreshingDirectories = false
                directoryForceRefresh = false
            }
            let fresh = await VisualAgentDirectoryRankCache.shared.refreshFromProviders(force: force)
            guard !Task.isCancelled else { return }
            if fresh != rankedAgentDirectories {
                rankedAgentDirectories = fresh
                rebuildCandidateDirectories()
            }
        }
    }

    private func selectHighlightedDirectory() {
        let filtered = filteredCandidateDirectories
        guard !filtered.isEmpty else { return }
        let index = filtered.indices.contains(highlightedDirectoryIndex) ? highlightedDirectoryIndex : 0
        selectDirectory(filtered[index].path)
        isShowingDirectoryPopover = false
    }

    private func selectDirectory(_ path: String) {
        let normalized = VisualAgentDirectoryCandidate.normalizedPath(path)
        guard VisualAgentDirectoryCandidate.canonicalKey(for: normalized) != canonicalWorkspaceKey else {
            return
        }
        draft.workingDirectory = normalized
        onDirectoryChanged(normalized)
        rebuildCandidateDirectories()
    }

    private func chooseFolderViaPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: workspacePath, isDirectory: true)
        panel.prompt = String(localized: "Choose")

        let handleResponse: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            selectDirectory(url.path(percentEncoded: false))
        }

        if let hostWindow = anchorWindow ?? NSApp.keyWindow {
            panel.beginSheetModal(for: hostWindow, completionHandler: handleResponse)
        } else {
            handleResponse(panel.runModal())
        }
    }

    private func applyCustomModel() {
        let trimmed = customModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.selectedModelID = trimmed.isEmpty ? nil : trimmed
        sanitizeEffortForCurrentModel()
        isShowingCustomModelInput = false
    }

    private func sanitizeEffortForCurrentModel() {
        if let effort = draft.selectedEffort,
           !availableEffortOptions.contains(effort) {
            draft.selectedEffort = nil
        }
    }

    private func loadModelCatalog() async {
        isLoadingCatalog = true
        let loaded = await AgentLiveModelCatalogLoader.loadAsync(
            agentID: selectedSourceID,
            workingDirectory: workspacePath
        )
        guard !Task.isCancelled else { return }
        catalog = loaded
        isLoadingCatalog = false
    }

    private func submitAndLaunch() {
        guard isSelectedAgentInstalled, hasPromptContent else { return }
        let composed = composer.composePayload(draftText: draftText)
        guard !composed.payload.isEmpty else { return }
        if !composed.trimmedText.isEmpty {
            composer.recordSentAndClear(trimmedText: composed.trimmedText, draftText: $draftText)
        } else {
            draftText = ""
            composer.attachments.removeAll()
        }
        var launchDraft = draft
        launchDraft.streamingOutputEnabled = globalStreamingOutputEnabled
        onLaunch(launchDraft, composed.payload)
    }

    private func effortDisplayTitle(_ effort: ALAgentReasoningEffort) -> String {
        switch effort {
        case .low: return String(localized: "Low")
        case .medium: return String(localized: "Medium")
        case .high: return String(localized: "High")
        case .xhigh: return String(localized: "XHigh")
        case .max: return String(localized: "Max")
        }
    }
}
#endif
