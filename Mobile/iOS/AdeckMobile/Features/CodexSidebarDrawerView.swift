import SwiftUI
import UIKit

/// Self-contained sidebar drawer content hosted inside `CodexInteractiveDrawerHost`'s
/// dedicated `UIHostingController`.
///
/// Keeping drawer-local search/collapse state and `MobileBotObserver` observation
/// isolated here prevents typing, folder toggling, or live bot updates from
/// invalidating the main thread canvas (`CodexThreadDetailView`).
struct CodexSidebarDrawerView: View {
    @ObservedObject var store: MobileStore
    @ObservedObject private var observer: MobileAgentObserver
    @ObservedObject private var bots: MobileBotObserver
    @ObservedObject private var attentionInbox: MobileAttentionInboxStore

    let selectedAgentID: String?
    let isBotCanvasActive: Bool
    let preferredLaunchCwd: String?
    let resumingSavedSessionID: String?
    @Binding var sidebarActionError: String?

    let onSelectAgent: (String) -> Void
    let onStartNewThread: (String?) -> Void
    let onSelectBot: (String, String) -> Void
    let onSelectBotSession: (String, BotConversationSummary) -> Void
    let onCreateBotSession: (String, String) -> Void
    let onOpenBotHistory: (String, String?) -> Void
    let onRenameBotSession: (BotConversationSummary) -> Void
    let onDeleteBotSession: (BotConversationSummary) -> Void
    let onTogglePinBotSession: (BotConversationSummary) -> Void
    let onNavigate: (CodexShellRoute) -> Void
    let onAddAccount: () -> Void
    let onOpenHistoryResume: (String, String?, String?) -> Void
    let onResumeSavedSession: (SavedAgentSessionRecord) -> Void
    let onDeleteSavedSession: (SavedAgentSessionRecord) -> Void
    let onRenameDevice: (RemoteDevice) -> Void
    let onDeleteDevice: (RemoteDevice) -> Void
    let onRenameAgent: (RemoteAgent) -> Void
    let onCloseAgent: (RemoteAgent) -> Void

    @State private var searchQuery = ""
    @State private var isBotsSectionExpanded = true
    @State private var isAgentsSectionExpanded = true
    @State private var manuallyExpandedBotIDs: Set<String> = []
    @State private var manuallyCollapsedBotIDs: Set<String> = []
    @State private var collapsedProjects: Set<String> = []
    @State private var isSavedHistoryExpanded = true
    @State private var collapsedHistoryDirectories: Set<String> = []
    @State private var expandedHistoryDirectoryLimits: [String: Int] = [:]

    init(
        store: MobileStore,
        selectedAgentID: String?,
        isBotCanvasActive: Bool,
        preferredLaunchCwd: String?,
        resumingSavedSessionID: String?,
        sidebarActionError: Binding<String?>,
        onSelectAgent: @escaping (String) -> Void,
        onStartNewThread: @escaping (String?) -> Void,
        onSelectBot: @escaping (String, String) -> Void,
        onSelectBotSession: @escaping (String, BotConversationSummary) -> Void,
        onCreateBotSession: @escaping (String, String) -> Void,
        onOpenBotHistory: @escaping (String, String?) -> Void,
        onRenameBotSession: @escaping (BotConversationSummary) -> Void,
        onDeleteBotSession: @escaping (BotConversationSummary) -> Void,
        onTogglePinBotSession: @escaping (BotConversationSummary) -> Void,
        onNavigate: @escaping (CodexShellRoute) -> Void,
        onAddAccount: @escaping () -> Void,
        onOpenHistoryResume: @escaping (String, String?, String?) -> Void,
        onResumeSavedSession: @escaping (SavedAgentSessionRecord) -> Void,
        onDeleteSavedSession: @escaping (SavedAgentSessionRecord) -> Void,
        onRenameDevice: @escaping (RemoteDevice) -> Void,
        onDeleteDevice: @escaping (RemoteDevice) -> Void,
        onRenameAgent: @escaping (RemoteAgent) -> Void,
        onCloseAgent: @escaping (RemoteAgent) -> Void
    ) {
        self.store = store
        self.observer = store.agents
        self.bots = store.bots
        self.attentionInbox = store.attentionInbox
        self.selectedAgentID = selectedAgentID
        self.isBotCanvasActive = isBotCanvasActive
        self.preferredLaunchCwd = preferredLaunchCwd
        self.resumingSavedSessionID = resumingSavedSessionID
        self._sidebarActionError = sidebarActionError
        self.onSelectAgent = onSelectAgent
        self.onStartNewThread = onStartNewThread
        self.onSelectBot = onSelectBot
        self.onSelectBotSession = onSelectBotSession
        self.onCreateBotSession = onCreateBotSession
        self.onOpenBotHistory = onOpenBotHistory
        self.onRenameBotSession = onRenameBotSession
        self.onDeleteBotSession = onDeleteBotSession
        self.onTogglePinBotSession = onTogglePinBotSession
        self.onNavigate = onNavigate
        self.onAddAccount = onAddAccount
        self.onOpenHistoryResume = onOpenHistoryResume
        self.onResumeSavedSession = onResumeSavedSession
        self.onDeleteSavedSession = onDeleteSavedSession
        self.onRenameDevice = onRenameDevice
        self.onDeleteDevice = onDeleteDevice
        self.onRenameAgent = onRenameAgent
        self.onCloseAgent = onCloseAgent
    }

    private var selectedDevice: RemoteDevice? {
        guard let id = store.selectedDeviceID else { return nil }
        return store.devices.first { $0.id == id }
    }

    private var inboxBadgeCount: Int {
        attentionInbox.badgeCount(prompts: observer.prompts, agents: observer.agents)
    }

    private var activeBotConversationID: String? {
        bots.selectedConversationID ?? bots.snapshot?.conversation.id
    }

    private var activeBotID: String {
        bots.selectedBotID
    }

    var body: some View {
        let device = selectedDevice
        let isSearching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let showsBotsSection = device != nil && bots.availability != .unsupported
        let botClusters: [CodexBotSidebarCluster] = if showsBotsSection {
            CodexBotSidebarGrouper.build(
                profiles: bots.botProfiles,
                sessions: bots.sessions,
                activeSnapshot: bots.snapshot,
                selectedConversationID: isBotCanvasActive ? activeBotConversationID : nil,
                searchQuery: searchQuery
            )
        } else {
            []
        }
        let liveGroups = CodexProjectThreadGrouper.group(
            agents: observer.agents,
            searchQuery: searchQuery
        )
        let historyGroups: [CodexHistoryDirectoryGroup] = if let deviceID = store.selectedDeviceID {
            CodexHistoryDirectoryGrouper.group(
                records: observer.archivedSessions(for: deviceID),
                searchQuery: searchQuery
            )
        } else {
            []
        }
        let hasArchivedSessions = historyGroups.contains { !$0.sessions.isEmpty }
        let hasAnyBotMatches = !botClusters.isEmpty
        let hasAnyAgentMatches = !liveGroups.isEmpty || hasArchivedSessions
        let referenceNow = Date()

        VStack(alignment: .leading, spacing: 0) {
            // Top search bar + new Agent thread action
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textTertiary)
                    TextField("Search bots & threads…", text: $searchQuery)
                        .font(.system(size: 13.5))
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
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Theme.surfaceRaised.opacity(0.8))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                Button {
                    onStartNewThread(nil)
                    MobileHaptics.light()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 34, height: 34)
                        .background(Theme.surfaceRaised.opacity(0.8))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("New Thread"))
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            // Compact 3-tile utility bar (Inbox, Terminals, Files)
            utilityStrip(device: device)
                .padding(.horizontal, 14)
                .padding(.bottom, 10)

            Rectangle().fill(Theme.hairline).frame(height: 1)

            if let sidebarActionError {
                ErrorBannerView(message: sidebarActionError, onDismiss: { self.sidebarActionError = nil })
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
            }

            // Unified scrollable Bots + Agents workspace list
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let device {
                        deviceStatusBanner(
                            device: device,
                            liveGroups: liveGroups,
                            hasArchivedSessions: hasArchivedSessions
                        )

                        if isSearching && !hasAnyBotMatches && !hasAnyAgentMatches {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("No matching bots or threads")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Theme.textSecondary)
                                Text("Try a different Bot, project, or thread name.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.top, 16)
                        } else {
                            // Zone 1: Bots
                            if showsBotsSection && (!isSearching || hasAnyBotMatches) {
                                botsSection(
                                    clusters: botClusters,
                                    device: device,
                                    isSearching: isSearching,
                                    referenceNow: referenceNow
                                )

                                Rectangle()
                                    .fill(Theme.hairline)
                                    .frame(height: 1)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 2)
                            }

                            // Zone 2: Agents (Projects + History)
                            if !isSearching || hasAnyAgentMatches {
                                agentsSection(
                                    liveGroups: liveGroups,
                                    historyGroups: historyGroups,
                                    hasArchivedSessions: hasArchivedSessions,
                                    device: device,
                                    isSearching: isSearching,
                                    referenceNow: referenceNow
                                )
                            }
                        }
                    } else if store.isLoadingDevices && store.devices.isEmpty {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(Theme.textSecondary)
                            Text("Loading remote hosts…")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Theme.textSecondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 16)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Choose a remote host")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.textSecondary)
                            Text("Select a remote host below to browse its threads.")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 16)
                    }
                }
                .padding(.vertical, 10)
            }
            .scrollDismissesKeyboard(.interactively)

            Rectangle().fill(Theme.hairline).frame(height: 1)

            // Bottom Remote Host switcher + Account avatar menu + Settings
            HStack(spacing: 8) {
                macSwitcherMenu(selectedDevice: device)
                Spacer(minLength: 4)
                accountAvatarMenu
                Button {
                    onNavigate(.settings)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Settings"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.sidebarBg.ignoresSafeArea())
        .onChange(of: store.selectedDeviceID) { _, _ in
            manuallyExpandedBotIDs = []
            manuallyCollapsedBotIDs = []
            collapsedHistoryDirectories = []
            expandedHistoryDirectoryLimits = [:]
            sidebarActionError = nil
        }
    }

    // MARK: - Compact Utility Strip

    private func utilityStrip(device: RemoteDevice?) -> some View {
        HStack(spacing: 6) {
            utilityTile(
                icon: "tray",
                title: "Inbox",
                badgeText: inboxBadgeCount > 0 ? "\(inboxBadgeCount)" : nil,
                badgeHighlighted: true
            ) {
                onNavigate(.inbox)
            }

            if let device {
                utilityTile(
                    icon: "terminal",
                    title: "Terminals",
                    badgeText: (device.online && device.terminal_count > 0) ? "\(device.terminal_count)" : nil,
                    badgeHighlighted: false
                ) {
                    onNavigate(.terminal(deviceID: device.id, terminalID: nil))
                }
            }

            utilityTile(
                icon: "folder",
                title: "Files",
                badgeText: nil,
                badgeHighlighted: false
            ) {
                onNavigate(.files)
            }
        }
    }

    private func utilityTile(
        icon: String,
        title: LocalizedStringKey,
        badgeText: String?,
        badgeHighlighted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            MobileHaptics.selection()
            action()
        } label: {
            VStack(spacing: 3) {
                HStack(spacing: 4) {
                    Image(systemName: icon)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                    if let badgeText {
                        Text(badgeText)
                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                            .foregroundStyle(badgeHighlighted ? .white : Theme.textSecondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(badgeHighlighted ? Theme.attention : Theme.surface)
                            .clipShape(Capsule())
                    }
                }
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(Theme.surfaceRaised.opacity(0.75))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Device Status Banner

    @ViewBuilder
    private func deviceStatusBanner(
        device: RemoteDevice,
        liveGroups: [CodexProjectThreadGroup],
        hasArchivedSessions: Bool
    ) -> some View {
        if !device.online {
            HStack(spacing: 6) {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.warning)
                Text(liveGroups.isEmpty && !hasArchivedSessions
                     ? String(localized: "Remote host offline")
                     : String(localized: "Offline · Showing saved sessions"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Theme.warning.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 10)
        } else if observer.isSyncingSnapshot || (!observer.hasReceivedInitialSnapshot && observer.connectionPhase != .idle) {
            HStack(spacing: 7) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(Theme.textSecondary)
                Text(liveGroups.isEmpty
                     ? String(localized: "Syncing threads…")
                     : String(localized: "Updating threads…"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.surfaceRaised.opacity(0.6))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 10)
        }
    }

    // MARK: - Zone 1: Bots Section

    private func isBotExpanded(_ cluster: CodexBotSidebarCluster, isSearching: Bool) -> Bool {
        if isSearching { return true }
        if manuallyExpandedBotIDs.contains(cluster.id) { return true }
        if manuallyCollapsedBotIDs.contains(cluster.id) { return false }
        let isSelected = isBotCanvasActive && activeBotID == cluster.id
        return isSelected || cluster.runningCount > 0 || cluster.hasAttention
    }

    private func toggleBotExpanded(_ botID: String, currentlyExpanded: Bool) {
        withAnimation(.easeOut(duration: 0.15)) {
            if currentlyExpanded {
                manuallyExpandedBotIDs.remove(botID)
                manuallyCollapsedBotIDs.insert(botID)
            } else {
                manuallyCollapsedBotIDs.remove(botID)
                manuallyExpandedBotIDs.insert(botID)
            }
        }
    }

    private func botsSection(
        clusters: [CodexBotSidebarCluster],
        device: RemoteDevice,
        isSearching: Bool,
        referenceNow: Date
    ) -> some View {
        let totalRunning = clusters.reduce(0) { $0 + $1.runningCount }
        let anyAttention = clusters.contains(where: \.hasAttention)
        let expanded = isSearching || isBotsSectionExpanded

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        isBotsSectionExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                        BotIcon(size: 13.5, style: .branded)
                        Text("Bots")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                        if totalRunning > 0 {
                            HStack(spacing: 3) {
                                Circle()
                                    .fill(Theme.success)
                                    .frame(width: 5, height: 5)
                                Text("\(totalRunning)")
                                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(Theme.textPrimary)
                            }
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Theme.success.opacity(0.14), in: Capsule())
                        }
                        if anyAttention {
                            Circle()
                                .fill(Theme.attention)
                                .frame(width: 6, height: 6)
                        } else if bots.loading && bots.sessions.isEmpty {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Theme.textTertiary)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    onOpenBotHistory(device.id, nil)
                    MobileHaptics.selection()
                } label: {
                    HStack(spacing: 2.5) {
                        Text("History")
                            .font(.system(size: 11, weight: .medium))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(Theme.textTertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("All Sessions"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 2)

            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(clusters) { cluster in
                        botClusterView(
                            cluster,
                            device: device,
                            isSearching: isSearching,
                            referenceNow: referenceNow
                        )
                    }
                }
                .padding(.horizontal, 8)
            }
        }
    }

    private func botClusterView(
        _ cluster: CodexBotSidebarCluster,
        device: RemoteDevice,
        isSearching: Bool,
        referenceNow: Date
    ) -> some View {
        let bot = cluster.profile
        let accent = BotVisualStyle.accentColor(for: bot.id)
        let isExpanded = isBotExpanded(cluster, isSearching: isSearching)
        let isBotSelected = isBotCanvasActive && activeBotID == bot.id

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Button {
                    toggleBotExpanded(bot.id, currentlyExpanded: isExpanded)
                    MobileHaptics.selection()
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 18, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(bot.displayName))

                Button {
                    manuallyCollapsedBotIDs.remove(bot.id)
                    manuallyExpandedBotIDs.insert(bot.id)
                    onSelectBot(device.id, bot.id)
                    MobileHaptics.selection()
                } label: {
                    HStack(spacing: 8) {
                        BotAvatarBadge(
                            profile: bot,
                            size: 24,
                            isRunning: cluster.runningCount > 0,
                            hasAttention: cluster.hasAttention,
                            ringColor: Theme.sidebarBg
                        )

                        VStack(alignment: .leading, spacing: 1) {
                            Text(bot.displayName)
                                .font(.system(size: 13.5, weight: isBotSelected ? .semibold : .medium))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)

                            botSubtitleView(cluster: cluster)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    manuallyCollapsedBotIDs.remove(bot.id)
                    manuallyExpandedBotIDs.insert(bot.id)
                    onCreateBotSession(device.id, bot.id)
                    MobileHaptics.light()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(bots.availability == .available ? Theme.textTertiary : Theme.textTertiary.opacity(0.4))
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(bots.availability != .available || bots.creatingSession)
                .accessibilityLabel(Text("New Session"))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isBotSelected ? accent.opacity(0.12) : Theme.surfaceRaised.opacity(0.35))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                isBotSelected ? accent.opacity(0.30) : Theme.hairline,
                                lineWidth: 0.75
                            )
                    )
            )
            .contextMenu {
                Button {
                    onCreateBotSession(device.id, bot.id)
                } label: {
                    Label("New Session", systemImage: "square.and.pencil")
                }
                .disabled(bots.availability != .available)

                Button {
                    onOpenBotHistory(device.id, bot.id)
                } label: {
                    Label("All Sessions", systemImage: "clock.arrow.circlepath")
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    if cluster.visibleSessions.isEmpty {
                        Button {
                            onCreateBotSession(device.id, bot.id)
                            MobileHaptics.light()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.bubble")
                                    .font(.system(size: 11))
                                Text("Start a session…")
                                    .font(.system(size: 12))
                            }
                            .foregroundStyle(Theme.textTertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(bots.availability != .available)
                    } else {
                        ForEach(cluster.visibleSessions) { session in
                            botSessionRow(
                                session,
                                botAccent: accent,
                                device: device,
                                referenceNow: referenceNow
                            )
                        }
                        if cluster.hiddenCount > 0 {
                            Button {
                                onOpenBotHistory(device.id, bot.id)
                                MobileHaptics.selection()
                            } label: {
                                Text(String(format: String(localized: "+%lld earlier sessions…"), Int64(cluster.hiddenCount)))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Theme.accentForeground)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.leading, 18)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(accent.opacity(0.28))
                        .frame(width: 1.5)
                        .padding(.leading, 10)
                        .padding(.vertical, 4)
                }
            }
        }
    }

    @ViewBuilder
    private func botSubtitleView(cluster: CodexBotSidebarCluster) -> some View {
        if cluster.hasAttention {
            Text("Needs attention")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.attention)
                .lineLimit(1)
        } else if cluster.runningCount > 0 {
            Text(cluster.runningCount == 1
                 ? String(localized: "Running")
                 : String(format: String(localized: "%lld running"), Int64(cluster.runningCount)))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.success)
                .lineLimit(1)
        } else if let latest = cluster.allSessions.first {
            if latest.hasExplicitTitle, let title = latest.title {
                Text(verbatim: title)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            } else {
                Text(String(format: String(localized: "%lld sessions"), Int64(cluster.allSessions.count)))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
            }
        } else {
            Text("No sessions yet")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
        }
    }

    private func botSessionRow(
        _ session: BotConversationSummary,
        botAccent: Color,
        device: RemoteDevice,
        referenceNow: Date
    ) -> some View {
        let isSelected = isBotCanvasActive && activeBotConversationID == session.id
        let isRunning = session.isLiveRunning
            || session.active_run_state?.isActive == true
            || (bots.snapshot?.isRunning == true && bots.snapshot?.conversation.id == session.id)
        let hasAttention = session.active_run_state == .awaitingConfiguration
            || session.active_run_state == .blocked
            || session.active_run_state == .partial
        let isMutating = bots.mutatingSessionIDs.contains(session.id)

        return Button {
            onSelectBotSession(device.id, session)
            MobileHaptics.selection()
        } label: {
            HStack(spacing: 7) {
                Group {
                    if isMutating || isRunning {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(Theme.accent)
                    } else if hasAttention {
                        Circle()
                            .fill(Theme.attention)
                            .frame(width: 6.5, height: 6.5)
                    } else {
                        Circle()
                            .fill(isSelected ? botAccent : Theme.textTertiary.opacity(0.45))
                            .frame(width: 5.5, height: 5.5)
                    }
                }
                .frame(width: 12, height: 12)

                if session.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.accent)
                }

                Text(session.hasExplicitTitle ? (session.title ?? "") : String(localized: "New Session"))
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(session.hasExplicitTitle ? Theme.textPrimary : Theme.textTertiary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let updated = session.updated_at ?? session.created_at,
                   let relative = Self.relativeTimeString(from: updated, relativeTo: referenceNow) {
                    Text(relative)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6.5)
            .background(
                isSelected ? Theme.surfaceRaised : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                onTogglePinBotSession(session)
            } label: {
                Label(
                    session.pinned ? String(localized: "Unpin") : String(localized: "Pin"),
                    systemImage: session.pinned ? "pin.slash" : "pin"
                )
            }
            Button {
                onRenameBotSession(session)
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive) {
                onDeleteBotSession(session)
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .disabled(session.isLiveRunning)
        }
    }

    // MARK: - Zone 2: Agents Section (Projects + History)

    private func agentsSection(
        liveGroups: [CodexProjectThreadGroup],
        historyGroups: [CodexHistoryDirectoryGroup],
        hasArchivedSessions: Bool,
        device: RemoteDevice,
        isSearching: Bool,
        referenceNow: Date
    ) -> some View {
        let liveThreadCount = liveGroups.reduce(0) { $0 + $1.threads.count }
        let expanded = isSearching || isAgentsSectionExpanded

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        isAgentsSectionExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                        Image(systemName: "terminal")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                        Text("Agents")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                        if liveThreadCount > 0 {
                            Text("\(liveThreadCount)")
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(Theme.textTertiary)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(Theme.surfaceRaised.opacity(0.85), in: Capsule())
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    onStartNewThread(nil)
                    MobileHaptics.light()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Theme.textTertiary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("New Thread"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 2)

            if expanded {
                if liveGroups.isEmpty && !hasArchivedSessions {
                    if device.online && !observer.hasReceivedInitialSnapshot {
                        VStack(spacing: 10) {
                            ForEach(0..<3, id: \.self) { _ in
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Theme.surfaceRaised.opacity(0.55))
                                    .frame(height: 36)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 4)
                    } else if !device.online {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Remote host offline")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.textSecondary)
                            Text("Live threads are unavailable while this remote host is offline.")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 4)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(searchQuery.isEmpty ? "No threads yet" : "No matching threads")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.textSecondary)
                            Text(searchQuery.isEmpty
                                 ? "Start a thread from the canvas or on your remote host."
                                 : "Try a different project or thread name.")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.top, 6)
                    }
                } else {
                    ForEach(liveGroups) { group in
                        projectSection(group, selectedDevice: device, referenceNow: referenceNow)
                    }
                    if !historyGroups.isEmpty || observer.isSyncingHistory || device.online {
                        historyDirectoriesSection(
                            historyGroups,
                            selectedDevice: device,
                            referenceNow: referenceNow
                        )
                    }
                }
            }
        }
    }

    private func projectSection(
        _ group: CodexProjectThreadGroup,
        selectedDevice: RemoteDevice,
        referenceNow: Date
    ) -> some View {
        let isCollapsed = collapsedProjects.contains(group.id)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        if isCollapsed {
                            collapsedProjects.remove(group.id)
                        } else {
                            collapsedProjects.insert(group.id)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isCollapsed ? "folder" : "folder.fill")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Theme.textTertiary)
                        Text(group.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let cwd = group.cwd {
                    if selectedDevice.online {
                        Button {
                            onOpenHistoryResume(selectedDevice.id, cwd, nil)
                            MobileHaptics.light()
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Theme.textTertiary)
                                .frame(width: 24, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Resume history in \(group.name)"))
                    }

                    Button {
                        onStartNewThread(cwd)
                        MobileHaptics.light()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("New thread in \(group.name)"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)

            if !isCollapsed {
                ForEach(group.threads) { agent in
                    sidebarThreadRow(agent, referenceNow: referenceNow)
                }
            }
        }
    }

    private func sidebarThreadRow(_ agent: RemoteAgent, referenceNow: Date) -> some View {
        let isSelected = !isBotCanvasActive && selectedAgentID == agent.id
        return Button {
            onSelectAgent(agent.id)
            MobileHaptics.selection()
        } label: {
            HStack(alignment: .center, spacing: 9) {
                threadStatusDot(agent.status)
                    .frame(width: 14, height: 14)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: codexDisplayTitle(for: agent))
                        .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        Text(agent.display_name)
                        if let remoteHost = agent.remoteHostLabel {
                            Text("@\(remoteHost)")
                                .foregroundStyle(Theme.accent)
                        }
                        if let relative = Self.relativeTimeString(from: agent.last_activity, relativeTo: referenceNow) {
                            Text("·")
                            Text(relative)
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(
                isSelected ? Theme.surfaceRaised : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .contextMenu {
            Button {
                onRenameAgent(agent)
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            Button(role: .destructive) {
                onCloseAgent(agent)
            } label: {
                Label("Close Agent", systemImage: "xmark.circle")
            }
        }
    }

    @ViewBuilder
    private func threadStatusDot(_ status: RemoteAgentStatus) -> some View {
        switch status {
        case .processing, .running:
            ProgressView()
                .controlSize(.mini)
                .tint(Theme.textSecondary)
        case .waitingApproval, .waitingQuestion:
            Circle()
                .fill(Theme.attention)
                .frame(width: 7, height: 7)
        case .idle:
            Circle()
                .fill(Theme.textTertiary.opacity(0.45))
                .frame(width: 6, height: 6)
        }
    }

    private func historyDirectoriesSection(
        _ groups: [CodexHistoryDirectoryGroup],
        selectedDevice: RemoteDevice,
        referenceNow: Date
    ) -> some View {
        let totalCount = groups.reduce(0) { $0 + $1.sessions.count }
        let isSearching = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        isSavedHistoryExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isSavedHistoryExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Theme.textTertiary)
                        Text("History")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                        if totalCount > 0 {
                            Text("\(totalCount)")
                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(Theme.textTertiary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Theme.surfaceRaised.opacity(0.8))
                                .clipShape(Capsule())
                        }
                        if observer.isSyncingHistory {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(Theme.textTertiary)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if selectedDevice.online {
                    Button {
                        observer.syncHistoryIndex(deviceID: selectedDevice.id, force: true)
                        MobileHaptics.light()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.textTertiary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(observer.isSyncingHistory)
                    .accessibilityLabel(Text("Refresh History"))

                    Button {
                        UIApplication.shared.sendAction(
                            #selector(UIResponder.resignFirstResponder),
                            to: nil,
                            from: nil,
                            for: nil
                        )
                        onOpenHistoryResume(selectedDevice.id, preferredLaunchCwd, nil)
                        MobileHaptics.light()
                    } label: {
                        Image(systemName: "list.bullet.rectangle")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Theme.textTertiary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Browse History"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 4)

            if isSavedHistoryExpanded && !groups.isEmpty {
                ForEach(groups) { group in
                    historyDirectoryGroupView(
                        group,
                        selectedDevice: selectedDevice,
                        isSearching: isSearching,
                        referenceNow: referenceNow
                    )
                }
            }
        }
    }

    private func historyDirectoryGroupView(
        _ group: CodexHistoryDirectoryGroup,
        selectedDevice: RemoteDevice,
        isSearching: Bool,
        referenceNow: Date
    ) -> some View {
        let isCollapsed = !isSearching && collapsedHistoryDirectories.contains(group.id)
        let visibleLimit = isSearching
            ? group.sessions.count
            : (expandedHistoryDirectoryLimits[group.id] ?? CodexHistoryDirectoryGrouper.defaultVisiblePerDirectory)
        let visibleRecords = group.visibleSessions(limit: visibleLimit)
        let remaining = isSearching ? 0 : group.remainingCount(limit: visibleLimit)

        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        if isCollapsed {
                            collapsedHistoryDirectories.remove(group.id)
                        } else {
                            collapsedHistoryDirectories.insert(group.id)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isCollapsed ? "folder" : "folder.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.textTertiary)
                        Text(group.name)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                        Text("\(group.sessions.count)")
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                            .foregroundStyle(Theme.textTertiary)
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let cwd = group.cwd {
                    Button {
                        onStartNewThread(cwd)
                        MobileHaptics.light()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.textTertiary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("New thread in \(group.name)"))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)

            if !isCollapsed {
                ForEach(visibleRecords) { record in
                    savedHistoryRow(
                        record,
                        selectedDevice: selectedDevice,
                        showWorkspaceName: false,
                        referenceNow: referenceNow
                    )
                }
                if remaining > 0 {
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) {
                            let nextLimit = visibleLimit + CodexHistoryDirectoryGrouper.loadMoreStep
                            expandedHistoryDirectoryLimits[group.id] = nextLimit
                        }
                        MobileHaptics.selection()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.down.circle")
                                .font(.system(size: 11, weight: .medium))
                            Text(String(format: String(localized: "Show more (%d more)"), remaining))
                                .font(.system(size: 11.5, weight: .medium))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(Theme.accentForeground)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func savedHistoryRow(
        _ record: SavedAgentSessionRecord,
        selectedDevice: RemoteDevice,
        showWorkspaceName: Bool = true,
        referenceNow: Date
    ) -> some View {
        let agent = record.agent
        let isSelected = !isBotCanvasActive && selectedAgentID == agent.id
        return Button {
            onSelectAgent(agent.id)
            MobileHaptics.selection()
        } label: {
            HStack(alignment: .center, spacing: 9) {
                Image(systemName: record.hasCachedDetail ? "doc.text" : "clock")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: 14, height: 14)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: codexDisplayTitle(for: agent))
                        .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        if showWorkspaceName, !agent.workspaceName.isEmpty {
                            Text(agent.workspaceName)
                                .lineLimit(1)
                            Text("·")
                        }
                        Text(agent.display_name)
                        if let relative = Self.relativeTimeString(from: agent.last_activity, relativeTo: referenceNow) {
                            Text("·")
                            Text(relative)
                        }
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                isSelected ? Theme.surfaceRaised : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .contextMenu {
            if selectedDevice.online, agent.supportsRemoteResume {
                Button {
                    onResumeSavedSession(record)
                } label: {
                    Label("Resume Session", systemImage: "play.fill")
                }
                .disabled(resumingSavedSessionID != nil)
            } else if selectedDevice.online, let cwd = agent.cwd, !cwd.isEmpty {
                Button {
                    onOpenHistoryResume(
                        selectedDevice.id,
                        cwd,
                        RemoteAgent.canonicalCatalogAgentID(
                            for: agent.source,
                            in: observer.catalogs[selectedDevice.id]
                        )
                    )
                } label: {
                    Label("Browse History…", systemImage: "clock.arrow.circlepath")
                }
            }
            Button(role: .destructive) {
                onDeleteSavedSession(record)
                MobileHaptics.medium()
            } label: {
                Label("Delete Saved Session", systemImage: "trash")
            }
        }
    }

    // MARK: - Bottom Bar Controls

    private var accountAvatarMenu: some View {
        Menu {
            if let active = store.activeAccount {
                Section {
                    Button {
                        onNavigate(.account)
                    } label: {
                        Label("Account Settings", systemImage: "person.crop.circle")
                    }
                } header: {
                    Text(verbatim: "\(active.login.user.username) · \(active.serverHostDisplay)")
                }
            }

            if store.accounts.count > 1 {
                Section("Switch Account") {
                    ForEach(store.accounts) { account in
                        Button {
                            store.switchAccount(to: account.id)
                            MobileHaptics.selection()
                        } label: {
                            let label = "\(account.login.user.username) (\(account.serverHostDisplay))"
                            if account.id == store.activeAccountID {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                }
            }

            Divider()

            Button {
                onAddAccount()
            } label: {
                Label("Add Account…", systemImage: "person.badge.plus")
            }
        } label: {
            Group {
                if let active = store.activeAccount {
                    AccountAvatarBadge(
                        account: active,
                        size: 28,
                        accountCount: store.accounts.count,
                        ringColor: Theme.sidebarBg,
                        showsAttentionDot: store.accountNeedsAttention
                    )
                } else {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text("Open Account Menu"))
    }

    private func macSwitcherMenu(selectedDevice: RemoteDevice?) -> some View {
        Menu {
            ForEach(store.devices) { device in
                Button {
                    store.selectedDeviceID = device.id
                    MobileHaptics.selection()
                } label: {
                    let label = device.online ? device.name : "\(device.name) (\(String(localized: "Offline")))"
                    if device.id == store.selectedDeviceID {
                        Label(label, systemImage: "checkmark")
                    } else {
                        Text(label)
                    }
                }
            }
            if let selectedDevice {
                Divider()
                Button {
                    onRenameDevice(selectedDevice)
                } label: {
                    Label(String(localized: "Rename Remote Host…"), systemImage: "pencil")
                }
                if !selectedDevice.online {
                    Button(role: .destructive) {
                        onDeleteDevice(selectedDevice)
                    } label: {
                        Label(String(localized: "Remove Remote Host…"), systemImage: "trash")
                    }
                }
            }
            Divider()
            Button {
                Task { await store.refresh() }
            } label: {
                Label("Refresh Remote Hosts", systemImage: "arrow.clockwise")
            }
        } label: {
            let dotColor: Color = if let selectedDevice {
                if !selectedDevice.online {
                    Theme.textTertiary
                } else if observer.connectionPhase == .connected || store.isForegroundRecovering {
                    Theme.success
                } else if observer.connectionPhase == .connecting || observer.connectionPhase == .reconnecting {
                    Theme.warning
                } else {
                    Theme.textTertiary
                }
            } else {
                Theme.textTertiary
            }

            HStack(spacing: 7) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                Text(selectedDevice?.name ?? String(localized: "Select Remote Host"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Theme.surfaceRaised.opacity(0.7))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .accessibilityLabel(Text("Switch Remote Host"))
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
