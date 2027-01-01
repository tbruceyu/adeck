#if os(macOS)
import AppKit
import AdeckHUD
import SwiftUI

/// Orca-style Bots roster displayed at the top of `VerticalTabRail`.
/// Composes the sticky `AdeckDaemonRailHeaderSection` and `AdeckDaemonRailBotsListSection`
/// for SwiftUI hosts; the AppKit rail mounts them separately so the header stays
/// pinned while only the bot list scrolls.
struct AdeckDaemonActiveRailSection: View {
    weak var anchorWindow: NSWindow?
    let ghostty: Ghostty.App?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AdeckDaemonRailHeaderSection(
                anchorWindow: anchorWindow,
                ghostty: ghostty
            )
            AdeckDaemonRailBotsListSection(
                anchorWindow: anchorWindow,
                ghostty: ghostty
            )
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// Sticky header bar for the Bots section (clickable `[Icon] Bots` -> Level-2 Session History + `+` New Bot).
struct AdeckDaemonRailHeaderSection: View {
    weak var anchorWindow: NSWindow?
    let ghostty: Ghostty.App?
    var resolveAnchorWindow: (() -> NSWindow?)? = nil

    private var currentAnchorWindow: NSWindow? {
        resolveAnchorWindow?() ?? anchorWindow ?? NSApp.keyWindow
    }

    @ObservedObject private var adeckDaemonStore = AdeckDaemonStore.shared
    @ObservedObject private var debugStore = AdeckDaemonDebugStore.shared
    @ObservedObject private var railStore = AdeckDaemonRailWorkspaceStore.shared
    @ObservedObject private var daemon = AdeckDaemonSupervisor.shared

    @State private var isBotsHeaderHovered = false
    @State private var isNewBotHovered = false

    private var runningConversationIDs: Set<String> {
        var ids = adeckDaemonStore.allRunningConversationIDs
        ids.formUnion(debugStore.coordinatorTurns.filter(\.isActive).map(\.sessionID))
        return ids
    }

    private var totalRunningCount: Int {
        runningConversationIDs.count
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                railStore.openHistoryPage(
                    for: currentAnchorWindow,
                    botID: nil,
                    adeckDaemonStore: adeckDaemonStore
                )
            } label: {
                HStack(spacing: 6) {
                    AdeckDaemonIcon(size: 14, style: .branded)

                    Text(String(localized: "Bots"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isBotsHeaderHovered ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    if totalRunningCount > 0 {
                        HStack(spacing: 3) {
                            Circle()
                                .fill(TabRailAdaptiveColor.runningGreenColor)
                                .frame(width: 5, height: 5)
                            Text("\(totalRunningCount)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 5)
                        .padding(.vertical, 0.5)
                        .background(TabRailAdaptiveColor.runningGreenColor.opacity(0.14), in: Capsule())
                        .help(String(format: String(localized: "%lld active sessions running"), Int64(totalRunningCount)))
                    }

                    if !adeckDaemonStore.openAttentions.isEmpty {
                        Circle()
                            .fill(TabRailAdaptiveColor.waitingOrangeColor)
                            .frame(width: 6, height: 6)
                            .help(String(localized: "Pending Bot approval"))
                    } else if !daemon.status.isRunning {
                        Circle()
                            .fill(Color.secondary.opacity(0.45))
                            .frame(width: 5.5, height: 5.5)
                            .help(String(localized: "Adeck Daemon Offline"))
                    }

                    if isBotsHeaderHovered {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isBotsHeaderHovered ? Color.primary.opacity(0.08) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isBotsHeaderHovered = $0 }
            .help(String(localized: "View All Bot Session History"))
            .accessibilityLabel(String(localized: "View All Bot Session History"))

            Button {
                railStore.openBotSettings(for: nil, tab: .profile)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isNewBotHovered ? Color.primary : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isNewBotHovered ? Color.primary.opacity(0.08) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isNewBotHovered = $0 }
            .help(String(localized: "Create New Bot"))
            .accessibilityLabel(String(localized: "Create New Bot"))
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .overlay(
            TabContextMenuHost(makeMenu: {
                AdeckDaemonSessionContextMenu.makeSectionHeaderMenu(
                    anchorWindow: currentAnchorWindow,
                    ghostty: ghostty,
                    adeckDaemonStore: adeckDaemonStore,
                    railStore: railStore
                )
            })
        )
    }
}

/// Scrollable list of Orca-style Bot clusters and nested concurrent sessions.
struct AdeckDaemonRailBotsListSection: View {
    weak var anchorWindow: NSWindow?
    let ghostty: Ghostty.App?
    var resolveAnchorWindow: (() -> NSWindow?)? = nil

    private var currentAnchorWindow: NSWindow? {
        resolveAnchorWindow?() ?? anchorWindow ?? NSApp.keyWindow
    }

    @ObservedObject private var adeckDaemonStore = AdeckDaemonStore.shared
    @ObservedObject private var debugStore = AdeckDaemonDebugStore.shared
    @ObservedObject private var railStore = AdeckDaemonRailWorkspaceStore.shared

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredBotID: String?
    @State private var hoveredSessionID: String?
    @State private var treeGuideLineWidth: CGFloat = CGFloat(SidebarAppearanceSettings.treeGuideWidth())

    /// Crisp ease-out disclosure curve matching the right-side File Tree / Changes
    /// expand/collapse motion: immediate response, smooth glide, zero spring bounce.
    private var disclosureAnimation: Animation? {
        AdeckDaemonBotDisclosureMotion.animation(reduceMotion: reduceMotion)
    }

    private var runningConversationIDs: Set<String> {
        var ids = adeckDaemonStore.allRunningConversationIDs
        ids.formUnion(debugStore.coordinatorTurns.filter(\.isActive).map(\.sessionID))
        return ids
    }

    private var presentedConversationID: String? {
        railStore.presentedConversationID(for: currentAnchorWindow)
    }

    private var presentedBotID: String? {
        guard let convID = presentedConversationID else { return nil }
        return adeckDaemonStore.sessions.first(where: { $0.id == convID })?.effectiveBotID
            ?? adeckDaemonStore.cachedSnapshot(for: convID)?.effectiveBotID
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AdeckDaemonBotsSectionLayout.botRowSpacing) {
            ForEach(adeckDaemonStore.sortedBots) { bot in
                botCluster(bot)
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, AdeckDaemonBotsSectionLayout.listTopPadding)
        .padding(.bottom, AdeckDaemonBotsSectionLayout.listBottomPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onHover { hovering in
            if !hovering {
                hoveredBotID = nil
                hoveredSessionID = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: SidebarAppearanceSettings.didChangeNotification)) { _ in
            treeGuideLineWidth = CGFloat(SidebarAppearanceSettings.treeGuideWidth())
        }
        .onReceive(NotificationCenter.default.publisher(for: AdeckSettingsRegistry.didChangeNotification)) { _ in
            treeGuideLineWidth = CGFloat(SidebarAppearanceSettings.treeGuideWidth())
        }
    }

    @ViewBuilder
    private func botCluster(_ bot: VaultAgentProfile) -> some View {
        let isExpanded = railStore.isBotExpanded(bot.id)
        let isBotSelected = presentedBotID == bot.id
        let isBotHovered = hoveredBotID == bot.id
        let botChannels = adeckDaemonStore.channels(forBotID: bot.id)
        let botAllSessions = adeckDaemonStore.sessions(forBotID: bot.id)
        let visibleSessions = railStore.visibleSessions(
            forBotID: bot.id,
            sessions: adeckDaemonStore.sessions,
            dispatches: adeckDaemonStore.dispatches,
            openAttentions: adeckDaemonStore.openAttentions,
            runningConversationIDs: runningConversationIDs
        )
        let botRunningCount = botAllSessions.filter { runningConversationIDs.contains($0.id) }.count
        let botHasAttention = !adeckDaemonStore.openAttentions(forBotID: bot.id).isEmpty
        let botEnabledSchedules = adeckDaemonStore.enabledCronJobCount(forBotID: bot.id)
        let hiddenSessionCount = max(0, botAllSessions.count - visibleSessions.count)
        let latestSessionByCronJob = latestSessionIDByCronJobID(in: botAllSessions)
        let cronJobsByID = Dictionary(
            adeckDaemonStore.cronJobs(forBotID: bot.id).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        VStack(alignment: .leading, spacing: 0) {
            // Single-line native Bot group header: calm transparent rest state, subtle
            // hover/collapsed-selection highlight, and single-place right-aligned status.
            HStack(spacing: 5) {
                Button {
                    withAnimation(disclosureAnimation) {
                        railStore.toggleBotExpanded(bot.id)
                    }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(isBotHovered ? Color.secondary : Color.secondary.opacity(0.65))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 12, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    if !isExpanded {
                        withAnimation(disclosureAnimation) {
                            railStore.expandBot(bot.id)
                        }
                    }
                    railStore.openBotWorkspace(bot, in: currentAnchorWindow, adeckDaemonStore: adeckDaemonStore)
                } label: {
                    HStack(spacing: 6) {
                        AdeckDaemonBotAvatar(
                            bot: bot,
                            size: 17,
                            isRunning: false,
                            hasAttention: false
                        )

                        Text(bot.title)
                            .font(.system(size: 12, weight: isBotSelected ? .semibold : .medium))
                            .foregroundStyle(isBotSelected ? Color.primary : Color.primary.opacity(0.90))
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if !botChannels.isEmpty {
                            HStack(spacing: 3) {
                                ForEach(botChannels.prefix(2)) { channel in
                                    RailChannelMiniIcon(channel: channel)
                                }
                                if botChannels.count > 2 {
                                    Text("+\(botChannels.count - 2)")
                                        .font(.system(size: 9, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        Spacer(minLength: 4)
                    }
                    .frame(maxWidth: .infinity, minHeight: AdeckDaemonBotsSectionLayout.collapsedBotContentHeight, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isBotHovered {
                    HStack(spacing: 2) {
                        Button {
                            withAnimation(disclosureAnimation) {
                                railStore.expandBot(bot.id)
                            }
                            adeckDaemonStore.createNewSession(agentID: bot.id) { createdID in
                                railStore.openSession(createdID, in: currentAnchorWindow, adeckDaemonStore: adeckDaemonStore)
                            }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "New Parallel Session"))

                        Button {
                            railStore.openBotSettings(for: bot, tab: .channels)
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 18, height: 18)
                                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Bot Settings & Channels"))
                    }
                } else if botHasAttention {
                    Circle()
                        .fill(TabRailAdaptiveColor.waitingOrangeColor)
                        .frame(width: 6, height: 6)
                        .padding(.trailing, 2)
                } else if botRunningCount > 0 {
                    HStack(spacing: 3) {
                        Circle()
                            .fill(TabRailAdaptiveColor.runningGreenColor)
                            .frame(width: 5, height: 5)
                        Text("\(botRunningCount)")
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(TabRailAdaptiveColor.runningGreenColor)
                    }
                    .padding(.trailing, 2)
                } else if !botAllSessions.isEmpty {
                    Text("\(botAllSessions.count)")
                        .font(.system(size: 10.5, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(Color.secondary.opacity(0.72))
                        .padding(.trailing, 2)
                }
            }
            .frame(
                maxWidth: .infinity,
                minHeight: AdeckDaemonBotsSectionLayout.collapsedBotContentHeight,
                maxHeight: AdeckDaemonBotsSectionLayout.collapsedBotContentHeight,
                alignment: .leading
            )
            .padding(.horizontal, 6)
            .padding(.vertical, AdeckDaemonBotsSectionLayout.collapsedBotVerticalPadding)
            .background(
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(
                        (isBotSelected && !isExpanded)
                            ? AdeckHighlight.accent.opacity(0.14)
                            : (isBotHovered ? Color.primary.opacity(0.055) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering {
                    hoveredBotID = bot.id
                    hoveredSessionID = nil
                } else if hoveredBotID == bot.id {
                    hoveredBotID = nil
                }
            }
            .help(botTooltip(bot, channels: botChannels, sessionCount: botAllSessions.count, scheduleCount: botEnabledSchedules))
            .overlay(
                TabContextMenuHost(makeMenu: {
                    AdeckDaemonSessionContextMenu.makeBotMenu(
                        bot: bot,
                        anchorWindow: currentAnchorWindow,
                        ghostty: ghostty,
                        adeckDaemonStore: adeckDaemonStore,
                        railStore: railStore
                    )
                })
            )

            // Indented concurrent sessions under this Bot, smoothly revealed via clipped
            // vertical height interpolation so sibling Bot cards glide without overlap.
            BotSessionsDisclosureContainer(
                isExpanded: isExpanded,
                animation: disclosureAnimation
            ) {
                VStack(alignment: .leading, spacing: 1) {
                    if visibleSessions.isEmpty {
                        Button {
                            adeckDaemonStore.createNewSession(agentID: bot.id) { createdID in
                                railStore.openSession(createdID, in: currentAnchorWindow, adeckDaemonStore: adeckDaemonStore)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "plus.bubble")
                                    .font(.system(size: 10))
                                Text(String(localized: "Start a session…"))
                                    .font(.system(size: 11))
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        ForEach(visibleSessions) { session in
                            let isLatestCronFailed: Bool = {
                                guard let jobID = session.cronJobID,
                                      latestSessionByCronJob[jobID] == session.id,
                                      let status = cronJobsByID[jobID]?.lastStatus?.lowercased() else {
                                    return false
                                }
                                return status == "failed" || status == "error"
                            }()
                            nestedSessionRow(
                                session,
                                isLatestCronFailed: isLatestCronFailed
                            )
                        }

                        if hiddenSessionCount > 0 {
                            RailMoreSessionsButton(totalCount: botAllSessions.count) {
                                railStore.openHistoryPage(
                                    for: currentAnchorWindow,
                                    botID: bot.id,
                                    adeckDaemonStore: adeckDaemonStore
                                )
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 16)
                .overlay(alignment: .leading) {
                    if treeGuideLineWidth > 0 {
                        let guideColor = AdeckDaemonBotVisualStyle.accentColor(for: bot.id)
                            .opacity(Double(TabRailAdaptiveColor.treeGuideAlpha(
                                isDark: colorScheme == .dark,
                                isActive: isBotSelected
                            )))
                        Capsule(style: .continuous)
                            .fill(guideColor)
                            .frame(width: treeGuideLineWidth)
                            .padding(.leading, max(0, 12 - treeGuideLineWidth * 0.5))
                            .padding(.vertical, 3)
                    }
                }
                .padding(.top, 1)
                .padding(.bottom, 2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func nestedSessionRow(
        _ session: AdeckDaemonConversationSummary,
        isLatestCronFailed: Bool
    ) -> some View {
        let isSelected = presentedConversationID == session.id
        let isHovered = hoveredSessionID == session.id
        let isRunning = adeckDaemonStore.isConversationActivelyRunning(session.id)
        let hasAttention = !adeckDaemonStore.openAttentions(forConversationID: session.id).isEmpty
        let activeWorkers = adeckDaemonStore.dispatches(forConversationID: session.id).filter(\.isActiveState).count
        let isPinned = railStore.isPinned(session.id)
        let isTerminalOpen = railStore.isTerminalShown(for: session.id)
        let rawTimestamp = session.updatedAt ?? session.createdAt
        let compactTime = AdeckDaemonRailTimestampFormatter.compactTimestamp(for: rawTimestamp)
        let parsedTimestamp = AdeckDaemonRailTimestampFormatter.parseDate(rawTimestamp)
        let showDismiss = isHovered && !isRunning

        return HStack(spacing: 5.5) {
            Button {
                railStore.openSession(session.id, in: currentAnchorWindow, adeckDaemonStore: adeckDaemonStore)
            } label: {
                HStack(spacing: 5.5) {
                    sessionLeadingIndicator(
                        sourceKind: session.railSourceKind,
                        isSelected: isSelected,
                        isRunning: isRunning,
                        hasAttention: hasAttention,
                        isLatestCronFailed: isLatestCronFailed
                    )
                    .frame(width: 13, height: 13, alignment: .center)

                    HStack(spacing: 4) {
                        Text(session.railDisplayTitle)
                            .font(.system(size: 11.5, weight: (isSelected && session.hasExplicitTitle) ? .medium : .regular))
                            .foregroundStyle(
                                session.hasExplicitTitle
                                    ? (isSelected ? Color.primary : Color.primary.opacity(0.86))
                                    : Color.secondary.opacity(isSelected ? 0.88 : 0.65)
                            )
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 7.5))
                                .foregroundStyle(Color.secondary.opacity(0.75))
                        }
                        if isTerminalOpen {
                            Image(systemName: "terminal")
                                .font(.system(size: 8))
                                .foregroundStyle(AdeckHighlight.foreground)
                                .help(String(localized: "Terminal Visible"))
                        }
                        if activeWorkers > 0 {
                            Text("\(activeWorkers)w")
                                .font(.system(size: 9.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(AdeckHighlight.foreground)
                                .fixedSize(horizontal: true, vertical: false)
                                .help(String(format: String(localized: "%lld workers"), Int64(activeWorkers)))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Zero-jitter trailing slot: timestamp stays in layout when hidden by hover dismiss button.
            ZStack(alignment: .trailing) {
                if isRunning {
                    if let parsedTimestamp {
                        RailRunningElapsedLabel(
                            startDate: parsedTimestamp,
                            fallbackText: compactTime
                        )
                    } else if let compactTime {
                        Text(compactTime)
                            .font(.system(size: 10, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(TabRailAdaptiveColor.runningGreenColor)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                } else if let compactTime {
                    Text(compactTime)
                        .font(.system(size: 10, weight: .regular))
                        .monospacedDigit()
                        .foregroundStyle(isSelected ? Color.secondary : Color.secondary.opacity(0.72))
                        .fixedSize(horizontal: true, vertical: false)
                        .opacity(showDismiss ? 0 : 1)
                }

                if showDismiss {
                    Button {
                        railStore.deactivateSession(session.id, in: currentAnchorWindow)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                            .background(Color.primary.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Hide from Active List"))
                }
            }
        }
        .frame(minHeight: 25)
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(
                    isSelected
                        ? AdeckHighlight.accent.opacity(0.15)
                        : (isHovered ? Color.primary.opacity(0.055) : Color.clear)
                )
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            if hovering {
                hoveredSessionID = session.id
                hoveredBotID = nil
            } else if hoveredSessionID == session.id {
                hoveredSessionID = nil
            }
        }
        .help(sessionTooltip(session, isLatestCronFailed: isLatestCronFailed))
        .overlay(
            TabContextMenuHost(makeMenu: {
                AdeckDaemonSessionContextMenu.makeSessionMenu(
                    session: session,
                    anchorWindow: currentAnchorWindow,
                    ghostty: ghostty,
                    adeckDaemonStore: adeckDaemonStore,
                    railStore: railStore,
                    isInActiveList: true
                )
            })
        )
    }

    @ViewBuilder
    private func sessionLeadingIndicator(
        sourceKind: AdeckDaemonSessionSourceKind,
        isSelected: Bool,
        isRunning: Bool,
        hasAttention: Bool,
        isLatestCronFailed: Bool
    ) -> some View {
        if hasAttention {
            Circle()
                .fill(TabRailAdaptiveColor.waitingOrangeColor)
                .frame(width: 6, height: 6)
        } else if isRunning {
            RailActivitySpinnerView(diameter: 10)
        } else if isLatestCronFailed {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.red.opacity(0.85))
        } else {
            switch sourceKind {
            case .cron:
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(isSelected ? AdeckHighlight.foreground : Color.secondary.opacity(0.78))
            case .wechat:
                Image(systemName: "message.fill")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(AdeckDaemonBotVisualStyle.channelColor(for: "wechat").opacity(0.82))
            case .feishu:
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(AdeckDaemonBotVisualStyle.channelColor(for: "feishu").opacity(0.82))
            case .webhook:
                Image(systemName: "link")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(isSelected ? AdeckHighlight.foreground : Color.secondary.opacity(0.78))
            case .cli:
                Image(systemName: "terminal")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(isSelected ? AdeckHighlight.foreground : Color.secondary.opacity(0.78))
            case .local:
                Circle()
                    .fill(isSelected ? AdeckHighlight.foreground : Color.secondary.opacity(0.28))
                    .frame(width: 4.5, height: 4.5)
            }
        }
    }

    private func latestSessionIDByCronJobID(
        in sessions: [AdeckDaemonConversationSummary]
    ) -> [String: String] {
        var latestID: [String: String] = [:]
        var latestDate: [String: Date] = [:]
        var latestRaw: [String: String] = [:]
        for session in sessions {
            guard let jobID = session.cronJobID else { continue }
            let raw = session.updatedAt ?? session.createdAt ?? ""
            let parsed = AdeckDaemonRailTimestampFormatter.parseDate(raw)
            if latestID[jobID] == nil {
                latestID[jobID] = session.id
                if let parsed { latestDate[jobID] = parsed }
                latestRaw[jobID] = raw
            } else if let parsed, let existing = latestDate[jobID] {
                if parsed > existing {
                    latestID[jobID] = session.id
                    latestDate[jobID] = parsed
                    latestRaw[jobID] = raw
                }
            } else if parsed != nil, latestDate[jobID] == nil {
                latestID[jobID] = session.id
                latestDate[jobID] = parsed
                latestRaw[jobID] = raw
            } else if raw > (latestRaw[jobID] ?? "") {
                latestID[jobID] = session.id
                latestRaw[jobID] = raw
            }
        }
        return latestID
    }

    private func sessionTooltip(
        _ session: AdeckDaemonConversationSummary,
        isLatestCronFailed: Bool
    ) -> String {
        var lines = [session.resolvedTitle]
        var meta: [String] = []
        if let channel = session.channelBadgeLabel {
            meta.append(channel)
        }
        if let fullTime = AdeckDaemonRailTimestampFormatter.fullTooltipTimestamp(
            for: session.updatedAt ?? session.createdAt
        ) {
            meta.append(fullTime)
        }
        if isLatestCronFailed {
            meta.append(String(localized: "Last run failed"))
        }
        if !meta.isEmpty {
            lines.append(meta.joined(separator: " · "))
        }
        if session.meaningfulWorkspaceDisplayName != nil,
           let path = session.effectiveWorkspacePath {
            lines.append(path)
        }
        lines.append("ID: \(session.shortID)")
        return lines.joined(separator: "\n")
    }

    private func botTooltip(
        _ bot: VaultAgentProfile,
        channels: [AdeckDaemonChannel],
        sessionCount: Int,
        scheduleCount: Int = 0
    ) -> String {
        var lines = ["\(bot.title) (@\(bot.name))"]
        if !bot.description.isEmpty {
            lines.append(bot.description)
        }
        if !channels.isEmpty {
            let names = channels.map { "\(AdeckDaemonBotVisualStyle.channelShortTitle(for: $0.kind)): \($0.displayBotName)" }
            lines.append(names.joined(separator: " · "))
        }
        if scheduleCount > 0 {
            lines.append(String(format: String(localized: "%lld active schedules"), Int64(scheduleCount)))
        }
        lines.append(String(format: String(localized: "%lld sessions"), Int64(sessionCount)))
        return lines.joined(separator: "\n")
    }
}

/// Shared timing constants for Bot roster expand/collapse disclosure animations,
/// aligned with the right-side File Tree / Git Changes ease-out motion.
enum AdeckDaemonBotDisclosureMotion {
    static let duration: TimeInterval = 0.12

    @MainActor
    static func animation(reduceMotion: Bool? = nil) -> Animation? {
        let shouldReduce = reduceMotion ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        return shouldReduce ? nil : .easeOut(duration: duration)
    }
}

/// Animatable clipped vertical reveal layout for a Bot's nested sessions list.
/// Interpolates container height smoothly `0 <-> naturalHeight` so sibling Bot cards
/// below glide in lockstep without overlapping or bleeding through translucent cards.
private struct BotSessionsRevealLayout: Layout {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let child = subviews.first else {
            return CGSize(width: proposal.width ?? 0, height: 0)
        }
        let childSize = child.sizeThatFits(
            ProposedViewSize(width: proposal.width, height: nil)
        )
        let clamped = min(max(progress, 0), 1)
        return CGSize(
            width: proposal.width ?? childSize.width,
            height: childSize.height * clamped
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let child = subviews.first else { return }
        let childSize = child.sizeThatFits(
            ProposedViewSize(width: bounds.width, height: nil)
        )
        let clamped = min(max(progress, 0), 1)
        // Subtle upward tuck while collapsed so sessions emerge smoothly out from
        // beneath the Bot header card and tuck cleanly back in on collapse.
        let slideOffset = (1 - clamped) * -4
        child.place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + slideOffset),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: bounds.width, height: childSize.height)
        )
    }
}

/// Manages clipped reveal animation and deferred unmount on collapse so collapsed Bots
/// retain zero hidden session subtrees at rest while animating smoothly on close.
private struct BotSessionsDisclosureContainer<Content: View>: View {
    let isExpanded: Bool
    let animation: Animation?
    @ViewBuilder let content: () -> Content

    @State private var keepMounted: Bool
    @State private var unmountTask: Task<Void, Never>?

    init(
        isExpanded: Bool,
        animation: Animation?,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isExpanded = isExpanded
        self.animation = animation
        self.content = content
        _keepMounted = State(initialValue: isExpanded)
    }

    var body: some View {
        let progress: CGFloat = isExpanded ? 1 : 0
        BotSessionsRevealLayout(progress: progress) {
            if isExpanded || keepMounted {
                content()
                    .transition(.identity)
            }
        }
        .opacity(Double(progress))
        .clipped()
        .allowsHitTesting(isExpanded)
        .accessibilityHidden(!isExpanded)
        .onChange(of: isExpanded) { _, expanded in
            unmountTask?.cancel()
            unmountTask = nil
            if expanded {
                keepMounted = true
            } else if animation == nil {
                keepMounted = false
            } else {
                unmountTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(160))
                    guard !Task.isCancelled else { return }
                    var txn = Transaction()
                    txn.disablesAnimations = true
                    withTransaction(txn) {
                        keepMounted = false
                    }
                }
            }
        }
        .onDisappear {
            unmountTask?.cancel()
            unmountTask = nil
        }
    }
}

/// Compact-rail (collapsed sidebar) top section showing Orca-style Bot avatar tiles.
struct AdeckDaemonCompactRailSection: View {
    weak var anchorWindow: NSWindow?
    let ghostty: Ghostty.App?
    var resolveAnchorWindow: (() -> NSWindow?)? = nil

    private var currentAnchorWindow: NSWindow? {
        resolveAnchorWindow?() ?? anchorWindow ?? NSApp.keyWindow
    }

    @ObservedObject private var adeckDaemonStore = AdeckDaemonStore.shared
    @ObservedObject private var debugStore = AdeckDaemonDebugStore.shared
    @ObservedObject private var railStore = AdeckDaemonRailWorkspaceStore.shared

    private var runningConversationIDs: Set<String> {
        var ids = adeckDaemonStore.allRunningConversationIDs
        ids.formUnion(debugStore.coordinatorTurns.filter(\.isActive).map(\.sessionID))
        return ids
    }

    private var presentedBotID: String? {
        guard let convID = railStore.presentedConversationID(for: currentAnchorWindow) else { return nil }
        return adeckDaemonStore.sessions.first(where: { $0.id == convID })?.effectiveBotID
            ?? adeckDaemonStore.cachedSnapshot(for: convID)?.effectiveBotID
    }

    var body: some View {
        VStack(spacing: 5) {
            ForEach(Array(adeckDaemonStore.sortedBots.prefix(5))) { bot in
                let isSelected = presentedBotID == bot.id
                let isRunning = adeckDaemonStore.sessions(forBotID: bot.id).contains { runningConversationIDs.contains($0.id) }
                let hasAttention = !adeckDaemonStore.openAttentions(forBotID: bot.id).isEmpty

                Button {
                    railStore.openBotWorkspace(bot, in: currentAnchorWindow, adeckDaemonStore: adeckDaemonStore)
                } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: TabRailCompactMetrics.tileCornerRadius, style: .continuous)
                            .fill(
                                isSelected
                                    ? AdeckDaemonBotVisualStyle.accentColor(for: bot.id).opacity(0.20)
                                    : Color.primary.opacity(TabRailCompactMetrics.unselectedFillOpacity)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: TabRailCompactMetrics.tileCornerRadius, style: .continuous)
                                    .strokeBorder(
                                        isSelected
                                            ? AdeckDaemonBotVisualStyle.accentColor(for: bot.id).opacity(0.55)
                                            : Color.clear,
                                        lineWidth: 1.2
                                    )
                            )

                        AdeckDaemonBotAvatar(
                            bot: bot,
                            size: 20,
                            isRunning: isRunning,
                            hasAttention: hasAttention
                        )
                    }
                    .frame(width: TabRailCompactMetrics.tileSize, height: TabRailCompactMetrics.tileSize)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(bot.title)
                .overlay(
                    TabContextMenuHost(makeMenu: {
                        AdeckDaemonSessionContextMenu.makeBotMenu(
                            bot: bot,
                            anchorWindow: currentAnchorWindow,
                            ghostty: ghostty,
                            adeckDaemonStore: adeckDaemonStore,
                            railStore: railStore
                        )
                    })
                )
            }

            Button {
                railStore.openBotSettings(for: nil, tab: .profile)
            } label: {
                RoundedRectangle(cornerRadius: TabRailCompactMetrics.tileCornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
                    .overlay(
                        Image(systemName: "plus")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    )
                    .frame(width: TabRailCompactMetrics.tileSize, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(String(localized: "Create New Bot"))
            .overlay(
                TabContextMenuHost(makeMenu: {
                    AdeckDaemonSessionContextMenu.makeSectionHeaderMenu(
                        anchorWindow: currentAnchorWindow,
                        ghostty: ghostty,
                        adeckDaemonStore: adeckDaemonStore,
                        railStore: railStore
                    )
                })
            )
        }
        .padding(.horizontal, 6)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }
}

/// Level-2 drill-down page inside `VerticalTabRail` displaying the full searchable,
/// Bot-filterable, time-grouped AdeckDaemon session history with complete right-click menus.
struct AdeckDaemonHistoryRailPage: View {
    weak var anchorWindow: NSWindow?
    let ghostty: Ghostty.App?
    var resolveAnchorWindow: (() -> NSWindow?)? = nil

    private var currentAnchorWindow: NSWindow? {
        resolveAnchorWindow?() ?? anchorWindow ?? NSApp.keyWindow
    }

    @ObservedObject private var adeckDaemonStore = AdeckDaemonStore.shared
    @ObservedObject private var debugStore = AdeckDaemonDebugStore.shared
    @ObservedObject private var railStore = AdeckDaemonRailWorkspaceStore.shared

    @State private var searchQuery = ""
    @State private var scope: AdeckDaemonHistoryFilterScope = .all
    @State private var hoveredSessionID: String?
    @FocusState private var searchFocused: Bool

    private var runningConversationIDs: Set<String> {
        var ids = adeckDaemonStore.allRunningConversationIDs
        ids.formUnion(debugStore.coordinatorTurns.filter(\.isActive).map(\.sessionID))
        return ids
    }

    private var activeIDSet: Set<String> {
        Set(
            railStore.activeSessions(
                sessions: adeckDaemonStore.sessions,
                dispatches: adeckDaemonStore.dispatches,
                openAttentions: adeckDaemonStore.openAttentions,
                runningConversationIDs: runningConversationIDs
            ).map(\.id)
        )
    }

    private var filteredSessions: [AdeckDaemonConversationSummary] {
        railStore.filteredHistorySessions(
            sessions: adeckDaemonStore.sessions,
            query: searchQuery,
            scope: scope,
            dispatches: adeckDaemonStore.dispatches,
            openAttentions: adeckDaemonStore.openAttentions,
            runningConversationIDs: runningConversationIDs,
            botID: railStore.historyFilterBotID
        )
    }

    private struct TimeBucket: Identifiable {
        let id: String
        let title: String
        let sessions: [AdeckDaemonConversationSummary]
    }

    private var groupedBuckets: [TimeBucket] {
        let calendar = Calendar.current
        let now = Date()
        let sevenDaysAgo = calendar.date(byAdding: .day, value: -7, to: now) ?? now

        var today: [AdeckDaemonConversationSummary] = []
        var yesterday: [AdeckDaemonConversationSummary] = []
        var pastWeek: [AdeckDaemonConversationSummary] = []
        var earlier: [AdeckDaemonConversationSummary] = []

        for item in filteredSessions {
            if let date = AdeckDaemonRailTimestampFormatter.parseDate(item.updatedAt ?? item.createdAt) {
                if calendar.isDateInToday(date) {
                    today.append(item)
                } else if calendar.isDateInYesterday(date) {
                    yesterday.append(item)
                } else if date >= sevenDaysAgo {
                    pastWeek.append(item)
                } else {
                    earlier.append(item)
                }
            } else {
                earlier.append(item)
            }
        }

        var result: [TimeBucket] = []
        if !today.isEmpty {
            result.append(TimeBucket(id: "today", title: String(localized: "Today"), sessions: today))
        }
        if !yesterday.isEmpty {
            result.append(TimeBucket(id: "yesterday", title: String(localized: "Yesterday"), sessions: yesterday))
        }
        if !pastWeek.isEmpty {
            result.append(TimeBucket(id: "week", title: String(localized: "Previous 7 Days"), sessions: pastWeek))
        }
        if !earlier.isEmpty {
            result.append(TimeBucket(id: "earlier", title: String(localized: "Earlier"), sessions: earlier))
        }
        return result
    }

    private var presentedConversationID: String? {
        railStore.presentedConversationID(for: currentAnchorWindow)
    }

    var body: some View {
        VStack(spacing: 0) {
            navigationHeader
            searchAndScopeBar
            Divider().opacity(0.6)

            if adeckDaemonStore.loading && adeckDaemonStore.sessions.isEmpty {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "Loading sessions…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filteredSessions.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: searchQuery.isEmpty ? "clock.arrow.circlepath" : "magnifyingglass")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text(searchQuery.isEmpty
                         ? String(localized: "No Bot sessions yet")
                         : String(localized: "No matching sessions"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if searchQuery.isEmpty {
                        Button(String(localized: "New Bot Session")) {
                            adeckDaemonStore.createNewSession(agentID: railStore.historyFilterBotID ?? adeckDaemonStore.selectedBotID) { createdID in
                                railStore.openSession(createdID, in: currentAnchorWindow, adeckDaemonStore: adeckDaemonStore)
                            }
                        }
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(16)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(groupedBuckets) { bucket in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(bucket.title)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)

                                ForEach(bucket.sessions) { session in
                                    historyRow(session)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                }
            }
        }
        .autoFocusOnAppear($searchFocused, reassertOnReappear: false)
    }

    private var navigationHeader: some View {
        HStack(spacing: 6) {
            Button {
                railStore.closeHistoryPage(for: currentAnchorWindow)
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(String(localized: "Back"))
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .buttonStyle(.plain)
            .help(String(localized: "Back to Bots and Projects"))

            Text(String(localized: "Session History"))
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)

            Spacer(minLength: 2)

            Button {
                adeckDaemonStore.refresh(limit: 200)
                adeckDaemonStore.refreshBots()
                adeckDaemonStore.refreshDispatches()
                adeckDaemonStore.refreshAttentions()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(String(localized: "Refresh"))

            Button {
                adeckDaemonStore.createNewSession(agentID: railStore.historyFilterBotID ?? adeckDaemonStore.selectedBotID) { createdID in
                    railStore.openSession(createdID, in: currentAnchorWindow, adeckDaemonStore: adeckDaemonStore)
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(String(localized: "New Bot Session"))
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var searchAndScopeBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField(String(localized: "Filter sessions…"), text: $searchQuery)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .focused($searchFocused)
                if !searchQuery.isEmpty {
                    Button {
                        searchQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

            HStack(spacing: 4) {
                ForEach(AdeckDaemonHistoryFilterScope.allCases) { item in
                    let selected = scope == item
                    Button {
                        scope = item
                    } label: {
                        Text(item.localizedTitle)
                            .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                selected ? AdeckHighlight.accent.opacity(0.18) : Color.primary.opacity(0.045),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
                Text("\(filteredSessions.count)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            // Bot filter pills
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    let allSelected = railStore.historyFilterBotID == nil
                    Button {
                        railStore.historyFilterBotID = nil
                    } label: {
                        Text(String(localized: "All Bots"))
                            .font(.system(size: 10, weight: allSelected ? .semibold : .medium))
                            .foregroundStyle(allSelected ? Color.primary : Color.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                allSelected ? AdeckHighlight.accent.opacity(0.18) : Color.primary.opacity(0.045),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)

                    ForEach(adeckDaemonStore.sortedBots) { bot in
                        let selected = railStore.historyFilterBotID == bot.id
                        let accent = AdeckDaemonBotVisualStyle.accentColor(for: bot.id)
                        Button {
                            railStore.historyFilterBotID = selected ? nil : bot.id
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(accent)
                                    .frame(width: 6, height: 6)
                                Text(bot.title)
                                    .font(.system(size: 10, weight: selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(
                                selected ? accent.opacity(0.20) : Color.primary.opacity(0.045),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private func historyRow(_ session: AdeckDaemonConversationSummary) -> some View {
        let isSelected = presentedConversationID == session.id
        let isHovered = hoveredSessionID == session.id
        let isRunning = adeckDaemonStore.isConversationActivelyRunning(session.id)
        let isActive = activeIDSet.contains(session.id)
        let isPinned = railStore.isPinned(session.id)
        let ownerBot = adeckDaemonStore.bot(forSession: session)

        return Button {
            railStore.openSession(session.id, in: currentAnchorWindow, adeckDaemonStore: adeckDaemonStore)
        } label: {
            HStack(spacing: 7) {
                AdeckDaemonBotAvatar(
                    bot: ownerBot,
                    size: 18,
                    isRunning: isRunning,
                    hasAttention: !adeckDaemonStore.openAttentions(forConversationID: session.id).isEmpty
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(session.railDisplayTitle)
                            .font(.system(size: 12, weight: (isSelected && session.hasExplicitTitle) ? .semibold : (session.hasExplicitTitle ? .medium : .regular)))
                            .foregroundStyle(session.hasExplicitTitle ? Color.primary : Color.secondary.opacity(0.78))
                            .lineLimit(1)
                        if isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 8.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 2)
                        if isRunning {
                            RailActivitySpinnerView(diameter: 10)
                                .frame(width: 12, height: 12)
                        } else if let dateText = AdeckDaemonRailTimestampFormatter.compactTimestamp(for: session.updatedAt ?? session.createdAt) {
                            Text(dateText)
                                .font(.system(size: 10))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }

                    HStack(spacing: 4) {
                        Text(ownerBot.title)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(AdeckDaemonBotVisualStyle.accentColor(for: ownerBot.id))
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 0.5)
                            .background(
                                AdeckDaemonBotVisualStyle.accentColor(for: ownerBot.id).opacity(0.12),
                                in: Capsule()
                            )
                        if let channel = session.channelBadgeLabel {
                            Text(channel)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        }
                        if let workspace = session.meaningfulWorkspaceDisplayName {
                            Text(workspace)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        isSelected
                            ? AdeckHighlight.accent.opacity(0.16)
                            : (isHovered ? Color.primary.opacity(0.06) : Color.clear)
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredSessionID = hovering ? session.id : (hoveredSessionID == session.id ? nil : hoveredSessionID)
        }
        .help(session.meaningfulWorkspaceDisplayName != nil ? (session.effectiveWorkspacePath ?? session.resolvedTitle) : session.resolvedTitle)
        .overlay(
            TabContextMenuHost(makeMenu: {
                AdeckDaemonSessionContextMenu.makeSessionMenu(
                    session: session,
                    anchorWindow: currentAnchorWindow,
                    ghostty: ghostty,
                    adeckDaemonStore: adeckDaemonStore,
                    railStore: railStore,
                    isInActiveList: isActive
                )
            })
        )
    }
}

#endif
