#if os(macOS)
import AppKit
import AdeckHUD
import Foundation

/// Target resolved when the user explicitly requests "View Terminal" on a AdeckDaemon session.
/// By default every AdeckDaemon session is presented purely as a graphical Agent view (nil target).
enum AdeckDaemonInlineTerminalTarget: Equatable, Sendable {
    /// Directly shares AdeckDaemon's live child terminal tab surface(s) without owning/killing them.
    case childTabs(conversationID: String)
    /// Attaches a lightweight viewer surface to a shared daemon-managed worker tmux session.
    case dispatch(dispatchID: String, title: String)
    /// Opens an interactive shell in the session's workspace (fallback when no worker exists).
    case workspace(path: String, executorID: String?, cliSessionID: String?)
}

/// Scope filter for the Level-2 AdeckDaemon All Sessions History page in the left sidebar.
enum AdeckDaemonHistoryFilterScope: String, CaseIterable, Identifiable, Sendable {
    case all
    case active
    case channels

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .all: return String(localized: "All")
        case .active: return String(localized: "Active")
        case .channels: return String(localized: "Channels")
        }
    }
}

/// Pure layout calculator for the expanded left sidebar's resizable Bots section.
/// Computes the all-collapsed minimum floor, maximum allowed height (preserving
/// usable space for Projects below), default initial height, clamping, and
/// double-click toggle target.
struct AdeckDaemonBotsSectionLayout {
    static let minProjectsSpace: CGFloat = 140
    static let defaultTargetHeight: CGFloat = 300
    static let defaultSidebarFraction: CGFloat = 0.38
    static let collapsedBotContentHeight: CGFloat = 24
    static let collapsedBotVerticalPadding: CGFloat = 2
    static let collapsedBotRowHeight: CGFloat = collapsedBotContentHeight + collapsedBotVerticalPadding * 2
    static let botRowSpacing: CGFloat = 2
    static let listTopPadding: CGFloat = 2
    static let listBottomPadding: CGFloat = 6

    struct Bounds: Equatable {
        let minHeight: CGFloat
        let maxHeight: CGFloat
        let allCollapsedHeight: CGFloat
        let defaultHeight: CGFloat
    }

    static func collapsedListHeight(botCount: Int) -> CGFloat {
        guard botCount > 0 else {
            return listTopPadding + listBottomPadding
        }
        return listTopPadding
            + CGFloat(botCount) * collapsedBotRowHeight
            + CGFloat(max(0, botCount - 1)) * botRowSpacing
            + listBottomPadding
    }

    static func computeBounds(
        availableHeight: CGFloat,
        headerHeight: CGFloat,
        botCount: Int
    ) -> Bounds {
        let safeHeader = max(24, ceil(headerHeight))
        let allCollapsed = safeHeader + collapsedListHeight(botCount: botCount)
        let maxHeight = max(safeHeader + 24, floor(availableHeight - minProjectsSpace))
        let minHeight = min(allCollapsed, maxHeight)
        let preferredDefault = max(
            allCollapsed,
            min(defaultTargetHeight, floor(availableHeight * defaultSidebarFraction))
        )
        let defaultHeight = min(max(preferredDefault, minHeight), maxHeight)
        return Bounds(
            minHeight: minHeight,
            maxHeight: maxHeight,
            allCollapsedHeight: allCollapsed,
            defaultHeight: defaultHeight
        )
    }

    static func resolvedHeight(
        savedHeight: CGFloat?,
        bounds: Bounds
    ) -> CGFloat {
        let candidate = savedHeight ?? bounds.defaultHeight
        return min(max(candidate, bounds.minHeight), bounds.maxHeight)
    }

    static func doubleClickTargetHeight(
        currentHeight: CGFloat,
        bounds: Bounds
    ) -> CGFloat {
        if abs(currentHeight - bounds.minHeight) <= 4 {
            return bounds.defaultHeight
        }
        return bounds.minHeight
    }
}

/// Canonical shared presentation store coordinating the left sidebar's top AdeckDaemon
/// active sessions area, Level-2 history drill-down page, inline graphical session canvas,
/// and opt-in terminal sharing across all windows in each `NSWindowTabGroup`.
@MainActor
final class AdeckDaemonRailWorkspaceStore: ObservableObject {
    static let shared = AdeckDaemonRailWorkspaceStore()

    private static let activeSessionIDsKey = "adeck_daemon.rail.activeSessionIDs"
    private static let pinnedSessionIDsKey = "adeck_daemon.rail.pinnedSessionIDs"
    private static let expandedBotIDsKey = "adeck_daemon.rail.expandedBotIDs"
    private static let terminalSplitRatioKey = "adeck_daemon.rail.terminalSplitRatio"
    private static let botsSectionHeightByDisplayKey = "adeck_daemon.rail.botsSectionHeightByDisplay"

    /// Currently presented graphical AdeckDaemon conversation ID per tab-group / window scope key.
    /// When non-nil, the active window's center workspace shows `AdeckDaemonInlineSessionView`
    /// instead of a terminal.
    @Published private(set) var presentedConversationByScope: [String: String] = [:]

    /// Whether the left sidebar is currently showing the Level-2 full history page, per scope key.
    @Published private(set) var showingHistoryPageByScope: [String: Bool] = [:]

    /// Optional Bot filter applied when opening the Level-2 History page from a specific Bot.
    @Published var historyFilterBotID: String?

    /// Expanded Bot IDs in the Orca-style left sidebar Bots roster (persisted).
    @Published private(set) var expandedBotIDs: Set<String> = ["assistant"]

    /// Pending Bot Settings / Channel Binding modal sheet request.
    @Published var botSettingsRequest: AdeckDaemonBotSettingsRequest?

    /// User-opened / activated AdeckDaemon session IDs shown in the top rail area (persisted).
    @Published private(set) var userActivatedSessionIDs: [String] = []

    /// User-pinned AdeckDaemon session IDs kept at the top of the active sessions area (persisted).
    @Published private(set) var pinnedSessionIDs: Set<String> = []

    /// Idle session IDs explicitly hidden from the top active tray by the user (non-destructive).
    @Published private(set) var dismissedIdleSessionIDs: Set<String> = []

    /// Per-conversation opt-in terminal target. Always `nil` by default (graphical-only).
    @Published private(set) var terminalTargetByConversationID: [String: AdeckDaemonInlineTerminalTarget] = [:]

    /// Persisted expanded-rail Bots section height (in points) keyed by display identifier
    /// so each monitor remembers its own custom split height independently.
    @Published private(set) var botsSectionHeightByDisplay: [String: CGFloat] = [:]

    /// Persisted horizontal split ratio (graphical chat fraction, 0.30...0.75) when terminal is shown.
    @Published var terminalSplitRatio: CGFloat = 0.56 {
        didSet {
            let clamped = min(max(terminalSplitRatio, 0.30), 0.75)
            if clamped != terminalSplitRatio {
                terminalSplitRatio = clamped
                return
            }
            defaults.set(Double(clamped), forKey: Self.terminalSplitRatioKey)
        }
    }

    private let defaults: UserDefaults
    private var windowCloseObserver: NSObjectProtocol?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.userActivatedSessionIDs = defaults.stringArray(forKey: Self.activeSessionIDsKey) ?? []
        self.pinnedSessionIDs = Set(defaults.stringArray(forKey: Self.pinnedSessionIDsKey) ?? [])
        if let savedExpandedBots = defaults.stringArray(forKey: Self.expandedBotIDsKey) {
            self.expandedBotIDs = Set(savedExpandedBots)
        } else {
            self.expandedBotIDs = ["assistant"]
        }
        let savedRatio = defaults.double(forKey: Self.terminalSplitRatioKey)
        if savedRatio >= 0.30, savedRatio <= 0.75 {
            self.terminalSplitRatio = CGFloat(savedRatio)
        }
        if let rawHeights = defaults.dictionary(forKey: Self.botsSectionHeightByDisplayKey) {
            var loaded: [String: CGFloat] = [:]
            for (key, value) in rawHeights {
                let numeric: Double?
                if let doubleValue = value as? Double {
                    numeric = doubleValue
                } else if let numberValue = value as? NSNumber {
                    numeric = numberValue.doubleValue
                } else {
                    numeric = nil
                }
                if let numeric, numeric.isFinite, numeric > 0 {
                    loaded[key] = CGFloat(numeric)
                }
            }
            self.botsSectionHeightByDisplay = loaded
        }
        windowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                self?.cleanupClosedWindow(window)
            }
        }
    }

    deinit {
        if let windowCloseObserver {
            NotificationCenter.default.removeObserver(windowCloseObserver)
        }
    }

    // MARK: - Per-Display Bots Section Height Persistence

    nonisolated static func displayStorageKey(for screen: NSScreen?) -> String {
        guard let screen else { return "default" }
        if let uuid = screen.displayUUID {
            return "uuid:\(uuid.uuidString)"
        }
        let width = Int(screen.frame.width.rounded())
        let height = Int(screen.frame.height.rounded())
        let name = screen.localizedName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            return "screen:\(name):\(width)x\(height)"
        }
        return "screen:\(width)x\(height)"
    }

    func savedBotsSectionHeight(for screen: NSScreen?) -> CGFloat? {
        savedBotsSectionHeight(forDisplayKey: Self.displayStorageKey(for: screen))
    }

    func savedBotsSectionHeight(forDisplayKey key: String) -> CGFloat? {
        guard let value = botsSectionHeightByDisplay[key], value.isFinite, value > 0 else {
            return nil
        }
        return value
    }

    func setBotsSectionHeight(_ height: CGFloat, for screen: NSScreen?) {
        setBotsSectionHeight(height, forDisplayKey: Self.displayStorageKey(for: screen))
    }

    func setBotsSectionHeight(_ height: CGFloat, forDisplayKey key: String) {
        guard height.isFinite, height > 0 else { return }
        let rounded = (height * 2).rounded() / 2
        if let existing = botsSectionHeightByDisplay[key], abs(existing - rounded) < 0.25 {
            return
        }
        botsSectionHeightByDisplay[key] = rounded
        persistBotsSectionHeights()
    }

    func clearBotsSectionHeight(for screen: NSScreen?) {
        clearBotsSectionHeight(forDisplayKey: Self.displayStorageKey(for: screen))
    }

    func clearBotsSectionHeight(forDisplayKey key: String) {
        guard botsSectionHeightByDisplay.removeValue(forKey: key) != nil else { return }
        persistBotsSectionHeights()
    }

    private func persistBotsSectionHeights() {
        var encoded: [String: Double] = [:]
        encoded.reserveCapacity(botsSectionHeightByDisplay.count)
        for (key, height) in botsSectionHeightByDisplay where height.isFinite && height > 0 {
            encoded[key] = Double(height)
        }
        defaults.set(encoded, forKey: Self.botsSectionHeightByDisplayKey)
    }

    // MARK: - Tab-Group Scope Resolution

    func scopeKey(for window: NSWindow?) -> String {
        guard let window else { return "default" }
        if let tabGroup = window.tabGroup {
            return "group:\(ObjectIdentifier(tabGroup).hashValue)"
        }
        return "window:\(ObjectIdentifier(window).hashValue)"
    }

    func presentedConversationID(for window: NSWindow?) -> String? {
        presentedConversationID(for: window, in: presentedConversationByScope)
    }

    func presentedConversationID(
        for window: NSWindow?,
        in map: [String: String]
    ) -> String? {
        map[scopeKey(for: window)]
    }

    func isPresentingAdeckDaemon(for window: NSWindow?) -> Bool {
        presentedConversationID(for: window) != nil
    }

    func isPresentingGraphicalOnly(for window: NSWindow?) -> Bool {
        guard let convID = presentedConversationID(for: window) else { return false }
        return terminalTargetByConversationID[convID] == nil
    }

    func isShowingHistoryPage(for window: NSWindow?) -> Bool {
        isShowingHistoryPage(for: window, in: showingHistoryPageByScope)
    }

    func isShowingHistoryPage(for window: NSWindow?, in map: [String: Bool]) -> Bool {
        map[scopeKey(for: window)] == true
    }

    // MARK: - Navigation & Presentation

    // MARK: - Bot Roster Expansion & Settings Sheet

    func isBotExpanded(_ botID: String) -> Bool {
        expandedBotIDs.contains(botID)
    }

    func toggleBotExpanded(_ botID: String) {
        if expandedBotIDs.contains(botID) {
            expandedBotIDs.remove(botID)
        } else {
            expandedBotIDs.insert(botID)
        }
        defaults.set(Array(expandedBotIDs).sorted(), forKey: Self.expandedBotIDsKey)
    }

    func expandBot(_ botID: String) {
        guard !expandedBotIDs.contains(botID) else { return }
        expandedBotIDs.insert(botID)
        defaults.set(Array(expandedBotIDs).sorted(), forKey: Self.expandedBotIDsKey)
    }

    func openBotSettings(
        for bot: VaultAgentProfile?,
        tab: AdeckDaemonBotSettingsTab = .profile
    ) {
        botSettingsRequest = AdeckDaemonBotSettingsRequest(bot: bot, initialTab: tab)
    }

    /// Opens an Orca-style Bot workspace: selects the Bot's most relevant existing
    /// session (running, active, or most recent), or creates a fresh session for the
    /// Bot if it has none yet.
    func openBotWorkspace(
        _ bot: VaultAgentProfile,
        in window: NSWindow?,
        adeckDaemonStore: AdeckDaemonStore = .shared
    ) {
        expandBot(bot.id)
        adeckDaemonStore.selectedBotID = bot.id
        let botSessions = adeckDaemonStore.sessions(forBotID: bot.id)
        if let currentID = presentedConversationID(for: window),
           botSessions.contains(where: { $0.id == currentID }) {
            return
        }
        let runningIDs = adeckDaemonStore.allRunningConversationIDs
        let visible = visibleSessions(
            forBotID: bot.id,
            sessions: adeckDaemonStore.sessions,
            dispatches: adeckDaemonStore.dispatches,
            openAttentions: adeckDaemonStore.openAttentions,
            runningConversationIDs: runningIDs
        )
        if let preferred = visible.first ?? botSessions.first {
            openSession(preferred.id, in: window, adeckDaemonStore: adeckDaemonStore)
        } else {
            adeckDaemonStore.createNewSession(agentID: bot.id) { [weak window, weak self] createdID in
                self?.openSession(createdID, in: window, adeckDaemonStore: adeckDaemonStore)
            }
        }
    }

    /// Opens a AdeckDaemon session in the main window's center workspace as a graphical
    /// Agent conversation view (without showing any terminal unless already opted in).
    func openSession(
        _ conversationID: String,
        in window: NSWindow?,
        adeckDaemonStore: AdeckDaemonStore = .shared
    ) {
        let key = scopeKey(for: window)
        let alreadyPresented = presentedConversationByScope[key] == conversationID
        activateSession(conversationID)
        if !alreadyPresented {
            presentedConversationByScope[key] = conversationID
        }
        if let summary = adeckDaemonStore.sessions.first(where: { $0.id == conversationID }) {
            expandBot(summary.effectiveBotID)
        } else if let cached = adeckDaemonStore.cachedSnapshot(for: conversationID) {
            expandBot(cached.effectiveBotID)
        }
        if adeckDaemonStore.selectedConversationID != conversationID {
            adeckDaemonStore.selectSession(conversationID)
        }
        AdeckHUDManager.shared.updateVisibleBotConversation(id: conversationID)
        if let controller = window?.windowController as? BaseTerminalController {
            controller.syncFocusToSurfaceTree()
        }
        syncTerminalOcclusion(for: window, forceRefreshIfVisible: false)
    }

    /// Exits inline AdeckDaemon view in `window`'s tab group and returns to the terminal canvas.
    func exitAdeckDaemonView(for window: NSWindow?) {
        let key = scopeKey(for: window)
        if presentedConversationByScope[key] != nil {
            presentedConversationByScope.removeValue(forKey: key)
            AdeckHUDManager.shared.updateVisibleBotConversation(id: nil)
            if let controller = window?.windowController as? BaseTerminalController {
                controller.syncFocusToSurfaceTree()
            }
            syncTerminalOcclusion(for: window, forceRefreshIfVisible: true)
        }
    }

    private func syncTerminalOcclusion(
        for window: NSWindow? = nil,
        forceRefreshIfVisible: Bool
    ) {
        let targets: [NSWindow]
        if let window {
            targets = window.tabGroup?.windows ?? [window]
        } else {
            targets = NSApp.windows
        }
        for target in targets {
            if let controller = target.windowController as? BaseTerminalController {
                controller.syncSurfaceTreeOcclusionState(
                    forceRefreshIfVisible: forceRefreshIfVisible
                )
            }
        }
    }

    func openHistoryPage(
        for window: NSWindow?,
        botID: String? = nil,
        adeckDaemonStore: AdeckDaemonStore = .shared
    ) {
        let key = scopeKey(for: window)
        historyFilterBotID = botID
        showingHistoryPageByScope[key] = true
        adeckDaemonStore.refresh(limit: 200)
        adeckDaemonStore.refreshBots()
        adeckDaemonStore.refreshDaemonChannels()
        adeckDaemonStore.refreshDispatches()
        adeckDaemonStore.refreshAttentions()
    }

    func closeHistoryPage(for window: NSWindow?) {
        let key = scopeKey(for: window)
        if showingHistoryPageByScope[key] == true {
            showingHistoryPageByScope[key] = false
            syncTerminalOcclusion(for: window, forceRefreshIfVisible: true)
        }
    }

    // MARK: - Active Sessions Tray Membership

    func activateSession(_ conversationID: String) {
        dismissedIdleSessionIDs.remove(conversationID)
        userActivatedSessionIDs.removeAll { $0 == conversationID }
        userActivatedSessionIDs.insert(conversationID, at: 0)
        if userActivatedSessionIDs.count > 12 {
            userActivatedSessionIDs = Array(userActivatedSessionIDs.prefix(12))
        }
        persistActiveSets()
    }

    /// Non-destructively removes an idle session from the top active area while keeping
    /// it intact in full AdeckDaemon history.
    func deactivateSession(_ conversationID: String, in window: NSWindow? = nil) {
        pinnedSessionIDs.remove(conversationID)
        userActivatedSessionIDs.removeAll { $0 == conversationID }
        dismissedIdleSessionIDs.insert(conversationID)
        hideTerminal(for: conversationID)
        if let window, presentedConversationID(for: window) == conversationID {
            exitAdeckDaemonView(for: window)
        } else {
            var removedAny = false
            for (scope, convID) in presentedConversationByScope where convID == conversationID {
                presentedConversationByScope.removeValue(forKey: scope)
                removedAny = true
            }
            if removedAny {
                syncTerminalOcclusion(forceRefreshIfVisible: true)
            }
        }
        persistActiveSets()
    }

    func togglePin(_ conversationID: String) {
        if pinnedSessionIDs.contains(conversationID) {
            pinnedSessionIDs.remove(conversationID)
        } else {
            pinnedSessionIDs.insert(conversationID)
            activateSession(conversationID)
        }
        persistActiveSets()
    }

    func isPinned(_ conversationID: String) -> Bool {
        pinnedSessionIDs.contains(conversationID)
    }

    func handleSessionDeleted(_ conversationID: String) {
        pinnedSessionIDs.remove(conversationID)
        userActivatedSessionIDs.removeAll { $0 == conversationID }
        dismissedIdleSessionIDs.remove(conversationID)
        terminalTargetByConversationID.removeValue(forKey: conversationID)
        var removedAny = false
        for (scope, convID) in presentedConversationByScope where convID == conversationID {
            presentedConversationByScope.removeValue(forKey: scope)
            removedAny = true
        }
        if removedAny {
            syncTerminalOcclusion(forceRefreshIfVisible: true)
        }
        persistActiveSets()
    }

    /// Computes the canonical list of active AdeckDaemon sessions for the top sidebar section.
    func activeSessions(
        sessions: [AdeckDaemonConversationSummary],
        dispatches: [AdeckDaemonClient.DaemonDispatch],
        openAttentions: [AdeckDaemonClient.DaemonAttention],
        runningConversationIDs: Set<String>,
        presentedIDs: Set<String>? = nil
    ) -> [AdeckDaemonConversationSummary] {
        let activeDispatchSessionIDs = Set(dispatches.filter(\.isActiveState).map(\.sessionID))
        let attentionSessionIDs = Set(openAttentions.compactMap(\.sessionID))
        let currentlyPresented = presentedIDs ?? Set(presentedConversationByScope.values)
        let activatedSet = Set(userActivatedSessionIDs)

        let filtered = sessions.filter { item in
            let isLive = item.activeRunState?.isActive == true
                || runningConversationIDs.contains(item.id)
                || activeDispatchSessionIDs.contains(item.id)
                || attentionSessionIDs.contains(item.id)
            if isLive { return true }
            if currentlyPresented.contains(item.id) { return true }
            if pinnedSessionIDs.contains(item.id) { return true }
            if activatedSet.contains(item.id), !dismissedIdleSessionIDs.contains(item.id) {
                return true
            }
            return false
        }

        return filtered.sorted { lhs, rhs in
            compareSessions(
                lhs,
                rhs,
                runningIDs: runningConversationIDs,
                dispatchIDs: activeDispatchSessionIDs,
                attentionIDs: attentionSessionIDs
            )
        }
    }

    /// Active sessions belonging to a specific Bot (`LogicalAgent`).
    func activeSessions(
        forBotID botID: String,
        sessions: [AdeckDaemonConversationSummary],
        dispatches: [AdeckDaemonClient.DaemonDispatch],
        openAttentions: [AdeckDaemonClient.DaemonAttention],
        runningConversationIDs: Set<String>,
        presentedIDs: Set<String>? = nil
    ) -> [AdeckDaemonConversationSummary] {
        activeSessions(
            sessions: sessions.filter { $0.effectiveBotID == botID },
            dispatches: dispatches,
            openAttentions: openAttentions,
            runningConversationIDs: runningConversationIDs,
            presentedIDs: presentedIDs
        )
    }

    /// Sessions shown nested under an expanded Bot in the Orca-style sidebar.
    /// Always keeps pinned, live (running/attention/dispatch), and currently
    /// presented sessions visible, collapses repeated idle runs of the same Cron
    /// job to its newest execution, and fills the remaining slots with the most
    /// recently updated non-dismissed sessions so newly completed Feishu/WeChat
    /// or background sessions stay at the top.
    func visibleSessions(
        forBotID botID: String,
        sessions: [AdeckDaemonConversationSummary],
        dispatches: [AdeckDaemonClient.DaemonDispatch],
        openAttentions: [AdeckDaemonClient.DaemonAttention],
        runningConversationIDs: Set<String>,
        presentedIDs: Set<String>? = nil,
        recentFallbackLimit: Int = 3,
        maxVisibleLimit: Int = 12,
        collapseRepeatedCronRuns: Bool = true
    ) -> [AdeckDaemonConversationSummary] {
        let botSessions = sessions.filter { $0.effectiveBotID == botID }
        guard !botSessions.isEmpty else { return [] }

        let activeDispatchSessionIDs = Set(dispatches.filter(\.isActiveState).map(\.sessionID))
        let attentionSessionIDs = Set(openAttentions.compactMap(\.sessionID))
        let currentlyPresented = presentedIDs ?? Set(presentedConversationByScope.values)

        let active = activeSessions(
            forBotID: botID,
            sessions: botSessions,
            dispatches: dispatches,
            openAttentions: openAttentions,
            runningConversationIDs: runningConversationIDs,
            presentedIDs: currentlyPresented
        )

        let mustShowIDs = Set(botSessions.compactMap { item -> String? in
            let isLive = item.activeRunState?.isActive == true
                || runningConversationIDs.contains(item.id)
                || activeDispatchSessionIDs.contains(item.id)
                || attentionSessionIDs.contains(item.id)
            if isLive || currentlyPresented.contains(item.id) || pinnedSessionIDs.contains(item.id) {
                return item.id
            }
            return nil
        })

        let sortedCandidates = botSessions
            .filter { mustShowIDs.contains($0.id) || !dismissedIdleSessionIDs.contains($0.id) }
            .sorted { lhs, rhs in
                compareSessions(
                    lhs,
                    rhs,
                    runningIDs: runningConversationIDs,
                    dispatchIDs: activeDispatchSessionIDs,
                    attentionIDs: attentionSessionIDs
                )
            }

        let candidates: [AdeckDaemonConversationSummary]
        if collapseRepeatedCronRuns {
            // Identify the newest execution per Cron job so older idle runs of the same
            // recurring schedule do not crowd out manual or channel conversations.
            var newestCronIDByKey: [String: String] = [:]
            var newestCronDateByKey: [String: Date] = [:]
            var newestCronRawByKey: [String: String] = [:]
            for item in sortedCandidates {
                guard let key = item.cronDeduplicationKey else { continue }
                let raw = item.updatedAt ?? item.createdAt ?? ""
                let parsed = AdeckDaemonConversationTurnBuilder.parseDate(raw)
                if newestCronIDByKey[key] == nil {
                    newestCronIDByKey[key] = item.id
                    if let parsed { newestCronDateByKey[key] = parsed }
                    newestCronRawByKey[key] = raw
                } else if let parsed, let existing = newestCronDateByKey[key] {
                    if parsed > existing {
                        newestCronIDByKey[key] = item.id
                        newestCronDateByKey[key] = parsed
                        newestCronRawByKey[key] = raw
                    }
                } else if parsed != nil, newestCronDateByKey[key] == nil {
                    newestCronIDByKey[key] = item.id
                    newestCronDateByKey[key] = parsed
                    newestCronRawByKey[key] = raw
                } else if raw > (newestCronRawByKey[key] ?? "") {
                    newestCronIDByKey[key] = item.id
                    newestCronRawByKey[key] = raw
                }
            }
            candidates = sortedCandidates.filter { item in
                guard let key = item.cronDeduplicationKey else { return true }
                if mustShowIDs.contains(item.id) { return true }
                return newestCronIDByKey[key] == item.id
            }
        } else {
            candidates = sortedCandidates
        }

        let targetCount = max(
            mustShowIDs.count,
            min(maxVisibleLimit, max(recentFallbackLimit, active.count))
        )
        guard candidates.count > targetCount else {
            return candidates
        }

        // Preserve every must-show item (pinned / live / currently presented),
        // then fill remaining capacity with the newest idle sessions so only
        // genuinely older sessions fold into the "All N sessions" link.
        var selected: [AdeckDaemonConversationSummary] = []
        selected.reserveCapacity(targetCount)
        var selectedIDs = Set<String>()

        for item in candidates where mustShowIDs.contains(item.id) {
            selected.append(item)
            selectedIDs.insert(item.id)
        }
        for item in candidates where selected.count < targetCount && !selectedIDs.contains(item.id) {
            selected.append(item)
            selectedIDs.insert(item.id)
        }

        return selected.sorted { lhs, rhs in
            compareSessions(
                lhs,
                rhs,
                runningIDs: runningConversationIDs,
                dispatchIDs: activeDispatchSessionIDs,
                attentionIDs: attentionSessionIDs
            )
        }
    }

    /// Filters all historical sessions for the Level-2 history page honestly matching
    /// search text, selected scope pill, and optional Bot filter.
    func filteredHistorySessions(
        sessions: [AdeckDaemonConversationSummary],
        query: String,
        scope: AdeckDaemonHistoryFilterScope,
        dispatches: [AdeckDaemonClient.DaemonDispatch],
        openAttentions: [AdeckDaemonClient.DaemonAttention],
        runningConversationIDs: Set<String>,
        botID: String? = nil
    ) -> [AdeckDaemonConversationSummary] {
        let botFiltered: [AdeckDaemonConversationSummary]
        if let botID, !botID.isEmpty {
            botFiltered = sessions.filter { $0.effectiveBotID == botID }
        } else {
            botFiltered = sessions
        }

        let scoped: [AdeckDaemonConversationSummary]
        switch scope {
        case .all:
            scoped = botFiltered
        case .active:
            let activeIDs = Set(activeSessions(
                sessions: botFiltered,
                dispatches: dispatches,
                openAttentions: openAttentions,
                runningConversationIDs: runningConversationIDs
            ).map(\.id))
            scoped = botFiltered.filter { activeIDs.contains($0.id) }
        case .channels:
            scoped = botFiltered.filter(\.isExternalChannel)
        }

        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return scoped }
        return scoped.filter { item in
            item.resolvedTitle.lowercased().contains(needle)
                || (item.effectiveWorkspacePath ?? "").lowercased().contains(needle)
                || (item.channelBadgeLabel ?? "").lowercased().contains(needle)
                || (item.executorID ?? "").lowercased().contains(needle)
                || item.effectiveBotID.lowercased().contains(needle)
                || item.id.lowercased().contains(needle)
        }
    }

    // MARK: - Opt-In Terminal Sharing

    func terminalTarget(for conversationID: String) -> AdeckDaemonInlineTerminalTarget? {
        terminalTargetByConversationID[conversationID]
    }

    func isTerminalShown(for conversationID: String) -> Bool {
        terminalTargetByConversationID[conversationID] != nil
    }

    /// Resolves the best terminal target to share/attach for a AdeckDaemon session:
    /// 1. Live `AdeckDaemonChildTab` surface(s) owned by AdeckDaemon (shared directly).
    /// 2. Active or most recent `tmux`-backed `DaemonDispatch` (attached as viewer).
    /// 3. Interactive workspace shell fallback (ephemeral viewer).
    func resolveDefaultTerminalTarget(
        for session: AdeckDaemonConversationSummary?,
        conversationID: String,
        dispatches: [AdeckDaemonClient.DaemonDispatch],
        childTabConversationIDs: Set<String>
    ) -> AdeckDaemonInlineTerminalTarget {
        if childTabConversationIDs.contains(conversationID) {
            return .childTabs(conversationID: conversationID)
        }
        let sessionDispatches = dispatches.filter { $0.sessionID == conversationID && $0.hasAttachableTmux }
        if let liveDispatch = sessionDispatches.first(where: \.isActiveState) ?? sessionDispatches.first {
            let label = Self.dispatchDisplayLabel(liveDispatch)
            return .dispatch(dispatchID: liveDispatch.id, title: label)
        }
        let workspace = session?.effectiveWorkspacePath
            ?? AdeckDaemonStore.shared.launcherWorkspace(for: conversationID)
            ?? AdeckDaemonSettings.shared.effectiveWorkingDirectoryURL.path
        return .workspace(
            path: workspace,
            executorID: session?.executorID,
            cliSessionID: session?.coordinatorCLISessionID
        )
    }

    func showTerminal(
        for conversationID: String,
        target: AdeckDaemonInlineTerminalTarget? = nil,
        in window: NSWindow?,
        adeckDaemonStore: AdeckDaemonStore = .shared
    ) {
        let session = adeckDaemonStore.sessions.first(where: { $0.id == conversationID })
        let childConvIDs = Set(
            (AdeckDaemonWindowController.existingShared?.childTabs ?? []).map(\.conversationID)
        )
        let resolved = target ?? resolveDefaultTerminalTarget(
            for: session,
            conversationID: conversationID,
            dispatches: adeckDaemonStore.dispatches,
            childTabConversationIDs: childConvIDs
        )
        terminalTargetByConversationID[conversationID] = resolved
        openSession(conversationID, in: window, adeckDaemonStore: adeckDaemonStore)
    }

    func hideTerminal(for conversationID: String) {
        terminalTargetByConversationID.removeValue(forKey: conversationID)
        syncTerminalOcclusion(forceRefreshIfVisible: false)
    }

    func toggleTerminal(
        for conversationID: String,
        in window: NSWindow?,
        adeckDaemonStore: AdeckDaemonStore = .shared
    ) {
        if isTerminalShown(for: conversationID) {
            hideTerminal(for: conversationID)
        } else {
            showTerminal(for: conversationID, in: window, adeckDaemonStore: adeckDaemonStore)
        }
        syncTerminalOcclusion(for: window, forceRefreshIfVisible: true)
    }

    /// Opens the session's terminal target as a standard Project tab in the main window.
    func openTerminalInNewProjectTab(
        for conversationID: String,
        target: AdeckDaemonInlineTerminalTarget? = nil,
        ghostty: Ghostty.App,
        anchor: NSWindow?,
        adeckDaemonStore: AdeckDaemonStore = .shared
    ) {
        let session = adeckDaemonStore.sessions.first(where: { $0.id == conversationID })
        let childConvIDs = Set(
            (AdeckDaemonWindowController.existingShared?.childTabs ?? []).map(\.conversationID)
        )
        let resolved = target ?? resolveDefaultTerminalTarget(
            for: session,
            conversationID: conversationID,
            dispatches: adeckDaemonStore.dispatches,
            childTabConversationIDs: childConvIDs
        )

        Task { @MainActor in
            var config = Ghostty.SurfaceConfiguration()
            let defaultDir = session?.effectiveWorkspacePath
                ?? AdeckDaemonSettings.shared.effectiveWorkingDirectoryURL.path
            config.workingDirectory = defaultDir

            switch resolved {
            case .dispatch(let dispatchID, _):
                if let attachCmd = try? await AdeckDaemonClient.shared.fetchDispatchAttachCommand(id: dispatchID),
                   !attachCmd.isEmpty {
                    config.command = attachCmd
                }
            case .childTabs:
                // Live child tab already exists; open a companion shell in its workspace.
                break
            case .workspace(let path, _, _):
                config.workingDirectory = path
            }

            self.exitAdeckDaemonView(for: anchor)
            if let anchor,
               TerminalController.newTab(ghostty, from: anchor, withBaseConfig: config) != nil {
                return
            }
            _ = TerminalController.newWindow(ghostty, withBaseConfig: config)
        }
    }

    /// Handles layered Escape while inline AdeckDaemon or Level-2 History is visible.
    /// Returns true if an internal layer was dismissed.
    @discardableResult
    func handleEscape(for window: NSWindow?) -> Bool {
        if isShowingHistoryPage(for: window) {
            closeHistoryPage(for: window)
            return true
        }
        if let convID = presentedConversationID(for: window),
           isTerminalShown(for: convID) {
            hideTerminal(for: convID)
            return true
        }
        return false
    }

    static func dispatchDisplayLabel(_ dispatch: AdeckDaemonClient.DaemonDispatch) -> String {
        let exec = dispatch.executor.isEmpty ? "worker" : dispatch.executor
        let folder = (dispatch.workspacePath as NSString).lastPathComponent
        let targetSuffix = dispatch.targetID == "local" ? "" : " @\(dispatch.targetID)"
        if !folder.isEmpty, folder != "/" {
            return "\(exec) · \(folder)\(targetSuffix)"
        }
        return "\(exec)\(targetSuffix)"
    }

    // MARK: - Private Helpers

    private func compareSessions(
        _ lhs: AdeckDaemonConversationSummary,
        _ rhs: AdeckDaemonConversationSummary,
        runningIDs: Set<String>,
        dispatchIDs: Set<String>,
        attentionIDs: Set<String>
    ) -> Bool {
        let lhsRank = sortPriority(
            lhs,
            runningIDs: runningIDs,
            dispatchIDs: dispatchIDs,
            attentionIDs: attentionIDs
        )
        let rhsRank = sortPriority(
            rhs,
            runningIDs: runningIDs,
            dispatchIDs: dispatchIDs,
            attentionIDs: attentionIDs
        )
        if lhsRank != rhsRank { return lhsRank > rhsRank }
        let lhsRaw = lhs.updatedAt ?? lhs.createdAt ?? ""
        let rhsRaw = rhs.updatedAt ?? rhs.createdAt ?? ""
        if let lhsDate = AdeckDaemonConversationTurnBuilder.parseDate(lhsRaw),
           let rhsDate = AdeckDaemonConversationTurnBuilder.parseDate(rhsRaw),
           lhsDate != rhsDate {
            return lhsDate > rhsDate
        }
        if lhsRaw != rhsRaw { return lhsRaw > rhsRaw }
        return lhs.id < rhs.id
    }

    private func sortPriority(
        _ item: AdeckDaemonConversationSummary,
        runningIDs: Set<String>,
        dispatchIDs: Set<String>,
        attentionIDs: Set<String>
    ) -> Int {
        var score = 0
        if pinnedSessionIDs.contains(item.id) { score += 100 }
        if item.activeRunState?.isActive == true || runningIDs.contains(item.id) { score += 40 }
        if attentionIDs.contains(item.id) { score += 30 }
        if dispatchIDs.contains(item.id) { score += 20 }
        return score
    }

    private func persistActiveSets() {
        defaults.set(userActivatedSessionIDs, forKey: Self.activeSessionIDsKey)
        defaults.set(Array(pinnedSessionIDs).sorted(), forKey: Self.pinnedSessionIDsKey)
    }

    private func cleanupClosedWindow(_ window: NSWindow) {
        let windowKey = "window:\(ObjectIdentifier(window).hashValue)"
        presentedConversationByScope.removeValue(forKey: windowKey)
        showingHistoryPageByScope.removeValue(forKey: windowKey)
        if let tabGroup = window.tabGroup, tabGroup.windows.count <= 1 {
            let groupKey = "group:\(ObjectIdentifier(tabGroup).hashValue)"
            presentedConversationByScope.removeValue(forKey: groupKey)
            showingHistoryPageByScope.removeValue(forKey: groupKey)
        }
    }
}

#endif
