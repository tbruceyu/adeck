#if os(macOS)
import AppKit
import AdeckHUD
import SwiftUI

/// Live debugging inspector for AdeckDaemon's internal coordinator turns,
/// dispatched sub-agents (workers), active tools, output tails,
/// and daemon event stream. Shown only when enabled in Settings → AdeckDaemon.
struct AdeckDaemonDebugPanelView: View {
    enum Scope: String, CaseIterable, Identifiable {
        case currentSession
        case allSessions

        var id: String { rawValue }
    }

    let isDockedDrawer: Bool
    let currentSessionID: String?
    let onInspectDispatch: (String) -> Void
    let onSteerDispatch: (String) -> Void
    let onFollowupDispatch: (String) -> Void
    let onCopyAttachCommand: (String) -> Void
    let onStopDispatch: (String) -> Void
    let onReplyAttention: (String) -> Void
    let onResolveAttention: (String, Bool) -> Void
    var onCloseDrawer: (() -> Void)? = nil
    var onOpenFullScreen: (() -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var debugStore = AdeckDaemonDebugStore.shared
    @ObservedObject private var adeckDaemonStore = AdeckDaemonStore.shared
    @ObservedObject private var daemon = AdeckDaemonSupervisor.shared

    @State private var consumerID = UUID()
    @State private var scope: Scope = .allSessions
    @State private var expandedDispatchIDs: Set<String> = []
    @State private var expandedEventIDs: Set<UUID> = []
    @State private var eventCategory: AdeckDaemonDebugEventCategory = .all
    @State private var eventSearchQuery = ""
    @State private var isEventSearchVisible = false
    @State private var searchFocusTrigger = 0
    @FocusState private var isEventSearchFocused: Bool

    private var effectiveSessionFilterID: String? {
        scope == .currentSession ? currentSessionID : nil
    }

    private var visibleCoordinatorTurns: [AdeckDaemonCoordinatorDebugState] {
        AdeckDaemonDebugPanelLogic.sortedCoordinatorTurns(
            debugStore.coordinatorTurns,
            scopedToSessionID: effectiveSessionFilterID
        )
    }

    private var visibleDispatches: [AdeckDaemonDebugDispatch] {
        AdeckDaemonDebugPanelLogic.sortedDispatches(
            debugStore.dispatches,
            scopedToSessionID: effectiveSessionFilterID
        )
    }

    private var visibleAttentions: [AdeckDaemonClient.DaemonAttention] {
        guard let filterID = effectiveSessionFilterID, !filterID.isEmpty else {
            return adeckDaemonStore.openAttentions
        }
        return adeckDaemonStore.openAttentions.filter {
            $0.sessionID == nil || $0.sessionID == filterID
        }
    }

    private var visibleEvents: [AdeckDaemonDebugEvent] {
        AdeckDaemonDebugPanelLogic.filteredEvents(
            debugStore.events,
            category: eventCategory,
            searchQuery: eventSearchQuery,
            scopedToSessionID: effectiveSessionFilterID
        )
    }

    private var activeCount: Int {
        visibleCoordinatorTurns.filter(\.isActive).count
            + visibleDispatches.filter(\.isActiveState).count
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if let error = debugStore.lastFetchError, !error.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.12))
                Divider()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    coordinatorSection
                    subAgentsSection
                    if !visibleAttentions.isEmpty {
                        attentionsSection
                    }
                    eventLogSection
                }
                .padding(12)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            debugStore.registerVisibleConsumer(consumerID)
            adeckDaemonStore.refreshDispatches()
            adeckDaemonStore.refreshAttentions()
        }
        .onDisappear {
            debugStore.unregisterVisibleConsumer(consumerID)
        }
        .onExitCommand {
            if isEventSearchVisible {
                eventSearchQuery = ""
                isEventSearchVisible = false
                isEventSearchFocused = false
            } else {
                onCloseDrawer?()
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "ladybug.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.orange)

                Text(String(localized: "Adeck Daemon Debug"))
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)

                statusCountBadge

                Spacer(minLength: 4)

                Button {
                    debugStore.refreshNow()
                    adeckDaemonStore.refreshDispatches()
                    adeckDaemonStore.refreshAttentions()
                } label: {
                    if debugStore.isRefreshing {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Refresh (⌘R)"))
                .keyboardShortcut("r", modifiers: .command)

                if isDockedDrawer, let onOpenFullScreen {
                    Button(action: onOpenFullScreen) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Expand Debug View"))
                }

                if isDockedDrawer, let onCloseDrawer {
                    Button(action: onCloseDrawer) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Close Debug Panel"))
                }
            }

            HStack(spacing: 8) {
                Picker(String(localized: "Scope"), selection: $scope) {
                    Text(String(localized: "All")).tag(Scope.allSessions)
                    Text(String(localized: "Current Session")).tag(Scope.currentSession)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 200)
                .disabled(currentSessionID == nil && scope == .allSessions)

                Spacer(minLength: 4)

                if let refreshed = debugStore.lastRefreshedAt {
                    Text(verbatim: Self.timeFormatter.string(from: refreshed))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var statusCountBadge: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(activeCount > 0 ? Color.green : (daemon.status.isRunning ? Color.secondary.opacity(0.6) : Color.orange))
                .frame(width: 6, height: 6)
            Text(
                activeCount > 0
                    ? String(format: String(localized: "%lld active"), Int64(activeCount))
                    : (daemon.status.isRunning ? String(localized: "Idle") : String(localized: "Offline"))
            )
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(activeCount > 0 ? .primary : .secondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(
            Capsule().fill(
                activeCount > 0
                    ? Color.green.opacity(colorScheme == .dark ? 0.18 : 0.12)
                    : Color.primary.opacity(0.06)
            )
        )
    }

    // MARK: - Section 1: Internal Coordinator

    private var coordinatorSection: some View {
        let trailing: String = {
            if let pidLabel = daemonPIDLabel {
                return "\(pidLabel) · \(visibleCoordinatorTurns.count)"
            }
            return "\(visibleCoordinatorTurns.count)"
        }()
        return VStack(alignment: .leading, spacing: 6) {
            sectionTitle(
                String(localized: "Internal Coordinator"),
                icon: "cpu",
                trailing: trailing
            )

            if visibleCoordinatorTurns.isEmpty {
                Text(
                    scope == .currentSession
                        ? String(localized: "No coordinator turns in this session yet.")
                        : String(localized: "No coordinator turns observed yet. Turns from Mac, Feishu, WeChat, and Cron appear here.")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(cardBackground)
                .overlay(cardBorder(active: false))
            } else {
                VStack(spacing: 8) {
                    ForEach(visibleCoordinatorTurns.prefix(8)) { coord in
                        coordinatorTurnCard(coord)
                    }
                }
            }
        }
    }

    private func coordinatorTurnCard(_ coord: AdeckDaemonCoordinatorDebugState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                AgentBrandIcon(source: coord.coordinatorCLI, size: 15)
                Text(verbatim: coord.coordinatorCLI)
                    .font(.system(size: 12, weight: .semibold))
                if let model = coord.model, !model.isEmpty {
                    Text(verbatim: model)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                channelBadge(coord.channelKind, label: coord.channelDisplayLabel)
                Spacer(minLength: 4)
                if coord.isActive {
                    Button {
                        AdeckDaemonStore.shared.cancelConversationRun(coord.sessionID)
                    } label: {
                        Label(String(localized: "Stop"), systemImage: "stop.fill")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .controlSize(.mini)
                    .help(String(localized: "Stop this running turn"))
                }
                phasePill(coord.phase)
            }

            HStack(spacing: 6) {
                Text(verbatim: "#\(coord.shortSessionID)")
                if let pid = coord.pid {
                    Text(verbatim: "PID \(pid)")
                }
                if coord.resumed {
                    Text(verbatim: "resumed")
                }
                if let exitCode = coord.exitCode, exitCode != 0 {
                    Text(verbatim: "exit \(exitCode)")
                        .foregroundStyle(.red)
                }
                if !coord.sessionTitle.isEmpty {
                    Text(verbatim: coord.sessionTitle)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(.secondary)

            if !coord.promptPreview.isEmpty {
                Text(verbatim: coord.promptPreview)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(2)
                    .textSelection(.enabled)
            }

            if let status = coord.statusText, !status.isEmpty {
                HStack(spacing: 5) {
                    if coord.isActive {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(status)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
            }

            if let error = coord.lastError, !error.isEmpty {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }

            HStack(spacing: 10) {
                let workspaceName = coord.workspaceBasename
                if !workspaceName.isEmpty {
                    Text(verbatim: workspaceName)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .help(coord.workspacePath ?? workspaceName)
                }
                if coord.outputCharCount > 0 {
                    Text(String(format: String(localized: "%lld chars"), Int64(coord.outputCharCount)))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(verbatim: Self.timeFormatter.string(from: coord.updatedAt))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .background(cardBackground)
        .overlay(cardBorder(active: coord.isActive))
        .contextMenu {
            if coord.isActive {
                Button(role: .destructive) {
                    AdeckDaemonStore.shared.cancelConversationRun(coord.sessionID)
                } label: {
                    Label(String(localized: "Stop Turn"), systemImage: "stop.circle")
                }
                Divider()
            }
            Button(String(localized: "Copy Session ID")) {
                copyToPasteboard(coord.sessionID)
            }
            Button(String(localized: "Copy Run ID")) {
                copyToPasteboard(coord.runID)
            }
            if !coord.promptPreview.isEmpty {
                Button(String(localized: "Copy Prompt")) {
                    copyToPasteboard(coord.promptPreview)
                }
            }
            if let workspace = coord.workspacePath, !workspace.isEmpty {
                Button(String(localized: "Copy Workspace Path")) {
                    copyToPasteboard(workspace)
                }
            }
        }
    }

    private func channelBadge(_ channelKind: String, label: String) -> some View {
        let tint: Color = {
            switch channelKind.lowercased() {
            case "feishu_cli": return .teal
            case "wechat_claw": return .green
            case "cron": return .orange
            case "mac_client": return AdeckHighlight.foreground
            default: return .secondary
            }
        }()
        return Text(verbatim: label)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.14), in: Capsule())
    }

    private var daemonPIDLabel: String? {
        if case .running(_, let pid) = daemon.status, let pid {
            return "PID \(pid)"
        }
        return nil
    }

    // MARK: - Section 2: Internal Sub-Agents (Dispatches)

    private var subAgentsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle(
                String(localized: "Internal Sub-Agents"),
                icon: "bolt.horizontal.circle",
                trailing: "\(visibleDispatches.count)"
            )

            if visibleDispatches.isEmpty {
                Text(
                    scope == .currentSession
                        ? String(localized: "No sub-agents dispatched in this session yet.")
                        : String(localized: "No sub-agents dispatched yet. Worker agents spawned by Adeck Daemon appear here with live tool status and output.")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(cardBackground)
                .overlay(cardBorder(active: false))
            } else {
                VStack(spacing: 8) {
                    ForEach(visibleDispatches) { summary in
                        let item = debugStore.mergedDispatch(summary)
                        subAgentCard(item)
                    }
                }
            }
        }
    }

    private func subAgentCard(_ item: AdeckDaemonDebugDispatch) -> some View {
        let isExpanded = expandedDispatchIDs.contains(item.id)
        return VStack(alignment: .leading, spacing: 7) {
            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    if isExpanded {
                        expandedDispatchIDs.remove(item.id)
                    } else {
                        expandedDispatchIDs.insert(item.id)
                        debugStore.fetchDispatchDetail(id: item.id)
                    }
                }
            } label: {
                HStack(alignment: .center, spacing: 7) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)

                    AgentBrandIcon(source: item.executor, size: 15)

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(verbatim: item.disambiguatedTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 6) {
                            Text(verbatim: "#\(item.shortID)")
                            if let pid = item.pid {
                                Text(verbatim: "PID \(pid)")
                            }
                            if let surface = item.surface, !surface.isEmpty {
                                Text(verbatim: surface)
                            }
                            if let attempt = item.attempt, attempt > 1 {
                                Text(String(format: String(localized: "attempt %lld"), Int64(attempt)))
                            }
                            if let exitCode = item.exitCode {
                                Text(verbatim: "exit \(exitCode)")
                                    .foregroundStyle(exitCode == 0 ? Color.secondary : Color.red)
                            }
                        }
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 4)

                    dispatchStatePill(item.state)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Current activity line: active tool + live progress note / summary
            if let tool = item.currentTool, !tool.isEmpty {
                HStack(spacing: 5) {
                    if item.isActiveState {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(AdeckHighlight.foreground)
                    Text(verbatim: tool)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(AdeckHighlight.foreground)
                        .lineLimit(1)
                    if let note = item.progressNote, !note.isEmpty {
                        Text(verbatim: "· \(note)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            } else if let note = item.progressNote ?? item.summary ?? item.stopReason, !note.isEmpty {
                Text(note)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(isExpanded ? 6 : 2)
                    .textSelection(.enabled)
            }

            // Expanded inline diagnostics: prompt, paths, CLI session ID, diff, live tail output
            if isExpanded {
                Divider().opacity(0.5)

                VStack(alignment: .leading, spacing: 6) {
                    if let cliSession = item.cliSessionID, !cliSession.isEmpty {
                        debugKeyValueRow(label: String(localized: "CLI Session"), value: cliSession)
                    }
                    if let tmux = item.tmuxSession, !tmux.isEmpty {
                        debugKeyValueRow(label: String(localized: "tmux"), value: tmux)
                    }
                    debugKeyValueRow(label: String(localized: "Workspace"), value: item.workspacePath)
                    if let worktree = item.worktreePath, !worktree.isEmpty, worktree != item.workspacePath {
                        debugKeyValueRow(label: String(localized: "Worktree"), value: worktree)
                    }
                    if let prompt = item.prompt, !prompt.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(localized: "Task Prompt"))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text(prompt)
                                .font(.system(size: 11))
                                .foregroundStyle(.primary)
                                .lineLimit(5)
                                .textSelection(.enabled)
                        }
                    }
                    if let diff = item.diffStat, !diff.isEmpty {
                        Text(verbatim: diff)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                    }
                    if let tail = item.tailOutput, !tail.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(String(localized: "Live Output Tail"))
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    copyToPasteboard(tail)
                                } label: {
                                    Label(String(localized: "Copy"), systemImage: "doc.on.doc")
                                        .font(.system(size: 10))
                                }
                                .buttonStyle(.borderless)
                            }
                            ScrollView {
                                Text(verbatim: tail)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(6)
                            }
                            .frame(maxHeight: 150)
                            .background(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.045), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }

                HStack(spacing: 6) {
                    Button(String(localized: "Inspect")) {
                        onInspectDispatch(item.id)
                    }
                    .controlSize(.mini)

                    if item.isActiveState {
                        Button(String(localized: "Steer")) {
                            onSteerDispatch(item.id)
                        }
                        .controlSize(.mini)

                        Button(String(localized: "Stop"), role: .destructive) {
                            onStopDispatch(item.id)
                        }
                        .controlSize(.mini)
                    } else {
                        Button(String(localized: "Follow-up")) {
                            onFollowupDispatch(item.id)
                        }
                        .controlSize(.mini)
                    }

                    Spacer()

                    Button(String(localized: "Copy Attach Command")) {
                        onCopyAttachCommand(item.id)
                    }
                    .controlSize(.mini)
                }
                .padding(.top, 2)
            }
        }
        .padding(10)
        .background(cardBackground)
        .overlay(cardBorder(active: item.isActiveState))
        .contextMenu {
            Button(String(localized: "Inspect Output & Diff")) {
                onInspectDispatch(item.id)
            }
            if item.isActiveState {
                Button(String(localized: "Steer Worker")) {
                    onSteerDispatch(item.id)
                }
                Button(String(localized: "Stop"), role: .destructive) {
                    onStopDispatch(item.id)
                }
            } else {
                Button(String(localized: "Follow-up Prompt")) {
                    onFollowupDispatch(item.id)
                }
            }
            Button(String(localized: "Copy Attach Command")) {
                onCopyAttachCommand(item.id)
            }
            Divider()
            Button(String(localized: "Copy Dispatch ID")) {
                copyToPasteboard(item.id)
            }
            if let cliSession = item.cliSessionID, !cliSession.isEmpty {
                Button(String(localized: "Copy CLI Session ID")) {
                    copyToPasteboard(cliSession)
                }
            }
            Button(String(localized: "Copy Workspace Path")) {
                copyToPasteboard(item.workspacePath)
            }
            if let tail = item.tailOutput, !tail.isEmpty {
                Button(String(localized: "Copy Tail Output")) {
                    copyToPasteboard(tail)
                }
            }
            if item.targetID == "local", FileManager.default.fileExists(atPath: item.workspacePath) {
                Divider()
                Button(String(localized: "Reveal in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.workspacePath)])
                }
            }
        }
    }

    // MARK: - Section 3: Open Attentions

    private var attentionsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle(
                String(localized: "Pending Sub-Agent Approvals"),
                icon: "hand.raised.fill",
                trailing: "\(visibleAttentions.count)"
            )

            VStack(spacing: 6) {
                ForEach(visibleAttentions) { attention in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: "hand.raised.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text(attention.title)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(2)
                        }
                        if let detail = attention.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                                .textSelection(.enabled)
                        }
                        HStack(spacing: 6) {
                            Button(String(localized: "Reply")) {
                                onReplyAttention(attention.id)
                            }
                            .controlSize(.mini)
                            Button(String(localized: "Deny")) {
                                onResolveAttention(attention.id, false)
                            }
                            .controlSize(.mini)
                            Button(String(localized: "Allow")) {
                                onResolveAttention(attention.id, true)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(colorScheme == .dark ? 0.14 : 0.08), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.orange.opacity(0.30), lineWidth: 0.75)
                    )
                }
            }
        }
    }

    // MARK: - Section 4: Live Event Log

    private var eventLogSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                sectionTitle(
                    String(localized: "Event Stream"),
                    icon: "list.bullet.rectangle.portrait",
                    trailing: "\(visibleEvents.count)"
                )

                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        isEventSearchVisible.toggle()
                        if isEventSearchVisible {
                            searchFocusTrigger &+= 1
                        } else {
                            eventSearchQuery = ""
                            isEventSearchFocused = false
                        }
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(isEventSearchVisible ? AdeckHighlight.foreground : Color.secondary)
                }
                .buttonStyle(.borderless)
                .help(String(localized: "Search Events"))

                if !debugStore.events.isEmpty {
                    Button {
                        debugStore.clearEvents()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Clear Events"))
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    eventFilterChip(.all, title: String(localized: "All"))
                    eventFilterChip(.dispatch, title: String(localized: "Sub-Agents"))
                    eventFilterChip(.coordinator, title: String(localized: "Coordinator"))
                    eventFilterChip(.hook, title: String(localized: "Hooks"))
                    eventFilterChip(.attention, title: String(localized: "Approvals"))
                }
            }

            if isEventSearchVisible {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(String(localized: "Filter events, tools, IDs…"), text: $eventSearchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .focused($isEventSearchFocused)
                        .autoFocusOnAppear($isEventSearchFocused, trigger: searchFocusTrigger)
                    if !eventSearchQuery.isEmpty {
                        Button {
                            eventSearchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6))
            }

            if visibleEvents.isEmpty {
                Text(String(localized: "No events captured yet."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardBackground)
                    .overlay(cardBorder(active: false))
            } else {
                LazyVStack(spacing: 4) {
                    ForEach(visibleEvents.prefix(80)) { event in
                        eventRow(event)
                    }
                }
            }
        }
    }

    private func eventFilterChip(_ category: AdeckDaemonDebugEventCategory, title: String) -> some View {
        let selected = eventCategory == category
        return Button {
            eventCategory = category
        } label: {
            Text(title)
                .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? AdeckHighlight.foreground : Color.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(
                        selected ? AdeckHighlight.accent.opacity(0.15) : Color.primary.opacity(0.05)
                    )
                )
        }
        .buttonStyle(.plain)
    }

    private func eventRow(_ event: AdeckDaemonDebugEvent) -> some View {
        let expanded = expandedEventIDs.contains(event.id)
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.12)) {
                    if expanded {
                        expandedEventIDs.remove(event.id)
                    } else {
                        expandedEventIDs.insert(event.id)
                    }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: Self.timeFormatter.string(from: event.timestamp))
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)

                    Text(verbatim: event.eventType)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(eventCategoryColor(event.category))
                        .lineLimit(1)

                    Text(verbatim: event.summary)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 2)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Text(verbatim: event.rawJSON)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 5))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(cardBackground)
        .overlay(cardBorder(active: false))
        .contextMenu {
            Button(String(localized: "Copy Event JSON")) {
                copyToPasteboard(event.rawJSON)
            }
            if let dispatchID = event.dispatchID, !dispatchID.isEmpty {
                Button(String(localized: "Copy Dispatch ID")) {
                    copyToPasteboard(dispatchID)
                }
            }
            if let sessionID = event.sessionID, !sessionID.isEmpty {
                Button(String(localized: "Copy Session ID")) {
                    copyToPasteboard(sessionID)
                }
            }
        }
    }

    // MARK: - Helpers

    private func sectionTitle(_ title: String, icon: String, trailing: String? = nil) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            if let trailing, !trailing.isEmpty {
                Text(verbatim: trailing)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func debugKeyValueRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func phasePill(_ phase: AdeckDaemonCoordinatorDebugState.Phase) -> some View {
        let color: Color = {
            switch phase {
            case .running: return .green
            case .completed: return .secondary
            case .failed: return .red
            case .stopped: return .orange
            case .idle: return .secondary
            }
        }()
        return Text(verbatim: phase.rawValue)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func dispatchStatePill(_ state: String) -> some View {
        let lower = state.lowercased()
        let color: Color = {
            switch lower {
            case "running", "starting", "working": return .green
            case "queued", "waiting", "waiting_approval", "waiting_question", "stalled": return .orange
            case "failed", "error": return .red
            case "succeeded", "completed", "done": return AdeckHighlight.foreground
            default: return .secondary
            }
        }()
        return Text(verbatim: state)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14), in: Capsule())
    }

    private func eventCategoryColor(_ category: AdeckDaemonDebugEventCategory) -> Color {
        switch category {
        case .dispatch: return AdeckHighlight.foreground
        case .coordinator: return .purple
        case .hook: return .green
        case .attention: return .orange
        case .all, .other: return .secondary
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.03))
    }

    private func cardBorder(active: Bool) -> some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(
                active
                    ? Color.green.opacity(colorScheme == .dark ? 0.45 : 0.35)
                    : Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.08),
                lineWidth: 0.75
            )
    }

    private func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()
}

#endif
