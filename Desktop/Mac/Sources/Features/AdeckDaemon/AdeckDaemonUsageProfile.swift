#if os(macOS)
import Foundation

/// Derives per-workspace Agent habits and recent resumable sessions from local
/// Agent session history so AdeckDaemon can automatically infer which Agent to
/// launch or which session to resume without forcing manual selection.
enum AdeckDaemonUsageProfile {
    struct WorkspaceHabit: Equatable, Sendable {
        let workspace: String
        let runCount: Int
        let preferredAgentID: String
        let lastUsedAt: Date
    }

    struct ResumableSession: Equatable, Sendable {
        let sessionID: String
        let agentID: String
        let displayName: String
        let workspace: String
        let title: String
        let lastModified: Date
        let supportsResume: Bool
        let isRunning: Bool
    }

    struct Snapshot: Equatable, Sendable {
        let globalPreferredAgentID: String?
        let workspaceHabits: [WorkspaceHabit]
        let recentSessions: [ResumableSession]

        static let empty = Snapshot(
            globalPreferredAgentID: nil,
            workspaceHabits: [],
            recentSessions: []
        )

        func preferredAgent(forWorkspace workspace: String) -> String? {
            workspaceHabits.first { $0.workspace == workspace }?.preferredAgentID
                ?? globalPreferredAgentID
        }
    }

    private struct WorkspaceAggregate {
        let workspace: String
        var totalRuns = 0
        var lastUsedAt: Date = .distantPast
        var agentScores: [String: Double] = [:]
    }

    /// Maps `AgentSource.id` (session history providers) to `ALAgent.id`
    /// (headless/interactive launcher catalog) using the shared canonical manifest.
    static func catalogAgentID(fromSourceID sourceID: String) -> String? {
        let canonical = AdeckDaemonAgentClient.canonicalDesktopIDSync(sourceID)
        switch canonical {
        case "claude": return ALAgent.Kind.claude.rawValue
        case "codex": return ALAgent.Kind.codex.rawValue
        case "cursor": return ALAgent.Kind.cursor.rawValue
        case "traecli": return ALAgent.Kind.traeCli.rawValue
        case "gemini": return ALAgent.Kind.gemini.rawValue
        case "agy": return ALAgent.Kind.agy.rawValue
        case "opencode": return ALAgent.Kind.openCode.rawValue
        default: return nil
        }
    }

    static func sourceID(fromCatalogAgentID agentID: String) -> String {
        AdeckDaemonAgentClient.canonicalDesktopIDSync(agentID)
    }

    /// Build a bounded usage profile from local session history.
    static func build(
        from records: [AgentSessionHistoryRecord],
        installedAgentIDs: Set<String>,
        now: Date = Date(),
        workspaceLimit: Int = 10,
        sessionLimit: Int = 12,
        validateDirectories: Bool = true
    ) -> Snapshot {
        guard !records.isEmpty else { return .empty }
        var aggregates: [String: WorkspaceAggregate] = [:]
        var globalAgentScores: [String: Double] = [:]
        var resumable: [ResumableSession] = []

        for item in records {
            guard let agentID = catalogAgentID(fromSourceID: item.record.source.id),
                  installedAgentIDs.isEmpty || installedAgentIDs.contains(agentID) else {
                continue
            }
            guard let workspace = canonicalWorkspace(
                item.directoryPath,
                validateExists: validateDirectories
            ) else { continue }

            // Recency-weighted score: recent runs weigh more heavily than stale ones
            // so switching daily driver tools is picked up naturally.
            let ageDays = max(0, now.timeIntervalSince(item.record.lastModified) / 86_400)
            let weight = 1.0 / (1.0 + ageDays / 7.0)
            globalAgentScores[agentID, default: 0] += weight

            var agg = aggregates[workspace] ?? WorkspaceAggregate(workspace: workspace)
            agg.totalRuns += 1
            agg.lastUsedAt = max(agg.lastUsedAt, item.record.lastModified)
            agg.agentScores[agentID, default: 0] += weight
            aggregates[workspace] = agg

            let catalogAgent = ALAgentCatalog.agent(id: agentID)
            let supportsResume = catalogAgent?.supportsResume ?? false
            let cleanedTitle = Self.cleanTitle(item.record.title)
            resumable.append(ResumableSession(
                sessionID: item.record.id,
                agentID: agentID,
                displayName: catalogAgent?.displayName ?? item.record.source.displayName,
                workspace: workspace,
                title: cleanedTitle,
                lastModified: item.record.lastModified,
                supportsResume: supportsResume,
                isRunning: item.record.isRunning
            ))
        }

        let globalPreferred = globalAgentScores
            .sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            .first?.key

        let habits: [WorkspaceHabit] = aggregates.values
            .compactMap { agg -> WorkspaceHabit? in
                guard let preferred = agg.agentScores
                    .sorted(by: { lhs, rhs in
                        if lhs.value != rhs.value { return lhs.value > rhs.value }
                        return lhs.key < rhs.key
                    })
                    .first?.key else { return nil }
                return WorkspaceHabit(
                    workspace: agg.workspace,
                    runCount: agg.totalRuns,
                    preferredAgentID: preferred,
                    lastUsedAt: agg.lastUsedAt
                )
            }
            .sorted { lhs, rhs in
                if lhs.lastUsedAt != rhs.lastUsedAt { return lhs.lastUsedAt > rhs.lastUsedAt }
                if lhs.runCount != rhs.runCount { return lhs.runCount > rhs.runCount }
                return lhs.workspace < rhs.workspace
            }
            .prefix(workspaceLimit)
            .map { $0 }

        var seenSessionKeys: Set<String> = []
        let recent = resumable
            .sorted { lhs, rhs in
                if lhs.lastModified != rhs.lastModified { return lhs.lastModified > rhs.lastModified }
                return lhs.sessionID < rhs.sessionID
            }
            .filter { seenSessionKeys.insert("\($0.agentID):\($0.sessionID)").inserted }
            .prefix(sessionLimit)
            .map { $0 }

        return Snapshot(
            globalPreferredAgentID: globalPreferred,
            workspaceHabits: habits,
            recentSessions: recent
        )
    }

    /// Filter historical sessions for `find_recent_sessions`.
    static func findMatchingSessions(
        in records: [AgentSessionHistoryRecord],
        workspace: String?,
        query: String?,
        agentID: String?,
        installedAgentIDs: Set<String>,
        limit: Int = 10,
        validateDirectories: Bool = true
    ) -> [ResumableSession] {
        let normalizedWorkspace = workspace.flatMap { canonicalWorkspace($0, validateExists: validateDirectories) }
        let normalizedAgent = agentID.flatMap { catalogAgentID(fromSourceID: $0) ?? $0 }
        let queryTokens = (query ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }

        var matches: [ResumableSession] = []
        var seen: Set<String> = []
        let sorted = records.sorted { $0.record.lastModified > $1.record.lastModified }

        for item in sorted {
            guard matches.count < limit else { break }
            guard let mappedAgent = catalogAgentID(fromSourceID: item.record.source.id),
                  installedAgentIDs.isEmpty || installedAgentIDs.contains(mappedAgent) else {
                continue
            }
            if let normalizedAgent,
               mappedAgent.caseInsensitiveCompare(normalizedAgent) != .orderedSame {
                continue
            }
            guard let canonicalDir = canonicalWorkspace(
                item.directoryPath,
                validateExists: validateDirectories
            ) else { continue }
            if let normalizedWorkspace, canonicalDir != normalizedWorkspace {
                continue
            }
            let cleanedTitle = Self.cleanTitle(item.record.title)
            if !queryTokens.isEmpty {
                let haystack = (cleanedTitle + " " + canonicalDir + " " + mappedAgent).lowercased()
                guard queryTokens.allSatisfy({ haystack.contains($0) }) else { continue }
            }
            guard seen.insert("\(mappedAgent):\(item.record.id)").inserted else { continue }
            let catalogAgent = ALAgentCatalog.agent(id: mappedAgent)
            matches.append(ResumableSession(
                sessionID: item.record.id,
                agentID: mappedAgent,
                displayName: catalogAgent?.displayName ?? item.record.source.displayName,
                workspace: canonicalDir,
                title: cleanedTitle,
                lastModified: item.record.lastModified,
                supportsResume: catalogAgent?.supportsResume ?? false,
                isRunning: item.record.isRunning
            ))
        }
        return matches
    }

    private static func canonicalWorkspace(_ path: String, validateExists: Bool) -> String? {
        guard path.hasPrefix("/"), !path.contains("\0"), path.utf8.count <= 4_096 else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        if validateExists {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else { return nil }
        }
        return url.path
    }

    private static func cleanTitle(_ raw: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(singleLine.prefix(160))
    }
}
#endif
