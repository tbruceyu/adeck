import Combine
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Workspace-grouped thread section rendered in the Codex-style left sidebar drawer.
struct CodexProjectThreadGroup: Identifiable, Equatable, Sendable {
    let id: String
    let cwd: String?
    let name: String
    let threads: [RemoteAgent]

    var hasActiveThread: Bool {
        threads.contains { $0.status.isActive }
    }

    var hasAttentionThread: Bool {
        threads.contains { $0.status.needsAttention }
    }
}

/// Pure grouping and filtering logic for the Codex sidebar drawer.
enum CodexProjectThreadGrouper {
    static let generalGroupID = "__general__"

    static func group(
        agents: [RemoteAgent],
        searchQuery: String
    ) -> [CodexProjectThreadGroup] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [RemoteAgent] = if query.isEmpty {
            agents
        } else {
            agents.filter { agent in
                agent.title.localizedCaseInsensitiveContains(query)
                    || agent.taskSummary.localizedCaseInsensitiveContains(query)
                    || agent.display_name.localizedCaseInsensitiveContains(query)
                    || agent.workspaceName.localizedCaseInsensitiveContains(query)
                    || (agent.cwd?.localizedCaseInsensitiveContains(query) == true)
                    || (agent.remoteHostLabel?.localizedCaseInsensitiveContains(query) == true)
            }
        }

        var buckets: [String: (cwd: String?, name: String, threads: [RemoteAgent])] = [:]
        for agent in filtered {
            let normalizedCwd = normalizePath(agent.cwd)
            let key = normalizedCwd ?? generalGroupID
            let name: String
            if let normalizedCwd {
                let last = URL(fileURLWithPath: normalizedCwd).lastPathComponent
                name = last.isEmpty ? normalizedCwd : last
            } else {
                name = String(localized: "General")
            }
            var entry = buckets[key] ?? (cwd: normalizedCwd, name: name, threads: [])
            entry.threads.append(agent)
            buckets[key] = entry
        }

        // Precompute sort keys once per thread (Schwartzian transform) instead
        // of re-parsing timestamps inside O(N log N) comparator closures.
        let keyedGroups = buckets.map { key, value -> (group: CodexProjectThreadGroup, latestDate: Date, latestRaw: String) in
            let keyedThreads = value.threads.map { agent in
                (agent: agent, date: agent.promptOrderDate, raw: agent.effectivePromptSubmittedAt)
            }.sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                if lhs.raw != rhs.raw { return lhs.raw > rhs.raw }
                return lhs.agent.id < rhs.agent.id
            }
            let group = CodexProjectThreadGroup(
                id: key,
                cwd: value.cwd,
                name: value.name,
                threads: keyedThreads.map(\.agent)
            )
            return (
                group: group,
                latestDate: keyedThreads.first?.date ?? .distantPast,
                latestRaw: keyedThreads.first?.raw ?? ""
            )
        }

        // Fixed, stable ordering aligned with Mac prompt time: projects and threads
        // with earlier user input stay behind newer ones and never jump around when
        // status changes (running / approval / idle) or live output streams.
        return keyedGroups.sorted { lhs, rhs in
            if lhs.latestDate != rhs.latestDate {
                return lhs.latestDate > rhs.latestDate
            }
            if lhs.latestRaw != rhs.latestRaw {
                return lhs.latestRaw > rhs.latestRaw
            }
            let nameOrder = lhs.group.name.localizedCaseInsensitiveCompare(rhs.group.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.group.id < rhs.group.id
        }.map(\.group)
    }

    private static func normalizePath(_ path: String?) -> String? {
        guard var trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }
}

/// Workspace-grouped historical session section rendered in the Codex-style left sidebar drawer.
struct CodexHistoryDirectoryGroup: Identifiable, Equatable, Sendable {
    let id: String
    let cwd: String?
    let name: String
    let sessions: [SavedAgentSessionRecord]

    var latestActivityDate: Date {
        sessions.first?.agent.promptOrderDate ?? sessions.first?.lastSeenLiveAt ?? .distantPast
    }

    func visibleSessions(limit: Int) -> [SavedAgentSessionRecord] {
        guard limit > 0, sessions.count > limit else { return sessions }
        return Array(sessions.prefix(limit))
    }

    func remainingCount(limit: Int) -> Int {
        guard limit > 0 else { return 0 }
        return max(0, sessions.count - limit)
    }
}

/// Pure directory-grouping, chronological sorting, and per-directory pagination
/// helper for historical CLI Agent sessions synced to iOS.
enum CodexHistoryDirectoryGrouper {
    static let generalGroupID = "__general__"
    static let defaultVisiblePerDirectory = 10
    static let loadMoreStep = 20

    static func group(
        records: [SavedAgentSessionRecord],
        searchQuery: String
    ) -> [CodexHistoryDirectoryGroup] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonBotRecords = records.filter { !$0.agent.isBotExecutionRecord }
        let filtered: [SavedAgentSessionRecord] = if query.isEmpty {
            nonBotRecords
        } else {
            nonBotRecords.filter { record in
                let agent = record.agent
                return agent.title.localizedCaseInsensitiveContains(query)
                    || agent.taskSummary.localizedCaseInsensitiveContains(query)
                    || agent.display_name.localizedCaseInsensitiveContains(query)
                    || agent.workspaceName.localizedCaseInsensitiveContains(query)
                    || (agent.cwd?.localizedCaseInsensitiveContains(query) == true)
                    || agent.session_id.localizedCaseInsensitiveContains(query)
            }
        }

        var buckets: [String: (cwd: String?, records: [SavedAgentSessionRecord])] = [:]
        for record in filtered {
            let normalizedCwd = normalizePath(record.agent.cwd)
            let key = normalizedCwd ?? generalGroupID
            var entry = buckets[key] ?? (cwd: normalizedCwd, records: [])
            entry.records.append(record)
            buckets[key] = entry
        }

        // Disambiguate directory names when two distinct workspace paths share a leaf folder name.
        let concretePaths = buckets.values.compactMap(\.cwd)
        let disambiguatedNames = disambiguateLabels(for: concretePaths)

        // Precompute sort timestamps once per record (Schwartzian transform)
        // instead of re-parsing timestamps inside O(N log N) comparators.
        let keyedGroups = buckets.map { key, value -> (group: CodexHistoryDirectoryGroup, latestDate: Date) in
            let keyedRecords = value.records.map { record in
                (
                    record: record,
                    date: record.agent.promptOrderDate,
                    raw: record.agent.effectivePromptSubmittedAt
                )
            }.sorted { lhs, rhs in
                if lhs.date != rhs.date {
                    return lhs.date > rhs.date
                }
                if lhs.record.lastSeenLiveAt != rhs.record.lastSeenLiveAt {
                    return lhs.record.lastSeenLiveAt > rhs.record.lastSeenLiveAt
                }
                if lhs.raw != rhs.raw {
                    return lhs.raw > rhs.raw
                }
                return lhs.record.agent.id < rhs.record.agent.id
            }
            let name: String = if let cwd = value.cwd {
                disambiguatedNames[cwd] ?? leafName(for: cwd)
            } else {
                String(localized: "General")
            }
            let latestDate = keyedRecords.first?.date
                ?? keyedRecords.first?.record.lastSeenLiveAt
                ?? .distantPast
            return (
                group: CodexHistoryDirectoryGroup(
                    id: key,
                    cwd: value.cwd,
                    name: name,
                    sessions: keyedRecords.map(\.record)
                ),
                latestDate: latestDate
            )
        }

        return keyedGroups.sorted { lhs, rhs in
            if lhs.latestDate != rhs.latestDate {
                return lhs.latestDate > rhs.latestDate
            }
            let nameOrder = lhs.group.name.localizedCaseInsensitiveCompare(rhs.group.name)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.group.id < rhs.group.id
        }.map(\.group)
    }

    private static func normalizePath(_ path: String?) -> String? {
        guard var trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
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

enum CodexMainSelection: Equatable {
    case newThread
    case agent(id: String)
    case bot(deviceID: String)
}

enum CodexShellRoute: Hashable {
    case bots(deviceID: String)
    case botHistory(deviceID: String, initialBotID: String?)
    case inbox
    case files
    case filesDirectory(deviceID: String, path: String?)
    case account
    case settings
    case terminal(deviceID: String, terminalID: String?)
}

private struct HistoryResumeSheetRequest: Identifiable, Equatable {
    let id = UUID()
    let deviceID: String
    let initialCwd: String?
    let initialAgentID: String?
}

private struct DirectoryHistorySheetRequest: Identifiable, Equatable {
    let id = UUID()
    let deviceID: String
    let cwd: String?
    let directoryName: String
}

/// Primary Codex-style iOS navigation shell: left-edge swipeable project/thread drawer
/// plus a full-screen chronological thread canvas (or new-thread composer canvas).
struct CodexWorkspaceShellView: View {
    @ObservedObject var store: MobileStore
    @ObservedObject private var observer: MobileAgentObserver
    @ObservedObject private var attentionInbox: MobileAttentionInboxStore

    @State private var navPath = NavigationPath()
    @State private var drawerController = CodexDrawerController()
    private struct PendingSavedResumeHandoff {
        let sourceAgent: RemoteAgent
        let launchOperationID: String?
        let knownAgentIDs: Set<String>
    }

    @State private var mainSelection: CodexMainSelection = .newThread
    @State private var preferredLaunchCwd: String?
    @State private var pendingLaunchKnownIDs: Set<String>?
    @State private var pendingSavedResume: PendingSavedResumeHandoff?
    @State private var historyResumeRequest: HistoryResumeSheetRequest?
    @State private var directoryHistoryRequest: DirectoryHistorySheetRequest?
    @State private var pendingComposeResume: RemoteHistoricalSessionItem?
    @State private var resumingSavedSessionID: String?
    @State private var restoredLastAgentForDeviceID: String?
    @State private var renamingDevice: RemoteDevice?
    @State private var renameDeviceDraft = ""
    @State private var deletingDevice: RemoteDevice?
    @State private var renamingSidebarAgent: RemoteAgent?
    @State private var renameSidebarAgentDraft = ""
    @State private var closingSidebarAgent: RemoteAgent?
    @State private var renamingBotSession: BotConversationSummary?
    @State private var renameBotSessionDraft = ""
    @State private var deletingBotSession: BotConversationSummary?
    @State private var showingAddAccount = false
    @State private var showingGlobalSearch = false
    @State private var threadSearchQuery: String?
    @State private var threadSearchToken: UInt64 = 0
    @State private var sidebarActionError: String?

    init(store: MobileStore) {
        self.store = store
        observer = store.agents
        attentionInbox = store.attentionInbox
    }

    private var selectedAgentID: String? {
        if case .agent(let id) = mainSelection { return id }
        return nil
    }

    private var isBotCanvasActive: Bool {
        if case .bot = mainSelection { return true }
        return false
    }

    private var inboxBadgeCount: Int {
        attentionInbox.badgeCount(prompts: observer.prompts, agents: observer.agents)
    }

    var body: some View {
        CodexInteractiveDrawerHost(
            controller: drawerController,
            isGestureEnabled: navPath.isEmpty,
            preferredColorScheme: store.appearanceMode.colorScheme
        ) {
            NavigationStack(path: $navPath) {
                mainCanvas
                    .navigationDestination(for: CodexShellRoute.self) { route in
                        switch route {
                        case .bots(let deviceID):
                            if let device = store.devices.first(where: { $0.id == deviceID }) {
                                BotChatSheet(store: store, device: device)
                            } else {
                                ContentUnavailableView("Remote host unavailable", systemImage: "server.rack")
                            }
                        case .botHistory(let deviceID, let initialBotID):
                            if let device = store.devices.first(where: { $0.id == deviceID }) {
                                BotHistoryView(
                                    store: store,
                                    device: device,
                                    initialBotID: initialBotID,
                                    onOpenSession: { session in
                                        store.bots.selectSession(session.id, botID: session.effectiveBotID)
                                        mainSelection = .bot(deviceID: device.id)
                                        if !navPath.isEmpty {
                                            navPath.removeLast(navPath.count)
                                        }
                                    },
                                    onCreateSession: { botID in
                                        mainSelection = .bot(deviceID: device.id)
                                        if !navPath.isEmpty {
                                            navPath.removeLast(navPath.count)
                                        }
                                        Task { await store.bots.createNewSession(agentID: botID) }
                                    }
                                )
                            } else {
                                ContentUnavailableView("Remote host unavailable", systemImage: "server.rack")
                            }
                        case .inbox:
                            AgentInboxView(store: store) { agentID in
                                mainSelection = .agent(id: agentID)
                                if !navPath.isEmpty {
                                    navPath.removeLast(navPath.count)
                                }
                            }
                        case .files:
                            RemoteFilesView(
                                store: store,
                                selectedDeviceID: $store.selectedDeviceID,
                                embeddedInNavigationStack: true
                            )
                        case .filesDirectory(let deviceID, let path):
                            RemoteFilesView(
                                store: store,
                                selectedDeviceID: Binding(
                                    get: { deviceID },
                                    set: { store.selectedDeviceID = $0 }
                                ),
                                embeddedInNavigationStack: true,
                                initialPath: path
                            )
                        case .account:
                            AccountSettingsView(store: store)
                        case .settings:
                            SettingsView(store: store)
                        case .terminal(let deviceID, let terminalID):
                            if let device = store.devices.first(where: { $0.id == deviceID }) {
                                TerminalScreen(
                                    store: store,
                                    device: device,
                                    initialTerminalID: terminalID
                                )
                            } else {
                                ContentUnavailableView("Remote host unavailable", systemImage: "server.rack")
                            }
                        }
                    }
            }
            .tint(Theme.accent)
        } drawer: {
            CodexSidebarDrawerView(
                store: store,
                drawerVisibility: drawerController.visibility,
                selectedAgentID: selectedAgentID,
                isBotCanvasActive: isBotCanvasActive,
                preferredLaunchCwd: preferredLaunchCwd,
                resumingSavedSessionID: resumingSavedSessionID,
                sidebarActionError: $sidebarActionError,
                onSelectAgent: { agentID in
                    closeDrawer()
                    mainSelection = .agent(id: agentID)
                },
                onStartNewThread: { cwd in
                    preferredLaunchCwd = cwd
                    mainSelection = .newThread
                    closeDrawer()
                },
                onSelectBot: { deviceID, botID in
                    store.bots.selectBot(botID)
                    mainSelection = .bot(deviceID: deviceID)
                    closeDrawer()
                },
                onSelectBotSession: { deviceID, session in
                    store.bots.selectSession(session.id, botID: session.effectiveBotID)
                    mainSelection = .bot(deviceID: deviceID)
                    closeDrawer()
                },
                onCreateBotSession: { deviceID, botID in
                    mainSelection = .bot(deviceID: deviceID)
                    closeDrawer()
                    Task { await store.bots.createNewSession(agentID: botID) }
                },
                onOpenBotHistory: { deviceID, botID in
                    navigateFromDrawer(.botHistory(deviceID: deviceID, initialBotID: botID))
                },
                onRenameBotSession: { session in
                    renameBotSessionDraft = session.title ?? ""
                    renamingBotSession = session
                },
                onDeleteBotSession: { session in
                    deletingBotSession = session
                },
                onTogglePinBotSession: { session in
                    Task { await store.bots.togglePinSession(session) }
                },
                onNavigate: { route in
                    navigateFromDrawer(route)
                },
                onAddAccount: {
                    closeDrawer()
                    showingAddAccount = true
                },
                onOpenHistoryResume: { deviceID, cwd, agentID in
                    historyResumeRequest = HistoryResumeSheetRequest(
                        deviceID: deviceID,
                        initialCwd: cwd,
                        initialAgentID: agentID
                    )
                },
                onOpenDirectoryHistory: { deviceID, cwd, directoryName in
                    directoryHistoryRequest = DirectoryHistorySheetRequest(
                        deviceID: deviceID,
                        cwd: cwd,
                        directoryName: directoryName
                    )
                },
                onResumeSavedSession: { record in
                    Task { await resumeSavedSession(record) }
                },
                onDeleteSavedSession: { record in
                    observer.deleteSavedSession(deviceID: record.deviceID, sessionID: record.sessionID)
                    if selectedAgentID == record.agent.id {
                        mainSelection = .newThread
                    }
                },
                onRenameDevice: { device in
                    renameDeviceDraft = device.label ?? device.name
                    renamingDevice = device
                },
                onDeleteDevice: { device in
                    deletingDevice = device
                },
                onRenameAgent: { agent in
                    renameSidebarAgentDraft = agent.title
                    renamingSidebarAgent = agent
                },
                onCloseAgent: { agent in
                    closingSidebarAgent = agent
                },
                onOpenGlobalSearch: {
                    showingGlobalSearch = true
                }
            )
            .tint(Theme.accent)
        }
        .ignoresSafeArea(.container, edges: .all)
        .onChange(of: store.selectedDeviceID) { _, newDeviceID in
            mainSelection = .newThread
            preferredLaunchCwd = nil
            pendingLaunchKnownIDs = nil
            pendingSavedResume = nil
            restoredLastAgentForDeviceID = nil
            if let newDeviceID {
                Task { await restoreLastSelectedAgentIfAvailable(deviceID: newDeviceID) }
            }
        }
        .task(id: "\(store.activeAccountID ?? "")::\(store.selectedDeviceID ?? "")") {
            if let deviceID = store.selectedDeviceID {
                await restoreLastSelectedAgentIfAvailable(deviceID: deviceID)
            }
        }
        .onChange(of: selectedAgentID) { _, newAgentID in
            if let deviceID = store.selectedDeviceID, let cache = store.sessionCache {
                Task { await cache.saveLastSelectedAgentID(newAgentID, deviceID: deviceID) }
            }
        }
        .onChange(of: observer.agents) { _, newAgents in
            if let handoff = pendingSavedResume {
                if let matched = MobileAgentObserver.matchResumedLiveAgent(
                    in: newAgents,
                    sourceAgent: handoff.sourceAgent,
                    launchOperationID: handoff.launchOperationID,
                    knownAgentIDs: handoff.knownAgentIDs
                ) {
                    observer.carryOverSavedSessionState(
                        from: handoff.sourceAgent,
                        to: matched
                    )
                    pendingSavedResume = nil
                    pendingLaunchKnownIDs = nil
                    mainSelection = .agent(id: matched.id)
                }
            } else if let known = pendingLaunchKnownIDs {
                if let newlyLaunched = newAgents.first(where: { !known.contains($0.id) }) {
                    pendingLaunchKnownIDs = nil
                    mainSelection = .agent(id: newlyLaunched.id)
                }
            }
            if mainSelection == .newThread,
               let deviceID = store.selectedDeviceID,
               restoredLastAgentForDeviceID != deviceID {
                Task { await restoreLastSelectedAgentIfAvailable(deviceID: deviceID) }
            }
        }
        .onChange(of: observer.savedSessions) { _, _ in
            if mainSelection == .newThread,
               let deviceID = store.selectedDeviceID,
               restoredLastAgentForDeviceID != deviceID {
                Task { await restoreLastSelectedAgentIfAvailable(deviceID: deviceID) }
            }
        }
        .alert(
            String(localized: "Rename Remote Host"),
            isPresented: Binding(
                get: { renamingDevice != nil },
                set: { if !$0 { renamingDevice = nil } }
            )
        ) {
            TextField(String(localized: "Host label"), text: $renameDeviceDraft)
            Button(String(localized: "Cancel"), role: .cancel) {
                renamingDevice = nil
            }
            Button(String(localized: "Save")) {
                guard let target = renamingDevice else { return }
                let draft = renameDeviceDraft
                renamingDevice = nil
                Task {
                    let ok = await store.updateDeviceLabel(deviceID: target.id, label: draft)
                    if ok { MobileHaptics.success() } else { MobileHaptics.error() }
                }
            }
        } message: {
            if let hostName = renamingDevice?.host_name, !hostName.isEmpty {
                Text("Leave empty to use the remote host's default name (\(hostName)).")
            } else {
                Text("Leave empty to use the remote host's default name.")
            }
        }
        .alert(
            String(localized: "Remove Remote Host"),
            isPresented: Binding(
                get: { deletingDevice != nil },
                set: { if !$0 { deletingDevice = nil } }
            )
        ) {
            Button(String(localized: "Cancel"), role: .cancel) {
                deletingDevice = nil
            }
            Button(String(localized: "Remove"), role: .destructive) {
                guard let target = deletingDevice else { return }
                deletingDevice = nil
                Task {
                    let ok = await store.deleteDevice(deviceID: target.id)
                    if ok { MobileHaptics.success() } else { MobileHaptics.error() }
                }
            }
        } message: {
            Text("Remove \(deletingDevice?.name ?? String(localized: "this remote host")) from your account? You can re-register it anytime by signing in again on that host.")
        }
        .alert(
            String(localized: "Rename session"),
            isPresented: Binding(
                get: { renamingSidebarAgent != nil },
                set: { if !$0 { renamingSidebarAgent = nil } }
            )
        ) {
            TextField(String(localized: "Session name"), text: $renameSidebarAgentDraft)
            Button(String(localized: "Cancel"), role: .cancel) {
                renamingSidebarAgent = nil
            }
            Button(String(localized: "Rename")) {
                guard let target = renamingSidebarAgent else { return }
                let nextName = renameSidebarAgentDraft
                renamingSidebarAgent = nil
                Task {
                    do {
                        _ = try await observer.sendMessage(AgentRenameCommand.build(name: nextName), to: target)
                        MobileHaptics.success()
                    } catch {
                        sidebarActionError = error.localizedDescription
                        MobileHaptics.error()
                    }
                }
            }
        }
        .alert(
            String(localized: "Close Agent?"),
            isPresented: Binding(
                get: { closingSidebarAgent != nil },
                set: { if !$0 { closingSidebarAgent = nil } }
            )
        ) {
            Button(String(localized: "Cancel"), role: .cancel) {
                closingSidebarAgent = nil
            }
            Button(String(localized: "Close Agent"), role: .destructive) {
                guard let target = closingSidebarAgent else { return }
                closingSidebarAgent = nil
                Task {
                    do {
                        try await observer.close(target)
                        if selectedAgentID == target.id {
                            mainSelection = .newThread
                        }
                        MobileHaptics.medium()
                    } catch {
                        sidebarActionError = error.localizedDescription
                        MobileHaptics.error()
                    }
                }
            }
        } message: {
            Text("This closes the terminal and ends all tasks running in this Agent session.")
        }
        .alert(
            String(localized: "Rename Session"),
            isPresented: Binding(
                get: { renamingBotSession != nil },
                set: { if !$0 { renamingBotSession = nil } }
            )
        ) {
            TextField(String(localized: "Session Name"), text: $renameBotSessionDraft)
            Button(String(localized: "Cancel"), role: .cancel) {
                renamingBotSession = nil
            }
            Button(String(localized: "Save")) {
                if let target = renamingBotSession {
                    let nextTitle = renameBotSessionDraft
                    renamingBotSession = nil
                    Task { await store.bots.renameSession(target.id, title: nextTitle) }
                }
            }
        } message: {
            Text("Enter a new name for this Bot session. Leave empty to reset.")
        }
        .alert(
            String(localized: "Delete Session?"),
            isPresented: Binding(
                get: { deletingBotSession != nil },
                set: { if !$0 { deletingBotSession = nil } }
            )
        ) {
            Button(String(localized: "Cancel"), role: .cancel) {
                deletingBotSession = nil
            }
            Button(String(localized: "Delete"), role: .destructive) {
                if let target = deletingBotSession {
                    deletingBotSession = nil
                    Task { await store.bots.deleteSession(target.id) }
                }
            }
        } message: {
            Text("This permanently deletes the session's conversation history.")
        }
        .sheet(isPresented: $showingAddAccount) {
            AddAccountSheet(store: store)
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .fullScreenCover(isPresented: $showingGlobalSearch) {
            MobileSessionSearchSheet(
                store: store,
                deviceID: store.selectedDeviceID,
                onSelectResult: { entry, query in
                    handleGlobalSearchSelection(entry: entry, query: query)
                }
            )
            .tint(Theme.accent)
        }
        .sheet(item: $historyResumeRequest) { request in
            RemoteHistoryResumeSheet(
                store: store,
                deviceID: request.deviceID,
                initialCwd: request.initialCwd,
                initialAgentID: request.initialAgentID,
                onLaunchStarted: {
                    pendingLaunchKnownIDs = Set(observer.agents.map(\.id))
                },
                onLaunchFailed: {
                    pendingLaunchKnownIDs = nil
                },
                onResumed: {
                    if drawerController.isOpen {
                        closeDrawer()
                    }
                },
                onSelectForCompose: { item in
                    pendingComposeResume = item
                    preferredLaunchCwd = item.cwd
                    mainSelection = .newThread
                    if drawerController.isOpen {
                        closeDrawer()
                    }
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $directoryHistoryRequest) { request in
            CodexDirectoryHistorySheet(
                store: store,
                deviceID: request.deviceID,
                cwd: request.cwd,
                directoryName: request.directoryName,
                onSelectSavedSession: { record in
                    if drawerController.isOpen {
                        closeDrawer()
                    }
                    mainSelection = .agent(id: record.agent.id)
                },
                onResumeSavedSession: { record in
                    if drawerController.isOpen {
                        closeDrawer()
                    }
                    Task { await resumeSavedSession(record) }
                },
                onDeleteSavedSession: { record in
                    observer.deleteSavedSession(deviceID: record.deviceID, sessionID: record.sessionID)
                    if selectedAgentID == record.agent.id {
                        mainSelection = .newThread
                    }
                },
                onRemoteLaunchStarted: {
                    pendingLaunchKnownIDs = Set(observer.agents.map(\.id))
                },
                onRemoteLaunchFailed: {
                    pendingLaunchKnownIDs = nil
                },
                onRemoteResumed: {
                    if drawerController.isOpen {
                        closeDrawer()
                    }
                },
                onSelectRemoteForCompose: { item in
                    pendingComposeResume = item
                    preferredLaunchCwd = item.cwd
                    mainSelection = .newThread
                    if drawerController.isOpen {
                        closeDrawer()
                    }
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Main Canvas

    @ViewBuilder
    private var mainCanvas: some View {
        ZStack {
            Theme.bg.ignoresSafeArea()
            switch mainSelection {
            case .agent(let activeAgentID):
                CodexThreadDetailView(
                    store: store,
                    agentID: activeAgentID,
                    inboxBadgeCount: inboxBadgeCount,
                    initialSearchQuery: threadSearchQuery,
                    searchActivationToken: threadSearchToken,
                    onOpenDrawer: openDrawer,
                    onNewThread: {
                        preferredLaunchCwd = observer.agents.first(where: { $0.id == activeAgentID })?.cwd
                        mainSelection = .newThread
                    },
                    onOpenTerminal: { deviceID, terminalID in
                        navPath.append(CodexShellRoute.terminal(deviceID: deviceID, terminalID: terminalID))
                    },
                    onOpenFiles: { deviceID, path in
                        store.selectedDeviceID = deviceID
                        navPath.append(CodexShellRoute.filesDirectory(deviceID: deviceID, path: path))
                    },
                    onClosed: {
                        mainSelection = .newThread
                    },
                    onResumeStarted: { sourceAgent, launchOpID in
                        let knownIDs = Set(observer.agents.map(\.id))
                        pendingLaunchKnownIDs = knownIDs
                        pendingSavedResume = PendingSavedResumeHandoff(
                            sourceAgent: sourceAgent,
                            launchOperationID: launchOpID,
                            knownAgentIDs: knownIDs
                        )
                    },
                    onResumeFailed: {
                        pendingLaunchKnownIDs = nil
                        pendingSavedResume = nil
                    },
                    onSelectLiveAgent: { liveID in
                        mainSelection = .agent(id: liveID)
                    },
                    onOpenHistoryResume: { deviceID, cwd in
                        historyResumeRequest = HistoryResumeSheetRequest(
                            deviceID: deviceID,
                            initialCwd: cwd,
                            initialAgentID: nil
                        )
                    }
                )
                .id(activeAgentID)

            case .bot(let deviceID):
                if let device = store.devices.first(where: { $0.id == deviceID }) {
                    BotChatSheet(
                        store: store,
                        device: device,
                        embeddedInWorkspaceShell: true,
                        inboxBadgeCount: inboxBadgeCount,
                        onOpenDrawer: openDrawer,
                        onOpenHistory: { botID in
                            navPath.append(CodexShellRoute.botHistory(deviceID: device.id, initialBotID: botID))
                        }
                    )
                    .id("bot-canvas-\(device.id)")
                } else {
                    CodexNewThreadCanvasView(
                        store: store,
                        initialCwd: preferredLaunchCwd,
                        initialResumeSelection: pendingComposeResume,
                        inboxBadgeCount: inboxBadgeCount,
                        onOpenDrawer: openDrawer,
                        onOpenInbox: { navPath.append(CodexShellRoute.inbox) },
                        onOpenBots: { targetDeviceID in
                            mainSelection = .bot(deviceID: targetDeviceID)
                        },
                        onSelectThread: { agentID in
                            mainSelection = .agent(id: agentID)
                        },
                        onLaunchStarted: {
                            pendingLaunchKnownIDs = Set(observer.agents.map(\.id))
                        },
                        onLaunchFailed: {
                            pendingLaunchKnownIDs = nil
                        },
                        onConsumeInitialResumeSelection: {
                            pendingComposeResume = nil
                        },
                        onOpenHistoryResume: { deviceID, cwd, agentID in
                            historyResumeRequest = HistoryResumeSheetRequest(
                                deviceID: deviceID,
                                initialCwd: cwd,
                                initialAgentID: agentID
                            )
                        }
                    )
                }

            case .newThread:
                CodexNewThreadCanvasView(
                    store: store,
                    initialCwd: preferredLaunchCwd,
                    initialResumeSelection: pendingComposeResume,
                    inboxBadgeCount: inboxBadgeCount,
                    onOpenDrawer: openDrawer,
                    onOpenInbox: { navPath.append(CodexShellRoute.inbox) },
                    onOpenBots: { deviceID in
                        mainSelection = .bot(deviceID: deviceID)
                    },
                    onSelectThread: { agentID in
                        mainSelection = .agent(id: agentID)
                    },
                    onLaunchStarted: {
                        pendingLaunchKnownIDs = Set(observer.agents.map(\.id))
                    },
                    onLaunchFailed: {
                        pendingLaunchKnownIDs = nil
                    },
                    onConsumeInitialResumeSelection: {
                        pendingComposeResume = nil
                    },
                    onOpenHistoryResume: { deviceID, cwd, agentID in
                        historyResumeRequest = HistoryResumeSheetRequest(
                            deviceID: deviceID,
                            initialCwd: cwd,
                            initialAgentID: agentID
                        )
                    }
                )
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    // MARK: - Saved Session Resume & Drawer Transitions

    private func handleGlobalSearchSelection(
        entry: RemoteUnifiedSessionSearchEntry,
        query: String
    ) {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let deviceID = store.selectedDeviceID else { return }

        if entry.bucket == "bot" {
            let botID = entry.bot_id ?? "assistant"
            store.bots.selectSession(entry.id, botID: botID)
            mainSelection = .bot(deviceID: deviceID)
            closeDrawer()
            return
        }

        if let live = observer.agents.first(where: { agent in
            agent.device_id == deviceID && (
                agent.session_id == entry.id
                    || (entry.terminal_id != nil && agent.terminal_id == entry.terminal_id)
            )
        }) {
            threadSearchQuery = trimmedQuery.isEmpty ? nil : trimmedQuery
            threadSearchToken &+= 1
            mainSelection = .agent(id: live.id)
            closeDrawer()
            return
        }

        if let archived = observer.archivedSessions(for: deviceID).first(where: { $0.sessionID == entry.id }) {
            threadSearchQuery = trimmedQuery.isEmpty ? nil : trimmedQuery
            threadSearchToken &+= 1
            mainSelection = .agent(id: archived.agent.id)
            closeDrawer()
            return
        }

        let registeredAgentID = observer.registerTransientHistorySession(
            entry.toHistorySummary(),
            deviceID: deviceID
        )
        threadSearchQuery = trimmedQuery.isEmpty ? nil : trimmedQuery
        threadSearchToken &+= 1
        mainSelection = .agent(id: registeredAgentID)
        closeDrawer()
    }

    private func resumeSavedSession(_ record: SavedAgentSessionRecord) async {
        let agent = record.agent
        if let existingLive = observer.agents.first(where: { $0.representsSameLogicalSession(as: agent) }) {
            mainSelection = .agent(id: existingLive.id)
            closeDrawer()
            MobileHaptics.selection()
            return
        }
        guard let cwd = agent.cwd,
              !cwd.isEmpty,
              let resumeID = agent.resumableSessionID,
              let canonicalAgentID = RemoteAgent.canonicalCatalogAgentID(
                for: agent.source,
                in: observer.catalogs[record.deviceID]
              ) else {
            return
        }
        resumingSavedSessionID = record.id
        sidebarActionError = nil
        let opID = UUID().uuidString
        let knownIDs = Set(observer.agents.map(\.id))
        pendingLaunchKnownIDs = knownIDs
        pendingSavedResume = PendingSavedResumeHandoff(
            sourceAgent: agent,
            launchOperationID: opID,
            knownAgentIDs: knownIDs
        )
        do {
            try await observer.launch(
                deviceID: record.deviceID,
                agentID: canonicalAgentID,
                modelID: "",
                cwd: cwd,
                task: "",
                mode: "default",
                resumeSessionID: resumeID,
                allowEmptyTask: true,
                operationID: opID
            )
            resumingSavedSessionID = nil
            closeDrawer()
            MobileHaptics.success()
        } catch {
            resumingSavedSessionID = nil
            pendingLaunchKnownIDs = nil
            pendingSavedResume = nil
            sidebarActionError = error.localizedDescription
            MobileHaptics.error()
        }
    }

    private func restoreLastSelectedAgentIfAvailable(deviceID: String) async {
        guard mainSelection == .newThread,
              restoredLastAgentForDeviceID != deviceID,
              let cache = store.sessionCache else { return }
        guard let lastAgentID = await cache.loadLastSelectedAgentID(deviceID: deviceID) else {
            return
        }
        guard store.selectedDeviceID == deviceID, mainSelection == .newThread else { return }
        if observer.agents.contains(where: { $0.id == lastAgentID })
            || observer.savedSession(agentID: lastAgentID) != nil {
            restoredLastAgentForDeviceID = deviceID
            mainSelection = .agent(id: lastAgentID)
        }
    }

    private func openDrawer() {
        drawerController.open(animated: true)
    }

    private func closeDrawer() {
        drawerController.close(animated: true)
    }

    /// Closes the drawer cleanly without a competing spring fade while pushing a
    /// destination onto the NavigationStack so the drawer never ghosts over the
    /// incoming screen.
    private func navigateFromDrawer(_ route: CodexShellRoute) {
        drawerController.close(animated: false)
        navPath.append(route)
    }
}

// MARK: - Codex Thread Detail Canvas (Monotonic Chronological Reconciler)

private struct PendingMobileSubmission {
    let rawDraft: String
    let value: String
    let attachments: [CodexMobileComposerAttachment]
    let skill: RemoteAgentSkill?
    let steered: Bool
    let deliveryMode: String?
}

private struct LocalConversationClearGuard: Equatable {
    let preClearGeneration: Int
    let preClearResumableID: String?
    let expiresAt: Date
}

private struct CodexThreadDetailView: View {
    @ObservedObject var store: MobileStore
    @ObservedObject private var observer: MobileAgentObserver
    @ObservedObject private var deviceChannel: MobileDeviceChannelManager
    @ObservedObject private var offlineQueue: MobileOfflineMessageQueue
    @ObservedObject private var dictation = MobileDictationManager.shared
    @Environment(\.scenePhase) private var scenePhase

    let agentID: String
    let inboxBadgeCount: Int
    let isScrollLocked: Bool
    let onOpenDrawer: () -> Void
    let onNewThread: () -> Void
    let onOpenTerminal: (String, String) -> Void
    let onOpenFiles: (String, String?) -> Void
    let onClosed: () -> Void
    let onResumeStarted: (RemoteAgent, String?) -> Void
    let onResumeFailed: () -> Void
    let onSelectLiveAgent: (String) -> Void
    let onOpenHistoryResume: (String, String?) -> Void

    @State private var timelineState: AgentThreadTimelineState
    @State private var detailRequestSeq: UInt64 = 0
    @State private var detailLoadTask: Task<Void, Never>?
    @State private var detailLoadSessionKey = ""
    @State private var detailLoadDirty = false
    @State private var initialDetailRetryCount = 0
    @State private var isLoadingDetail = false
    @State private var hasHydratedDiskCache = false
    @State private var detailLoadFailed = false
    @State private var loadingOlderTurns = false
    @State private var olderTurnsLoadTask: Task<Void, Never>?
    @State private var failedAutoLoadBeforeIndex: Int?
    @State private var cancelPrependAnchorToken: UInt64 = 0
    @State private var presentation: AgentDetailPresentationState
    @State private var localClearGuard: LocalConversationClearGuard?

    @ObservedObject private var followUpStore = CodexMobileFollowUpStore.shared

    @State private var interrupting = false
    @State private var closing = false
    @State private var isResumingArchived = false
    @State private var resumeResetTask: Task<Void, Never>?
    @State private var confirmClose = false
    @State private var actionError: String?
    @State private var actionNotice: String?
    @State private var noticeDismissTask: Task<Void, Never>?
    @State private var draftController = CodexComposerDraftController()
    @State private var scrollToBottomTrigger: UInt64 = 0
    @State private var scrollToEntryID: String?
    @State private var scrollToEntryTrigger: UInt64 = 0
    @State private var activeSearchQuery: String = ""
    @State private var activeSearchMatchIndex: Int = 0
    @State private var lastAppliedSearchToken: UInt64 = 0
    @State private var didAutoJumpForActiveSearch = false
    let initialSearchQuery: String?
    let searchActivationToken: UInt64
    @State private var postSendRefreshToken: UInt64 = 0
    @State private var pendingSubmissions: [String: PendingMobileSubmission] = [:]
    @State private var responseStreamReveal = MobileResponseStreamRevealController()
    @State private var dictationToken: UUID?
    @State private var selectedSkill: RemoteAgentSkill?
    @State private var showingSkills = false
    @State private var showingCommands = false
    @State private var showingQuickCommands = false
    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    @State private var showingCameraPicker = false
    @State private var showingLiveModelPicker = false
    @State private var annotatingAttachment: CodexMobileComposerAttachment?
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @StateObject private var attachmentCoordinator = MobileComposerAttachmentCoordinator()
    @State private var workspaceFiles: [String] = []
    @State private var workspaceFilesLoadedKey: String?
    @State private var workspaceFilesTask: Task<Void, Never>?
    @State private var mentionableBots: [CodexMobileBotMention]
    @State private var botProfilesRefreshTask: Task<Void, Never>?
    @State private var lastBotProfilesRefreshAt: Date?
    @State private var historyNavigator = CodexMobileHistoryNavigator()
    @State private var followUpHandlerToken: UUID?
    @State private var followUpHandlerDeviceID: String?
    @State private var followUpHandlerSessionID: String?
    @State private var selectedEffortOverride: CodexMobileEffortOption?
    @State private var selectedModeOverride: CodexMobilePermissionMode?
    @State private var showingMoreActions = false
    @State private var markdownSharePayload: MobileMarkdownSharePayload?
    @State private var showingRename = false
    @State private var renameDraft = ""
    @State private var renaming = false
    private struct SelectedDiffPresentation: Identifiable, Equatable {
        let diff: RemoteAgentCodeDiff
        let allDiffs: [RemoteAgentCodeDiff]
        var id: String { diff.id }
    }

    @State private var selectedDiffPresentation: SelectedDiffPresentation?
    @State private var previewFileTarget: RemoteFilePreviewSheetTarget?
    @State private var imageLightbox: MobileImageLightboxState?
    @State private var resolvingPromptIDs: Set<String> = []
    @State private var submittingPendingQuestionID: String?
    @State private var submittedPendingQuestionID: String?
    @State private var pendingQuestionError: String?
    @State private var pendingQuestionErrorToolID: String?
    @State private var pendingQuestionRecoveryTask: Task<Void, Never>?
    @State private var suppressBackgroundDismissUntil: Date = .distantPast

    init(
        store: MobileStore,
        agentID: String,
        inboxBadgeCount: Int,
        isScrollLocked: Bool = false,
        initialSearchQuery: String? = nil,
        searchActivationToken: UInt64 = 0,
        onOpenDrawer: @escaping () -> Void,
        onNewThread: @escaping () -> Void,
        onOpenTerminal: @escaping (String, String) -> Void,
        onOpenFiles: @escaping (String, String?) -> Void,
        onClosed: @escaping () -> Void,
        onResumeStarted: @escaping (RemoteAgent, String?) -> Void,
        onResumeFailed: @escaping () -> Void,
        onSelectLiveAgent: @escaping (String) -> Void,
        onOpenHistoryResume: @escaping (String, String?) -> Void
    ) {
        self.store = store
        self.agentID = agentID
        self.inboxBadgeCount = inboxBadgeCount
        self.isScrollLocked = isScrollLocked
        self.initialSearchQuery = initialSearchQuery
        self.searchActivationToken = searchActivationToken
        self.onOpenDrawer = onOpenDrawer
        self.onNewThread = onNewThread
        self.onOpenTerminal = onOpenTerminal
        self.onOpenFiles = onOpenFiles
        self.onClosed = onClosed
        self.onResumeStarted = onResumeStarted
        self.onResumeFailed = onResumeFailed
        self.onSelectLiveAgent = onSelectLiveAgent
        self.onOpenHistoryResume = onOpenHistoryResume
        observer = store.agents
        deviceChannel = store.deviceChannel
        offlineQueue = store.offlineQueue

        let initialLive = store.agents.agents.first { $0.id == agentID }
        let initialSaved = store.agents.savedSession(agentID: agentID)?.agent
        let initialAgent = initialLive ?? initialSaved
        var initialPresentation = AgentDetailPresentationState(liveAgent: initialAgent)
        if initialLive == nil && initialSaved != nil {
            initialPresentation.reconcile(liveAgent: nil)
        }
        _presentation = State(initialValue: initialPresentation)

        let initialBots: [CodexMobileBotMention] = if let initialAgent,
            store.bots.selectedDeviceID == initialAgent.device_id,
            store.bots.availability != .unsupported {
            CodexMobileBotMention.fromProfiles(store.bots.botProfiles)
        } else {
            []
        }
        _mentionableBots = State(initialValue: initialBots)

        if let initialAgent {
            _draftController = State(
                initialValue: CodexComposerDraftController(
                    initialText: store.agents.draft(for: initialAgent)
                )
            )
            let isFreshlyCleared = initialAgent.isConversationCleared
                && initialAgent.resumableSessionID == nil
                && (initialAgent.transcript_path?.isEmpty != false)
            if isFreshlyCleared {
                _timelineState = State(initialValue: AgentThreadTimelineState(
                    initialDetail: nil,
                    liveAgent: initialAgent,
                    isDisconnected: initialPresentation.isDisconnected
                ))
                _hasHydratedDiskCache = State(initialValue: true)
            } else if let cachedState = store.agents.cachedTimelineState(
                deviceID: initialAgent.device_id,
                sessionID: initialAgent.session_id
            ) {
                var seeded = cachedState
                seeded.reconcile(liveAgent: initialAgent, isDisconnected: initialPresentation.isDisconnected)
                _timelineState = State(initialValue: seeded)
                _hasHydratedDiskCache = State(initialValue: seeded.committedDetail != nil)
            } else {
                let cachedDetail = store.agents.cachedExecutionDetail(
                    deviceID: initialAgent.device_id,
                    sessionID: initialAgent.session_id
                )
                _timelineState = State(initialValue: AgentThreadTimelineState(
                    initialDetail: cachedDetail,
                    liveAgent: initialAgent,
                    isDisconnected: initialPresentation.isDisconnected
                ))
                _hasHydratedDiskCache = State(initialValue: cachedDetail != nil)
            }
        } else {
            _timelineState = State(initialValue: AgentThreadTimelineState())
        }
    }

    private var liveAgent: RemoteAgent? { observer.agent(id: agentID) }
    private var agent: RemoteAgent? { presentation.displayedAgent }

    // Non-body proxies into the isolated `@Observable` draft controller.
    // Never read these inside `CodexThreadDetailView.body` so keystrokes and
    // caret movements invalidate ONLY `CodexThreadComposerHost`.
    private var draftText: String {
        get { draftController.text }
        nonmutating set { draftController.text = newValue }
    }
    private var caretUTF16: Int {
        get { draftController.caretUTF16 }
        nonmutating set { draftController.caretUTF16 = newValue }
    }
    private var requestedCaretUTF16: Int? {
        get { draftController.requestedCaretUTF16 }
        nonmutating set { draftController.requestedCaretUTF16 = newValue }
    }
    private var activeTrigger: CodexMobileTrigger? {
        get { draftController.activeTrigger }
        nonmutating set { draftController.activeTrigger = newValue }
    }
    private var composerFocused: Bool {
        get { draftController.isFocused }
        nonmutating set { draftController.isFocused = newValue }
    }
    private var isDisconnected: Bool { presentation.isDisconnected }
    private var isSocketOffline: Bool { !observer.connected }
    private var isEffectivelyOffline: Bool { isDisconnected || isSocketOffline }
    private var canFetchRemoteDetail: Bool { !isDisconnected || isHostOnlineForDisplayedAgent }
    private var shouldShowSocketOfflineBanner: Bool { isSocketOffline && !store.isForegroundRecovering }
    private var savedSessionMode: SavedSessionComposerMode {
        SavedSessionComposerMode.resolve(
            isDisconnected: isDisconnected,
            isSocketOffline: isSocketOffline,
            isHostOnline: isHostOnlineForDisplayedAgent,
            supportsRemoteResume: agent?.supportsRemoteResume == true,
            isResumingArchived: isResumingArchived
        )
    }
    private var isComposerOfflineMode: Bool {
        savedSessionMode.isComposerOffline(isSocketOffline: isSocketOffline)
    }

    private var activePromptsForAgent: [RemoteAgentPrompt] {
        guard let agent else { return [] }
        return observer.prompts.filter { prompt in
            prompt.device_id == agent.device_id
                && (prompt.session_id == agent.session_id || prompt.agent_id == agent.id)
        }
    }

    private var availableSkills: [RemoteAgentSkill] {
        guard let agent else { return [] }
        return (observer.catalogs[agent.device_id]?.skills ?? [])
            .filter { $0.isAvailable(in: agent.cwd) }
    }

    private var slashCommands: [AgentSlashCommandOption] {
        let catalog = agent.flatMap { observer.catalogs[$0.device_id] }
        let common = CodexMobileAgentCapabilities.slashCommands(for: agent?.source, catalog: catalog)
        var seen = Set(common.map { $0.name.lowercased() })
        let skills = availableSkills.compactMap { skill -> AgentSlashCommandOption? in
            let name = skill.name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { return nil }
            return AgentSlashCommandOption(name: name, description: skill.description)
        }
        return common + skills
    }

    private func composerCapabilities(for agent: RemoteAgent) -> CodexMobileAgentCapabilities {
        CodexMobileAgentCapabilities.forAgent(agent.source)
    }

    private func catalogModels(for agent: RemoteAgent) -> [RemoteAgentCatalogModel] {
        guard let catalog = observer.catalogs[agent.device_id] else { return [] }
        let canonical = RemoteAgent.canonicalCatalogAgentID(for: agent.source, in: catalog) ?? agent.source
        return catalog.agents.first(where: {
            $0.id.caseInsensitiveCompare(canonical) == .orderedSame
                || $0.id.caseInsensitiveCompare(agent.source) == .orderedSame
        })?.models ?? []
    }

    private func matchedCatalogModel(for agent: RemoteAgent) -> RemoteAgentCatalogModel? {
        guard let raw = activeModelID(for: agent) else { return nil }
        return catalogModels(for: agent).first(where: {
            $0.id.caseInsensitiveCompare(raw) == .orderedSame
                || $0.display_name.caseInsensitiveCompare(raw) == .orderedSame
        })
    }

    private func liveEffortOptions(for agent: RemoteAgent) -> [CodexMobileEffortOption] {
        let caps = composerCapabilities(for: agent)
        return caps.liveEffortOptions(
            agentSource: agent.source,
            modelID: activeModelID(for: agent),
            catalogModel: matchedCatalogModel(for: agent)
        )
    }

    private func activeEffort(for agent: RemoteAgent) -> CodexMobileEffortOption? {
        selectedEffortOverride ?? CodexMobileEffortOption(rawConfigValue: agent.reasoning_effort)
    }

    private var isHostOnlineForDisplayedAgent: Bool {
        guard let agent else { return false }
        return store.devices.first(where: { $0.id == agent.device_id })?.online == true
    }

    private func activeModelID(for agent: RemoteAgent) -> String? {
        if let m = agent.model?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
            return m
        }
        if let m = timelineState.tokenUsage?.model?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
            return m
        }
        return nil
    }

    private func activeModelLabel(for agent: RemoteAgent) -> String {
        guard let raw = activeModelID(for: agent) else {
            return String(localized: "Model")
        }
        if let matched = catalogModels(for: agent).first(where: {
            $0.id.caseInsensitiveCompare(raw) == .orderedSame
        }) {
            return matched.display_name
        }
        return raw
    }

    private func activePermissionMode(for agent: RemoteAgent) -> CodexMobilePermissionMode {
        selectedModeOverride
            ?? CodexMobilePermissionMode(rawModeValue: agent.permission_mode)
            ?? .defaultMode
    }

    private func inlineCompletions(
        for agent: RemoteAgent,
        trigger: CodexMobileTrigger? = nil
    ) -> (header: String, items: [CodexMobileCompletionItem]) {
        guard let trigger = trigger ?? activeTrigger else { return ("", []) }
        let caps = composerCapabilities(for: agent)
        switch trigger {
        case .fileMention(_, let query):
            return CodexMobileMentionCompletionBuilder.build(
                query: query,
                availableBots: mentionableBots,
                workspaceFiles: workspaceFiles,
                botLimit: 8,
                fileLimit: 8
            )

        case .slashCommand(_, let query):
            let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            var scored: [(score: Int, order: Int, item: CodexMobileCompletionItem)] = []
            for (idx, cmd) in slashCommands.enumerated() {
                if let score = CodexMobileAgentCapabilities.matchScore(
                    query: trimmedQuery,
                    name: cmd.name,
                    description: cmd.description
                ) {
                    scored.append((
                        score: score,
                        order: idx,
                        item: CodexMobileCompletionItem(
                            id: "cmd::\(cmd.name)",
                            title: "/\(cmd.name)",
                            subtitle: cmd.description.isEmpty ? nil : cmd.description,
                            iconName: "command",
                            kind: .slashCommand(name: cmd.name, insertsSpace: cmd.insertsSpace)
                        )
                    ))
                }
            }
            if !trimmedQuery.isEmpty {
                scored.sort { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.order < rhs.order
                }
            }
            return (String(localized: "Commands & Skills"), Array(scored.prefix(60).map(\.item)))

        case .skillMention(_, let query):
            let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = caps.skillPrefix ?? "$"
            var scored: [(score: Int, order: Int, item: CodexMobileCompletionItem)] = []
            for (idx, skill) in availableSkills.enumerated() {
                let clean = skill.name.trimmingCharacters(in: CharacterSet(charactersIn: "/$"))
                if let score = CodexMobileAgentCapabilities.matchScore(
                    query: trimmedQuery,
                    name: clean,
                    description: skill.description
                ) {
                    scored.append((
                        score: score,
                        order: idx,
                        item: CodexMobileCompletionItem(
                            id: "skill::\(clean)",
                            title: "\(prefix)\(clean)",
                            subtitle: skill.description.isEmpty ? nil : skill.description,
                            iconName: "wand.and.sparkles",
                            kind: .skill(name: clean, prefix: prefix)
                        )
                    ))
                }
            }
            if !trimmedQuery.isEmpty {
                scored.sort { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.order < rhs.order
                }
            }
            return (String(localized: "Skills"), Array(scored.prefix(60).map(\.item)))
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeaderBar
            Rectangle().fill(Theme.hairline).frame(height: 1)

            if let agent,
               deviceChannel.activeDeviceID == agent.device_id,
               let mismatch = deviceChannel.hostKeyMismatch {
                CodexDeviceHostKeyMismatchBanner(mismatch: mismatch) {
                    deviceChannel.trustUpdatedHostKeyAndReconnect()
                }
            }

            if let agent {
                transcriptCanvas(for: agent)
                    .overlay(alignment: .bottom) {
                        if !activeSearchQuery.isEmpty {
                            searchHitStepperBar
                                .padding(.horizontal, 14)
                                .padding(.bottom, 10)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                    }
                bottomDock(agent)
            } else {
                ContentUnavailableView(
                    "Agent unavailable",
                    systemImage: "sparkles",
                    description: Text("The Agent may have ended or moved to another terminal.")
                )
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .photosPicker(
            isPresented: $showingPhotoPicker,
            selection: $selectedPhotos,
            maxSelectionCount: max(1, attachmentCoordinator.remainingSlots),
            matching: .any(of: [.images, .videos])
        )
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                Task { await loadFileAttachments(from: urls) }
            case .failure:
                actionNotice = nil
                actionError = String(localized: "Some selected files could not be attached.")
                MobileHaptics.warning()
            }
        }
        .fullScreenCover(isPresented: $showingCameraPicker) {
            CodexCameraImagePicker { captured in
                Task { await attachUIImage(captured) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showingLiveModelPicker) {
            if let agent {
                let caps = composerCapabilities(for: agent)
                LiveModelPickerSheet(
                    models: catalogModels(for: agent),
                    currentModelID: activeModelID(for: agent),
                    effortOptions: liveEffortOptions(for: agent),
                    currentEffort: activeEffort(for: agent),
                    usesDirectEffortCommand: caps.usesDirectEffortCommand,
                    onSelectEffort: { chosenEffort in
                        Task { await switchLiveEffort(agent, effort: chosenEffort) }
                    }
                ) { chosenID, displayName, chosenEffort in
                    showingLiveModelPicker = false
                    Task {
                        await switchLiveModel(
                            agent,
                            modelID: chosenID,
                            displayName: displayName,
                            effort: chosenEffort
                        )
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
        .sheet(isPresented: $showingMoreActions) {
            if let agent {
                AgentSessionOverflowSheet(
                    agent: agent,
                    detail: timelineState.committedDetail,
                    usage: timelineState.tokenUsage,
                    workingDirectory: timelineState.workingDirectory ?? agent.cwd,
                    isRefreshing: isLoadingDetail,
                    isClosing: closing,
                    onOpenFiles: { path in
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(180))
                            onOpenFiles(agent.device_id, path)
                        }
                    },
                    onRefresh: {
                        scheduleExecutionDetailLoad(forceImmediate: true)
                        showNotice(String(localized: "Refreshing session…"))
                    },
                    onRename: {
                        renameDraft = agent.title
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            showingRename = true
                        }
                    },
                    onExportMarkdown: { payload in
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            markdownSharePayload = payload
                        }
                    },
                    onRequestClose: {
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(260))
                            confirmClose = true
                        }
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(24)
            }
        }
        .sheet(item: $markdownSharePayload) { payload in
            MobileMarkdownActivityView(payload: payload) {
                markdownSharePayload = nil
            }
            .ignoresSafeArea()
        }
        .alert("Close Agent?", isPresented: $confirmClose) {
            Button("Cancel", role: .cancel) {}
            Button("Close Agent", role: .destructive) {
                guard let agent else { return }
                Task { await close(agent) }
            }
        } message: {
            Text("This closes the terminal and ends all tasks running in this Agent session.")
        }
        .alert("Rename session", isPresented: $showingRename) {
            TextField("Session name", text: $renameDraft)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                guard let agent else { return }
                Task { await rename(agent, to: renameDraft) }
            }
            .disabled(renaming)
        }
        .sheet(isPresented: $showingSkills) {
            SkillPickerSheet(skills: availableSkills) { skill in
                selectedSkill = skill
                showingSkills = false
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingCommands) {
            SlashCommandPickerSheet(commands: slashCommands) { command in
                insertSlashCommand(command)
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingQuickCommands) {
            if let agent {
                QuickCommandsSheet(
                    store: store,
                    deviceID: agent.device_id,
                    preferredKind: .prompt,
                    cwd: timelineState.workingDirectory ?? agent.cwd
                ) { command in
                    let next = draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? command.body
                        : "\(draftText)\n\(command.body)"
                    updateDraft(next, for: agent)
                }
            }
        }
        .sheet(item: $annotatingAttachment) { target in
            if let agent, let sourceImage = target.previewImage {
                ImagePinAnnotatorView(sourceImage: sourceImage) { annotatedImage, items in
                    Task {
                        do {
                            let result = try await AgentImageAttachmentProcessor.processUIImage(annotatedImage)
                            attachmentCoordinator.updateAnnotation(
                                id: target.id,
                                attachment: result.attachment,
                                previewImage: result.preview,
                                prompt: "annotated"
                            )
                        } catch {
                            self.actionError = String(localized: "The annotated image could not be compressed.")
                        }
                        let updated = MobileImageAnnotationPromptFormatter.appendingNotes(
                            items,
                            to: draftText
                        )
                        updateDraft(updated, for: agent)
                    }
                }
            }
        }
        .sheet(item: $selectedDiffPresentation) { presentation in
            RemoteCodeDiffSheet(
                diff: presentation.diff,
                allDiffs: presentation.allDiffs,
                workingDirectory: timelineState.workingDirectory ?? agent?.cwd,
                onOpenFile: { path in
                    if let deviceID = agent?.device_id {
                        previewFileTarget = RemoteFilePreviewSheetTarget(deviceID: deviceID, filePath: path)
                    }
                },
                onSendFeedback: { snippet in
                    guard let agent else { return }
                    let next = draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? snippet
                        : "\(draftText)\n\(snippet)"
                    updateDraft(next, for: agent)
                    composerFocused = true
                }
            )
        }
        .sheet(item: $previewFileTarget) { target in
            NavigationStack {
                RemoteFileViewerView(
                    store: store,
                    deviceID: target.deviceID,
                    filePath: target.filePath
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { self.previewFileTarget = nil }
                    }
                }
            }
        }
        .overlay {
            MobileImageLightboxOverlay(
                state: $imageLightbox,
                store: store,
                onAnnotate: { item, _ in
                    if let matched = attachmentCoordinator.attachments.first(where: {
                        $0.id.uuidString == item.id && $0.isImage && $0.previewImage != nil
                    }) {
                        annotatingAttachment = matched
                    }
                },
                onOpenFullViewer: { path in
                    if let deviceID = agent?.device_id {
                        previewFileTarget = RemoteFilePreviewSheetTarget(deviceID: deviceID, filePath: path)
                    }
                }
            )
        }
        .onAppear {
            if let agent {
                draftText = observer.draft(for: agent)
                registerThreadDictationHandler(for: agent)
                registerFollowUpHandlerIfNeeded(for: agent)
                syncMentionableBots(deviceID: agent.device_id)
            } else {
                syncMentionableBots(deviceID: nil)
            }
        }
        .onReceive(store.bots.$botProfiles.removeDuplicates()) { _ in
            syncMentionableBots()
        }
        .onReceive(store.bots.$selectedDeviceID.removeDuplicates()) { _ in
            syncMentionableBots()
        }
        .onReceive(store.bots.$loading.removeDuplicates()) { _ in
            syncMentionableBots()
        }
        .onReceive(store.bots.$snapshot.map { $0?.supportsBots }.removeDuplicates()) { _ in
            syncMentionableBots()
        }
        .onChange(of: dictation.error) { _, newError in
            if let newError, !newError.isEmpty {
                actionError = newError
            }
        }
        .onDisappear {
            dictation.unregisterInsertHandler(dictationToken)
            dictationToken = nil
            detailLoadTask?.cancel()
            detailLoadTask = nil
            detailLoadDirty = false
            olderTurnsLoadTask?.cancel()
            olderTurnsLoadTask = nil
            noticeDismissTask?.cancel()
            noticeDismissTask = nil
            pendingQuestionRecoveryTask?.cancel()
            pendingQuestionRecoveryTask = nil
            resumeResetTask?.cancel()
            resumeResetTask = nil
            workspaceFilesTask?.cancel()
            workspaceFilesTask = nil
            botProfilesRefreshTask?.cancel()
            botProfilesRefreshTask = nil
            responseStreamReveal.finishImmediately()
            if let deviceID = followUpHandlerDeviceID,
               let sessionID = followUpHandlerSessionID {
                observer.unregisterActiveFollowUpHandler(
                    deviceID: deviceID,
                    sessionID: sessionID,
                    token: followUpHandlerToken
                )
            }
            followUpHandlerToken = nil
            followUpHandlerDeviceID = nil
            followUpHandlerSessionID = nil
        }
        .task(id: "\(agent?.device_id ?? "")::\(agent?.session_id ?? "")") {
            syncMentionableBots(deviceID: agent?.device_id)
            syncResponseStreamReveal(seedOnly: true)
            applyIncomingSearchIfNeeded()
            await hydrateDetailFromDiskCacheIfNeeded()
        }
        .onChange(of: searchActivationToken) { _, _ in
            applyIncomingSearchIfNeeded()
        }
        .onChange(of: timelineState.entriesRevision) { _, _ in
            syncResponseStreamReveal(seedOnly: false)
            autoJumpToSearchMatchIfReady()
        }
        .onChange(of: isDisconnected) { _, _ in
            syncResponseStreamReveal(seedOnly: false)
        }
        .onChange(of: detailRefreshKey, initial: true) { _, _ in
            scheduleExecutionDetailLoad(forceImmediate: false)
        }
        .task(id: activeDetailPollKey) {
            guard activeDetailPollKey != "inactive" else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(2500))
                guard !Task.isCancelled, activeDetailPollKey != "inactive" else { return }
                scheduleExecutionDetailLoad(forceImmediate: true)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            guard newPhase == .active, canFetchRemoteDetail else { return }
            scheduleExecutionDetailLoad(forceImmediate: true)
        }
        .onChange(of: selectedPhotos) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            selectedPhotos = []
            Task { await loadAttachments(from: picked) }
        }
        .onChange(of: observer.lastSettledOptimisticID) { _, settledID in
            guard let settledID,
                  let displayed = presentation.displayedAgent,
                  timelineState.optimisticMessages.contains(where: { $0.id == settledID }) else {
                return
            }
            pendingSubmissions.removeValue(forKey: settledID)
            timelineState.markOptimisticMessageSent(
                id: settledID,
                liveAgent: displayed,
                isDisconnected: isDisconnected
            )
            observer.cacheTimelineState(
                timelineState,
                deviceID: displayed.device_id,
                sessionID: displayed.session_id
            )
        }
        .onChange(of: liveAgent, initial: true) { _, newAgent in
            let previousAgent = presentation.displayedAgent
            if let newAgent, let guardState = localClearGuard {
                let isStillStalePreClearSnapshot = Date() < guardState.expiresAt
                    && !newAgent.isConversationCleared
                    && newAgent.effectiveConversationGeneration <= guardState.preClearGeneration
                    && newAgent.resumableSessionID == guardState.preClearResumableID
                if isStillStalePreClearSnapshot {
                    return
                }
                localClearGuard = nil
            }
            let switchedConversation = newAgent.map {
                AgentThreadTimelineState.didSwitchConversation(from: previousAgent, to: $0)
            } ?? false
            presentation.reconcile(liveAgent: newAgent)
            if newAgent != nil {
                resumeResetTask?.cancel()
                resumeResetTask = nil
                isResumingArchived = false
            }
            if switchedConversation, let newAgent {
                detailLoadTask?.cancel()
                detailLoadTask = nil
                detailLoadDirty = false
                olderTurnsLoadTask?.cancel()
                olderTurnsLoadTask = nil
                loadingOlderTurns = false
                failedAutoLoadBeforeIndex = nil
                initialDetailRetryCount = 0
                hasHydratedDiskCache = true
                pendingSubmissions.removeAll()
                observer.clearCachedConversationState(
                    deviceID: newAgent.device_id,
                    sessionID: newAgent.session_id
                )
                timelineState.resetForConversationClear(
                    liveAgent: presentation.displayedAgent,
                    isDisconnected: presentation.isDisconnected
                )
                syncResponseStreamReveal(seedOnly: true)
            } else {
                timelineState.reconcile(
                    liveAgent: presentation.displayedAgent,
                    isDisconnected: presentation.isDisconnected
                )
            }
            if let displayed = presentation.displayedAgent {
                observer.cacheTimelineState(
                    timelineState,
                    deviceID: displayed.device_id,
                    sessionID: displayed.session_id
                )
                registerFollowUpHandlerIfNeeded(for: displayed)
            }
            guard newAgent == nil, presentation.isDisconnected else { return }
            composerFocused = false
            showingSkills = false
            showingCommands = false
            showingMoreActions = false
            markdownSharePayload = nil
            showingRename = false
            confirmClose = false
            activeTrigger = nil
            actionError = nil
            actionNotice = nil
        }
    }

    // MARK: - Thread Header & Empty State Helpers

    private func streamSessionIdentity(for agent: RemoteAgent? = nil) -> String? {
        guard let target = agent ?? self.agent else { return nil }
        return "\(target.device_id)::\(target.session_id)"
    }

    private func syncResponseStreamReveal(seedOnly: Bool) {
        let blocks: [MobileResponseStreamRevealController.RevealBlock] = timelineState.entries.compactMap { entry in
            guard case .assistantMessage(let text, _, _, _) = entry.kind else { return nil }
            return MobileResponseStreamRevealController.RevealBlock(id: entry.id, text: text)
        }
        responseStreamReveal.ingest(
            blocks: blocks,
            sessionIdentity: streamSessionIdentity(),
            isLiveSession: !isDisconnected,
            seedOnly: seedOnly
        )
    }

    private func transcriptCanvas(for agent: RemoteAgent) -> some View {
        let canAutoLoadEarlier = canFetchRemoteDetail && (
            (timelineState.committedDetail == nil && detailLoadTask == nil)
                || (timelineState.hasEarlierTurns
                    && timelineState.nextBeforeTurnIndex != failedAutoLoadBeforeIndex)
        )
        let showsLoadEarlierHeader = timelineState.hasEarlierTurns
            && canFetchRemoteDetail
            && !timelineState.entries.isEmpty
        let resolvedWorkingDir = timelineState.workingDirectory ?? agent.cwd

        return VirtualizedTranscriptCollectionView(
            sessionKey: "\(agent.device_id)::\(agent.session_id)::\(agent.effectiveConversationGeneration)",
            items: timelineState.entries,
            itemsRevision: timelineState.entriesRevision,
            contentFingerprint: "\(resolvedWorkingDir ?? "")::\(activeFocusedMatchEntryID ?? "")",
            scrollToBottomTrigger: scrollToBottomTrigger,
            scrollToItemID: scrollToEntryID,
            scrollToItemTrigger: scrollToEntryTrigger,
            contentPadding: EdgeInsets(top: 16, leading: 18, bottom: 12, trailing: 18),
            itemSpacing: 16,
            hasEarlierContent: canAutoLoadEarlier,
            isLoadingEarlier: loadingOlderTurns,
            cancelPrependAnchorToken: cancelPrependAnchorToken,
            showsHeader: showsLoadEarlierHeader,
            headerFingerprint: "\(loadingOlderTurns):\(timelineState.remainingEarlierTurnCount)",
            isScrollLocked: isScrollLocked,
            isActivelyStreaming: responseStreamReveal.activeBlockID != nil,
            reuseClassKey: { entry in
                switch entry.kind {
                case .userPrompt, .optimisticUserPrompt: return 0
                case .assistantMessage: return 1
                case .toolGroup: return 2
                case .changedFiles: return 3
                case .taskChecklist: return 4
                case .pendingReply, .liveActivity: return 5
                }
            },
            contextMenuPayload: { entry in
                switch entry.kind {
                case .userPrompt(let text):
                    return TranscriptContextMenuPayload(copyText: text, isMarkdown: false)
                case .optimisticUserPrompt(_, let text, _, _, _):
                    return TranscriptContextMenuPayload(copyText: text, isMarkdown: false)
                case .assistantMessage(let text, _, _, _):
                    return TranscriptContextMenuPayload(copyText: text, isMarkdown: true)
                case .toolGroup, .changedFiles, .taskChecklist, .pendingReply, .liveActivity:
                    return nil
                }
            },
            onLoadEarlier: {
                if timelineState.committedDetail == nil {
                    cancelPrependAnchorToken &+= 1
                    scheduleExecutionDetailLoad(forceImmediate: true)
                } else {
                    startLoadingOlderTurns(isManual: false)
                }
            },
            onTapBackground: {
                dismissComposerKeyboard()
            },
            header: {
                loadEarlierHeaderButton
            },
            footer: {
                EmptyView()
            },
            emptyContent: {
                emptyThreadPlaceholder(for: agent)
            },
            rowContent: { entry in
                CodexThreadEntryRow(
                    entry: entry,
                    streamReveal: responseStreamReveal,
                    enableInPlaceMenu: false,
                    workingDirectory: resolvedWorkingDir,
                    diffLookup: timelineState.sessionDiffLookup,
                    suppressedFilePaths: timelineState.changedPathKeys(forTurnID: entry.turnID),
                    onOpenFile: { path in
                        openFileOrImageLightbox(path, deviceID: agent.device_id)
                    },
                    onOpenImagePaths: { paths, index in
                        presentRemoteImageLightbox(
                            paths: paths,
                            selectedIndex: index,
                            deviceID: agent.device_id
                        )
                    },
                    onOpenOptimisticAttachments: { optimisticID in
                        presentOptimisticAttachmentsLightbox(for: optimisticID)
                    },
                    onOpenDiff: { diff, allDiffs in
                        selectedDiffPresentation = SelectedDiffPresentation(
                            diff: diff,
                            allDiffs: allDiffs
                        )
                    },
                    onRetryOptimistic: { optimisticID in
                        retryOptimisticSubmission(id: optimisticID, agent: agent)
                    },
                    onEditOptimistic: { optimisticID in
                        editOptimisticSubmission(id: optimisticID, agent: agent)
                    },
                    onDismissOptimistic: { optimisticID in
                        dismissOptimisticSubmission(id: optimisticID, agent: agent)
                    },
                    onSteerOptimistic: { optimisticID in
                        steerTerminalQueuedOptimistic(id: optimisticID, agent: agent)
                    }
                )
                .equatable()
                .padding(entry.id == activeFocusedMatchEntryID ? 6 : 0)
                .background(
                    entry.id == activeFocusedMatchEntryID
                        ? RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Theme.accent.opacity(0.08))
                        : nil
                )
                .overlay(
                    entry.id == activeFocusedMatchEntryID
                        ? RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(Theme.accent.opacity(0.45), lineWidth: 1.2)
                        : nil
                )
            },
            jumpButton: { scrollToBottom in
                Button(action: scrollToBottom) {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 34, height: 34)
                        .background(Theme.composerSurface)
                        .overlay(Circle().stroke(Theme.border, lineWidth: 1))
                        .clipShape(Circle())
                        .shadow(color: .black.opacity(0.14), radius: 8, y: 3)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 16)
                .padding(.bottom, 12)
            }
        )
    }

    private var matchedSearchEntryIDs: [String] {
        MobileSearchHighlighter.matchingEntryIDs(
            in: timelineState.entries,
            query: activeSearchQuery
        )
    }

    private var activeFocusedMatchEntryID: String? {
        let matches = matchedSearchEntryIDs
        guard !matches.isEmpty else { return nil }
        let clamped = min(max(0, activeSearchMatchIndex), matches.count - 1)
        return matches[clamped]
    }

    private func applyIncomingSearchIfNeeded() {
        guard searchActivationToken != lastAppliedSearchToken else { return }
        lastAppliedSearchToken = searchActivationToken
        let trimmed = (initialSearchQuery ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        activeSearchQuery = trimmed
        activeSearchMatchIndex = 0
        didAutoJumpForActiveSearch = false
        autoJumpToSearchMatchIfReady()
    }

    private func autoJumpToSearchMatchIfReady() {
        guard !activeSearchQuery.isEmpty, !didAutoJumpForActiveSearch else { return }
        let matches = matchedSearchEntryIDs
        guard let first = matches.first else { return }
        didAutoJumpForActiveSearch = true
        activeSearchMatchIndex = 0
        scrollToEntryID = first
        scrollToEntryTrigger &+= 1
    }

    private func stepSearchMatch(delta: Int) {
        let matches = matchedSearchEntryIDs
        guard !matches.isEmpty else { return }
        let next = (activeSearchMatchIndex + delta + matches.count) % matches.count
        activeSearchMatchIndex = next
        scrollToEntryID = matches[next]
        scrollToEntryTrigger &+= 1
        MobileHaptics.selection()
    }

    private var searchHitStepperBar: some View {
        let matches = matchedSearchEntryIDs
        let displayIndex = matches.isEmpty ? 0 : (min(max(0, activeSearchMatchIndex), matches.count - 1) + 1)
        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.accentForeground)

            Text(activeSearchQuery)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)

            Text(
                matches.isEmpty
                    ? (isLoadingDetail ? String(localized: "Loading…") : "0/0")
                    : String(format: String(localized: "Match %lld/%lld"), Int64(displayIndex), Int64(matches.count))
            )
            .font(.system(size: 12, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(matches.isEmpty ? Theme.textTertiary : Theme.accentForeground)
            .fixedSize()

            Spacer(minLength: 2)

            Button {
                stepSearchMatch(delta: -1)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(matches.count > 1 ? Theme.textPrimary : Theme.textTertiary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matches.count <= 1)
            .accessibilityLabel(Text(String(localized: "Previous Match")))

            Button {
                stepSearchMatch(delta: 1)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(matches.count > 1 ? Theme.textPrimary : Theme.textTertiary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(matches.count <= 1)
            .accessibilityLabel(Text(String(localized: "Next Match")))

            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    activeSearchQuery = ""
                    scrollToEntryID = nil
                }
                MobileHaptics.light()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(Theme.surface)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(String(localized: "Close Search")))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule().stroke(Theme.accent.opacity(0.35), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
        .accessibilityIdentifier("thread-search-hit-stepper")
    }

    private var loadEarlierHeaderButton: some View {
        Group {
            if loadingOlderTurns {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Theme.accent)
                    Text(String(localized: "Loading earlier messages…"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.accentForeground)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 6)
                .background(Theme.accent.opacity(0.12))
                .overlay(Capsule().stroke(Theme.accent.opacity(0.22), lineWidth: 0.75))
                .clipShape(Capsule())
                .accessibilityElement(children: .combine)
            } else {
                Button {
                    startLoadingOlderTurns(isManual: true)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(String(
                            format: String(localized: "Load earlier messages (%lld remaining)"),
                            Int64(timelineState.remainingEarlierTurnCount)
                        ))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.accentForeground)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 6)
                    .background(Theme.accent.opacity(0.12))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 32)
        .padding(.bottom, 12)
    }

    private func displayedThreadTitle(for agent: RemoteAgent) -> String {
        codexDisplayTitle(for: agent)
    }

    private func emptyThreadPlaceholder(for agent: RemoteAgent) -> some View {
        VStack(spacing: 12) {
            if isLoadingDetail
                || (!hasHydratedDiskCache && timelineState.committedDetail == nil)
                || (!isDisconnected && agent.status.isActive)
                || (isDisconnected && isResumingArchived)
                || (detailRequestSeq == 0 && canFetchRemoteDetail) {
                ProgressView()
                    .tint(Theme.textSecondary)
                Text(
                    isDisconnected && isResumingArchived
                        ? String(localized: "Resuming session on remote host…")
                        : (isSocketOffline && !isDisconnected
                            ? deviceChannel.stage.localizedDescription
                            : (agent.status.isActive
                                ? String(format: String(localized: "Starting %@…"), agent.display_name)
                                : String(localized: "Loading conversation…")))
                )
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                if isSocketOffline && !isDisconnected {
                    Button {
                        deviceChannel.forceReconnect()
                        scheduleExecutionDetailLoad(forceImmediate: true)
                    } label: {
                        Text("Reconnect")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Theme.accentForeground)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(Theme.surfaceRaised)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                }
            } else if detailLoadFailed {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(Theme.warning)
                Text("Unable to load conversation.")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
                Button {
                    detailLoadFailed = false
                    scheduleExecutionDetailLoad(forceImmediate: true)
                } label: {
                    Text("Retry")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Theme.accentForeground)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Theme.surfaceRaised)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            } else if isDisconnected {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(Theme.textTertiary)
                Text("No saved messages for this archived session.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                if savedSessionMode.isAutoResumeOnPrompt {
                    Text("Send a message below to resume automatically.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.textTertiary)
                        .multilineTextAlignment(.center)
                }
            } else {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(Theme.textTertiary)
                Text(String(format: String(localized: "Send a message to continue with %@."), agent.display_name))
                    .font(.system(size: 13.5))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 96)
        .padding(.horizontal, 24)
    }

    // MARK: - Minimal Codex Top Header

    private var topHeaderBar: some View {
        HStack(spacing: 10) {
            Button(action: onOpenDrawer) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 34, height: 34)
                    if inboxBadgeCount > 0 {
                        Circle()
                            .fill(Theme.attention)
                            .frame(width: 8, height: 8)
                            .offset(x: -3, y: 4)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Open sidebar"))

            if let agent {
                VStack(alignment: .leading, spacing: 1) {
                    Button {
                        guard !isDisconnected else { return }
                        renameDraft = agent.title
                        showingRename = true
                    } label: {
                        Text(verbatim: displayedThreadTitle(for: agent))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 5) {
                        if deviceChannel.isEncrypted(for: agent.device_id) {
                            MobileE2EEBadge(
                                mode: MobileE2EEConnectionMode(deviceTransport: deviceChannel.transport),
                                fingerprint: deviceChannel.hostKeyFingerprint
                                    ?? store.devices.first(where: { $0.id == agent.device_id })?.e2ee_key_fingerprint,
                                style: .compact
                            )
                        }
                        Button {
                            if shouldShowSocketOfflineBanner {
                                deviceChannel.forceReconnect()
                                MobileHaptics.light()
                                return
                            }
                            guard !isDisconnected else { return }
                            renameDraft = agent.title
                            showingRename = true
                        } label: {
                            HStack(spacing: 5) {
                                if !agent.workspaceName.isEmpty {
                                    Text(agent.workspaceName)
                                        .lineLimit(1)
                                    Text("·")
                                }
                                Text(agent.display_name)
                                if isDisconnected {
                                    Text("·")
                                    if isResumingArchived {
                                        Text("Resuming…")
                                            .foregroundStyle(Theme.accent)
                                    } else if shouldShowSocketOfflineBanner {
                                        Text(deviceChannel.state == .connecting
                                             ? deviceChannel.stage.localizedDescription
                                             : String(localized: "Reconnecting…"))
                                            .foregroundStyle(Theme.warning)
                                    } else if !isHostOnlineForDisplayedAgent {
                                        Text("Offline")
                                            .foregroundStyle(Theme.warning)
                                    } else {
                                        Text("Saved")
                                            .foregroundStyle(Theme.textSecondary)
                                    }
                                } else if shouldShowSocketOfflineBanner {
                                    Text("·")
                                    Text(deviceChannel.state == .connecting
                                         ? deviceChannel.stage.localizedDescription
                                         : String(localized: "Reconnecting…"))
                                        .foregroundStyle(Theme.warning)
                                } else if isLoadingDetail {
                                    Text("·")
                                    Text("Syncing…")
                                        .foregroundStyle(Theme.textSecondary)
                                } else if agent.status.isActive {
                                    Text("·")
                                    Text(codexStatusText(agent.status))
                                        .foregroundStyle(codexStatusColor(agent.status))
                                }
                            }
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.textTertiary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer()
            }

            if let agent, isDisconnected, isHostOnlineForDisplayedAgent {
                if agent.supportsRemoteResume {
                    Button {
                        Task { await resumeArchivedAgent(agent) }
                    } label: {
                        Group {
                            if isResumingArchived {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(.white)
                            } else {
                                Label("Resume", systemImage: "play.fill")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Theme.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isResumingArchived)
                    .accessibilityLabel(Text("Resume Session"))
                } else {
                    Button {
                        onOpenHistoryResume(agent.device_id, agent.cwd)
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Resume History"))
                }
            }

            if let agent, !isEffectivelyOffline {
                if let terminalID = agent.terminal_id {
                    Button {
                        onOpenTerminal(agent.device_id, terminalID)
                    } label: {
                        Image(systemName: "terminal")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Terminal"))
                }

                Button {
                    MobileHaptics.light()
                    showingMoreActions = true
                } label: {
                    if closing {
                        ProgressView().controlSize(.small)
                            .frame(width: 32, height: 32)
                    } else {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: 32, height: 32)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("More Agent actions"))
            }

            Button(action: onNewThread) {
                Image(systemName: "square.and.pencil")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("New Thread"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.bg)
    }

    // MARK: - Bottom Dock (Inline Prompts + Offline Queue + Floating Codex Composer)

    private func bottomDock(_ agent: RemoteAgent) -> some View {
        let queued = offlineQueue.items(
            targetKind: .agent,
            deviceID: agent.device_id,
            sessionID: agent.session_id
        )

        return VStack(alignment: .leading, spacing: 8) {
            switch savedSessionMode {
            case .autoResumeOnPrompt(let resuming):
                HStack(spacing: 7) {
                    if resuming {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(Theme.accent)
                        Text("Resuming session on remote host…")
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    } else {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(Theme.accent)
                        Text("Saved session · Send a message to resume automatically")
                            .lineLimit(2)
                        Spacer(minLength: 6)
                        Button {
                            Task { await resumeArchivedAgent(agent) }
                        } label: {
                            Text("Resume")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Theme.accent)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(resuming ? Theme.textPrimary : Theme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(resuming ? Theme.accent.opacity(0.10) : Theme.surfaceRaised)
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(Theme.accent.opacity(resuming ? 0.28 : 0.22), lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            case .readOnlyUnsupported:
                HStack(spacing: 7) {
                    Image(systemName: "clock.arrow.circlepath")
                        .foregroundStyle(Theme.textSecondary)
                    Text("Saved session — cannot resume directly")
                        .lineLimit(2)
                    Spacer(minLength: 6)
                    if isHostOnlineForDisplayedAgent {
                        Button {
                            onOpenHistoryResume(agent.device_id, agent.cwd)
                        } label: {
                            Text("Browse History")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Theme.accentForeground)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(Theme.surface)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Theme.surfaceRaised)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            case .offlineHost, .live:
                // Connection / offline status is shown in the top thread header;
                // keep the composer dock free of duplicate connection banners.
                EmptyView()
            }

            if let actionError {
                ErrorBannerView(message: actionError, onDismiss: { self.actionError = nil })
            } else if let actionNotice {
                Label(actionNotice, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.success)
                    .padding(.horizontal, 4)
            }

            if !activePromptsForAgent.isEmpty {
                ForEach(activePromptsForAgent) { prompt in
                    CodexInlinePromptCard(
                        prompt: prompt,
                        busy: resolvingPromptIDs.contains(prompt.id)
                    ) { decision, answer in
                        Task { await resolvePrompt(prompt, decision: decision, answer: answer) }
                    }
                }
            } else if let pendingQuestion = timelineState.committedDetail?.pending_question,
                      !pendingQuestion.items.isEmpty,
                      submittedPendingQuestionID != pendingQuestion.tool_id,
                      !isEffectivelyOffline,
                      liveAgent?.id == agent.id {
                CodexPendingQuestionCard(
                    pendingQuestion: pendingQuestion,
                    busy: submittingPendingQuestionID == pendingQuestion.tool_id,
                    errorMessage: pendingQuestionErrorToolID == pendingQuestion.tool_id ? pendingQuestionError : nil,
                    onOpenTerminal: agent.terminal_id.map { tid in
                        {
                            pendingQuestionError = nil
                            pendingQuestionErrorToolID = nil
                            onOpenTerminal(agent.device_id, tid)
                        }
                    }
                ) { answers in
                    Task { await submitPendingQuestion(pendingQuestion, answers: answers, for: agent) }
                }
            }

            if !queued.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(queued) { item in
                        HStack(spacing: 8) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.warning)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.text)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                                Text(item.lastError ?? String(localized: "Queued · sends automatically on reconnect"))
                                    .font(.system(size: 10))
                                    .foregroundStyle(item.lastError != nil ? Theme.danger : Theme.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            if item.lastError != nil && !isEffectivelyOffline {
                                Button(String(localized: "Retry")) {
                                    observer.retryOfflineMessage(id: item.id)
                                }
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                                .buttonStyle(.plain)
                            }
                            Button {
                                offlineQueue.remove(id: item.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("Remove queued message"))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.surface)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.warning.opacity(0.35)))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }

            let hostQueued = agent.hostQueuedItems
            if !hostQueued.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(
                            systemName: agent.canDismissHostOverlay
                                ? "exclamationmark.triangle.fill"
                                : "clock.arrow.circlepath"
                        )
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(agent.canDismissHostOverlay ? Theme.warning : Theme.accent)
                        Text(hostQueueStatusTitle(for: agent))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        if agent.canDismissHostOverlay && !isEffectivelyOffline {
                            Button {
                                Task {
                                    do {
                                        try await observer.dismissOverlayAndFlush(for: agent)
                                        MobileHaptics.light()
                                        showNotice(String(localized: "Dismissing terminal overlay and sending…"))
                                    } catch {
                                        actionNotice = nil
                                        actionError = error.localizedDescription
                                        MobileHaptics.error()
                                    }
                                }
                            } label: {
                                Text(String(localized: "Close Overlay & Send"))
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Theme.accent)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(Theme.accent.opacity(0.14), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 4)

                    ForEach(hostQueued) { item in
                        HStack(spacing: 8) {
                            if item.mode == "steer" {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Theme.accent)
                            }
                            Text(item.preview)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if !isEffectivelyOffline {
                                Button {
                                    Task {
                                        do {
                                            try await observer.cancelHostQueuedItem(item.id, for: agent)
                                            MobileHaptics.light()
                                        } catch {
                                            actionNotice = nil
                                            actionError = error.localizedDescription
                                            MobileHaptics.error()
                                        }
                                    }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(Theme.textTertiary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text("Remove queued message"))
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10).stroke(
                                agent.canDismissHostOverlay
                                    ? Theme.warning.opacity(0.45)
                                    : Theme.accent.opacity(0.28)
                            )
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }

            let liveQueued = followUpStore.queuedItems(
                deviceID: agent.device_id,
                sessionID: agent.session_id
            )
            if !liveQueued.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                        Text(String(
                            format: String(localized: "Queued (%lld) · sends automatically when idle"),
                            Int64(liveQueued.count)
                        ))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        Spacer()
                    }
                    .padding(.horizontal, 4)

                    ForEach(liveQueued) { item in
                        HStack(spacing: 8) {
                            Text(item.previewLine)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            if !item.attachments.isEmpty {
                                Text("+\(item.attachments.count)")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Theme.accent)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Theme.accent.opacity(0.14), in: Capsule())
                            }
                            Spacer(minLength: 4)
                            if !isEffectivelyOffline && agent.supportsNativeSteerEffective {
                                Button {
                                    steerQueuedFollowUp(item, agent: agent)
                                } label: {
                                    Image(systemName: "bolt.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Theme.accent)
                                        .frame(width: 26, height: 26)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Text("Steer now"))
                            }
                            Button {
                                editQueuedFollowUp(item, agent: agent)
                            } label: {
                                Image(systemName: "pencil")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Theme.textSecondary)
                                    .frame(width: 26, height: 26)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("Edit queued message"))
                            Button {
                                _ = followUpStore.remove(
                                    id: item.id,
                                    deviceID: agent.device_id,
                                    sessionID: agent.session_id
                                )
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("Remove queued message"))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.surface)
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.accent.opacity(0.28)))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
            }

            let caps = composerCapabilities(for: agent)
            let history = followUpStore.history(
                deviceID: agent.device_id,
                sessionID: agent.session_id
            )
            let completionSourceSig = "\(agent.id)|\(mentionableBots.count)|\(workspaceFiles.count)|\(availableSkills.count)"
            let hasBlockingUploads = attachmentCoordinator.hasInFlightUploads || attachmentCoordinator.hasFailedUploads
            let hasAttachments = !attachmentCoordinator.attachments.isEmpty

            let isComposerRunning: Bool = switch savedSessionMode {
            case .live:
                agent.status.isActive
            case .autoResumeOnPrompt(let resuming):
                resuming
            case .offlineHost, .readOnlyUnsupported:
                false
            }
            let composerPlaceholder: String = switch savedSessionMode {
            case .live:
                agent.status.isActive
                    ? String(localized: "Queue a follow-up…")
                    : String(localized: "Ask a follow-up…")
            case .autoResumeOnPrompt(let resuming):
                resuming
                    ? String(localized: "Resuming session… Queue next message…")
                    : String(localized: "Send a message to resume this session…")
            case .offlineHost:
                String(localized: "Host offline — reconnect to resume…")
            case .readOnlyUnsupported:
                String(localized: "Saved session (read-only)")
            }

            CodexThreadComposerHost(
                draftController: draftController,
                savedSessionMode: savedSessionMode,
                isSocketOffline: isSocketOffline,
                hasBlockingUploads: hasBlockingUploads,
                hasAttachments: hasAttachments,
                placeholder: composerPlaceholder,
                isEffectivelyOffline: isComposerOfflineMode,
                isAgentRunning: isComposerRunning,
                isStopping: interrupting,
                isLoadingAttachment: attachmentCoordinator.isPreparing,
                selectedSkill: selectedSkill,
                attachments: attachmentCoordinator.attachments,
                transferSummary: attachmentCoordinator.transferSummary,
                completionSourceSignature: completionSourceSig,
                resolveCompletions: { trigger in
                    inlineCompletions(for: agent, trigger: trigger)
                },
                supportsBotMentions: !mentionableBots.isEmpty,
                recentPrompts: history,
                isDictationListening: dictation.isListening,
                sendAccessibilityLabel: savedSessionMode == .autoResumeOnPrompt(isResuming: false)
                    ? "Send and resume session"
                    : nil,
                onDraftChanged: { value in
                    observer.setDraft(value, for: agent)
                },
                onTextOrCaretChanged: { text, caret in
                    updateInlineTrigger(text: text, caret: caret)
                },
                onRemoveSkill: { selectedSkill = nil },
                onOpenSkills: { showingSkills = true },
                onOpenSlashCommands: { showingCommands = true },
                onOpenQuickCommands: { showingQuickCommands = true },
                onOpenPhotoPicker: { showingPhotoPicker = true },
                onOpenFilePicker: { showingFileImporter = true },
                onOpenCamera: { showingCameraPicker = true },
                onPasteImage: { image in
                    Task { await attachUIImage(image) }
                },
                onInsertTrigger: { token in
                    insertInlineTrigger(token, for: agent)
                },
                onSelectRecentPrompt: { prompt in
                    updateDraft(prompt, for: agent)
                    let end = (prompt as NSString).length
                    caretUTF16 = end
                    requestedCaretUTF16 = end
                    composerFocused = true
                },
                onSelectCompletion: { item in
                    acceptInlineCompletion(item, for: agent)
                },
                onDismissCompletion: {
                    draftController.clearTrigger()
                },
                onPreviewAttachment: { target in
                    if target.isImage && target.previewImage != nil {
                        presentComposerImageLightbox(selected: target)
                    } else if let remotePath = target.attachment.uploadedRemotePath {
                        previewFileTarget = RemoteFilePreviewSheetTarget(deviceID: agent.device_id, filePath: remotePath)
                    }
                },
                onAnnotateAttachment: { target in
                    if target.isImage && target.previewImage != nil {
                        annotatingAttachment = target
                    }
                },
                onRetryAttachment: { id in
                    attachmentCoordinator.retryUpload(
                        id: id,
                        api: store.api,
                        deviceID: agent.device_id,
                        transportMode: store.mode
                    )
                },
                onRetryFailedAttachments: {
                    attachmentCoordinator.retryAllFailed(
                        api: store.api,
                        deviceID: agent.device_id,
                        transportMode: store.mode
                    )
                },
                onCancelUploads: {
                    attachmentCoordinator.cancelActiveUploads()
                },
                onRemoveAttachment: { id in
                    attachmentCoordinator.remove(id: id)
                },
                onHistoryUp: {
                    handleMobileHistoryUp(agent: agent)
                },
                onHistoryDown: {
                    handleMobileHistoryDown(agent: agent)
                },
                onToggleDictation: {
                    registerThreadDictationHandler(for: agent)
                    composerFocused = true
                    dictation.toggle()
                },
                onSend: {
                    submitComposer(agent, forceSteerImmediate: false)
                },
                onSteerNow: (isDisconnected || !agent.supportsNativeSteerEffective) ? nil : {
                    submitComposer(agent, forceSteerImmediate: true)
                },
                onStop: isDisconnected ? nil : {
                    Task { await interrupt(agent) }
                },
                leadingChips: {
                    if !isEffectivelyOffline && caps.supportsModelSwitch {
                        Button {
                            showingLiveModelPicker = true
                        } label: {
                            CodexComposerChipLabel(
                                icon: "sparkles",
                                text: activeModelLabel(for: agent),
                                showChevron: true
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    let effortOptions = liveEffortOptions(for: agent)
                    let currentEffort = activeEffort(for: agent)
                    if !isEffectivelyOffline && !effortOptions.isEmpty {
                        Menu {
                            ForEach(effortOptions) { effort in
                                Button {
                                    Task { await switchLiveEffort(agent, effort: effort) }
                                } label: {
                                    if currentEffort == effort {
                                        Label(effort.localizedTitle, systemImage: "checkmark")
                                    } else {
                                        Text(effort.localizedTitle)
                                    }
                                }
                            }
                        } label: {
                            CodexComposerChipLabel(
                                icon: "bolt",
                                text: currentEffort?.localizedTitle ?? String(localized: "Thinking Depth"),
                                showChevron: true,
                                tint: currentEffort != nil ? Theme.accent : nil
                            )
                        }
                    }

                    if !isEffectivelyOffline && !caps.modes.isEmpty {
                        let currentMode = activePermissionMode(for: agent)
                        let supportsShiftTabCycle = ["claude", "claude-code", "agy", "antigravity", "google-antigravity", "antigravity-cli", "googleantigravity"]
                            .contains(agent.source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                        Menu {
                            ForEach(caps.modes) { mode in
                                Button {
                                    Task { await switchLiveMode(agent, mode: mode) }
                                } label: {
                                    if currentMode == mode {
                                        Label(mode.localizedTitle, systemImage: "checkmark")
                                    } else {
                                        Label(mode.localizedTitle, systemImage: mode.iconName)
                                    }
                                }
                            }
                            if supportsShiftTabCycle {
                                Divider()
                                Button {
                                    Task { await cycleLiveMode(agent) }
                                } label: {
                                    Label(
                                        String(localized: "Cycle Mode (Shift+Tab)"),
                                        systemImage: "arrow.triangle.2.circlepath"
                                    )
                                }
                            }
                        } label: {
                            CodexComposerChipLabel(
                                icon: currentMode.iconName,
                                text: currentMode.localizedTitle,
                                showChevron: true,
                                tint: currentMode.isWarning
                                    ? Theme.warning
                                    : (currentMode == .plan ? Theme.accent : nil)
                            )
                        }
                    }
                }
            )
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 10)
        .background(Theme.bg)
    }

    // MARK: - Detail Loading & Monotonic Reconciliation

    /// Drives a lightweight, view-scoped conditional refresh loop (`known_content_signature`)
    /// ONLY while the viewed live thread is actively generating or awaiting optimistic
    /// reconciliation in the foreground, so hook-sparse CLIs (e.g. Antigravity `update_steps`
    /// and multi-tool turns) stream tool groups and checklist progress onto iOS without
    /// waiting for the turn to complete, and stops automatically on idle/background/disappear.
    private var activeDetailPollKey: String {
        guard scenePhase == .active,
              let agent,
              canFetchRemoteDetail,
              !isDisconnected,
              agent.status.isActive || !timelineState.optimisticMessages.isEmpty else {
            return "inactive"
        }
        return "\(agent.device_id)::\(agent.session_id)"
    }

    /// O(1) edge+length signature avoiding full multi-KB FNV-1a scans of
    /// `last_user_prompt` / `last_assistant_message` on every SwiftUI `body` pass.
    private static func fastEdgeSignature(_ text: String) -> String {
        let utf8 = text.utf8
        let count = utf8.count
        var h: UInt64 = 0xcbf2_9ce4_8422_2325 ^ UInt64(count)
        let prime: UInt64 = 0x0000_0100_0000_01b3
        let head = utf8.prefix(128)
        for b in head { h ^= UInt64(b); h &*= prime }
        if count > 128 {
            let tail = utf8.suffix(128)
            for b in tail { h ^= UInt64(b); h &*= prime }
        }
        return "\(count):\(String(h, radix: 16))"
    }

    private var detailRefreshKey: String {
        guard let agent, canFetchRemoteDetail else { return "disconnected" }
        if isDisconnected {
            return [
                "archived-online",
                agent.device_id,
                agent.session_id,
                agent.last_activity,
                agent.transcript_path ?? "",
            ].joined(separator: "|")
        }
        let promptHash = agent.last_user_prompt.map(Self.fastEdgeSignature) ?? ""
        let replyHash = agent.last_assistant_message.map(Self.fastEdgeSignature) ?? ""
        return [
            agent.device_id,
            agent.session_id,
            agent.status.rawValue,
            agent.last_activity,
            String(agent.conversationMessages.count),
            agent.current_tool ?? "",
            agent.hook_session_id ?? "",
            agent.provider_session_id ?? "",
            agent.transcript_path ?? "",
            String(agent.effectiveConversationGeneration),
            agent.isConversationCleared ? "1" : "0",
            promptHash,
            replyHash,
            String(postSendRefreshToken),
        ].joined(separator: "|")
    }

    /// Single-flight coalescing scheduler for `agents.detail`: never cancels an
    /// in-flight fetch for the same session when high-frequency live activity
    /// ticks arrive (preventing starvation on multi-MB transcripts), instead
    /// queuing one follow-up pass once the active request lands.
    private func scheduleExecutionDetailLoad(forceImmediate: Bool) {
        guard let agent, canFetchRemoteDetail else {
            detailLoadTask?.cancel()
            detailLoadTask = nil
            detailLoadDirty = false
            return
        }
        let sessionKey = "\(agent.device_id)::\(agent.session_id)"
        if detailLoadSessionKey != sessionKey {
            detailLoadTask?.cancel()
            detailLoadTask = nil
            detailLoadSessionKey = sessionKey
            detailLoadDirty = false
            initialDetailRetryCount = 0
            failedAutoLoadBeforeIndex = nil
        }
        if detailLoadTask != nil {
            detailLoadDirty = true
            return
        }
        detailLoadTask = Task {
            var immediate = forceImmediate
            defer {
                detailLoadTask = nil
            }
            while !Task.isCancelled {
                detailLoadDirty = false
                if !immediate, timelineState.committedDetail != nil {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled else { return }
                }
                immediate = false

                let succeeded = await loadExecutionDetail()
                guard !Task.isCancelled else { return }

                if succeeded {
                    initialDetailRetryCount = 0
                } else if timelineState.committedDetail == nil, initialDetailRetryCount < 3 {
                    initialDetailRetryCount += 1
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled else { return }
                    detailLoadDirty = true
                }

                if !detailLoadDirty {
                    break
                }
            }
        }
    }

    private func hydrateDetailFromDiskCacheIfNeeded() async {
        guard let agent else { return }
        defer { hasHydratedDiskCache = true }
        guard timelineState.committedDetail == nil else { return }
        guard let cached = await observer.loadCachedExecutionDetail(
            deviceID: agent.device_id,
            sessionID: agent.session_id
        ) else { return }
        guard !Task.isCancelled else { return }
        timelineState.reconcile(
            liveAgent: presentation.displayedAgent,
            incomingDetail: cached.detail,
            isDisconnected: isDisconnected
        )
        syncResponseStreamReveal(seedOnly: true)
        observer.cacheTimelineState(
            timelineState,
            deviceID: agent.device_id,
            sessionID: agent.session_id,
            lastActivity: cached.lastActivity
        )
    }

    @discardableResult
    private func loadExecutionDetail(forceFetch: Bool = false) async -> Bool {
        guard let api = store.api, let agent, canFetchRemoteDetail else { return false }
        let isFreshlyCleared = agent.isConversationCleared
            && agent.resumableSessionID == nil
            && (agent.transcript_path?.isEmpty != false)
        if isFreshlyCleared {
            hasHydratedDiskCache = true
            detailLoadFailed = false
            return true
        }
        if timelineState.committedDetail == nil && !hasHydratedDiskCache {
            await hydrateDetailFromDiskCacheIfNeeded()
        }
        // Skip redundant network fetch for idle/archived sessions whose cached detail already matches `last_activity`.
        if !forceFetch,
           (agent.status == .idle || isDisconnected),
           let cachedDetail = timelineState.committedDetail,
           !cachedDetail.turns.isEmpty,
           observer.cachedExecutionDetailLastActivity(deviceID: agent.device_id, sessionID: agent.session_id) == agent.last_activity {
            detailLoadFailed = false
            return true
        }
        detailRequestSeq &+= 1
        let seq = detailRequestSeq
        isLoadingDetail = true
        defer { isLoadingDetail = false }
        observer.pausePrefetchForForegroundLoad()
        let requestedTurns = timelineState.committedDetail == nil ? 5 : 8
        do {
            let result = try await api.agentDetailResult(
                deviceID: agent.device_id,
                sessionID: agent.session_id,
                terminalID: agent.terminal_id,
                source: agent.source,
                cwd: agent.cwd,
                transcriptPath: agent.transcript_path,
                maxTurns: requestedTurns,
                knownContentSignature: timelineState.committedDetail?.content_signature
            )
            guard !Task.isCancelled else { return false }
            switch result {
            case .unchanged(_, _, let rev, _):
                detailLoadFailed = false
                observer.markExecutionDetailValidated(
                    deviceID: agent.device_id,
                    sessionID: agent.session_id,
                    lastActivity: agent.last_activity,
                    snapshotRevision: rev
                )
                return true
            case .detail(let loaded):
                detailLoadFailed = false
                let prewarmDir = loaded.working_directory ?? agent.cwd
                let tailMarkdown = loaded.turns.suffix(2).flatMap(\.responses)
                let earlierMarkdown = loaded.turns.dropLast(2).flatMap(\.responses)
                if !tailMarkdown.isEmpty {
                    await Task.detached(priority: .userInitiated) {
                        MarkdownRenderCache.shared.prewarm(
                            markdownTexts: tailMarkdown,
                            workingDirectory: prewarmDir,
                            fontSize: 15
                        )
                    }.value
                }
                guard !Task.isCancelled else { return false }
                timelineState.reconcile(
                    liveAgent: presentation.displayedAgent,
                    incomingDetail: loaded,
                    requestSeq: seq,
                    isDisconnected: isDisconnected
                )
                if !earlierMarkdown.isEmpty {
                    Task.detached(priority: .utility) {
                        MarkdownRenderCache.shared.prewarm(
                            markdownTexts: earlierMarkdown,
                            workingDirectory: prewarmDir,
                            fontSize: 15
                        )
                    }
                }
                if let committed = timelineState.committedDetail {
                    observer.cacheExecutionDetail(
                        committed,
                        deviceID: agent.device_id,
                        sessionID: agent.session_id,
                        lastActivity: agent.last_activity
                    )
                }
                observer.cacheTimelineState(
                    timelineState,
                    deviceID: agent.device_id,
                    sessionID: agent.session_id,
                    lastActivity: agent.last_activity
                )
                return true
            }
        } catch is CancellationError {
            return false
        } catch {
            // Keep existing reconciled timeline entries intact on transient network errors.
            if timelineState.committedDetail == nil {
                detailLoadFailed = true
            }
            return false
        }
    }

    private func startLoadingOlderTurns(isManual: Bool) {
        guard !loadingOlderTurns, olderTurnsLoadTask == nil else { return }
        olderTurnsLoadTask = Task {
            await loadOlderTurns(isManual: isManual)
        }
    }

    private func loadOlderTurns(isManual: Bool = true) async {
        defer { olderTurnsLoadTask = nil }
        guard !loadingOlderTurns,
              let api = store.api,
              let agent,
              canFetchRemoteDetail,
              let beforeIndex = timelineState.nextBeforeTurnIndex,
              beforeIndex > 0 else {
            cancelPrependAnchorToken &+= 1
            return
        }
        if isManual {
            failedAutoLoadBeforeIndex = nil
        } else if failedAutoLoadBeforeIndex == beforeIndex {
            cancelPrependAnchorToken &+= 1
            return
        }
        let targetDeviceID = agent.device_id
        let targetSessionID = agent.session_id
        let loadingStartedAt = ContinuousClock.now
        loadingOlderTurns = true
        defer { loadingOlderTurns = false }
        observer.pausePrefetchForForegroundLoad()
        let beforeTurnCount = timelineState.committedDetail?.turns.count ?? 0
        do {
            let older = try await api.agentDetail(
                deviceID: targetDeviceID,
                sessionID: targetSessionID,
                terminalID: agent.terminal_id,
                source: agent.source,
                cwd: agent.cwd,
                transcriptPath: agent.transcript_path,
                maxTurns: 15,
                beforeTurnIndex: beforeIndex
            )
            guard !Task.isCancelled else {
                cancelPrependAnchorToken &+= 1
                return
            }
            let markdownToPrewarm = older.turns.flatMap(\.responses)
            let prewarmDir = older.working_directory ?? timelineState.workingDirectory ?? agent.cwd
            await Task.detached(priority: .userInitiated) {
                MarkdownRenderCache.shared.prewarm(
                    markdownTexts: markdownToPrewarm,
                    workingDirectory: prewarmDir,
                    fontSize: 15
                )
            }.value
            guard !Task.isCancelled else {
                cancelPrependAnchorToken &+= 1
                return
            }
            // Keep the top loading spinner visible for at least 1 second before
            // prepending earlier turns so fast P2P loads feel smooth and deliberate.
            let remainingDelay = VirtualizedTranscriptDiff.remainingLoadEarlierDelay(
                elapsed: ContinuousClock.now - loadingStartedAt
            )
            if remainingDelay > .zero {
                try await Task.sleep(for: remainingDelay)
            }
            guard !Task.isCancelled,
                  self.agent?.device_id == targetDeviceID,
                  self.agent?.session_id == targetSessionID,
                  canFetchRemoteDetail else {
                cancelPrependAnchorToken &+= 1
                return
            }
            timelineState.prependOlderDetail(
                older,
                liveAgent: presentation.displayedAgent,
                isDisconnected: isDisconnected
            )
            syncResponseStreamReveal(seedOnly: true)
            let afterTurnCount = timelineState.committedDetail?.turns.count ?? 0
            if afterTurnCount <= beforeTurnCount {
                cancelPrependAnchorToken &+= 1
            } else {
                failedAutoLoadBeforeIndex = nil
            }
            if let committed = timelineState.committedDetail {
                observer.cacheExecutionDetail(committed, deviceID: targetDeviceID, sessionID: targetSessionID)
            }
            observer.cacheTimelineState(timelineState, deviceID: targetDeviceID, sessionID: targetSessionID)
        } catch is CancellationError {
            cancelPrependAnchorToken &+= 1
            return
        } catch {
            failedAutoLoadBeforeIndex = beforeIndex
            cancelPrependAnchorToken &+= 1
            if isManual {
                actionError = error.localizedDescription
            }
        }
    }

    // MARK: - Actions

    private func resolvePrompt(_ prompt: RemoteAgentPrompt, decision: String, answer: String?) async {
        guard !resolvingPromptIDs.contains(prompt.id) else { return }
        resolvingPromptIDs.insert(prompt.id)
        do {
            try await observer.resolve(prompt, decision: decision, answer: answer)
            actionError = nil
            MobileHaptics.success()
            try? await Task.sleep(for: .milliseconds(600))
            resolvingPromptIDs.remove(prompt.id)
        } catch {
            resolvingPromptIDs.remove(prompt.id)
            actionError = error.localizedDescription
            MobileHaptics.error()
        }
    }

    private func submitPendingQuestion(
        _ pendingQuestion: RemoteAgentPendingQuestion,
        answers: [RemoteTerminalQuestionAnswerPayload],
        for agent: RemoteAgent
    ) async {
        guard submittingPendingQuestionID == nil else { return }
        submittingPendingQuestionID = pendingQuestion.tool_id
        pendingQuestionError = nil
        pendingQuestionErrorToolID = nil
        do {
            try await observer.answerTerminalQuestion(answers, for: agent)
            actionError = nil
            submittedPendingQuestionID = pendingQuestion.tool_id
            MobileHaptics.success()
            showNotice(String(localized: "Question answers sent to terminal."))
            // Bounded recovery watchdog: if the exact same pending question is
            // still unresolved after 6s (e.g. terminal stalled on an unexpected
            // confirmation screen), resurface the card with an Open Terminal hint.
            let submittedToolID = pendingQuestion.tool_id
            pendingQuestionRecoveryTask?.cancel()
            pendingQuestionRecoveryTask = Task {
                try? await Task.sleep(for: .seconds(6.0))
                guard !Task.isCancelled else { return }
                if submittedPendingQuestionID == submittedToolID,
                   timelineState.committedDetail?.pending_question?.tool_id == submittedToolID {
                    submittedPendingQuestionID = nil
                    pendingQuestionError = String(localized: "Still waiting for confirmation in Terminal. Open Terminal to check or submit again.")
                    pendingQuestionErrorToolID = submittedToolID
                }
            }
            try? await Task.sleep(for: .milliseconds(800))
            submittingPendingQuestionID = nil
        } catch {
            pendingQuestionRecoveryTask?.cancel()
            pendingQuestionRecoveryTask = nil
            submittingPendingQuestionID = nil
            pendingQuestionError = error.localizedDescription
            pendingQuestionErrorToolID = pendingQuestion.tool_id
            MobileHaptics.error()
        }
    }

    private func updateDraft(_ value: String, for agent: RemoteAgent) {
        draftText = value
        observer.setDraft(value, for: agent)
    }

    private func showNotice(_ message: String) {
        actionError = nil
        actionNotice = message
        noticeDismissTask?.cancel()
        noticeDismissTask = Task {
            try? await Task.sleep(for: .seconds(3.0))
            guard !Task.isCancelled else { return }
            actionNotice = nil
        }
    }

    private func insertSlashCommand(_ command: AgentSlashCommandOption) {
        guard let agent else { return }
        updateDraft(
            AgentSlashCommandPrompt.inserting(commandName: command.name, into: draftText),
            for: agent
        )
        selectedSkill = nil
        showingCommands = false
    }

    private func draftBinding(_ agent: RemoteAgent) -> Binding<String> {
        Binding(
            get: { draftText },
            set: { updateDraft($0, for: agent) }
        )
    }

    private func canSend(_ agent: RemoteAgent) -> Bool {
        guard !attachmentCoordinator.hasInFlightUploads,
              !attachmentCoordinator.hasFailedUploads else {
            return false
        }
        let hasText = !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return savedSessionMode.canSend(
            hasText: hasText,
            hasAttachments: !attachmentCoordinator.attachments.isEmpty,
            isSocketOffline: isSocketOffline
        )
    }

    private func isTransportOfflineError(_ error: Error) -> Bool {
        if error is URLError { return true }
        if let apiError = error as? RemoteAPIError {
            return ["network", "device_offline", "host_offline", "timeout"].contains(apiError.code)
                || apiError.status == 0
                || (502...504).contains(apiError.status)
        }
        return false
    }

    private func updateInlineTrigger(text: String, caret: Int) {
        guard let agent else {
            draftController.clearTrigger()
            return
        }
        let caps = composerCapabilities(for: agent)
        let (_, detected) = draftController.syncTriggerIfNeeded(
            text: text,
            caret: caret,
            skillPrefix: caps.skillPrefix
        )
        if case .fileMention = detected {
            ensureBotProfilesLoaded(for: agent)
            ensureWorkspaceFilesLoaded(for: agent)
        }
    }

    private func syncMentionableBots(deviceID: String? = nil) {
        guard let targetDeviceID = deviceID ?? agent?.device_id,
              store.bots.selectedDeviceID == targetDeviceID,
              store.bots.availability != .unsupported else {
            if !mentionableBots.isEmpty {
                mentionableBots = []
            }
            return
        }
        let next = CodexMobileBotMention.fromProfiles(store.bots.botProfiles)
        if mentionableBots != next {
            mentionableBots = next
        }
    }

    private func ensureBotProfilesLoaded(for agent: RemoteAgent) {
        syncMentionableBots(deviceID: agent.device_id)
        guard !isComposerOfflineMode,
              store.bots.selectedDeviceID == agent.device_id,
              store.bots.availability != .unsupported else { return }
        if botProfilesRefreshTask != nil { return }
        if let last = lastBotProfilesRefreshAt,
           Date().timeIntervalSince(last) < 30,
           !mentionableBots.isEmpty {
            return
        }
        lastBotProfilesRefreshAt = Date()
        botProfilesRefreshTask = Task {
            defer { botProfilesRefreshTask = nil }
            await store.bots.refreshBotProfiles()
            guard !Task.isCancelled else { return }
            syncMentionableBots(deviceID: agent.device_id)
        }
    }

    private func ensureWorkspaceFilesLoaded(for agent: RemoteAgent) {
        guard !isComposerOfflineMode,
              let api = store.api,
              let cwd = timelineState.workingDirectory ?? agent.cwd,
              !cwd.isEmpty else { return }
        let key = "\(agent.device_id)::\(cwd)"
        if workspaceFilesLoadedKey == key, !workspaceFiles.isEmpty { return }
        workspaceFilesTask?.cancel()
        workspaceFilesTask = Task {
            let files = await CodexMobileWorkspaceFileCache.shared.fetchFiles(
                api: api,
                deviceID: agent.device_id,
                cwd: cwd
            )
            guard !Task.isCancelled else { return }
            workspaceFiles = files
            workspaceFilesLoadedKey = key
        }
    }

    private func insertInlineTrigger(_ token: String, for agent: RemoteAgent) {
        let next: String
        if draftText.isEmpty {
            next = token
        } else if draftText.hasSuffix(" ") || draftText.hasSuffix("\n") {
            next = draftText + token
        } else {
            next = draftText + " " + token
        }
        updateDraft(next, for: agent)
        let end = (next as NSString).length
        caretUTF16 = end
        requestedCaretUTF16 = end
        composerFocused = true
        updateInlineTrigger(text: next, caret: end)
    }

    private func acceptInlineCompletion(_ item: CodexMobileCompletionItem, for agent: RemoteAgent) {
        guard let trigger = activeTrigger else { return }
        let replaced = CodexMobileTriggerParser.replacing(
            trigger: trigger,
            in: draftText,
            with: item.insertionText
        )
        activeTrigger = nil
        updateDraft(replaced.text, for: agent)
        caretUTF16 = replaced.caretUTF16
        requestedCaretUTF16 = replaced.caretUTF16
        MobileHaptics.light()
    }

    private func handleMobileHistoryUp(agent: RemoteAgent) -> Bool {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty || historyNavigator.isBrowsing else { return false }
        let history = followUpStore.history(deviceID: agent.device_id, sessionID: agent.session_id)
        guard let recalled = historyNavigator.stepBackward(currentDraft: draftText, history: history) else {
            return false
        }
        updateDraft(recalled, for: agent)
        let end = (recalled as NSString).length
        caretUTF16 = end
        requestedCaretUTF16 = end
        return true
    }

    private func handleMobileHistoryDown(agent: RemoteAgent) -> Bool {
        guard historyNavigator.isBrowsing else { return false }
        let history = followUpStore.history(deviceID: agent.device_id, sessionID: agent.session_id)
        guard let next = historyNavigator.stepForward(history: history) else { return false }
        updateDraft(next, for: agent)
        let end = (next as NSString).length
        caretUTF16 = end
        requestedCaretUTF16 = end
        return true
    }

    private func registerThreadDictationHandler(for agent: RemoteAgent) {
        dictationToken = dictation.registerLiveFieldHandler(
            read: { draftText },
            write: { next in
                updateDraft(next, for: agent)
                let end = (next as NSString).length
                caretUTF16 = end
                requestedCaretUTF16 = end
            }
        )
    }

    private func submitComposer(_ agent: RemoteAgent, forceSteerImmediate: Bool) {
        if dictation.isListening {
            dictation.stop(commit: false, clearOutput: true)
        }
        guard canSend(agent),
              !attachmentCoordinator.hasInFlightUploads,
              !attachmentCoordinator.hasFailedUploads else { return }
        activeTrigger = nil
        historyNavigator.reset()

        // Submitting a prompt in a resumable saved historical session auto-resumes
        // the session on the remote host with frame-0 optimistic feedback.
        if savedSessionMode.isAutoResumeOnPrompt {
            if isResumingArchived {
                if followUpStore.enqueue(
                    text: draftText,
                    attachments: attachmentCoordinator.attachments,
                    skillName: selectedSkill?.name,
                    deviceID: agent.device_id,
                    sessionID: agent.session_id
                ) != nil {
                    let cleared = draftText
                    draftText = ""
                    observer.clearDraft(cleared, for: agent)
                    _ = attachmentCoordinator.consumeReadyAttachmentsForSubmit()
                    selectedPhotos = []
                    selectedSkill = nil
                    MobileHaptics.light()
                    showNotice(String(localized: "Queued follow-up — will send once resumed session is ready."))
                } else {
                    actionNotice = nil
                    actionError = String(localized: "Follow-up queue is full. Remove a queued message and try again.")
                    MobileHaptics.error()
                }
                return
            }
            composerFocused = false
            autoResumeSavedSessionWithPrompt(agent)
            return
        }

        // While online and the Agent is actively generating, transmit directly to
        // the Mac Host with explicit `queue` or `steer` intent so supporting CLIs
        // queue natively in the terminal and unsupported/overlay-blocked sessions
        // stage safely on Mac Host (surviving iOS backgrounding or disconnects).
        if !isEffectivelyOffline && agent.status.isActive {
            let canSteer = forceSteerImmediate && agent.supportsNativeSteerEffective
            composerFocused = false
            sendImmediately(
                agent,
                steered: canSteer,
                deliveryMode: canSteer ? "steer" : "queue"
            )
            return
        }

        composerFocused = false
        sendImmediately(agent, steered: false, deliveryMode: "normal")
    }

    private func registerFollowUpHandlerIfNeeded(for agent: RemoteAgent) {
        if followUpHandlerDeviceID == agent.device_id,
           followUpHandlerSessionID == agent.session_id,
           followUpHandlerToken != nil {
            return
        }
        if let prevDevice = followUpHandlerDeviceID,
           let prevSession = followUpHandlerSessionID {
            observer.unregisterActiveFollowUpHandler(
                deviceID: prevDevice,
                sessionID: prevSession,
                token: followUpHandlerToken
            )
        }
        followUpHandlerDeviceID = agent.device_id
        followUpHandlerSessionID = agent.session_id
        followUpHandlerToken = observer.registerActiveFollowUpHandler(
            deviceID: agent.device_id,
            sessionID: agent.session_id
        ) { item, target in
            deliverFollowUpImmediately(item, to: target, steered: false, autoFlushedItem: item)
        }
    }

    private func steerQueuedFollowUp(_ item: CodexMobileQueuedFollowUp, agent: RemoteAgent) {
        guard !isEffectivelyOffline else { return }
        guard let removed = followUpStore.remove(
            id: item.id,
            deviceID: agent.device_id,
            sessionID: agent.session_id
        ) else { return }
        deliverFollowUpImmediately(removed, to: agent, steered: true, autoFlushedItem: nil)
    }

    private func editQueuedFollowUp(_ item: CodexMobileQueuedFollowUp, agent: RemoteAgent) {
        guard let removed = followUpStore.remove(
            id: item.id,
            deviceID: agent.device_id,
            sessionID: agent.session_id
        ) else { return }
        updateDraft(removed.text, for: agent)
        attachmentCoordinator.attachments = removed.attachments
        let end = (removed.text as NSString).length
        caretUTF16 = end
        requestedCaretUTF16 = end
        composerFocused = true
    }

    private func deliverFollowUpImmediately(
        _ item: CodexMobileQueuedFollowUp,
        to agent: RemoteAgent,
        steered: Bool,
        autoFlushedItem: CodexMobileQueuedFollowUp?
    ) {
        let value = AgentSkillPrompt.build(
            skillName: item.skillName,
            text: item.text,
            imageDefaultText: RemoteAttachmentPromptDefaults.defaultText(
                for: item.attachments.map(\.attachment)
            )
        )
        if !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            followUpStore.recordHistory(item.text, deviceID: agent.device_id, sessionID: agent.session_id)
        }
        let submission = PendingMobileSubmission(
            rawDraft: item.text,
            value: value,
            attachments: item.attachments,
            skill: nil,
            steered: steered,
            deliveryMode: steered ? "steer" : "queue"
        )
        let optimisticID = timelineState.appendOptimisticMessage(
            text: value,
            attachmentCount: item.attachments.count,
            liveAgent: presentation.displayedAgent,
            isDisconnected: isDisconnected
        )
        if let optimisticID {
            responseStreamReveal.markExpectingLiveReply(sessionIdentity: streamSessionIdentity(for: agent))
            pendingSubmissions[optimisticID] = submission
            observer.cacheTimelineState(
                timelineState,
                deviceID: agent.device_id,
                sessionID: agent.session_id
            )
        }
        scrollToBottomTrigger &+= 1
        MobileHaptics.light()
        dispatchSubmission(
            submission,
            optimisticID: optimisticID,
            to: agent,
            isQueuedFollowUp: true,
            autoFlushedItem: autoFlushedItem
        )
    }

    private func hostQueueStatusTitle(for agent: RemoteAgent) -> String {
        switch agent.host_queue_block_reason {
        case "overlay_open", "not_at_main_composer":
            return String(localized: "Terminal panel is open · staged to avoid misdirected keys")
        case "user_draft_present":
            return String(localized: "Unsent draft in terminal · waiting to send")
        case "interactive_prompt":
            return String(localized: "Waiting for terminal prompt · staged safely")
        case "pending_launch":
            return String(localized: "Agent starting up · will send automatically")
        default:
            return String(
                format: String(localized: "Queued on Mac (%lld) · sends automatically when idle"),
                Int64(agent.hostQueuedItems.count)
            )
        }
    }

    /// Zero-wait optimistic send: synchronously clears the composer and appends
    /// the user prompt bubble on frame 0, then delivers over a per-session FIFO
    /// queue in the background without ever locking the composer.
    private func sendImmediately(
        _ agent: RemoteAgent,
        steered: Bool = false,
        deliveryMode: String? = nil
    ) {
        guard canSend(agent) else { return }
        let draft = draftText
        let attachmentsSnapshot = attachmentCoordinator.attachments
        let skillToSend = selectedSkill
        let value = AgentSkillPrompt.build(
            skillName: skillToSend?.name,
            text: draft,
            imageDefaultText: RemoteAttachmentPromptDefaults.defaultText(
                for: attachmentsSnapshot.map(\.attachment)
            )
        )

        if isEffectivelyOffline || liveAgent?.id != agent.id {
            if !attachmentsSnapshot.isEmpty {
                actionNotice = nil
                actionError = String(localized: "Attachments cannot be queued offline. Remove them or wait to reconnect.")
                MobileHaptics.warning()
                return
            }
            if observer.enqueueOfflineMessage(value, for: agent) != nil {
                draftText = ""
                observer.clearDraft(draft, for: agent)
                selectedSkill = nil
                MobileHaptics.light()
                showNotice(String(localized: "Queued offline — will send automatically on reconnect."))
            } else {
                actionNotice = nil
                actionError = String(localized: "Offline queue is full. Remove a queued message and try again.")
                MobileHaptics.error()
            }
            return
        }

        // Frame-0 commit: clear composer immediately and render optimistic bubble.
        draftText = ""
        observer.clearDraft(draft, for: agent)
        let attachmentsToSend = attachmentCoordinator.consumeReadyAttachmentsForSubmit()
        selectedPhotos = []
        selectedSkill = nil
        actionError = nil
        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            followUpStore.recordHistory(draft, deviceID: agent.device_id, sessionID: agent.session_id)
        }

        let submission = PendingMobileSubmission(
            rawDraft: draft,
            value: value,
            attachments: attachmentsToSend,
            skill: skillToSend,
            steered: steered,
            deliveryMode: deliveryMode
        )
        let optimisticID = timelineState.appendOptimisticMessage(
            text: value,
            attachmentCount: attachmentsToSend.count,
            liveAgent: presentation.displayedAgent,
            isDisconnected: isDisconnected
        )
        if let optimisticID {
            responseStreamReveal.markExpectingLiveReply(sessionIdentity: streamSessionIdentity(for: agent))
            pendingSubmissions[optimisticID] = submission
            observer.cacheTimelineState(
                timelineState,
                deviceID: agent.device_id,
                sessionID: agent.session_id
            )
        }
        scrollToBottomTrigger &+= 1
        MobileHaptics.light()

        dispatchSubmission(
            submission,
            optimisticID: optimisticID,
            to: agent,
            isQueuedFollowUp: false
        )
    }

    private func dispatchSubmission(
        _ submission: PendingMobileSubmission,
        optimisticID: String?,
        to agent: RemoteAgent,
        isQueuedFollowUp: Bool,
        autoFlushedItem: CodexMobileQueuedFollowUp? = nil
    ) {
        observer.enqueueSerializedSend(
            deviceID: agent.device_id,
            sessionID: agent.session_id
        ) {
            let targetAgent = observer.agents.first(where: {
                $0.device_id == agent.device_id && $0.session_id == agent.session_id
            }) ?? agent
            do {
                let actionResult = try await observer.sendMessage(
                    submission.value,
                    to: targetAgent,
                    attachments: submission.attachments.map(\.attachment),
                    force: submission.steered,
                    deliveryMode: submission.deliveryMode
                )
                if !submission.attachments.isEmpty {
                    let accountID = store.activeAccountID ?? "default"
                    if let paths = actionResult.attachment_paths,
                       paths.count == submission.attachments.count {
                        for (path, item) in zip(paths, submission.attachments) {
                            guard item.isImage, !item.attachment.data.isEmpty, let preview = item.previewImage else {
                                continue
                            }
                            MobileImagePipeline.shared.seedUploadedImage(
                                accountID: accountID,
                                deviceID: agent.device_id,
                                path: path,
                                image: preview,
                                data: item.attachment.data,
                                mimeType: item.attachment.mediaType
                            )
                        }
                    } else {
                        let inlineImagePayloads: [MobileImagePipeline.LocalUploadPayload] = submission.attachments.compactMap { item in
                            guard item.isImage, !item.attachment.data.isEmpty, let preview = item.previewImage else {
                                return nil
                            }
                            return MobileImagePipeline.LocalUploadPayload(
                                image: preview,
                                data: item.attachment.data,
                                mimeType: item.attachment.mediaType
                            )
                        }
                        if !inlineImagePayloads.isEmpty {
                            MobileImagePipeline.shared.recordPendingLocalUpload(
                                accountID: accountID,
                                deviceID: agent.device_id,
                                sessionID: agent.session_id,
                                promptText: submission.value,
                                payloads: inlineImagePayloads
                            )
                        }
                    }
                }
                let deliveryTag = actionResult.delivery ?? ""
                if deliveryTag.hasPrefix("host_queued:") {
                    // Safely staged on the Mac Host (shown in Host Queue tray);
                    // remove the transient optimistic bubble to avoid double display.
                    if let optimisticID {
                        pendingSubmissions.removeValue(forKey: optimisticID)
                        timelineState.removeOptimisticMessage(
                            id: optimisticID,
                            liveAgent: presentation.displayedAgent,
                            isDisconnected: isDisconnected
                        )
                        observer.cacheTimelineState(
                            timelineState,
                            deviceID: agent.device_id,
                            sessionID: agent.session_id
                        )
                    }
                    if autoFlushedItem != nil {
                        observer.noteFollowUpFlushCompleted(
                            deviceID: agent.device_id,
                            sessionID: agent.session_id,
                            outcome: .sent
                        )
                    }
                    let reason = String(deliveryTag.dropFirst("host_queued:".count))
                    if reason == "overlay_open" || reason == "not_at_main_composer" {
                        showNotice(String(localized: "Terminal panel is open — staged on Mac until dismissed."))
                    } else if reason == "user_draft_present" {
                        showNotice(String(localized: "Unsent draft in terminal — staged safely on Mac."))
                    } else {
                        showNotice(String(localized: "Queued on Mac — will send automatically when ready."))
                    }
                    postSendRefreshToken &+= 1
                    return
                }
                if AgentThreadTimelineState.isConversationResetCommand(submission.value) {
                    let preClear = presentation.displayedAgent ?? targetAgent
                    localClearGuard = LocalConversationClearGuard(
                        preClearGeneration: preClear.effectiveConversationGeneration,
                        preClearResumableID: preClear.resumableSessionID,
                        expiresAt: Date().addingTimeInterval(3.0)
                    )
                    detailLoadTask?.cancel()
                    detailLoadTask = nil
                    detailLoadDirty = false
                    olderTurnsLoadTask?.cancel()
                    olderTurnsLoadTask = nil
                    loadingOlderTurns = false
                    failedAutoLoadBeforeIndex = nil
                    initialDetailRetryCount = 0
                    hasHydratedDiskCache = true
                    pendingSubmissions.removeAll()
                    presentation.clearDisplayedConversationFields()
                    observer.clearCachedConversationState(
                        deviceID: agent.device_id,
                        sessionID: agent.session_id
                    )
                    timelineState.resetForConversationClear(
                        liveAgent: presentation.displayedAgent,
                        isDisconnected: isDisconnected
                    )
                    syncResponseStreamReveal(seedOnly: true)
                    if let displayed = presentation.displayedAgent {
                        observer.cacheTimelineState(
                            timelineState,
                            deviceID: displayed.device_id,
                            sessionID: displayed.session_id
                        )
                    }
                    if autoFlushedItem != nil {
                        observer.noteFollowUpFlushCompleted(
                            deviceID: agent.device_id,
                            sessionID: agent.session_id,
                            outcome: .sent
                        )
                    }
                    postSendRefreshToken &+= 1
                    return
                }
                if let optimisticID {
                    pendingSubmissions.removeValue(forKey: optimisticID)
                    if deliveryTag == "terminal_queued" && targetAgent.supportsTerminalQueuePromoteEffective {
                        timelineState.markOptimisticMessageTerminalQueued(
                            id: optimisticID,
                            liveAgent: presentation.displayedAgent,
                            isDisconnected: isDisconnected
                        )
                    } else {
                        timelineState.markOptimisticMessageSent(
                            id: optimisticID,
                            liveAgent: presentation.displayedAgent,
                            isDisconnected: isDisconnected
                        )
                    }
                    observer.cacheTimelineState(
                        timelineState,
                        deviceID: agent.device_id,
                        sessionID: agent.session_id
                    )
                    observer.markOptimisticLaunchSettled(
                        optimisticID: optimisticID,
                        deviceID: agent.device_id
                    )
                }
                if autoFlushedItem != nil {
                    observer.noteFollowUpFlushCompleted(
                        deviceID: agent.device_id,
                        sessionID: agent.session_id,
                        outcome: .sent
                    )
                }
                if deliveryTag == "steered" || submission.steered {
                    showNotice(String(localized: "Steered live session."))
                } else if deliveryTag == "terminal_queued" {
                    showNotice(String(localized: "Sent to terminal queue."))
                } else if isQueuedFollowUp {
                    showNotice(String(localized: "Queued follow-up sent."))
                }
                postSendRefreshToken &+= 1
            } catch {
                // Backward-compatible fallback for older Mac hosts that still return
                // `agent_busy` on non-forced busy sends: fall back to iOS local follow-up queue.
                if autoFlushedItem == nil,
                   submission.deliveryMode == "queue",
                   let apiError = error as? RemoteAPIError,
                   apiError.code == "agent_busy",
                   followUpStore.enqueue(
                       text: submission.rawDraft,
                       attachments: submission.attachments,
                       skillName: submission.skill?.name,
                       deviceID: agent.device_id,
                       sessionID: agent.session_id
                   ) != nil {
                    if let optimisticID {
                        pendingSubmissions.removeValue(forKey: optimisticID)
                        timelineState.removeOptimisticMessage(
                            id: optimisticID,
                            liveAgent: presentation.displayedAgent,
                            isDisconnected: isDisconnected
                        )
                        observer.cacheTimelineState(
                            timelineState,
                            deviceID: agent.device_id,
                            sessionID: agent.session_id
                        )
                    }
                    showNotice(String(localized: "Queued follow-up — will send when current turn completes."))
                    observer.evaluateFollowUpFlush(deviceID: agent.device_id, sessionID: agent.session_id)
                    return
                }
                if let autoFlushedItem,
                   let apiError = error as? RemoteAPIError,
                   apiError.code == "agent_busy" {
                    followUpStore.requeueFront(
                        autoFlushedItem,
                        deviceID: agent.device_id,
                        sessionID: agent.session_id
                    )
                    if let optimisticID {
                        pendingSubmissions.removeValue(forKey: optimisticID)
                        timelineState.removeOptimisticMessage(
                            id: optimisticID,
                            liveAgent: presentation.displayedAgent,
                            isDisconnected: isDisconnected
                        )
                        observer.cacheTimelineState(
                            timelineState,
                            deviceID: agent.device_id,
                            sessionID: agent.session_id
                        )
                    }
                    observer.noteFollowUpFlushCompleted(
                        deviceID: agent.device_id,
                        sessionID: agent.session_id,
                        outcome: .busyRetry
                    )
                    return
                }
                if submission.attachments.isEmpty, isTransportOfflineError(error) {
                    if observer.enqueueOfflineMessage(submission.value, for: targetAgent) != nil {
                        if let optimisticID {
                            pendingSubmissions.removeValue(forKey: optimisticID)
                            timelineState.removeOptimisticMessage(
                                id: optimisticID,
                                liveAgent: presentation.displayedAgent,
                                isDisconnected: isDisconnected
                            )
                            observer.cacheTimelineState(
                                timelineState,
                                deviceID: agent.device_id,
                                sessionID: agent.session_id
                            )
                        }
                        if autoFlushedItem != nil {
                            observer.noteFollowUpFlushCompleted(
                                deviceID: agent.device_id,
                                sessionID: agent.session_id,
                                outcome: .failedOrOffline
                            )
                        }
                        MobileHaptics.warning()
                        showNotice(String(localized: "Connection dropped — queued for automatic resend."))
                        return
                    }
                }
                if autoFlushedItem != nil {
                    observer.noteFollowUpFlushCompleted(
                        deviceID: agent.device_id,
                        sessionID: agent.session_id,
                        outcome: .failedOrOffline
                    )
                }
                if let optimisticID {
                    timelineState.markOptimisticMessageFailed(
                        id: optimisticID,
                        error: error.localizedDescription,
                        liveAgent: presentation.displayedAgent,
                        isDisconnected: isDisconnected
                    )
                    observer.cacheTimelineState(
                        timelineState,
                        deviceID: agent.device_id,
                        sessionID: agent.session_id
                    )
                } else {
                    actionNotice = nil
                    actionError = error.localizedDescription
                }
                MobileHaptics.error()
            }
        }
    }

    private func retryOptimisticSubmission(id: String, agent: RemoteAgent) {
        guard let submission = pendingSubmissions[id] else {
            dismissOptimisticSubmission(id: id, agent: agent)
            return
        }
        if savedSessionMode.isAutoResumeOnPrompt {
            guard !isResumingArchived else { return }
            timelineState.markOptimisticMessageSending(
                id: id,
                liveAgent: presentation.displayedAgent,
                isDisconnected: isDisconnected
            )
            observer.cacheTimelineState(
                timelineState,
                deviceID: agent.device_id,
                sessionID: agent.session_id
            )
            MobileHaptics.light()
            dispatchAutoResumeSubmission(
                submission,
                optimisticID: id,
                for: agent
            )
            return
        }
        timelineState.markOptimisticMessageSending(
            id: id,
            liveAgent: presentation.displayedAgent,
            isDisconnected: isDisconnected
        )
        observer.cacheTimelineState(
            timelineState,
            deviceID: agent.device_id,
            sessionID: agent.session_id
        )
        MobileHaptics.light()
        dispatchSubmission(
            submission,
            optimisticID: id,
            to: agent,
            isQueuedFollowUp: false
        )
    }

    private func editOptimisticSubmission(id: String, agent: RemoteAgent) {
        suppressBackgroundDismissUntil = Date().addingTimeInterval(0.25)
        let submission = pendingSubmissions.removeValue(forKey: id)
        let fallbackText: String = {
            if let existing = timelineState.optimisticMessages.first(where: { $0.id == id }) {
                return existing.text
            }
            return ""
        }()
        timelineState.removeOptimisticMessage(
            id: id,
            liveAgent: presentation.displayedAgent,
            isDisconnected: isDisconnected
        )
        observer.cacheTimelineState(
            timelineState,
            deviceID: agent.device_id,
            sessionID: agent.session_id
        )
        let restoredText = submission?.rawDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? submission!.rawDraft
            : fallbackText
        let currentDraftTrimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        if currentDraftTrimmed.isEmpty {
            updateDraft(restoredText, for: agent)
            if let restoredAttachments = submission?.attachments {
                attachmentCoordinator.restoreIfEmpty(restoredAttachments)
            }
            if let restoredSkill = submission?.skill, selectedSkill == nil {
                selectedSkill = restoredSkill
            }
        } else if !restoredText.isEmpty {
            updateDraft("\(restoredText)\n\(draftText)", for: agent)
        }
        let end = (draftText as NSString).length
        caretUTF16 = end
        requestedCaretUTF16 = end
        composerFocused = true
    }

    private func steerTerminalQueuedOptimistic(id: String, agent: RemoteAgent) {
        suppressBackgroundDismissUntil = Date().addingTimeInterval(0.25)
        MobileHaptics.light()
        Task {
            do {
                let targetAgent = observer.agents.first(where: {
                    $0.device_id == agent.device_id && $0.session_id == agent.session_id
                }) ?? agent
                try await observer.promoteTerminalQueue(for: targetAgent)
                timelineState.markTerminalQueuedMessagesSteered(
                    liveAgent: presentation.displayedAgent,
                    isDisconnected: isDisconnected
                )
                observer.cacheTimelineState(
                    timelineState,
                    deviceID: agent.device_id,
                    sessionID: agent.session_id
                )
                showNotice(String(localized: "Steered live session."))
                postSendRefreshToken &+= 1
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func dismissComposerKeyboard() {
        guard Date() >= suppressBackgroundDismissUntil else { return }
        if composerFocused {
            composerFocused = false
        }
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
    }

    private func dismissOptimisticSubmission(id: String, agent: RemoteAgent) {
        pendingSubmissions.removeValue(forKey: id)
        timelineState.removeOptimisticMessage(
            id: id,
            liveAgent: presentation.displayedAgent,
            isDisconnected: isDisconnected
        )
        observer.cacheTimelineState(
            timelineState,
            deviceID: agent.device_id,
            sessionID: agent.session_id
        )
    }

    private func switchLiveModel(
        _ agent: RemoteAgent,
        modelID: String,
        displayName: String,
        effort: CodexMobileEffortOption? = nil
    ) async {
        guard !isEffectivelyOffline else { return }
        let caps = composerCapabilities(for: agent)
        let cmd = caps.modelSwitchCommand(modelID: modelID, effort: effort)
        do {
            _ = try await observer.sendMessage(cmd, to: agent)
            if let effort, !caps.usesDirectEffortCommand {
                selectedEffortOverride = effort
                showNotice(String(
                    format: String(localized: "Switched model: %@ (%@)"),
                    displayName,
                    effort.localizedTitle
                ))
            } else {
                if !caps.usesDirectEffortCommand {
                    selectedEffortOverride = nil
                } else if let existing = selectedEffortOverride,
                          !caps.liveEffortOptions(agentSource: agent.source, modelID: modelID).contains(existing) {
                    selectedEffortOverride = nil
                }
                showNotice(String(format: String(localized: "Switched model: %@"), displayName))
            }
            MobileHaptics.success()
        } catch {
            actionNotice = nil
            actionError = error.localizedDescription
            MobileHaptics.error()
        }
    }

    private func switchLiveEffort(_ agent: RemoteAgent, effort: CodexMobileEffortOption) async {
        guard !isEffectivelyOffline else { return }
        let caps = composerCapabilities(for: agent)
        guard let cmd = caps.effortSwitchCommand(effort: effort, activeModelID: activeModelID(for: agent)) else {
            showingLiveModelPicker = true
            actionError = String(localized: "Select a model first to apply thinking depth.")
            MobileHaptics.warning()
            return
        }
        do {
            _ = try await observer.sendMessage(cmd, to: agent)
            selectedEffortOverride = effort
            MobileHaptics.success()
            showNotice(String(format: String(localized: "Set thinking depth: %@"), effort.localizedTitle))
        } catch {
            actionNotice = nil
            actionError = error.localizedDescription
            MobileHaptics.error()
        }
    }

    private func scheduleResumeFallbackReset() {
        resumeResetTask?.cancel()
        resumeResetTask = Task {
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled else { return }
            isResumingArchived = false
            onResumeFailed()
        }
    }

    /// Frame-0 optimistic commit + auto-resume for a saved historical session:
    /// clears the composer and appends the user's message immediately, then
    /// resumes the remote session with the submitted prompt and carries timeline
    /// state seamlessly across the saved -> live transition.
    private func autoResumeSavedSessionWithPrompt(_ agent: RemoteAgent) {
        guard canSend(agent) else { return }
        let draft = draftText
        let attachmentsToSend = attachmentCoordinator.consumeReadyAttachmentsForSubmit()
        let skillToSend = selectedSkill
        let value = AgentSkillPrompt.build(
            skillName: skillToSend?.name,
            text: draft,
            imageDefaultText: RemoteAttachmentPromptDefaults.defaultText(
                for: attachmentsToSend.map(\.attachment)
            )
        )

        // Frame-0 commit: clear composer immediately and render optimistic bubble.
        draftText = ""
        observer.clearDraft(draft, for: agent)
        selectedPhotos = []
        selectedSkill = nil
        actionError = nil
        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            followUpStore.recordHistory(draft, deviceID: agent.device_id, sessionID: agent.session_id)
        }

        let submission = PendingMobileSubmission(
            rawDraft: draft,
            value: value,
            attachments: attachmentsToSend,
            skill: skillToSend,
            steered: false,
            deliveryMode: "normal"
        )

        // If the session already came back online on the host, deliver directly to it.
        if let existingLive = observer.agents.first(where: { $0.representsSameLogicalSession(as: agent) }) {
            let optimisticID = timelineState.appendOptimisticMessage(
                text: value,
                attachmentCount: attachmentsToSend.count,
                liveAgent: existingLive,
                isDisconnected: false
            )
            if let optimisticID {
                responseStreamReveal.markExpectingLiveReply(sessionIdentity: streamSessionIdentity(for: existingLive))
                pendingSubmissions[optimisticID] = submission
            }
            observer.cacheTimelineState(
                timelineState,
                deviceID: agent.device_id,
                sessionID: agent.session_id
            )
            observer.carryOverSavedSessionState(from: agent, to: existingLive)
            scrollToBottomTrigger &+= 1
            MobileHaptics.light()
            onSelectLiveAgent(existingLive.id)
            dispatchSubmission(
                submission,
                optimisticID: optimisticID,
                to: existingLive,
                isQueuedFollowUp: false
            )
            return
        }

        let optimisticID = timelineState.appendOptimisticMessage(
            text: value,
            attachmentCount: attachmentsToSend.count,
            liveAgent: presentation.displayedAgent,
            isDisconnected: isDisconnected
        )
        if let optimisticID {
            responseStreamReveal.markExpectingLiveReply(sessionIdentity: streamSessionIdentity(for: agent))
            pendingSubmissions[optimisticID] = submission
        }
        observer.cacheTimelineState(
            timelineState,
            deviceID: agent.device_id,
            sessionID: agent.session_id
        )
        scrollToBottomTrigger &+= 1
        MobileHaptics.light()

        dispatchAutoResumeSubmission(
            submission,
            optimisticID: optimisticID,
            for: agent
        )
    }

    private func dispatchAutoResumeSubmission(
        _ submission: PendingMobileSubmission,
        optimisticID: String?,
        for agent: RemoteAgent
    ) {
        guard let cwd = agent.cwd,
              !cwd.isEmpty,
              let resumeID = agent.resumableSessionID,
              let canonicalAgentID = RemoteAgent.canonicalCatalogAgentID(
                for: agent.source,
                in: observer.catalogs[agent.device_id]
              ) else {
            if let optimisticID {
                timelineState.markOptimisticMessageFailed(
                    id: optimisticID,
                    error: String(localized: "Saved session — cannot resume directly"),
                    liveAgent: presentation.displayedAgent,
                    isDisconnected: isDisconnected
                )
                observer.cacheTimelineState(
                    timelineState,
                    deviceID: agent.device_id,
                    sessionID: agent.session_id
                )
            }
            onOpenHistoryResume(agent.device_id, agent.cwd)
            return
        }

        let opID = UUID().uuidString
        isResumingArchived = true
        actionError = nil
        onResumeStarted(agent, opID)
        scheduleResumeFallbackReset()

        Task {
            do {
                let actionResult = try await observer.launch(
                    deviceID: agent.device_id,
                    agentID: canonicalAgentID,
                    modelID: "",
                    cwd: cwd,
                    task: submission.value,
                    mode: "default",
                    resumeSessionID: resumeID,
                    allowEmptyTask: false,
                    attachments: submission.attachments.map(\.attachment),
                    operationID: opID
                )
                if !submission.attachments.isEmpty {
                    let accountID = store.activeAccountID ?? "default"
                    if let paths = actionResult.attachment_paths,
                       paths.count == submission.attachments.count {
                        for (path, item) in zip(paths, submission.attachments) {
                            guard item.isImage, !item.attachment.data.isEmpty, let preview = item.previewImage else {
                                continue
                            }
                            MobileImagePipeline.shared.seedUploadedImage(
                                accountID: accountID,
                                deviceID: agent.device_id,
                                path: path,
                                image: preview,
                                data: item.attachment.data,
                                mimeType: item.attachment.mediaType
                            )
                        }
                    } else {
                        let payloads: [MobileImagePipeline.LocalUploadPayload] = submission.attachments.compactMap { item in
                            guard item.isImage, !item.attachment.data.isEmpty, let preview = item.previewImage else {
                                return nil
                            }
                            return MobileImagePipeline.LocalUploadPayload(
                                image: preview,
                                data: item.attachment.data,
                                mimeType: item.attachment.mediaType
                            )
                        }
                        if !payloads.isEmpty {
                            MobileImagePipeline.shared.recordPendingLocalUpload(
                                accountID: accountID,
                                deviceID: agent.device_id,
                                sessionID: opID,
                                promptText: submission.value,
                                payloads: payloads
                            )
                            MobileImagePipeline.shared.recordPendingLocalUpload(
                                accountID: accountID,
                                deviceID: agent.device_id,
                                sessionID: agent.session_id,
                                promptText: submission.value,
                                payloads: payloads
                            )
                        }
                    }
                }
                if let optimisticID {
                    pendingSubmissions.removeValue(forKey: optimisticID)
                    timelineState.markOptimisticMessageSent(
                        id: optimisticID,
                        liveAgent: presentation.displayedAgent,
                        isDisconnected: isDisconnected
                    )
                    observer.cacheTimelineState(
                        timelineState,
                        deviceID: agent.device_id,
                        sessionID: agent.session_id
                    )
                    observer.markOptimisticLaunchSettled(
                        optimisticID: optimisticID,
                        deviceID: agent.device_id
                    )
                }
                MobileHaptics.success()
                showNotice(String(localized: "Session resumed — sending your message…"))
            } catch {
                resumeResetTask?.cancel()
                resumeResetTask = nil
                isResumingArchived = false
                onResumeFailed()
                if let optimisticID {
                    timelineState.markOptimisticMessageFailed(
                        id: optimisticID,
                        error: error.localizedDescription,
                        liveAgent: presentation.displayedAgent,
                        isDisconnected: isDisconnected
                    )
                    observer.cacheTimelineState(
                        timelineState,
                        deviceID: agent.device_id,
                        sessionID: agent.session_id
                    )
                } else {
                    actionNotice = nil
                    actionError = error.localizedDescription
                }
                MobileHaptics.error()
            }
        }
    }

    private func resumeArchivedAgent(_ agent: RemoteAgent) async {
        guard !isResumingArchived else { return }
        if let existingLive = observer.agents.first(where: { $0.representsSameLogicalSession(as: agent) }) {
            onSelectLiveAgent(existingLive.id)
            MobileHaptics.selection()
            return
        }
        guard let cwd = agent.cwd,
              !cwd.isEmpty,
              let resumeID = agent.resumableSessionID,
              let canonicalAgentID = RemoteAgent.canonicalCatalogAgentID(
                for: agent.source,
                in: observer.catalogs[agent.device_id]
              ) else {
            onOpenHistoryResume(agent.device_id, agent.cwd)
            return
        }
        let opID = UUID().uuidString
        isResumingArchived = true
        actionError = nil
        observer.cacheTimelineState(
            timelineState,
            deviceID: agent.device_id,
            sessionID: agent.session_id
        )
        onResumeStarted(agent, opID)
        scheduleResumeFallbackReset()
        do {
            try await observer.launch(
                deviceID: agent.device_id,
                agentID: canonicalAgentID,
                modelID: "",
                cwd: cwd,
                task: "",
                mode: "default",
                resumeSessionID: resumeID,
                allowEmptyTask: true,
                operationID: opID
            )
            MobileHaptics.success()
            showNotice(String(localized: "Resuming session on remote host…"))
        } catch {
            resumeResetTask?.cancel()
            resumeResetTask = nil
            isResumingArchived = false
            onResumeFailed()
            actionNotice = nil
            actionError = error.localizedDescription
            MobileHaptics.error()
        }
    }

    private func switchLiveMode(_ agent: RemoteAgent, mode: CodexMobilePermissionMode) async {
        guard !isEffectivelyOffline else { return }
        let fallbackCmd = composerCapabilities(for: agent).modeSwitchCommand(
            mode: mode,
            agentSource: agent.source
        )
        do {
            try await observer.switchPermissionMode(
                mode.rawValue,
                for: agent,
                fallbackCommand: fallbackCmd
            )
            selectedModeOverride = mode
            MobileHaptics.success()
            showNotice(String(format: String(localized: "Switched mode: %@"), mode.localizedTitle))
        } catch {
            actionNotice = nil
            actionError = error.localizedDescription
            MobileHaptics.error()
        }
    }

    private func cycleLiveMode(_ agent: RemoteAgent) async {
        guard !isEffectivelyOffline else { return }
        do {
            try await observer.switchPermissionMode(
                "cycle",
                for: agent,
                fallbackCommand: nil
            )
            selectedModeOverride = nil
            MobileHaptics.success()
            showNotice(String(localized: "Cycled mode (Shift+Tab)"))
        } catch {
            actionNotice = nil
            actionError = error.localizedDescription
            MobileHaptics.error()
        }
    }

    private func openFileOrImageLightbox(_ path: String, deviceID: String) {
        if MobileImageLightboxState.isSupportedRasterImagePath(path) {
            presentRemoteImageLightbox(paths: [path], selectedIndex: 0, deviceID: deviceID)
        } else {
            previewFileTarget = RemoteFilePreviewSheetTarget(deviceID: deviceID, filePath: path)
        }
    }

    private func presentRemoteImageLightbox(paths: [String], selectedIndex: Int, deviceID: String) {
        if let activeAgent = presentation.displayedAgent {
            let accountID = store.activeAccountID ?? "default"
            for entry in timelineState.entries.reversed() {
                if case .userPrompt(let promptText) = entry.kind {
                    let extracted = CodexUserPromptImageExtractor.extract(from: promptText)
                    if extracted.imagePaths == paths {
                        _ = MobileImagePipeline.shared.bindPendingLocalUploadsIfMatched(
                            accountID: accountID,
                            deviceID: deviceID,
                            sessionID: activeAgent.session_id,
                            cleanedPromptText: extracted.cleanedText,
                            remotePaths: paths
                        )
                        break
                    }
                }
            }
        }
        let items = paths.enumerated().map { idx, path in
            MobileImageLightboxItem.remote(
                deviceID: deviceID,
                path: path,
                ordinal: paths.count > 1 ? idx + 1 : nil
            )
        }
        guard let next = MobileImageLightboxState(items: items, currentIndex: selectedIndex) else {
            return
        }
        composerFocused = false
        withAnimation(.easeOut(duration: 0.16)) {
            imageLightbox = next
        }
    }

    private func presentOptimisticAttachmentsLightbox(for optimisticID: String) {
        guard let submission = pendingSubmissions[optimisticID],
              !submission.attachments.isEmpty else {
            return
        }
        let imageAttachments = submission.attachments.filter { $0.isImage && $0.previewImage != nil }
        let items = imageAttachments.enumerated().compactMap { idx, item -> MobileImageLightboxItem? in
            guard let preview = item.previewImage else { return nil }
            return MobileImageLightboxItem.local(
                preview,
                id: item.id.uuidString,
                title: item.attachment.filename,
                ordinal: imageAttachments.count > 1 ? idx + 1 : nil,
                supportsAnnotate: false
            )
        }
        if let next = MobileImageLightboxState(items: items, currentIndex: 0) {
            composerFocused = false
            withAnimation(.easeOut(duration: 0.16)) {
                imageLightbox = next
            }
            return
        }
        if let firstRemotePath = submission.attachments.compactMap(\.attachment.uploadedRemotePath).first,
           let deviceID = agent?.device_id {
            previewFileTarget = RemoteFilePreviewSheetTarget(deviceID: deviceID, filePath: firstRemotePath)
        }
    }

    private func presentComposerImageLightbox(selected target: CodexMobileComposerAttachment) {
        let imageAttachments = attachmentCoordinator.attachments.filter { $0.isImage && $0.previewImage != nil }
        let items = imageAttachments.enumerated().compactMap { idx, item -> MobileImageLightboxItem? in
            guard let preview = item.previewImage else { return nil }
            return MobileImageLightboxItem.local(
                preview,
                id: item.id.uuidString,
                title: item.attachment.filename,
                ordinal: imageAttachments.count > 1 ? idx + 1 : nil,
                supportsAnnotate: true
            )
        }
        let idx = imageAttachments.firstIndex(where: { $0.id == target.id }) ?? 0
        guard let next = MobileImageLightboxState(items: items, currentIndex: idx) else {
            return
        }
        composerFocused = false
        withAnimation(.easeOut(duration: 0.16)) {
            imageLightbox = next
        }
    }

    private func loadAttachments(from items: [PhotosPickerItem]) async {
        let deviceID = agent?.device_id ?? store.selectedDeviceID ?? ""
        let error = await attachmentCoordinator.loadPhotosAndVideos(
            from: items,
            api: store.api,
            deviceID: deviceID,
            transportMode: store.mode
        )
        if let error {
            actionNotice = nil
            actionError = error
        } else {
            actionError = nil
        }
    }

    private func loadFileAttachments(from urls: [URL]) async {
        let deviceID = agent?.device_id ?? store.selectedDeviceID ?? ""
        let error = await attachmentCoordinator.loadFiles(
            from: urls,
            api: store.api,
            deviceID: deviceID,
            transportMode: store.mode
        )
        if let error {
            actionNotice = nil
            actionError = error
        } else {
            actionError = nil
        }
    }

    private func attachUIImage(_ image: UIImage) async {
        if let error = await attachmentCoordinator.attachUIImage(image) {
            actionNotice = nil
            actionError = error
        } else {
            actionError = nil
        }
    }

    private func rename(_ agent: RemoteAgent, to name: String) async {
        guard !isEffectivelyOffline, liveAgent?.id == agent.id else { return }
        renaming = true
        defer { renaming = false }
        do {
            _ = try await observer.sendMessage(AgentRenameCommand.build(name: name), to: agent)
            MobileHaptics.success()
            showNotice(String(localized: "Session renamed."))
        } catch {
            actionNotice = nil
            actionError = error.localizedDescription
            MobileHaptics.error()
        }
    }

    private func close(_ agent: RemoteAgent) async {
        guard !isEffectivelyOffline, liveAgent?.id == agent.id else { return }
        closing = true
        defer { closing = false }
        do {
            try await observer.close(agent)
            MobileHaptics.medium()
            onClosed()
        } catch {
            actionNotice = nil
            actionError = error.localizedDescription
            MobileHaptics.error()
        }
    }

    private func interrupt(_ agent: RemoteAgent) async {
        guard !isEffectivelyOffline, !interrupting, liveAgent?.id == agent.id else { return }
        interrupting = true
        defer { interrupting = false }
        do {
            try await observer.interrupt(agent)
            MobileHaptics.medium()
            showNotice(String(localized: "Stop signal sent."))
        } catch {
            actionNotice = nil
            actionError = error.localizedDescription
            MobileHaptics.error()
        }
    }
}

// MARK: - Codex New Thread Canvas

private struct CodexNewThreadCanvasView: View {
    private static let historySessionID = "__new_thread__"

    @ObservedObject var store: MobileStore
    @ObservedObject private var observer: MobileAgentObserver
    @ObservedObject private var deviceChannel: MobileDeviceChannelManager
    @ObservedObject private var followUpStore = CodexMobileFollowUpStore.shared
    @ObservedObject private var dictation = MobileDictationManager.shared

    let initialCwd: String?
    let initialResumeSelection: RemoteHistoricalSessionItem?
    let inboxBadgeCount: Int
    let onOpenDrawer: () -> Void
    let onOpenInbox: () -> Void
    let onOpenBots: (String) -> Void
    let onSelectThread: (String) -> Void
    let onLaunchStarted: () -> Void
    let onLaunchFailed: () -> Void
    let onConsumeInitialResumeSelection: () -> Void
    let onOpenHistoryResume: (String, String?, String?) -> Void

    @AppStorage(CodexSidebarPreferences.hideHistoricalSessionsKey)
    private var hideHistoricalSessions = false

    @State private var agentID = ""
    @State private var modelID = ""
    @State private var reasoningEffort: CodexMobileEffortOption?
    @State private var cwd = ""
    @State private var taskText = ""
    @State private var caretUTF16: Int = 0
    @State private var requestedCaretUTF16: Int?
    @State private var mode = "default"
    @State private var sessions: [RemoteAgentSession] = []
    @State private var resumeSessionID = ""
    @State private var resumeSessionTitle = ""
    @State private var loadingSessions = false
    @State private var launching = false
    @State private var launchError: String?
    @State private var showingDirectoryBrowser = false
    @State private var showingQuickCommands = false
    @State private var showingSkills = false
    @State private var showingCommands = false
    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    @State private var showingCameraPicker = false
    @State private var selectedSkill: RemoteAgentSkill?
    @State private var annotatingAttachment: CodexMobileComposerAttachment?
    @State private var selectedPhotos: [PhotosPickerItem] = []
    @StateObject private var attachmentCoordinator = MobileComposerAttachmentCoordinator()
    @State private var activeTrigger: CodexMobileTrigger?
    @State private var workspaceFiles: [String] = []
    @State private var workspaceFilesLoadedKey: String?
    @State private var workspaceFilesTask: Task<Void, Never>?
    @State private var mentionableBots: [CodexMobileBotMention]
    @State private var botProfilesRefreshTask: Task<Void, Never>?
    @State private var lastBotProfilesRefreshAt: Date?
    @State private var lastInlineTriggerInputKey = ""
    @State private var historyNavigator = CodexMobileHistoryNavigator()
    @State private var dictationToken: UUID?
    @State private var composerFocused = false

    init(
        store: MobileStore,
        initialCwd: String?,
        initialResumeSelection: RemoteHistoricalSessionItem? = nil,
        inboxBadgeCount: Int,
        onOpenDrawer: @escaping () -> Void,
        onOpenInbox: @escaping () -> Void,
        onOpenBots: @escaping (String) -> Void,
        onSelectThread: @escaping (String) -> Void,
        onLaunchStarted: @escaping () -> Void,
        onLaunchFailed: @escaping () -> Void,
        onConsumeInitialResumeSelection: @escaping () -> Void,
        onOpenHistoryResume: @escaping (String, String?, String?) -> Void
    ) {
        self.store = store
        self.initialCwd = initialCwd
        self.initialResumeSelection = initialResumeSelection
        self.inboxBadgeCount = inboxBadgeCount
        self.onOpenDrawer = onOpenDrawer
        self.onOpenInbox = onOpenInbox
        self.onOpenBots = onOpenBots
        self.onSelectThread = onSelectThread
        self.onLaunchStarted = onLaunchStarted
        self.onLaunchFailed = onLaunchFailed
        self.onConsumeInitialResumeSelection = onConsumeInitialResumeSelection
        self.onOpenHistoryResume = onOpenHistoryResume
        observer = store.agents
        deviceChannel = store.deviceChannel
        _cwd = State(initialValue: initialResumeSelection?.cwd ?? initialCwd ?? "")
        let initialBots: [CodexMobileBotMention] = if let deviceID = store.selectedDeviceID,
            store.bots.selectedDeviceID == deviceID,
            store.bots.availability != .unsupported {
            CodexMobileBotMention.fromProfiles(store.bots.botProfiles)
        } else {
            []
        }
        _mentionableBots = State(initialValue: initialBots)
    }

    private var selectedDevice: RemoteDevice? {
        guard let id = store.selectedDeviceID else { return nil }
        return store.devices.first { $0.id == id }
    }

    private var onlineDevices: [RemoteDevice] {
        store.devices.filter(\.online)
    }

    private var catalog: RemoteAgentCatalog {
        guard let deviceID = store.selectedDeviceID else { return .empty }
        return observer.catalogs[deviceID] ?? .empty
    }

    private var selectedAgent: RemoteAgentCatalogAgent? {
        catalog.agents.first { $0.id == agentID }
    }

    private var activeAgents: [RemoteAgent] {
        observer.agents.filter { $0.status.isActive || $0.status.needsAttention }
    }

    private var cwdDisplayName: String {
        guard !cwd.isEmpty else { return String(localized: "Project") }
        let last = URL(fileURLWithPath: cwd).lastPathComponent
        return last.isEmpty ? cwd : last
    }

    private var availableLaunchEffortOptions: [CodexMobileEffortOption] {
        let matchedModel = selectedAgent?.models.first(where: { $0.id == modelID })
        return CodexMobileAgentCapabilities.launchEffortOptions(
            for: agentID,
            modelID: modelID.isEmpty ? nil : modelID,
            catalogModel: matchedModel
        )
    }

    private var canLaunch: Bool {
        guard selectedDevice?.online == true,
              !agentID.isEmpty,
              !cwd.isEmpty,
              !attachmentCoordinator.hasInFlightUploads,
              !attachmentCoordinator.hasFailedUploads else {
            return false
        }
        if !resumeSessionID.isEmpty {
            return true
        }
        let hasText = !taskText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return hasText || !attachmentCoordinator.attachments.isEmpty
    }

    private var availableSkills: [RemoteAgentSkill] {
        let workspace: String? = cwd.isEmpty ? nil : cwd
        return catalog.skills.filter { $0.isAvailable(in: workspace) }
    }

    private var slashCommands: [AgentSlashCommandOption] {
        let common = [
            AgentSlashCommandOption(
                name: "plan",
                description: String(localized: "Enter planning mode.")
            ),
            AgentSlashCommandOption(
                name: "model",
                description: String(localized: "Switch active model.")
            ),
            AgentSlashCommandOption(
                name: "compact",
                description: String(localized: "Compact conversation context.")
            ),
            AgentSlashCommandOption(
                name: "review",
                description: String(localized: "Review current code changes.")
            ),
            AgentSlashCommandOption(
                name: "goal",
                description: String(localized: "Set or update the current goal.")
            ),
            AgentSlashCommandOption(
                name: "loop",
                description: String(localized: "Run a prompt repeatedly on an interval.")
            )
        ]
        var seen = Set(common.map(\.name))
        let skills = availableSkills.compactMap { skill -> AgentSlashCommandOption? in
            let name = skill.name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !name.isEmpty, seen.insert(name).inserted else { return nil }
            return AgentSlashCommandOption(name: name, description: skill.description)
        }
        return common + skills
    }

    private var composerCapabilities: CodexMobileAgentCapabilities {
        CodexMobileAgentCapabilities.forAgent(agentID)
    }

    private var inlineCompletions: (header: String, items: [CodexMobileCompletionItem]) {
        guard let trigger = activeTrigger else { return ("", []) }
        switch trigger {
        case .fileMention(_, let query):
            return CodexMobileMentionCompletionBuilder.build(
                query: query,
                availableBots: mentionableBots,
                workspaceFiles: workspaceFiles,
                botLimit: 8,
                fileLimit: 8
            )

        case .slashCommand(_, let query):
            let lower = query.lowercased()
            let items: [CodexMobileCompletionItem] = slashCommands
                .filter { lower.isEmpty || $0.name.lowercased().contains(lower) || $0.description.lowercased().contains(lower) }
                .prefix(8)
                .map { cmd in
                    CodexMobileCompletionItem(
                        id: "cmd::\(cmd.name)",
                        title: "/\(cmd.name)",
                        subtitle: cmd.description.isEmpty ? nil : cmd.description,
                        iconName: "command",
                        kind: .slashCommand(name: cmd.name, insertsSpace: true)
                    )
                }
            return (String(localized: "Commands & Skills"), items)

        case .skillMention(_, let query):
            let lower = query.lowercased()
            let prefix = composerCapabilities.skillPrefix ?? "$"
            let items: [CodexMobileCompletionItem] = availableSkills
                .filter { lower.isEmpty || $0.name.lowercased().contains(lower) || $0.description.lowercased().contains(lower) }
                .prefix(8)
                .map { skill in
                    let clean = skill.name.trimmingCharacters(in: CharacterSet(charactersIn: "/$"))
                    return CodexMobileCompletionItem(
                        id: "skill::\(clean)",
                        title: "\(prefix)\(clean)",
                        subtitle: skill.description.isEmpty ? nil : skill.description,
                        iconName: "wand.and.sparkles",
                        kind: .skill(name: clean, prefix: prefix)
                    )
                }
            return (String(localized: "Skills"), items)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 10) {
                Button(action: onOpenDrawer) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "line.3.horizontal")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                            .frame(width: 34, height: 34)
                        if inboxBadgeCount > 0 {
                            Circle()
                                .fill(Theme.attention)
                                .frame(width: 8, height: 8)
                                .offset(x: -3, y: 4)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Open sidebar"))

                VStack(alignment: .leading, spacing: 1) {
                    Text(selectedDevice == nil ? "Adeck" : "New Thread")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    if let selectedDevice {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(selectedDevice.online ? Theme.success : Theme.textTertiary)
                                .frame(width: 6, height: 6)
                            Text(selectedDevice.name)
                                .lineLimit(1)
                            if deviceChannel.isEncrypted(for: selectedDevice.id) {
                                MobileE2EEBadge(
                                    mode: MobileE2EEConnectionMode(deviceTransport: deviceChannel.transport),
                                    fingerprint: deviceChannel.hostKeyFingerprint ?? selectedDevice.e2ee_key_fingerprint,
                                    style: .compact
                                )
                            }
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.textTertiary)
                    }
                }

                Spacer()

                if inboxBadgeCount > 0 {
                    Button(action: onOpenInbox) {
                        HStack(spacing: 4) {
                            Image(systemName: "bell.badge.fill")
                                .font(.system(size: 11))
                            Text("\(inboxBadgeCount)")
                                .font(.system(size: 11.5, weight: .bold).monospacedDigit())
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Theme.attention)
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if let device = selectedDevice {
                    Button {
                        onOpenBots(device.id)
                    } label: {
                        BotIcon(size: 20, style: .branded)
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Open Bots"))
                }

                Menu {
                    Button {
                        hideHistoricalSessions.toggle()
                        MobileHaptics.selection()
                    } label: {
                        Label(
                            hideHistoricalSessions
                                ? String(localized: "Show Historical Sessions")
                                : String(localized: "Hide Historical Sessions"),
                            systemImage: hideHistoricalSessions ? "eye" : "eye.slash"
                        )
                    }

                    if let device = selectedDevice, device.online {
                        Divider()
                        Button {
                            observer.syncHistoryIndex(deviceID: device.id, force: true)
                            MobileHaptics.light()
                        } label: {
                            Label("Refresh History", systemImage: "arrow.clockwise")
                        }
                        .disabled(observer.isSyncingHistory)

                        Button {
                            onOpenHistoryResume(device.id, cwd.isEmpty ? nil : cwd, nil)
                            MobileHaptics.light()
                        } label: {
                            Label("Browse History…", systemImage: "clock.arrow.circlepath")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("More options"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Rectangle().fill(Theme.hairline).frame(height: 1)

            if let selectedDevice,
               deviceChannel.activeDeviceID == selectedDevice.id,
               let mismatch = deviceChannel.hostKeyMismatch {
                CodexDeviceHostKeyMismatchBanner(mismatch: mismatch) {
                    deviceChannel.trustUpdatedHostKeyAndReconnect()
                }
            }

            // Center content
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let notice = store.accountNotice {
                        AccountNoticeBanner(message: notice) {
                            store.dismissAccountNotice()
                        }
                    }
                    if let storeError = store.error {
                        ErrorBannerView(
                            message: storeError,
                            onRetry: { Task { await store.refresh() } },
                            onDismiss: { store.error = nil }
                        )
                    }
                    if let selectedDevice {
                        if selectedDevice.online {
                            if let observerError = observer.error {
                                ErrorBannerView(message: observerError, onRetry: { deviceChannel.forceReconnect(); observer.probeNow() })
                            }
                            if observer.isSyncingSnapshot && !observer.hasReceivedInitialSnapshot {
                                HStack(spacing: 8) {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(Theme.textSecondary)
                                    Text(deviceChannel.state == .connecting
                                         ? deviceChannel.stage.localizedDescription
                                         : String(localized: "Syncing threads…"))
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(Theme.textSecondary)
                                    Spacer()
                                    if deviceChannel.state == .connecting || observer.connectionPhase == .reconnecting {
                                        Button("Reconnect") {
                                            deviceChannel.forceReconnect()
                                        }
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Theme.accentForeground)
                                        .buttonStyle(.plain)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 9)
                                .background(Theme.surface)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .stroke(Theme.border, lineWidth: 1)
                                )
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            welcomeHero
                            if !activeAgents.isEmpty {
                                activeThreadsQuickList
                            }
                        } else {
                            offlineMacState(selectedDevice)
                        }
                    } else {
                        macSelectionState
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 20)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if composerFocused {
                    composerFocused = false
                }
                UIApplication.shared.sendAction(
                    #selector(UIResponder.resignFirstResponder),
                    to: nil,
                    from: nil,
                    for: nil
                )
            }
            .scrollDismissesKeyboard(.interactively)

            // Floating Codex New-Thread Composer
            if let selectedDevice, selectedDevice.online {
                let completion = inlineCompletions
                let history = followUpStore.history(
                    deviceID: selectedDevice.id,
                    sessionID: Self.historySessionID
                )

                VStack(alignment: .leading, spacing: 8) {
                    if let launchError {
                        ErrorBannerView(message: launchError, onDismiss: { self.launchError = nil })
                    }

                    if !resumeSessionID.isEmpty {
                        HStack(spacing: 7) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                            Text(
                                String(
                                    format: String(localized: "Resuming: %@"),
                                    resumeSessionTitle.isEmpty ? resumeSessionID : resumeSessionTitle
                                )
                            )
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            Spacer(minLength: 4)
                            Button {
                                resumeSessionID = ""
                                resumeSessionTitle = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 13))
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("Clear resumed session"))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Theme.accent.opacity(0.10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Theme.accent.opacity(0.28), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }

                    CodexComposerView(
                        text: $taskText,
                        placeholder: resumeSessionID.isEmpty
                            ? String(localized: "What should we build next?")
                            : String(localized: "Optional follow-up to resume…"),
                        isFocused: $composerFocused,
                        isEffectivelyOffline: false,
                        isSending: launching,
                        isAgentRunning: false,
                        isStopping: false,
                        canSend: canLaunch,
                        supportsAttachments: true,
                        isLoadingAttachment: attachmentCoordinator.isPreparing,
                        selectedSkill: selectedSkill,
                        attachments: attachmentCoordinator.attachments,
                        transferSummary: attachmentCoordinator.transferSummary,
                        completionHeader: completion.header,
                        completionItems: completion.items,
                        supportsBotMentions: !mentionableBots.isEmpty,
                        recentPrompts: history,
                        isDictationListening: dictation.isListening,
                        caretUTF16: $caretUTF16,
                        requestedCaretUTF16: $requestedCaretUTF16,
                        onRemoveSkill: { selectedSkill = nil },
                        onOpenSkills: { showingSkills = true },
                        onOpenSlashCommands: { showingCommands = true },
                        onOpenQuickCommands: { showingQuickCommands = true },
                        onOpenPhotoPicker: { showingPhotoPicker = true },
                        onOpenFilePicker: { showingFileImporter = true },
                        onOpenCamera: { showingCameraPicker = true },
                        onPasteImage: { image in
                            Task { await attachUIImage(image) }
                        },
                        onInsertTrigger: { token in
                            insertInlineTrigger(token, deviceID: selectedDevice.id)
                        },
                        onSelectRecentPrompt: { prompt in
                            taskText = prompt
                            let end = (prompt as NSString).length
                            caretUTF16 = end
                            requestedCaretUTF16 = end
                            composerFocused = true
                        },
                        onSelectCompletion: { item in
                            acceptInlineCompletion(item)
                        },
                        onDismissCompletion: {
                            activeTrigger = nil
                        },
                        onAnnotateAttachment: { target in
                            if target.isImage && target.previewImage != nil {
                                annotatingAttachment = target
                            }
                        },
                        onRetryAttachment: { id in
                            attachmentCoordinator.retryUpload(
                                id: id,
                                api: store.api,
                                deviceID: selectedDevice.id,
                                transportMode: store.mode
                            )
                        },
                        onRetryFailedAttachments: {
                            attachmentCoordinator.retryAllFailed(
                                api: store.api,
                                deviceID: selectedDevice.id,
                                transportMode: store.mode
                            )
                        },
                        onCancelUploads: {
                            attachmentCoordinator.cancelActiveUploads()
                        },
                        onRemoveAttachment: { id in
                            attachmentCoordinator.remove(id: id)
                        },
                        onHistoryUp: {
                            handleHistoryUp(deviceID: selectedDevice.id)
                        },
                        onHistoryDown: {
                            handleHistoryDown(deviceID: selectedDevice.id)
                        },
                        onToggleDictation: {
                            registerNewThreadDictationHandler()
                            composerFocused = true
                            dictation.toggle()
                        },
                        onSend: {
                            composerFocused = false
                            Task { await launch(deviceID: selectedDevice.id) }
                        },
                        leadingChips: {
                            workspaceChip(deviceID: selectedDevice.id)
                            agentChip
                            if let selectedAgent,
                               selectedAgent.models.contains(where: { !$0.id.isEmpty }) {
                                modelChip(selectedAgent)
                            }
                            if !availableLaunchEffortOptions.isEmpty {
                                effortChip
                            }
                            modeChip
                            if RemoteAgent.supportsSessionResume(agentID: agentID)
                                || !sessions.isEmpty
                                || loadingSessions {
                                resumeSessionChip(deviceID: selectedDevice.id)
                            }
                        }
                    )
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)
                .padding(.bottom, 10)
                .background(Theme.bg)
            }
        }
        .photosPicker(
            isPresented: $showingPhotoPicker,
            selection: $selectedPhotos,
            maxSelectionCount: max(1, attachmentCoordinator.remainingSlots),
            matching: .any(of: [.images, .videos])
        )
        .fileImporter(
            isPresented: $showingFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                Task { await loadFileAttachments(from: urls) }
            case .failure:
                launchError = String(localized: "Some selected files could not be attached.")
                MobileHaptics.warning()
            }
        }
        .fullScreenCover(isPresented: $showingCameraPicker) {
            CodexCameraImagePicker { captured in
                Task { await attachUIImage(captured) }
            }
            .ignoresSafeArea()
        }
        .task {
            selectCatalogDefaults()
            applyInitialResumeSelectionIfNeeded()
        }
        .task(id: sessionQueryKey) { await loadSessions() }
        .onChange(of: initialCwd) { _, nextCwd in
            if let nextCwd, !nextCwd.isEmpty {
                cwd = nextCwd
            }
        }
        .onChange(of: cwd) { _, nextCwd in
            let workspace: String? = nextCwd.isEmpty ? nil : nextCwd
            if let selectedSkill, !selectedSkill.isAvailable(in: workspace) {
                self.selectedSkill = nil
            }
            if case .fileMention = activeTrigger, let deviceID = store.selectedDeviceID {
                ensureWorkspaceFilesLoaded(deviceID: deviceID)
            }
        }
        .onChange(of: initialResumeSelection) { _, _ in
            applyInitialResumeSelectionIfNeeded()
        }
        .onChange(of: catalog) { _, _ in
            selectCatalogDefaults()
            applyInitialResumeSelectionIfNeeded()
        }
        .onChange(of: agentID) { _, _ in
            if !modelID.isEmpty,
               selectedAgent?.models.contains(where: { $0.id == modelID }) != true {
                modelID = ""
            }
            if let eff = reasoningEffort, !availableLaunchEffortOptions.contains(eff) {
                reasoningEffort = nil
            }
            updateInlineTrigger(text: taskText, caret: caretUTF16)
        }
        .onChange(of: modelID) { _, _ in
            if let eff = reasoningEffort, !availableLaunchEffortOptions.contains(eff) {
                reasoningEffort = nil
            }
        }
        .onChange(of: selectedPhotos) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            selectedPhotos = []
            Task { await loadAttachments(from: picked) }
        }
        .onChange(of: taskText) { _, newValue in
            updateInlineTrigger(text: newValue, caret: caretUTF16)
        }
        .onChange(of: caretUTF16) { _, newCaret in
            updateInlineTrigger(text: taskText, caret: newCaret)
        }
        .onAppear {
            registerNewThreadDictationHandler()
            syncMentionableBots()
        }
        .onChange(of: store.selectedDeviceID) { _, nextDeviceID in
            syncMentionableBots(deviceID: nextDeviceID)
        }
        .onReceive(store.bots.$botProfiles.removeDuplicates()) { _ in
            syncMentionableBots()
        }
        .onReceive(store.bots.$selectedDeviceID.removeDuplicates()) { _ in
            syncMentionableBots()
        }
        .onReceive(store.bots.$loading.removeDuplicates()) { _ in
            syncMentionableBots()
        }
        .onReceive(store.bots.$snapshot.map { $0?.supportsBots }.removeDuplicates()) { _ in
            syncMentionableBots()
        }
        .onChange(of: dictation.error) { _, newError in
            if let newError, !newError.isEmpty {
                launchError = newError
            }
        }
        .onDisappear {
            dictation.unregisterInsertHandler(dictationToken)
            dictationToken = nil
            workspaceFilesTask?.cancel()
            workspaceFilesTask = nil
            botProfilesRefreshTask?.cancel()
            botProfilesRefreshTask = nil
        }
        .sheet(isPresented: $showingDirectoryBrowser) {
            if let deviceID = store.selectedDeviceID {
                NavigationStack {
                    AgentDirectoryBrowserView(store: store, deviceID: deviceID) { path in
                        cwd = path
                    }
                }
            }
        }
        .sheet(isPresented: $showingSkills) {
            SkillPickerSheet(skills: availableSkills) { skill in
                selectedSkill = skill
                showingSkills = false
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingCommands) {
            SlashCommandPickerSheet(commands: slashCommands) { command in
                taskText = AgentSlashCommandPrompt.inserting(commandName: command.name, into: taskText)
                selectedSkill = nil
                showingCommands = false
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingQuickCommands) {
            if let deviceID = store.selectedDeviceID {
                QuickCommandsSheet(
                    store: store,
                    deviceID: deviceID,
                    preferredKind: .prompt,
                    cwd: cwd.isEmpty ? nil : cwd
                ) { command in
                    let trimmed = taskText.trimmingCharacters(in: .whitespacesAndNewlines)
                    taskText = trimmed.isEmpty ? command.body : "\(taskText)\n\(command.body)"
                }
            }
        }
        .sheet(item: $annotatingAttachment) { target in
            if let sourceImage = target.previewImage {
                ImagePinAnnotatorView(sourceImage: sourceImage) { annotatedImage, items in
                    Task {
                        do {
                            let result = try await AgentImageAttachmentProcessor.processUIImage(annotatedImage)
                            attachmentCoordinator.updateAnnotation(
                                id: target.id,
                                attachment: result.attachment,
                                previewImage: result.preview,
                                prompt: "annotated"
                            )
                        } catch {
                            self.launchError = String(localized: "The annotated image could not be compressed.")
                        }
                        taskText = MobileImageAnnotationPromptFormatter.appendingNotes(
                            items,
                            to: taskText
                        )
                    }
                }
            }
        }
    }

    // MARK: - Welcome & Active Threads

    private var welcomeHero: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 24)
            Image(systemName: "terminal.fill")
                .font(.system(size: 32, weight: .regular))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 58, height: 58)
                .background(Theme.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Theme.border, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

            VStack(spacing: 5) {
                Text("Start a new thread")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                if !cwd.isEmpty {
                    Text(cwd)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }

            if catalog.agents.isEmpty && observer.hasReceivedInitialSnapshot {
                if let device = selectedDevice,
                   device.online,
                   (device.capabilities?.contains("bots_v1") == true
                       || device.capabilities?.contains("adeck_daemon_v1") == true) {
                    VStack(spacing: 12) {
                        Text("Headless AdeckDaemon connected. Interactive terminal Agents require Adeck on desktop; you can use Bots, Files, or History now.")
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 12)

                        Button {
                            onOpenBots(device.id)
                            MobileHaptics.light()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "sparkles")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("Open Bots")
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                            .foregroundStyle(Theme.accentForeground)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                            .overlay(
                                Capsule().stroke(Theme.accent.opacity(0.28), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("headless-open-bots-button")
                    }
                    .padding(.top, 4)
                } else {
                    Text("No Agent CLIs detected on this remote host.")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.top, 4)
                }
            } else if let device = selectedDevice,
                      device.online,
                      catalog.agents.contains(where: { RemoteAgent.supportsSessionResume(agentID: $0.id) }) {
                Button {
                    onOpenHistoryResume(device.id, cwd.isEmpty ? nil : cwd, nil)
                    MobileHaptics.light()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Resume Historical Session")
                            .font(.system(size: 12.5, weight: .semibold))
                    }
                    .foregroundStyle(Theme.accentForeground)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 7)
                    .background(Theme.accent.opacity(0.12), in: Capsule())
                    .overlay(
                        Capsule().stroke(Theme.accent.opacity(0.28), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 8)
    }

    private var activeThreadsQuickList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Active Threads")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .textCase(.uppercase)
                Spacer()
                Button("All threads") {
                    onOpenDrawer()
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Theme.textTertiary)
                .buttonStyle(.plain)
            }

            VStack(spacing: 0) {
                ForEach(Array(activeAgents.prefix(4).enumerated()), id: \.element.id) { index, agent in
                    Button {
                        onSelectThread(agent.id)
                    } label: {
                        HStack(spacing: 10) {
                            if agent.status.needsAttention {
                                Circle()
                                    .fill(Theme.attention)
                                    .frame(width: 8, height: 8)
                            } else {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(Theme.textSecondary)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: codexDisplayTitle(for: agent))
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(1)
                                HStack(spacing: 5) {
                                    if !agent.workspaceName.isEmpty {
                                        Text(agent.workspaceName)
                                        Text("·")
                                    }
                                    Text(agent.display_name)
                                    if let activity = agent.currentActivitySummary {
                                        Text("·")
                                        Text(activity).lineLimit(1)
                                    }
                                }
                                .font(.system(size: 11.5))
                                .foregroundStyle(Theme.textTertiary)
                                .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < min(activeAgents.count, 4) - 1 {
                        Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 32)
                    }
                }
            }
            .background(Theme.surface)
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Theme.border, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func offlineMacState(_ device: RemoteDevice) -> some View {
        let savedCount = observer.savedSessions.filter { $0.deviceID == device.id }.count
        return VStack(spacing: 14) {
            ContentUnavailableView(
                "Remote host offline",
                systemImage: "server.rack",
                description: Text(
                    savedCount > 0
                        ? String(localized: "Live controls are unavailable, but you can browse saved sessions or open Bots.")
                        : String(localized: "Agent controls are unavailable, but you can still open Bots.")
                )
            )
            .foregroundStyle(Theme.textSecondary)
            .padding(.top, 50)

            if savedCount > 0 {
                Button {
                    onOpenDrawer()
                } label: {
                    Label("Browse Saved History", systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(PrimaryButtonStyle())
                .frame(maxWidth: 240)
            }

            Button {
                onOpenBots(device.id)
            } label: {
                Label("Open Bots", systemImage: "sparkles")
            }
            .buttonStyle(PrimaryButtonStyle())
            .frame(maxWidth: 240)
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var macSelectionState: some View {
        if !store.hasLoadedDevices && store.devices.isEmpty {
            VStack(spacing: 12) {
                ProgressView().tint(Theme.textSecondary)
                Text("Loading remote hosts…")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 80)
        } else if onlineDevices.isEmpty {
            VStack(spacing: 16) {
                ContentUnavailableView(
                    "No remote hosts available",
                    systemImage: "server.rack",
                    description: Text("Bring a signed-in remote host online, then refresh to connect.")
                )
                .foregroundStyle(Theme.textSecondary)
                .padding(.top, 60)

                Button {
                    Task { await store.refresh() }
                } label: {
                    HStack(spacing: 8) {
                        if store.isLoadingDevices {
                            ProgressView().controlSize(.small).tint(Theme.primaryActionForeground)
                        }
                        Text("Refresh")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(store.isLoadingDevices)
                .frame(maxWidth: 200)
            }
            .frame(maxWidth: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Text("Connect to a remote host")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Select a remote host to browse projects and run threads on it.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(Theme.textSecondary)

                ForEach(onlineDevices) { device in
                    Button {
                        store.selectedDeviceID = device.id
                        MobileHaptics.selection()
                    } label: {
                        HStack(spacing: 12) {
                            IconTile(
                                systemName: "desktopcomputer",
                                size: 40,
                                cornerRadius: 12,
                                color: Theme.textPrimary,
                                fill: Theme.surfaceRaised
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Theme.textPrimary)
                                Text("Online")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Theme.success)
                            }
                            Spacer()
                            Image(systemName: "arrow.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary)
                        }
                        .padding(14)
                        .card(cornerRadius: 14)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 20)
        }
    }

    // MARK: - Composer Configuration Chips

    private func workspaceChip(deviceID: String) -> some View {
        Menu {
            if !catalog.common_project_directories.isEmpty {
                Section("Common Projects") {
                    ForEach(catalog.common_project_directories.prefix(6)) { project in
                        Button {
                            if cwd != project.path {
                                resumeSessionID = ""
                                resumeSessionTitle = ""
                            }
                            cwd = project.path
                        } label: {
                            let label = URL(fileURLWithPath: project.path).lastPathComponent
                            if cwd == project.path {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                }
            } else if !catalog.workspaces.isEmpty {
                Section("Workspaces") {
                    ForEach(catalog.workspaces.prefix(6), id: \.self) { path in
                        Button {
                            if cwd != path {
                                resumeSessionID = ""
                                resumeSessionTitle = ""
                            }
                            cwd = path
                        } label: {
                            let label = URL(fileURLWithPath: path).lastPathComponent
                            if cwd == path {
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
                showingDirectoryBrowser = true
            } label: {
                Label("Browse…", systemImage: "folder")
            }
        } label: {
            CodexComposerChipLabel(icon: "folder", text: cwdDisplayName, showChevron: true)
        }
    }

    private var agentChip: some View {
        Menu {
            ForEach(catalog.agents) { option in
                Button {
                    if agentID != option.id {
                        resumeSessionID = ""
                        resumeSessionTitle = ""
                    }
                    agentID = option.id
                } label: {
                    if option.id == agentID {
                        Label(option.display_name, systemImage: "checkmark")
                    } else {
                        Text(option.display_name)
                    }
                }
            }
        } label: {
            CodexComposerChipLabel(
                icon: "sparkles",
                text: selectedAgent?.display_name ?? String(localized: "Agent"),
                showChevron: true
            )
        }
    }

    private func modelChip(_ agent: RemoteAgentCatalogAgent) -> some View {
        let explicitModels = agent.models.filter { !$0.id.isEmpty }
        let selectedModelName = explicitModels.first(where: { $0.id == modelID })?.display_name
            ?? String(localized: "Default")
        return Menu {
            Button {
                modelID = ""
            } label: {
                if modelID.isEmpty {
                    Label("CLI default", systemImage: "checkmark")
                } else {
                    Text("CLI default")
                }
            }
            ForEach(explicitModels) { model in
                Button {
                    modelID = model.id
                } label: {
                    if model.id == modelID {
                        Label(model.display_name, systemImage: "checkmark")
                    } else {
                        Text(model.display_name)
                    }
                }
            }
        } label: {
            CodexComposerChipLabel(icon: "cpu", text: selectedModelName, showChevron: true)
        }
    }

    private var effortChip: some View {
        Menu {
            Button {
                reasoningEffort = nil
            } label: {
                if reasoningEffort == nil {
                    Label("CLI default", systemImage: "checkmark")
                } else {
                    Text("CLI default")
                }
            }
            ForEach(availableLaunchEffortOptions) { effort in
                Button {
                    reasoningEffort = effort
                } label: {
                    if reasoningEffort == effort {
                        Label(effort.localizedTitle, systemImage: "checkmark")
                    } else {
                        Text(effort.localizedTitle)
                    }
                }
            }
        } label: {
            CodexComposerChipLabel(
                icon: "bolt",
                text: reasoningEffort?.localizedTitle ?? String(localized: "Thinking Depth"),
                showChevron: true,
                tint: reasoningEffort != nil ? Theme.accent : nil
            )
        }
    }

    private var modeChip: some View {
        let modeTitle: String = switch mode {
        case "plan": String(localized: "Plan")
        case "chat": String(localized: "Chat")
        default: String(localized: "Auto")
        }
        return Menu {
            Button { mode = "default" } label: {
                mode == "default" ? Label("Autonomous", systemImage: "checkmark") : Label("Autonomous", systemImage: "bolt")
            }
            Button { mode = "plan" } label: {
                mode == "plan" ? Label("Plan first", systemImage: "checkmark") : Label("Plan first", systemImage: "list.bullet.clipboard")
            }
            Button { mode = "chat" } label: {
                mode == "chat" ? Label("Chat only", systemImage: "checkmark") : Label("Chat only", systemImage: "bubble.left")
            }
        } label: {
            CodexComposerChipLabel(icon: "slider.horizontal.3", text: modeTitle, showChevron: true)
        }
    }

    private func resumeSessionChip(deviceID: String) -> some View {
        Menu {
            Button {
                resumeSessionID = ""
                resumeSessionTitle = ""
            } label: {
                if resumeSessionID.isEmpty {
                    Label("New session", systemImage: "checkmark")
                } else {
                    Text("New session")
                }
            }
            if !sessions.isEmpty {
                Section(String(localized: "Recent Sessions")) {
                    ForEach(sessions.prefix(8)) { session in
                        Button {
                            resumeSessionID = session.id
                            resumeSessionTitle = session.title.isEmpty ? session.id : session.title
                        } label: {
                            let title = session.title.isEmpty ? session.id : session.title
                            if resumeSessionID == session.id {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Text(title)
                            }
                        }
                    }
                }
            }
            Divider()
            Button {
                onOpenHistoryResume(deviceID, cwd.isEmpty ? nil : cwd, agentID.isEmpty ? nil : agentID)
            } label: {
                Label("Browse All History…", systemImage: "clock.arrow.circlepath")
            }
        } label: {
            CodexComposerChipLabel(
                icon: "clock.arrow.circlepath",
                text: resumeSessionID.isEmpty ? String(localized: "Resume") : String(localized: "Resuming"),
                showChevron: true,
                tint: resumeSessionID.isEmpty ? nil : Theme.accent
            )
        }
    }

    // MARK: - Launch Helpers

    private var sessionQueryKey: String {
        [store.selectedDeviceID ?? "", agentID, cwd].joined(separator: "\u{1f}")
    }

    private func selectCatalogDefaults() {
        if !catalog.agents.contains(where: { $0.id == agentID }) {
            agentID = catalog.agents.first?.id ?? ""
            modelID = ""
        }
        if cwd.isEmpty {
            cwd = initialCwd?.isEmpty == false ? (initialCwd ?? "") : preferredAgentDirectory(in: catalog)
        }
    }

    private func applyInitialResumeSelectionIfNeeded() {
        guard let pending = initialResumeSelection else { return }
        cwd = pending.cwd
        agentID = pending.agentID
        resumeSessionID = pending.session.id
        resumeSessionTitle = pending.displayTitle
        onConsumeInitialResumeSelection()
    }

    private func loadSessions() async {
        let preservedID = resumeSessionID
        let preservedTitle = resumeSessionTitle
        sessions = []
        guard let deviceID = store.selectedDeviceID, !agentID.isEmpty, !cwd.isEmpty else {
            resumeSessionID = ""
            resumeSessionTitle = ""
            return
        }
        let query = sessionQueryKey
        loadingSessions = true
        defer {
            if sessionQueryKey == query {
                loadingSessions = false
            }
        }
        do {
            let loaded = try await observer.sessions(deviceID: deviceID, agentID: agentID, cwd: cwd)
            guard !Task.isCancelled, sessionQueryKey == query else { return }
            sessions = loaded
            if !preservedID.isEmpty && !loaded.contains(where: { $0.id == preservedID }) {
                resumeSessionID = ""
                resumeSessionTitle = ""
            } else if !preservedID.isEmpty {
                resumeSessionID = preservedID
                resumeSessionTitle = preservedTitle
            }
        } catch {
            // Silently keep "New session" available if session listing fails.
        }
    }

    // MARK: - Composer Attachments, Inline Triggers & History

    private func updateInlineTrigger(text: String, caret: Int) {
        let inputKey = "\(caret)|\(text.utf8.count)|\(text)"
        guard inputKey != lastInlineTriggerInputKey else { return }
        lastInlineTriggerInputKey = inputKey
        let detected = CodexMobileTriggerParser.detect(
            in: text,
            caretUTF16: caret,
            skillPrefix: composerCapabilities.skillPrefix
        )
        if activeTrigger != detected {
            activeTrigger = detected
        }
        if case .fileMention = detected, let deviceID = store.selectedDeviceID {
            ensureBotProfilesLoaded(deviceID: deviceID)
            ensureWorkspaceFilesLoaded(deviceID: deviceID)
        }
    }

    private func syncMentionableBots(deviceID: String? = nil) {
        guard let targetDeviceID = deviceID ?? store.selectedDeviceID,
              store.bots.selectedDeviceID == targetDeviceID,
              store.bots.availability != .unsupported else {
            if !mentionableBots.isEmpty {
                mentionableBots = []
            }
            return
        }
        let next = CodexMobileBotMention.fromProfiles(store.bots.botProfiles)
        if mentionableBots != next {
            mentionableBots = next
        }
    }

    private func ensureBotProfilesLoaded(deviceID: String) {
        syncMentionableBots(deviceID: deviceID)
        guard store.bots.selectedDeviceID == deviceID,
              store.bots.availability != .unsupported else { return }
        if botProfilesRefreshTask != nil { return }
        if let last = lastBotProfilesRefreshAt,
           Date().timeIntervalSince(last) < 30,
           !mentionableBots.isEmpty {
            return
        }
        lastBotProfilesRefreshAt = Date()
        botProfilesRefreshTask = Task {
            defer { botProfilesRefreshTask = nil }
            await store.bots.refreshBotProfiles()
            guard !Task.isCancelled else { return }
            syncMentionableBots(deviceID: deviceID)
        }
    }

    private func ensureWorkspaceFilesLoaded(deviceID: String) {
        guard let api = store.api, !cwd.isEmpty else { return }
        let key = "\(deviceID)::\(cwd)"
        if workspaceFilesLoadedKey == key, !workspaceFiles.isEmpty { return }
        workspaceFilesTask?.cancel()
        workspaceFilesTask = Task {
            let files = await CodexMobileWorkspaceFileCache.shared.fetchFiles(
                api: api,
                deviceID: deviceID,
                cwd: cwd
            )
            guard !Task.isCancelled else { return }
            workspaceFiles = files
            workspaceFilesLoadedKey = key
        }
    }

    private func insertInlineTrigger(_ token: String, deviceID: String) {
        let next: String
        if taskText.isEmpty {
            next = token
        } else if taskText.hasSuffix(" ") || taskText.hasSuffix("\n") {
            next = taskText + token
        } else {
            next = taskText + " " + token
        }
        taskText = next
        let end = (next as NSString).length
        caretUTF16 = end
        requestedCaretUTF16 = end
        composerFocused = true
        updateInlineTrigger(text: next, caret: end)
        if token == "@" {
            ensureWorkspaceFilesLoaded(deviceID: deviceID)
        }
    }

    private func acceptInlineCompletion(_ item: CodexMobileCompletionItem) {
        guard let trigger = activeTrigger else { return }
        let replaced = CodexMobileTriggerParser.replacing(
            trigger: trigger,
            in: taskText,
            with: item.insertionText
        )
        activeTrigger = nil
        taskText = replaced.text
        caretUTF16 = replaced.caretUTF16
        requestedCaretUTF16 = replaced.caretUTF16
        MobileHaptics.light()
    }

    private func handleHistoryUp(deviceID: String) -> Bool {
        let trimmed = taskText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty || historyNavigator.isBrowsing else { return false }
        let history = followUpStore.history(deviceID: deviceID, sessionID: Self.historySessionID)
        guard let recalled = historyNavigator.stepBackward(currentDraft: taskText, history: history) else {
            return false
        }
        taskText = recalled
        let end = (recalled as NSString).length
        caretUTF16 = end
        requestedCaretUTF16 = end
        return true
    }

    private func handleHistoryDown(deviceID: String) -> Bool {
        guard historyNavigator.isBrowsing else { return false }
        let history = followUpStore.history(deviceID: deviceID, sessionID: Self.historySessionID)
        guard let next = historyNavigator.stepForward(history: history) else { return false }
        taskText = next
        let end = (next as NSString).length
        caretUTF16 = end
        requestedCaretUTF16 = end
        return true
    }

    private func loadAttachments(from items: [PhotosPickerItem]) async {
        let deviceID = selectedDevice?.id ?? store.selectedDeviceID ?? ""
        let error = await attachmentCoordinator.loadPhotosAndVideos(
            from: items,
            api: store.api,
            deviceID: deviceID,
            transportMode: store.mode
        )
        launchError = error
    }

    private func loadFileAttachments(from urls: [URL]) async {
        let deviceID = selectedDevice?.id ?? store.selectedDeviceID ?? ""
        let error = await attachmentCoordinator.loadFiles(
            from: urls,
            api: store.api,
            deviceID: deviceID,
            transportMode: store.mode
        )
        launchError = error
    }

    private func attachUIImage(_ image: UIImage) async {
        launchError = await attachmentCoordinator.attachUIImage(image)
    }

    private func registerNewThreadDictationHandler() {
        dictationToken = dictation.registerLiveFieldHandler(
            read: { taskText },
            write: { next in
                taskText = next
                let end = (next as NSString).length
                caretUTF16 = end
                requestedCaretUTF16 = end
            }
        )
    }

    private func launch(deviceID: String) async {
        if dictation.isListening {
            dictation.stop(commit: false, clearOutput: true)
        }
        guard canLaunch,
              !attachmentCoordinator.hasInFlightUploads,
              !attachmentCoordinator.hasFailedUploads else { return }
        launching = true
        defer { launching = false }
        activeTrigger = nil
        historyNavigator.reset()
        let rawDraft = taskText
        let attachmentsToSend = attachmentCoordinator.attachments
        let skillToSend = selectedSkill
        let targetResumeID = resumeSessionID.isEmpty ? nil : resumeSessionID
        let prompt = AgentSkillPrompt.build(
            skillName: skillToSend?.name,
            text: rawDraft,
            imageDefaultText: RemoteAttachmentPromptDefaults.defaultText(
                for: attachmentsToSend.map(\.attachment)
            )
        )
        do {
            onLaunchStarted()
            let actionResult = try await observer.launch(
                deviceID: deviceID,
                agentID: agentID,
                modelID: modelID,
                cwd: cwd,
                task: prompt,
                mode: mode,
                resumeSessionID: targetResumeID,
                reasoningEffort: reasoningEffort?.rawValue,
                allowEmptyTask: targetResumeID != nil && prompt.isEmpty && attachmentsToSend.isEmpty,
                attachments: attachmentsToSend.map(\.attachment)
            )
            if !attachmentsToSend.isEmpty,
               let paths = actionResult.attachment_paths,
               paths.count == attachmentsToSend.count {
                let accountID = store.activeAccountID ?? "default"
                for (path, item) in zip(paths, attachmentsToSend) {
                    guard item.isImage, !item.attachment.data.isEmpty, let preview = item.previewImage else {
                        continue
                    }
                    MobileImagePipeline.shared.seedUploadedImage(
                        accountID: accountID,
                        deviceID: deviceID,
                        path: path,
                        image: preview,
                        data: item.attachment.data,
                        mimeType: item.attachment.mediaType
                    )
                }
            }
            if !rawDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                followUpStore.recordHistory(rawDraft, deviceID: deviceID, sessionID: Self.historySessionID)
            }
            taskText = ""
            resumeSessionID = ""
            resumeSessionTitle = ""
            _ = attachmentCoordinator.consumeReadyAttachmentsForSubmit()
            selectedPhotos = []
            selectedSkill = nil
            launchError = nil
            MobileHaptics.success()
        } catch {
            onLaunchFailed()
            launchError = error.localizedDescription
            MobileHaptics.error()
        }
    }
}

func codexDisplayTitle(for agent: RemoteAgent) -> String {
    let placeholderTitles: Set<String> = ["", "👻", "Terminal", "Adeck"]
    let trimmed = agent.title.trimmingCharacters(in: .whitespacesAndNewlines)
    if !placeholderTitles.contains(trimmed) {
        return trimmed
    }
    let summary = agent.taskSummary.trimmingCharacters(in: .whitespacesAndNewlines)
    if !placeholderTitles.contains(summary) {
        return summary
    }
    return agent.display_name
}

private func codexStatusText(_ status: RemoteAgentStatus) -> String {
    switch status {
    case .idle: String(localized: "Completed")
    case .processing: String(localized: "Thinking")
    case .running: String(localized: "Running")
    case .waitingApproval: String(localized: "Needs approval")
    case .waitingQuestion: String(localized: "Waiting for answer")
    }
}

private func codexStatusColor(_ status: RemoteAgentStatus) -> Color {
    switch status {
    case .idle: Theme.textTertiary
    case .processing, .running: Theme.success
    case .waitingApproval, .waitingQuestion: Theme.attention
    }
}

private struct CodexDeviceHostKeyMismatchBanner: View {
    let mismatch: RemoteHostKeyMismatchInfo
    let onTrustAndReconnect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "lock.trianglebadge.exclamationmark.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.danger)
                Text(String(localized: "Host encryption key changed"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.danger)
                Spacer()
                Button(String(localized: "Trust New Key"), action: onTrustAndReconnect)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Theme.danger)
                    .clipShape(Capsule())
                    .buttonStyle(.plain)
            }
            Text("\(mismatch.pinnedFingerprint) → \(mismatch.receivedFingerprint)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Theme.surfaceDeep)
    }
}
