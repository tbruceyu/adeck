#if os(macOS)
import AppKit
import AdeckHUD
import SwiftUI

enum PersonalAIVaultNotificationKeys {
    static let openVaultNotification = Notification.Name("dev.adeck.personalAIVault.open")
}

enum AdeckDaemonChatNotificationKeys {
    static let openScheduledTasksNotification = Notification.Name("dev.adeck.adeckDaemon.openScheduledTasks")
}

/// Native macOS AdeckDaemon workspace backed directly by the standalone headless
/// Rust `adeck-daemon` daemon (Winc Markdown chat, live SSE updates, SSH Targets,
/// Worker Dispatches, Cron v2 Jobs, Open Attentions, and Personal AI Vault).
struct AdeckDaemonChatView: View {
    enum WorkspaceSection: String, CaseIterable, Identifiable {
        case chat
        case targets
        case dispatches
        case cron
        case vault
        case debug

        var id: String { rawValue }
    }

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared
    @ObservedObject private var store = AdeckDaemonStore.shared
    @ObservedObject private var settings = AdeckDaemonSettings.shared
    @ObservedObject private var daemon = AdeckDaemonSupervisor.shared
    @ObservedObject private var experimental = ExperimentalFeaturesSettings.shared
    @ObservedObject private var resourceMonitor = GlobalStatusStore.shared.resourceMonitor
    @ObservedObject private var debugStore = AdeckDaemonDebugStore.shared

    @State private var activeSection: WorkspaceSection = .chat
    @State private var showDebugDrawer = AdeckDaemonSettings.shared.debugPanelEnabled
    @State private var sessionSearch = ""
    @State private var expandedBotIDs: Set<String> = ["assistant"]
    @State private var botSettingsRequest: AdeckDaemonBotSettingsRequest?
    @State private var renamingSessionID: String?
    @State private var renameDraft = ""
    @State private var showNewTargetSheet = false
    @State private var steeringDispatchID: String?
    @State private var steerDraft = ""
    @State private var followupDispatchID: String?
    @State private var followupDraft = ""
    @State private var replyingAttentionID: String?
    @State private var attentionReplyDraft = ""
    @State private var isSearchVisible = false
    @State private var searchFocusTrigger = 0
    @State private var scrollToBottomTrigger = 0
    @State private var imageLightbox: ConversationImageLightboxState?

    private var palette: CodexThreadPalette {
        CodexThreadPalette.forScheme(colorScheme)
    }

    private var activeConversationID: String {
        store.selectedConversationID ?? store.snapshot?.id ?? "__adeck_daemon_default__"
    }

    private var activeBot: VaultAgentProfile {
        let sessionBotID = store.sessions.first(where: { $0.id == activeConversationID })?.effectiveBotID
            ?? store.snapshot?.effectiveBotID
            ?? store.selectedBotID
        return store.resolvedBot(forID: sessionBotID)
    }

    private var activeBotChannels: [AdeckDaemonChannel] {
        store.channels(forBotID: activeBot.id)
    }

    private var activeBotSessions: [AdeckDaemonConversationSummary] {
        store.sessions(forBotID: activeBot.id)
    }

    private var filteredSessions: [AdeckDaemonConversationSummary] {
        let query = sessionSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return store.sessions }
        return store.sessions.filter {
            ($0.title ?? "").lowercased().contains(query)
                || ($0.preview ?? "").lowercased().contains(query)
                || $0.effectiveBotID.lowercased().contains(query)
                || $0.id.lowercased().contains(query)
        }
    }

    private var adeckDaemonResourceRow: ResourceGroupRow? {
        resourceMonitor.snapshot.group(id: "adeck-daemon")
    }

    var body: some View {
        NavigationSplitView {
            sidebarContent
                .navigationSplitViewColumnWidth(min: 230, ideal: 268, max: 350)
        } detail: {
            VStack(spacing: 0) {
                if let banner = store.actionBanner, !banner.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(banner)
                            .font(.caption.weight(.medium))
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.green.opacity(0.10))
                    Divider()
                }
                if let pendingUpgrade = daemon.pendingUpgradeRestart {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                            .foregroundStyle(.orange)
                        Text(
                            String(
                                format: String(
                                    localized: "An updated Adeck Daemon is ready and will restart automatically once %lld active Bot task(s) finish."
                                ),
                                Int64(pendingUpgrade.activeWorkCount)
                            )
                        )
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        Button(String(localized: "Restart Now")) {
                            Task { await daemon.applyPendingUpgradeNow() }
                        }
                        .controlSize(.small)
                        .help(String(localized: "Immediately restart Adeck Daemon with the new version (interrupts active Bot tasks)."))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.orange.opacity(0.10))
                    Divider()
                }
                if let interrupted = store.interruptedTurn(forConversationID: store.selectedConversationID ?? store.snapshot?.id)
                    ?? store.interruptedTurns.first {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(localized: "Previous Bot task was interrupted by a service restart"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            if !interrupted.promptPreview.isEmpty {
                                Text(interrupted.promptPreview)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 8)
                        Button(String(localized: "Continue")) {
                            store.continueInterruptedTurn(interrupted)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .help(String(localized: "Resume this Bot session and ask it to continue the interrupted task."))
                        Button(String(localized: "Dismiss")) {
                            store.dismissInterruptedTurn(interrupted)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.11))
                    Divider()
                }
                if !store.openAttentions.isEmpty {
                    openAttentionsBar
                    Divider()
                }
                detailContent
            }
        }
        .onAppear {
            store.ensureWorkingDirectory()
            settings.refreshDetectedModels()
            store.acquireEventStream(token: "standalone-adeck-daemon-window")
            if let pendingSection = AdeckDaemonWindowController.consumePendingInitialSection() {
                activeSection = pendingSection
            }
            Task {
                await daemon.refreshStatus()
                store.refresh()
                store.refreshBots()
                store.refreshTargets()
                store.refreshCronJobs()
                store.refreshDispatches()
                store.refreshAttentions()
                store.refreshInterruptedTurns()
                store.refreshDaemonChannels()
            }
        }
        .onDisappear {
            store.releaseEventStream(token: "standalone-adeck-daemon-window")
        }
        .onReceive(NotificationCenter.default.publisher(for: PersonalAIVaultNotificationKeys.openVaultNotification)) { _ in
            if experimental.personalAIVaultEnabled {
                activeSection = .vault
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AdeckDaemonChatNotificationKeys.openScheduledTasksNotification)) { _ in
            activeSection = .cron
            store.refreshCronJobs()
        }
        .onReceive(NotificationCenter.default.publisher(for: AdeckDaemonDebugNotificationKeys.openDebugPanelNotification)) { _ in
            if settings.debugPanelEnabled {
                if activeSection == .chat {
                    showDebugDrawer = true
                } else {
                    activeSection = .debug
                }
            }
        }
        .onChange(of: experimental.personalAIVaultEnabled) { _, enabled in
            if !enabled && activeSection == .vault {
                activeSection = .chat
            }
        }
        .onChange(of: settings.debugPanelEnabled) { _, enabled in
            if enabled {
                showDebugDrawer = true
            } else {
                showDebugDrawer = false
                if activeSection == .debug {
                    activeSection = .chat
                }
            }
        }
        .sheet(item: $botSettingsRequest) { request in
            AdeckDaemonBotSettingsSheet(
                bot: request.bot,
                initialTab: request.initialTab,
                onOpenSession: { sessionID in
                    activeSection = .chat
                    store.selectSession(sessionID)
                },
                onBotSaved: { saved in
                    expandedBotIDs.insert(saved.id)
                }
            )
        }
        .sheet(isPresented: $showNewTargetSheet) {
            NewRustTargetSheet { name, host, user, port, identityFile, autoConnect in
                store.createTarget(
                    name: name,
                    host: host,
                    user: user,
                    port: port,
                    identityFile: identityFile,
                    autoConnect: autoConnect
                )
            }
        }
        .sheet(item: Binding(
            get: { store.inspectedDispatch },
            set: { if $0 == nil { store.clearInspectedDispatch() } }
        )) { detail in
            DispatchDetailSheet(
                dispatch: detail,
                onRefresh: { store.inspectDispatch(id: detail.id) },
                onSteer: { msg in store.steerDispatch(id: detail.id, message: msg) },
                onFollowup: { prompt in store.followupDispatch(id: detail.id, prompt: prompt) },
                onCopyAttach: { store.copyDispatchAttachCommand(id: detail.id) },
                onStop: { store.stopDispatch(id: detail.id) }
            )
        }
        .alert(String(localized: "Rename Session"), isPresented: Binding(
            get: { renamingSessionID != nil },
            set: { if !$0 { renamingSessionID = nil } }
        )) {
            TextField(String(localized: "Session Title"), text: $renameDraft)
            Button(String(localized: "Cancel"), role: .cancel) { renamingSessionID = nil }
            Button(String(localized: "Save")) {
                if let id = renamingSessionID {
                    store.renameSession(id, title: renameDraft)
                }
                renamingSessionID = nil
            }
        }
        .alert(String(localized: "Steer Worker"), isPresented: Binding(
            get: { steeringDispatchID != nil },
            set: { if !$0 { steeringDispatchID = nil } }
        )) {
            TextField(String(localized: "Guidance message"), text: $steerDraft)
            Button(String(localized: "Cancel"), role: .cancel) { steeringDispatchID = nil }
            Button(String(localized: "Send")) {
                if let id = steeringDispatchID {
                    store.steerDispatch(id: id, message: steerDraft)
                }
                steerDraft = ""
                steeringDispatchID = nil
            }
        }
        .alert(String(localized: "Follow-up Prompt"), isPresented: Binding(
            get: { followupDispatchID != nil },
            set: { if !$0 { followupDispatchID = nil } }
        )) {
            TextField(String(localized: "Follow-up instruction"), text: $followupDraft)
            Button(String(localized: "Cancel"), role: .cancel) { followupDispatchID = nil }
            Button(String(localized: "Send")) {
                if let id = followupDispatchID {
                    store.followupDispatch(id: id, prompt: followupDraft)
                }
                followupDraft = ""
                followupDispatchID = nil
            }
        }
        .alert(String(localized: "Reply to Worker"), isPresented: Binding(
            get: { replyingAttentionID != nil },
            set: { if !$0 { replyingAttentionID = nil } }
        )) {
            TextField(String(localized: "Answer"), text: $attentionReplyDraft)
            Button(String(localized: "Cancel"), role: .cancel) { replyingAttentionID = nil }
            Button(String(localized: "Send")) {
                if let id = replyingAttentionID {
                    store.resolveAttention(id: id, allow: true, answer: attentionReplyDraft)
                }
                attentionReplyDraft = ""
                replyingAttentionID = nil
            }
        }
    }

    // MARK: - Open Attentions Bar

    private var openAttentionsBar: some View {
        VStack(spacing: 6) {
            ForEach(store.openAttentions.prefix(3)) { attention in
                HStack(spacing: 10) {
                    Image(systemName: "hand.raised.fill")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(attention.title)
                            .font(.callout.weight(.semibold))
                            .lineLimit(1)
                        if let detail = attention.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    Spacer()
                    Button(String(localized: "Reply")) {
                        attentionReplyDraft = ""
                        replyingAttentionID = attention.id
                    }
                    .controlSize(.small)
                    Button(String(localized: "Deny")) {
                        store.resolveAttention(id: attention.id, allow: false)
                    }
                    .controlSize(.small)
                    Button(String(localized: "Allow")) {
                        store.resolveAttention(id: attention.id, allow: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.10))
            }
        }
    }

    // MARK: - Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    AdeckDaemonIcon(size: 18, style: .branded)
                    Text(String(localized: "Bots"))
                        .font(.headline)
                    Spacer()
                    Button {
                        botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: nil, initialTab: .profile)
                    } label: {
                        Image(systemName: "plus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Create New Bot"))

                    Button {
                        activeSection = .chat
                        expandedBotIDs.insert(activeBot.id)
                        store.createNewSession(agentID: activeBot.id)
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "New Parallel Session"))

                    Button {
                        AdeckDaemonHubStatus.shared.openSettings(tab: .runtime)
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(.borderless)
                    .help(String(localized: "Open Bots Settings"))
                }

                HStack(spacing: 6) {
                    Circle()
                        .fill(daemon.status.isRunning ? Color.green : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(daemon.status.isRunning
                         ? String(localized: "Adeck Daemon Online")
                         : String(localized: "Adeck Daemon Offline"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let row = adeckDaemonResourceRow {
                        Text(resourceSummary(for: row))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else if !daemon.status.isRunning {
                        Button(String(localized: "Start")) {
                            Task {
                                _ = await daemon.ensureRunning(timeout: 5.0)
                                store.refresh()
                                store.refreshTargets()
                            }
                        }
                        .controlSize(.mini)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 10)

            Divider()

            VStack(spacing: 2) {
                sectionRow(.chat, title: String(localized: "Bots"), icon: "bubble.left.and.bubble.right", badge: store.sortedBots.count)
                sectionRow(.cron, title: String(localized: "Scheduled Tasks"), icon: "clock.badge.checkmark", badge: store.cronJobs.count)
                sectionRow(.targets, title: String(localized: "Targets"), icon: "server.rack", badge: store.targets.count)
                sectionRow(.dispatches, title: String(localized: "Dispatches"), icon: "bolt.horizontal.circle", badge: store.dispatches.count)
                sectionRow(
                    .vault,
                    title: String(localized: "Adeck Hub"),
                    icon: "square.grid.2x2"
                )
                if settings.debugPanelEnabled {
                    sectionRow(
                        .debug,
                        title: String(localized: "Debug"),
                        icon: "ladybug",
                        badge: debugStore.activeWorkCount
                    )
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)

            Divider()

            if activeSection == .chat {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(String(localized: "Filter sessions…"), text: $sessionSearch)
                        .textFieldStyle(.plain)
                        .font(.callout)
                    if !sessionSearch.isEmpty {
                        Button {
                            sessionSearch = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 10)
                .padding(.vertical, 8)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        let isFiltering = !sessionSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ForEach(store.sortedBots) { bot in
                            let botSessions = filteredSessions.filter { $0.effectiveBotID == bot.id }
                            if !isFiltering || !botSessions.isEmpty {
                                standaloneBotRosterCluster(
                                    bot: bot,
                                    sessions: botSessions,
                                    forceExpanded: isFiltering
                                )
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 10)
                }
            } else {
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func standaloneBotRosterCluster(
        bot: VaultAgentProfile,
        sessions: [AdeckDaemonConversationSummary],
        forceExpanded: Bool
    ) -> some View {
        let isExpanded = forceExpanded || expandedBotIDs.contains(bot.id)
        let botChannels = store.channels(forBotID: bot.id)
        let runningCount = store.activeSessionCount(forBotID: bot.id)
        let hasAttention = !store.openAttentions(forBotID: bot.id).isEmpty
        let isCurrentBot = activeBot.id == bot.id
        let accent = AdeckDaemonBotVisualStyle.accentColor(for: bot.id)

        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        if expandedBotIDs.contains(bot.id) {
                            expandedBotIDs.remove(bot.id)
                        } else {
                            expandedBotIDs.insert(bot.id)
                        }
                    }
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 18)
                }
                .buttonStyle(.plain)

                AdeckDaemonBotAvatar(
                    bot: bot,
                    size: 20,
                    isRunning: runningCount > 0,
                    hasAttention: hasAttention
                )

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(bot.title)
                            .font(.system(size: 12, weight: isCurrentBot ? .semibold : .medium))
                            .lineLimit(1)
                        ForEach(botChannels.prefix(2)) { ch in
                            AdeckDaemonChannelBadgePill(channel: ch, compact: true)
                        }
                    }
                    if runningCount > 0 {
                        Text(String(format: String(localized: "%lld running"), Int64(runningCount)))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.green)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    expandedBotIDs.insert(bot.id)
                    activeSection = .chat
                    store.createNewSession(agentID: bot.id)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(String(localized: "New Parallel Session"))

                Button {
                    botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: bot, initialTab: .channels)
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Bot Settings & Channels"))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isCurrentBot ? accent.opacity(0.13) : Color.primary.opacity(0.03))
            )
            .contentShape(Rectangle())
            .onTapGesture {
                expandedBotIDs.insert(bot.id)
                store.selectedBotID = bot.id
                activeSection = .chat
                if let first = sessions.first {
                    store.selectSession(first.id)
                } else {
                    store.createNewSession(agentID: bot.id)
                }
            }
            .contextMenu {
                Button(String(localized: "New Parallel Session")) {
                    expandedBotIDs.insert(bot.id)
                    activeSection = .chat
                    store.createNewSession(agentID: bot.id)
                }
                Button(String(localized: "Bind Feishu / WeChat Channel…")) {
                    botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: bot, initialTab: .channels)
                }
                Button(String(localized: "Bot Settings & Soul…")) {
                    botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: bot, initialTab: .profile)
                }
                Button(String(localized: "Copy Bot ID")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(bot.id, forType: .string)
                }
                if bot.id != "assistant" {
                    Divider()
                    Button(String(localized: "Delete Bot…"), role: .destructive) {
                        Task { _ = try? await store.deleteBot(id: bot.id) }
                    }
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(sessions) { item in
                        let isSelected = store.selectedConversationID == item.id
                        let isItemRunning = store.isConversationActivelyRunning(item.id)
                        HStack(spacing: 6) {
                            Circle()
                                .fill(isItemRunning ? Color.green : (isSelected ? accent : Color.secondary.opacity(0.35)))
                                .frame(width: 5.5, height: 5.5)
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 4) {
                                    Text(item.resolvedTitle)
                                        .font(.system(size: 11.5, weight: (isSelected && item.hasExplicitTitle) ? .semibold : .regular))
                                        .foregroundStyle(item.hasExplicitTitle ? Color.primary : Color.secondary.opacity(0.78))
                                        .lineLimit(1)
                                    if let channel = item.channelBadgeLabel {
                                        Text(channel)
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 4)
                                            .background(Color.primary.opacity(0.07), in: Capsule())
                                    }
                                }
                                if let workspace = item.workspaceDisplayName {
                                    Text(workspace)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            Spacer(minLength: 2)
                            if isItemRunning {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.68)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? AdeckHighlight.accent.opacity(0.16) : Color.clear)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture {
                            activeSection = .chat
                            store.selectSession(item.id)
                        }
                        .contextMenu {
                            Button(String(localized: "Rename…")) {
                                renameDraft = item.title ?? ""
                                renamingSessionID = item.id
                            }
                            Button(String(localized: "Copy Session ID")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(item.id, forType: .string)
                            }
                            Divider()
                            Button(String(localized: "Delete Session"), role: .destructive) {
                                store.deleteSession(item.id)
                            }
                        }
                    }
                }
                .padding(.leading, 14)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(accent.opacity(0.22))
                        .frame(width: 1.5)
                        .padding(.leading, 8)
                        .padding(.vertical, 2)
                }
            }
        }
    }

    private func resourceSummary(for row: ResourceGroupRow) -> String {
        let memMB = Int((Double(row.memoryBytes) / (1024 * 1024)).rounded())
        if let cpu = row.cpuPercent {
            return String(format: "%.0f%% · %dM", cpu, memMB)
        }
        return "\(memMB)M"
    }

    private func sectionRow(
        _ section: WorkspaceSection,
        title: String,
        icon: String,
        badge: Int = 0
    ) -> some View {
        let isSelected = activeSection == section
        return Button {
            activeSection = section
            switch section {
            case .chat: store.refresh()
            case .targets: store.refreshTargets()
            case .dispatches: store.refreshDispatches()
            case .cron: store.refreshCronJobs()
            case .vault: break
            case .debug:
                debugStore.refreshNow()
                store.refreshDispatches()
                store.refreshAttentions()
                store.refreshInterruptedTurns()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .frame(width: 16)
                Text(title)
                    .font(.callout)
                Spacer()
                if badge > 0 {
                    Text("\(badge)")
                        .font(.caption2.monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                isSelected ? AdeckHighlight.accent.opacity(0.16) : Color.clear,
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Detail Content

    @ViewBuilder
    private var detailContent: some View {
        switch activeSection {
        case .chat:
            HStack(spacing: 0) {
                chatDetailView
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if settings.debugPanelEnabled && showDebugDrawer {
                    Divider()
                    AdeckDaemonDebugPanelView(
                        isDockedDrawer: true,
                        currentSessionID: store.selectedConversationID,
                        onInspectDispatch: { store.inspectDispatch(id: $0) },
                        onSteerDispatch: { id in
                            steerDraft = ""
                            steeringDispatchID = id
                        },
                        onFollowupDispatch: { id in
                            followupDraft = ""
                            followupDispatchID = id
                        },
                        onCopyAttachCommand: { store.copyDispatchAttachCommand(id: $0) },
                        onStopDispatch: { store.stopDispatch(id: $0) },
                        onReplyAttention: { id in
                            attentionReplyDraft = ""
                            replyingAttentionID = id
                        },
                        onResolveAttention: { id, allow in
                            store.resolveAttention(id: id, allow: allow)
                        },
                        onCloseDrawer: {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                showDebugDrawer = false
                            }
                        },
                        onOpenFullScreen: {
                            activeSection = .debug
                        }
                    )
                    .frame(minWidth: 320, idealWidth: 360, maxWidth: 420)
                }
            }
        case .targets:
            targetsView
        case .dispatches:
            dispatchesView
        case .cron:
            cronJobsView
        case .vault:
            AdeckHubView()
        case .debug:
            if settings.debugPanelEnabled {
                AdeckDaemonDebugPanelView(
                    isDockedDrawer: false,
                    currentSessionID: store.selectedConversationID,
                    onInspectDispatch: { store.inspectDispatch(id: $0) },
                    onSteerDispatch: { id in
                        steerDraft = ""
                        steeringDispatchID = id
                    },
                    onFollowupDispatch: { id in
                        followupDraft = ""
                        followupDispatchID = id
                    },
                    onCopyAttachCommand: { store.copyDispatchAttachCommand(id: $0) },
                    onStopDispatch: { store.stopDispatch(id: $0) },
                    onReplyAttention: { id in
                        attentionReplyDraft = ""
                        replyingAttentionID = id
                    },
                    onResolveAttention: { id, allow in
                        store.resolveAttention(id: id, allow: allow)
                    }
                )
            } else {
                chatDetailView
            }
        }
    }

    // MARK: - Chat View (Unified Winc Conversation + Codex Composer)

    private var chatDetailView: some View {
        let activeConvID = activeConversationID
        let snap = store.snapshot?.id == activeConvID ? store.snapshot : store.cachedSnapshot(for: activeConvID)
        let messages = snap?.messages ?? []
        let activeSession = store.sessions.first(where: { $0.id == activeConvID })
        let workspacePath = activeSession?.effectiveWorkspacePath
            ?? store.launcherWorkspace(for: activeConvID)
            ?? activeBot.defaultWorkspace?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? settings.effectiveWorkingDirectoryURL.path
        let isWaitingAttention = !store.openAttentions(forConversationID: activeConvID).isEmpty
        let isCurrentRunning = store.isConversationActivelyRunning(activeConvID)

        return VStack(spacing: 0) {
            chatHeader
            Rectangle().fill(palette.border).frame(height: 1)

            standaloneBotSessionStrip
            Rectangle().fill(palette.border).frame(height: 1)

            if let error = store.errorMessage, !error.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(2)
                    Spacer()
                    Button(String(localized: "Refresh")) {
                        store.refresh()
                    }
                    .controlSize(.mini)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.12))
                Rectangle().fill(palette.border).frame(height: 1)
            }

            AdeckDaemonConversationTranscriptView(
                conversationID: activeConvID,
                messages: messages,
                workingDirectory: workspacePath,
                isRunning: isCurrentRunning,
                isWaitingAttention: isWaitingAttention,
                transcriptAgentID: snap?.transcriptAgentID,
                transcriptPath: snap?.transcriptPath,
                liveTranscriptTurn: snap?.liveTranscriptTurn,
                emptyTitle: String(format: String(localized: "%@ Ready"), activeBot.title),
                emptySubtitle: activeBot.description.isEmpty
                    ? String(localized: "Isolated sessions, local/SSH worker dispatch, memory recall, and bot channels all run through the headless Rust engine.")
                    : activeBot.description,
                palette: palette,
                isSearchVisible: $isSearchVisible,
                searchFocusTrigger: $searchFocusTrigger,
                scrollToBottomTrigger: $scrollToBottomTrigger,
                onPreviewImages: { items, index in
                    presentImageLightbox(items: items, index: index)
                }
            )

            AdeckDaemonComposerView(
                conversationID: activeConvID,
                workingDirectory: workspacePath,
                isRunning: isCurrentRunning,
                isDaemonRunning: daemon.status.isRunning,
                isTerminalShown: false,
                palette: palette,
                bot: activeBot,
                botTitle: activeBot.title,
                onSend: { payload, overrides in
                    store.sendMessage(
                        payload,
                        conversationID: store.selectedConversationID,
                        agentID: activeBot.id,
                        executionOverrides: overrides
                    )
                    scrollToBottomTrigger &+= 1
                },
                onStop: {
                    store.cancelConversationRun(activeConvID)
                },
                onPreviewImages: { items, index in
                    presentImageLightbox(items: items, index: index)
                }
            )
        }
        .background(palette.canvasBg)
        .overlay {
            ConversationImageLightboxOverlay(
                state: $imageLightbox,
                onOpenInTab: { item in
                    if let url = item.fileURL {
                        AgentMarkdownHostActions.presentFilePreview(url)
                    }
                },
                onAnnotate: { _, image in
                    AdeckDaemonConversationTranscriptView.presentAnnotationWindow(for: image)
                }
            )
        }
        .onChange(of: activeConvID) { _, _ in
            imageLightbox = nil
        }
        .onChange(of: activeSection) { _, _ in
            imageLightbox = nil
        }
    }

    private func presentImageLightbox(
        items: [ConversationImageLightboxItem],
        index: Int
    ) {
        guard let next = ConversationImageLightboxState(items: items, currentIndex: index) else {
            return
        }
        withAnimation(.easeOut(duration: 0.16)) {
            imageLightbox = next
        }
    }

    private var chatHeader: some View {
        let botRunningCount = store.activeSessionCount(forBotID: activeBot.id)
        let botHasAttention = !store.openAttentions(forBotID: activeBot.id).isEmpty

        return HStack(spacing: 10) {
            AdeckDaemonBotAvatar(
                bot: activeBot,
                size: 26,
                isRunning: botRunningCount > 0,
                hasAttention: botHasAttention
            )
            VStack(alignment: .leading, spacing: 2) {
                Menu {
                    ForEach(store.sortedBots) { bot in
                        Button {
                            expandedBotIDs.insert(bot.id)
                            store.selectedBotID = bot.id
                            if let first = store.sessions(forBotID: bot.id).first {
                                store.selectSession(first.id)
                            } else {
                                store.createNewSession(agentID: bot.id)
                            }
                        } label: {
                            if bot.id == activeBot.id {
                                Label(bot.title, systemImage: "checkmark")
                            } else {
                                Text(bot.title)
                            }
                        }
                    }
                    Divider()
                    Button {
                        botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: nil, initialTab: .profile)
                    } label: {
                        Label(String(localized: "Create New Bot…"), systemImage: "plus.circle")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(activeBot.title)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                let activeConvID = store.selectedConversationID ?? store.snapshot?.id ?? ""
                let activeSummary = activeConvID.isEmpty ? nil : store.sessions.first(where: { $0.id == activeConvID })
                let resolvedWorkspacePath = activeSummary?.effectiveWorkspacePath
                    ?? (activeConvID.isEmpty ? nil : store.launcherWorkspace(for: activeConvID))
                    ?? activeBot.defaultWorkspace?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? settings.effectiveWorkingDirectoryURL.path
                let workspaceName = activeSummary?.workspaceDisplayName
                    ?? (resolvedWorkspacePath as NSString).lastPathComponent
                let lastUpdatedDate = AdeckDaemonConversationTurnBuilder.parseDate(
                    store.snapshot?.updatedAt
                        ?? activeSummary?.updatedAt
                        ?? activeSummary?.createdAt
                )

                AdeckDaemonHeaderSubtitleItem(
                    conversationID: activeConvID,
                    sourceLabel: settings.effectiveDriverSummary(for: activeBot),
                    workspaceName: workspaceName.isEmpty ? nil : workspaceName,
                    workspaceTooltip: resolvedWorkspacePath,
                    lastUpdatedDate: lastUpdatedDate,
                    palette: palette
                )
                .onAppear {
                    if !activeConvID.isEmpty {
                        store.refreshUnderlyingCLIMetadataIfNeeded(forConversationID: activeConvID)
                    }
                }
                .onChange(of: activeConvID) { _, nextID in
                    if !nextID.isEmpty {
                        store.refreshUnderlyingCLIMetadataIfNeeded(forConversationID: nextID)
                    }
                }
            }
            Spacer()

            HStack(spacing: 5) {
                ForEach(activeBotChannels.prefix(3)) { channel in
                    Button {
                        botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: activeBot, initialTab: .channels)
                    } label: {
                        AdeckDaemonChannelBadgePill(channel: channel, compact: false)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: activeBot, initialTab: .channels)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: activeBotChannels.isEmpty ? "paperplane" : "plus")
                            .font(.system(size: 10, weight: .semibold))
                        if activeBotChannels.isEmpty {
                            Text(String(localized: "Bind Channel"))
                                .font(.system(size: 10.5, weight: .medium))
                        }
                    }
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, activeBotChannels.isEmpty ? 8 : 6)
                    .frame(height: 22)
                    .background(Capsule().fill(palette.hoverBg.opacity(0.75)))
                    .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .help(String(localized: "Bind Feishu, WeChat, or Webhook channel to this Bot"))
            }

            Button {
                botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: activeBot, initialTab: .profile)
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Bot Settings & Soul"))

            Button {
                withAnimation(.easeOut(duration: 0.14)) {
                    if isSearchVisible {
                        isSearchVisible = false
                    } else {
                        isSearchVisible = true
                        searchFocusTrigger &+= 1
                    }
                }
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isSearchVisible ? palette.textPrimary : palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isSearchVisible ? palette.hoverBg : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(ShortcutTooltipFormatter.tooltip(String(localized: "Toggle Search"), shortcut: "⌘F"))
            .commandShortcutOverlayBadge(
                "⌘F",
                style: .overlay,
                alignment: .bottom,
                compact: true,
                offset: CGSize(width: 0, height: 7)
            )

            if let copyConvID = store.selectedConversationID ?? store.snapshot?.id,
               !copyConvID.isEmpty {
                let copySummary = store.sessions.first(where: { $0.id == copyConvID })
                let copyWorkspace = copySummary?.effectiveWorkspacePath
                    ?? store.launcherWorkspace(for: copyConvID)
                    ?? activeBot.defaultWorkspace?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? settings.effectiveWorkingDirectoryURL.path
                AgentSessionCopyMenuButton(
                    latestResponseText: store.latestAssistantReply(forConversationID: copyConvID),
                    fullConversationText: (store.cachedSnapshot(for: copyConvID)?.messages.isEmpty == false)
                        ? { store.fullConversationText(forConversationID: copyConvID) }
                        : nil,
                    sessionID: copyConvID,
                    resumeCommand: nil,
                    workingDirectory: copyWorkspace,
                    isRemote: false,
                    transcriptFileURL: store.underlyingCLITranscriptURL(forConversationID: copyConvID),
                    palette: palette
                )
            }

            if settings.debugPanelEnabled {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showDebugDrawer.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: showDebugDrawer ? "ladybug.fill" : "ladybug")
                            .font(.system(size: 12))
                            .foregroundStyle(showDebugDrawer ? Color.orange : palette.textSecondary)
                        Text(String(localized: "Debug"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textPrimary)
                        if debugStore.activeWorkCount > 0 {
                            Text("\(debugStore.activeWorkCount)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.green)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 0.5)
                                .background(Color.green.opacity(0.16), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(showDebugDrawer ? Color.orange.opacity(0.14) : palette.hoverBg.opacity(0.65))
                    )
                }
                .buttonStyle(.plain)
                .help(String(localized: "Toggle Adeck Daemon Debug Panel"))
            }
            Button {
                store.refresh()
                store.refreshBots()
                store.refreshDaemonChannels()
                store.refreshAttentions()
                store.refreshInterruptedTurns()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Refresh"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(palette.headerBg)
    }

    private var standaloneBotSessionStrip: some View {
        let sessions = Array(activeBotSessions.prefix(12))
        let runningCount = store.activeSessionCount(forBotID: activeBot.id)
        let accent = AdeckDaemonBotVisualStyle.accentColor(for: activeBot.id)

        return HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(sessions) { session in
                        let isSelected = session.id == store.selectedConversationID
                        let isSessionRunning = store.isConversationActivelyRunning(session.id)
                        let hasAttention = !store.openAttentions(forConversationID: session.id).isEmpty

                        Button {
                            store.selectSession(session.id)
                        } label: {
                            HStack(spacing: 5) {
                                if isSessionRunning {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .scaleEffect(0.62)
                                        .frame(width: 11, height: 11)
                                } else {
                                    Circle()
                                        .fill(hasAttention ? Color.orange : (isSelected ? accent : palette.textDim.opacity(0.6)))
                                        .frame(width: 5.5, height: 5.5)
                                }
                                if let kind = session.channelKind, session.isExternalChannel {
                                    Image(systemName: AdeckDaemonBotVisualStyle.channelIcon(for: kind))
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(AdeckDaemonBotVisualStyle.channelColor(for: kind))
                                }
                                Text(session.resolvedTitle)
                                    .font(.system(size: 11, weight: (isSelected && session.hasExplicitTitle) ? .semibold : (session.hasExplicitTitle ? .medium : .regular)))
                                    .foregroundStyle(
                                        session.hasExplicitTitle
                                            ? (isSelected ? palette.textPrimary : palette.textSecondary)
                                            : palette.textDim
                                    )
                                    .lineLimit(1)
                                    .frame(maxWidth: 155, alignment: .leading)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(isSelected ? palette.cardBg : palette.hoverBg.opacity(0.45))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? accent.opacity(0.45) : palette.border.opacity(0.75),
                                        lineWidth: isSelected ? 1 : 0.75
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 1)
            }

            if runningCount > 1 {
                HStack(spacing: 3) {
                    Circle().fill(Color.green).frame(width: 5, height: 5)
                    Text(String(format: String(localized: "%lld parallel"), Int64(runningCount)))
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.green)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.12), in: Capsule())
            }

            Button {
                expandedBotIDs.insert(activeBot.id)
                store.createNewSession(agentID: activeBot.id)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                    Text(String(localized: "New Session"))
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(palette.hoverBg.opacity(0.65)))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(palette.border, lineWidth: 0.75))
            }
            .buttonStyle(.plain)
            .help(String(localized: "Start another concurrent session with this Bot"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(palette.headerBg.opacity(0.75))
    }

    // MARK: - Targets View (Local & SSH Inject 2.0)

    private var targetsView: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Execution Targets"))
                        .font(.headline)
                    Text(String(localized: "Local machine and SSH remote hosts orchestrated by Adeck Daemon."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(String(localized: "Refresh")) {
                    store.refreshTargets()
                }
                Button(String(localized: "Add SSH Target")) {
                    showNewTargetSheet = true
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(16)
            Divider()

            if store.targets.isEmpty {
                ContentUnavailableView(
                    String(localized: "No Targets"),
                    systemImage: "server.rack",
                    description: Text(String(localized: "Add an SSH remote host to probe CLIs, inject hooks, and dispatch isolated workers remotely."))
                )
            } else {
                List(store.targets) { target in
                    HStack(spacing: 12) {
                        Circle()
                            .fill(target.status == "connected" || target.kind == "local" ? Color.green : Color.secondary)
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(target.name)
                                    .font(.callout.weight(.semibold))
                                Text(target.kind.uppercased())
                                    .font(.caption2.monospaced())
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.primary.opacity(0.08), in: Capsule())
                                Text(target.status)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            let hostDisplay = [target.user, target.host].compactMap { $0 }.joined(separator: "@")
                            Text(hostDisplay.isEmpty ? target.id : hostDisplay)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            if let clis = target.capabilities?.installedCLIs, !clis.isEmpty {
                                Text("CLIs: \(clis.joined(separator: ", "))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Button(String(localized: "Probe")) {
                            store.runTargetAction(id: target.id, action: "probe")
                        }
                        .controlSize(.small)
                        if target.kind == "ssh" {
                            Button(String(localized: "Inject")) {
                                store.runTargetAction(id: target.id, action: "inject", body: ["global": false])
                            }
                            .controlSize(.small)
                            Button(String(localized: "Test Tunnel")) {
                                store.runTargetAction(id: target.id, action: "test-tunnel")
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                    .contextMenu {
                        Button(String(localized: "Probe")) {
                            store.runTargetAction(id: target.id, action: "probe")
                        }
                        if target.kind == "ssh" {
                            Button(String(localized: "Connect Tunnel")) {
                                store.runTargetAction(id: target.id, action: "connect")
                            }
                            Button(String(localized: "Disconnect Tunnel")) {
                                store.runTargetAction(id: target.id, action: "disconnect")
                            }
                            Button(String(localized: "Inject Scoped Kit")) {
                                store.runTargetAction(id: target.id, action: "inject", body: ["global": false])
                            }
                            Button(String(localized: "Inject Host-Wide Hooks")) {
                                store.runTargetAction(id: target.id, action: "inject", body: ["global": true])
                            }
                            Button(String(localized: "Uninject Hooks")) {
                                store.runTargetAction(id: target.id, action: "uninject")
                            }
                            Button(String(localized: "Test Tunnel")) {
                                store.runTargetAction(id: target.id, action: "test-tunnel")
                            }
                        }
                        Divider()
                        Button(String(localized: "Copy Target ID")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(target.id, forType: .string)
                        }
                        if target.kind != "local" {
                            Divider()
                            Button(String(localized: "Delete"), role: .destructive) {
                                store.deleteTarget(id: target.id)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Rust Dispatches View

    private var dispatchesView: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Worker Dispatches"))
                        .font(.headline)
                    Text(String(localized: "Local and SSH worker agents orchestrated by the headless Adeck Daemon."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(String(localized: "Refresh")) {
                    store.refreshDispatches()
                }
            }
            .padding(16)
            Divider()

            if store.dispatches.isEmpty {
                ContentUnavailableView(
                    String(localized: "No Dispatches"),
                    systemImage: "bolt.horizontal.circle",
                    description: Text(String(localized: "Worker dispatches launched by Adeck Daemon across local and SSH targets appear here."))
                )
            } else {
                List(store.dispatches) { item in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text("\(item.executor) @ \(item.targetID)")
                                    .font(.callout.weight(.semibold))
                                Text(item.state)
                                    .font(.caption.monospaced())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(AdeckHighlight.accent.opacity(0.14), in: Capsule())
                                if let tool = item.currentTool, !tool.isEmpty {
                                    Text(tool)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(item.workspacePath)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let summary = item.summary ?? item.progressNote, !summary.isEmpty {
                                Text(summary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer()
                        Button(String(localized: "Inspect")) {
                            store.inspectDispatch(id: item.id)
                        }
                        .controlSize(.small)
                        if item.state == "running" || item.state == "queued" {
                            Button(String(localized: "Steer")) {
                                steerDraft = ""
                                steeringDispatchID = item.id
                            }
                            .controlSize(.small)
                            Button(String(localized: "Stop"), role: .destructive) {
                                store.stopDispatch(id: item.id)
                            }
                            .controlSize(.small)
                        } else {
                            Button(String(localized: "Follow-up")) {
                                followupDraft = ""
                                followupDispatchID = item.id
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 4)
                    .contextMenu {
                        Button(String(localized: "Inspect Output & Diff")) {
                            store.inspectDispatch(id: item.id)
                        }
                        if item.state == "running" || item.state == "queued" {
                            Button(String(localized: "Steer Worker")) {
                                steerDraft = ""
                                steeringDispatchID = item.id
                            }
                            Button(String(localized: "Stop"), role: .destructive) {
                                store.stopDispatch(id: item.id)
                            }
                        } else {
                            Button(String(localized: "Follow-up Prompt")) {
                                followupDraft = ""
                                followupDispatchID = item.id
                            }
                        }
                        Button(String(localized: "Copy Attach Command")) {
                            store.copyDispatchAttachCommand(id: item.id)
                        }
                        Divider()
                        Button(String(localized: "Copy Dispatch ID")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(item.id, forType: .string)
                        }
                        Button(String(localized: "Copy Workspace Path")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(item.workspacePath, forType: .string)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Bot-Bound Scheduled Tasks View

    private var cronJobsView: some View {
        AdeckDaemonScheduledTasksManagerView(
            scopedBot: nil,
            compactHeader: false,
            autoFocusSearch: true,
            onOpenSession: { sessionID in
                activeSection = .chat
                store.selectSession(sessionID)
            },
            onOpenBotSettings: { bot, tab in
                botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: bot, initialTab: tab)
            }
        )
    }
}

// MARK: - Sheets

struct DispatchDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    let dispatch: AdeckDaemonClient.DaemonDispatch
    let onRefresh: () -> Void
    let onSteer: (String) -> Void
    let onFollowup: (String) -> Void
    let onCopyAttach: () -> Void
    let onStop: () -> Void

    @State private var inputText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(dispatch.executor) @ \(dispatch.targetID)")
                        .font(.headline)
                    Text("\(dispatch.state) · \(dispatch.workspacePath)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(String(localized: "Copy Attach Command"), action: onCopyAttach)
                    .controlSize(.small)
                Button(String(localized: "Refresh"), action: onRefresh)
                    .controlSize(.small)
                if dispatch.state == "running" || dispatch.state == "queued" {
                    Button(String(localized: "Stop"), role: .destructive, action: onStop)
                        .controlSize(.small)
                }
                Button(String(localized: "Done")) { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }

            if let diff = dispatch.diffStat, !diff.isEmpty {
                Text(diff)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            }

            ScrollView {
                Text(dispatch.tailOutput ?? dispatch.summary ?? String(localized: "No output captured yet."))
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))

            HStack(spacing: 8) {
                TextField(
                    dispatch.state == "running"
                        ? String(localized: "Send live guidance to worker…")
                        : String(localized: "Send follow-up prompt…"),
                    text: $inputText
                )
                .textFieldStyle(.roundedBorder)
                Button(dispatch.state == "running"
                       ? String(localized: "Steer")
                       : String(localized: "Follow-up")) {
                    let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    if dispatch.state == "running" {
                        onSteer(trimmed)
                    } else {
                        onFollowup(trimmed)
                    }
                    inputText = ""
                }
                .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 640, height: 480)
    }
}

private struct NewRustTargetSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var host = ""
    @State private var user = ""
    @State private var portText = "22"
    @State private var identityFile = ""
    @State private var autoConnect = true

    let onCreate: (String, String, String?, Int?, String?, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "Add SSH Target"))
                .font(.headline)

            Form {
                TextField(String(localized: "Target Name"), text: $name)
                TextField(String(localized: "Host (IP or hostname)"), text: $host)
                TextField(String(localized: "SSH User (optional)"), text: $user)
                TextField(String(localized: "SSH Port"), text: $portText)
                TextField(String(localized: "Identity File (optional)"), text: $identityFile)
                Toggle(String(localized: "Auto-connect reverse tunnel"), isOn: $autoConnect)
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(String(localized: "Cancel")) { dismiss() }
                Button(String(localized: "Add Target")) {
                    onCreate(
                        name.trimmingCharacters(in: .whitespacesAndNewlines),
                        host.trimmingCharacters(in: .whitespacesAndNewlines),
                        user.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                        Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
                        identityFile.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                        autoConnect
                    )
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(18)
        .frame(width: 460)
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

#endif
