import AdeckCore
import AdeckHUD
import AppKit
import Foundation

/// Selectable ambient context attachments shown as toggleable chips in AI mode.
enum ALContextAttachment: String, CaseIterable, Identifiable, Hashable, Sendable {
    case selection
    case clipboard
    case terminal

    var id: String { rawValue }

    var label: String {
        switch self {
        case .selection: return String(localized: "Selection")
        case .clipboard: return String(localized: "Clipboard")
        case .terminal: return String(localized: "Terminal")
        }
    }

    var systemImage: String {
        switch self {
        case .selection: return "text.cursor"
        case .clipboard: return "doc.on.clipboard"
        case .terminal: return "terminal"
        }
    }
}

/// `@` context mentions offered inline in the root search bar (symmetric with `/` skills).
enum ALContextMention: String, CaseIterable, Identifiable, Sendable {
    case terminal
    case clipboard
    case selection
    case git

    var id: String { rawValue }

    var token: String { "@\(rawValue)" }

    var title: String {
        switch self {
        case .terminal: return "@terminal"
        case .clipboard: return "@clipboard"
        case .selection: return "@selection"
        case .git: return "@git"
        }
    }

    var subtitle: String {
        switch self {
        case .terminal: return String(localized: "Attach active terminal context & directory")
        case .clipboard: return String(localized: "Attach current clipboard text")
        case .selection: return String(localized: "Attach selected text from active app")
        case .git: return String(localized: "Attach current git branch & status")
        }
    }

    var systemImage: String {
        switch self {
        case .terminal: return "terminal"
        case .clipboard: return "doc.on.clipboard"
        case .selection: return "text.cursor"
        case .git: return "arrow.triangle.branch"
        }
    }

    var attachment: ALContextAttachment? {
        switch self {
        case .terminal: return .terminal
        case .clipboard: return .clipboard
        case .selection: return .selection
        case .git: return nil
        }
    }
}

/// Hashable live status projection for `ALItem` rows backed by `AgentBrandIcon`.
enum ALLiveAgentStatus: String, Hashable, Sendable {
    case idle
    case running
    case waitingApproval
    case waitingQuestion
    case errored

    var agentStatus: AgentStatus {
        switch self {
        case .idle: return .idle
        case .running: return .running
        case .waitingApproval: return .waitingApproval
        case .waitingQuestion: return .waitingQuestion
        case .errored: return .errored
        }
    }

    init(from status: AgentStatus) {
        switch status {
        case .idle: self = .idle
        case .running, .processing: self = .running
        case .waitingApproval: self = .waitingApproval
        case .waitingQuestion: self = .waitingQuestion
        case .errored: self = .errored
        }
    }

    var shortLabel: String {
        switch self {
        case .running: return String(localized: "Running")
        case .waitingApproval, .waitingQuestion: return String(localized: "Waiting")
        case .errored: return String(localized: "Error")
        case .idle: return String(localized: "Idle")
        }
    }
}

/// Disambiguated snapshot of a live Adeck terminal surface or running CLI Agent,
/// backed directly by `BaseTerminalController.allLive`, `AdeckHUDManager`, and
/// `RemoteAccessController`.
struct ALLiveSessionEntry: Identifiable, Hashable {
    let surfaceID: String
    let title: String
    let subtitle: String
    let workspace: String
    let isAgent: Bool
    let agentSource: String?
    let agentStatus: ALLiveAgentStatus?
    let statusLabel: String
    let searchFields: [String]

    var id: String { surfaceID }

    func asItem(relevanceScore: Int? = nil) -> ALItem {
        ALItem(
            id: "live-terminal:\(surfaceID)",
            kind: .liveTerminal,
            title: title,
            subtitle: subtitle,
            systemImage: isAgent ? "cpu" : "terminal",
            accentColor: isAgent ? .purple : .blue,
            payload: surfaceID,
            category: statusLabel.isEmpty ? nil : statusLabel,
            relevanceScore: relevanceScore,
            agentSource: agentSource,
            agentBadgeStatus: agentStatus
        )
    }
}

@MainActor
enum ALLiveSessions {
    static let focusTerminalNotification = Notification.Name("dev.adeck.mac.focusTerminalSurface")

    struct ResolvedAgentIdentity: Equatable, Sendable {
        let sourceID: String
        let displayName: String
        let status: ALLiveAgentStatus?
    }

    /// Pure agent identity resolver used by `snapshot()` and unit tests.
    /// Priority: canonical HUD session -> visual streaming binding -> remote
    /// daemon metadata -> foreground CLI / restored session -> Cursor CLI
    /// native terminal title suffix (`" - ✅ Ready"`, `" - ⏳ Working ..."`).
    nonisolated static func resolveAgentIdentity(
        hudSource: String?,
        hudStatus: AgentStatus?,
        streamingSourceID: String?,
        streamingDisplayName: String?,
        streamingIsRunning: Bool?,
        remoteSource: String?,
        remoteDisplayName: String?,
        remoteStatus: String?,
        foregroundAgentID: String?,
        restoredAgentID: String?,
        surfaceTitle: String
    ) -> ResolvedAgentIdentity? {
        if let hudSource, !hudSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let resolved = AgentSessionRecord.source(forSessionSource: hudSource)
            return ResolvedAgentIdentity(
                sourceID: resolved.id,
                displayName: resolved.displayName,
                status: hudStatus.map(ALLiveAgentStatus.init(from:))
            )
        }

        if let streamingSourceID, !streamingSourceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let resolved = AgentSessionRecord.source(forSessionSource: streamingSourceID)
            let name = (streamingDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? resolved.displayName
            return ResolvedAgentIdentity(
                sourceID: resolved.id,
                displayName: name,
                status: (streamingIsRunning == true) ? .running : .idle
            )
        }

        let trimmedRemoteSource = remoteSource?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedRemoteName = remoteDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedRemoteSource.isEmpty || !trimmedRemoteName.isEmpty {
            let raw = !trimmedRemoteSource.isEmpty ? trimmedRemoteSource : trimmedRemoteName
            let resolved = AgentSessionRecord.source(forSessionSource: raw)
            return ResolvedAgentIdentity(
                sourceID: resolved.id,
                displayName: trimmedRemoteName.isEmpty ? resolved.displayName : trimmedRemoteName,
                status: parseRemoteStatus(remoteStatus)
            )
        }

        if let foregroundAgentID, !foregroundAgentID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let resolved = AgentSessionRecord.source(forSessionSource: foregroundAgentID)
            return ResolvedAgentIdentity(
                sourceID: resolved.id,
                displayName: resolved.displayName,
                status: inferCursorNativeTitleStatus(surfaceTitle)
            )
        }

        if let restoredAgentID, !restoredAgentID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let resolved = AgentSessionRecord.source(forSessionSource: restoredAgentID)
            return ResolvedAgentIdentity(
                sourceID: resolved.id,
                displayName: resolved.displayName,
                status: inferCursorNativeTitleStatus(surfaceTitle)
            )
        }

        if surfaceTitle.hasTrailingNativeAgentStatus {
            let resolved = AgentSessionRecord.source(forSessionSource: "cursor")
            return ResolvedAgentIdentity(
                sourceID: resolved.id,
                displayName: resolved.displayName,
                status: inferCursorNativeTitleStatus(surfaceTitle)
            )
        }

        return nil
    }

    private nonisolated static func parseRemoteStatus(_ raw: String?) -> ALLiveAgentStatus? {
        switch (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "running", "working", "thinking", "processing":
            return .running
        case "waiting", "approval", "needs_attention", "permission":
            return .waitingApproval
        case "question":
            return .waitingQuestion
        case "error", "errored", "failed":
            return .errored
        case "idle":
            return .idle
        default:
            return nil
        }
    }

    private nonisolated static func inferCursorNativeTitleStatus(_ title: String) -> ALLiveAgentStatus? {
        guard title.hasTrailingNativeAgentStatus else { return nil }
        if title.contains("Waiting for confirmation") || title.contains("🔐") {
            return .waitingApproval
        }
        if title.contains("Waiting for you") || title.contains("❓") {
            return .waitingQuestion
        }
        if title.contains("Ready") || title.contains("✅") {
            return .idle
        }
        return .running
    }

    static func snapshot() -> [ALLiveSessionEntry] {
        var agentMetaBySurfaceID: [String: [String: Any]] = [:]
        for item in RemoteAccessController.shared.adeckDaemonItems {
            if let sid = item["surface_id"] as? String ?? item["id"] as? String {
                agentMetaBySurfaceID[sid] = item
            }
        }

        let liveControllers = BaseTerminalController.allLive.filter { !($0 is ALController) }
        let groupIDs = Set(
            liveControllers
                .flatMap(\.allManagedSurfaces)
                .compactMap { $0.surfaceModel?.foregroundPID }
        )
        let processGroups = groupIDs.isEmpty
            ? [:]
            : Ghostty.Surface.processIdentitiesByGroup(groupIDs)

        var entries: [ALLiveSessionEntry] = []
        var seen = Set<String>()
        for controller in liveControllers {
            let streamingBinding: VisualAgentStreamingSessionBinding? = {
                if case .streamingSession(let binding) = controller.visualAgentPresentation {
                    return binding
                }
                return nil
            }()
            for surface in controller.allManagedSurfaces {
                let sid = surface.id.uuidString
                guard seen.insert(sid).inserted else { continue }
                let cwd = surface.effectivePwd ?? ""
                let folder = cwd.isEmpty ? "" : URL(fileURLWithPath: cwd).lastPathComponent
                let branch = ALSnippetPlaceholderEngine.gitBranch(in: cwd)
                let surfaceTitle = surface.title.trimmingCharacters(in: .whitespacesAndNewlines)

                let hudMatch = AdeckHUDManager.shared.session(forSurfaceId: sid)
                let agentMeta = agentMetaBySurfaceID[sid]
                let fgProcesses = surface.surfaceModel?.foregroundPID.flatMap { processGroups[$0] } ?? []
                let extractedForegroundAgent = AgentLaunchFlagsExtractor.extract(from: fgProcesses)?.agentID
                let restoredAgentID = (surface.restoredAgentSession?.wasAgentRunningAtSave == true)
                    ? surface.restoredAgentSession?.agentID
                    : nil
                let applicableStreaming: VisualAgentStreamingSessionBinding? =
                    (controller.focusedSurface === surface || controller.allManagedSurfaces.count == 1)
                        ? streamingBinding
                        : nil

                let identity = resolveAgentIdentity(
                    hudSource: hudMatch?.session.source,
                    hudStatus: hudMatch?.session.status,
                    streamingSourceID: applicableStreaming?.sourceID,
                    streamingDisplayName: applicableStreaming?.displayName,
                    streamingIsRunning: applicableStreaming?.isRunning,
                    remoteSource: agentMeta?["source"] as? String,
                    remoteDisplayName: agentMeta?["display_name"] as? String,
                    remoteStatus: agentMeta?["status"] as? String,
                    foregroundAgentID: extractedForegroundAgent,
                    restoredAgentID: restoredAgentID,
                    surfaceTitle: surfaceTitle
                )

                let isAgent = identity != nil
                let agentName = identity?.displayName ?? ""
                let agentTitle: String
                if let hudMatch {
                    let source = AgentSessionRecord.source(forSessionSource: hudMatch.session.source)
                    let sessionID = hudMatch.session.displaySessionId(sessionId: hudMatch.sessionId)
                    agentTitle = AgentTargetLabelFormatter.resolvedSessionTitle(
                        sourceID: source.id,
                        sessionID: sessionID,
                        session: hudMatch.session,
                        controllerTitleOverride: controller.titleOverride,
                        surfaceTitle: surfaceTitle
                    ) ?? ""
                } else if let streamingTitle = applicableStreaming?.title?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !streamingTitle.isEmpty {
                    agentTitle = streamingTitle
                } else {
                    agentTitle = (agentMeta?["title"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                }

                let primaryTitle: String
                if !agentTitle.isEmpty {
                    primaryTitle = agentTitle
                } else if !surfaceTitle.isEmpty {
                    primaryTitle = surfaceTitle
                } else if !folder.isEmpty {
                    primaryTitle = folder
                } else {
                    primaryTitle = String(localized: "Terminal") + " · " + String(sid.prefix(6))
                }

                var subtitleParts: [String] = []
                if !agentName.isEmpty { subtitleParts.append(agentName) }
                if !folder.isEmpty && folder != primaryTitle { subtitleParts.append(folder) }
                if let branch, !branch.isEmpty { subtitleParts.append(branch) }
                if subtitleParts.isEmpty && !cwd.isEmpty {
                    subtitleParts.append(ALViewModel.displayPath(cwd))
                }

                let statusLabel = identity?.status?.shortLabel ?? ""

                let fields = [primaryTitle, agentName, identity?.sourceID ?? "", folder, branch ?? "", cwd, sid]
                    .filter { !$0.isEmpty }

                entries.append(ALLiveSessionEntry(
                    surfaceID: sid,
                    title: primaryTitle,
                    subtitle: subtitleParts.joined(separator: " · "),
                    workspace: cwd,
                    isAgent: isAgent,
                    agentSource: identity?.sourceID,
                    agentStatus: identity?.status,
                    statusLabel: statusLabel,
                    searchFields: fields
                ))
            }
        }
        return entries
    }

    static func items(matching query: String) -> [ALItem] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let all = snapshot()
        guard !all.isEmpty else { return [] }
        if trimmed.isEmpty {
            // Surface active running agents or up to `alRootMaxLiveItems` active terminals on empty root view.
            let prioritized = all.sorted { lhs, rhs in
                if lhs.isAgent != rhs.isAgent { return lhs.isAgent }
                return false
            }
            return prioritized.prefix(UnifiedSessionSearchEngine.alRootMaxLiveItems).map { $0.asItem() }
        }
        // Strictly cap root-page live matches so sessions never crowd out
        // Applications, Commands, Skills, or Calculator rows.
        return all.compactMap { entry -> (ALItem, Int)? in
            guard let best = entry.searchFields
                .compactMap({ QPSearch.score(query: trimmed, candidate: $0) })
                .max() else { return nil }
            return (entry.asItem(relevanceScore: best), best)
        }
        .sorted { $0.1 > $1.1 }
        .prefix(UnifiedSessionSearchEngine.alRootMaxLiveItems)
        .map(\.0)
    }

    static func focus(surfaceID: String) {
        NotificationCenter.default.post(
            name: focusTerminalNotification,
            object: nil,
            userInfo: ["surfaceId": surfaceID]
        )
    }

    static func controller(forSurfaceID surfaceID: String) -> BaseTerminalController? {
        for controller in BaseTerminalController.allLive {
            if controller is ALController { continue }
            if controller.allManagedSurfaces.contains(where: { $0.id.uuidString == surfaceID }) {
                return controller
            }
        }
        return nil
    }

    static func visualToggleMode(forSurfaceID surfaceID: String) -> VisualAgentTitlebarToggleMode {
        controller(forSurfaceID: surfaceID)?.visualAgentTitlebarToggleMode ?? .hidden
    }

    static func toggleVisualView(forSurfaceID surfaceID: String) {
        DispatchQueue.main.async {
            guard let controller = controller(forSurfaceID: surfaceID) else { return }
            NSApp.activate(ignoringOtherApps: true)
            controller.window?.makeKeyAndOrderFront(nil)
            switch controller.visualAgentTitlebarToggleMode {
            case .canSwitchToTerminal:
                controller.showTerminalCanvas()
            case .canSwitchToVisual:
                _ = controller.toggleVisualAgentAndTerminal()
            case .hidden:
                break
            }
        }
    }
}
