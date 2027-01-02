import Foundation
import Testing
@testable import Adeck

@Suite
struct AgentCommonProjectDirectoriesTests {
    @Test
    func ranksNormalizedExistingDirectoriesByCountRecencyAndPath() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let alpha = root.appendingPathComponent("alpha", isDirectory: true)
        let beta = root.appendingPathComponent("beta", isDirectory: true)
        let gamma = root.appendingPathComponent("gamma", isDirectory: true)
        let delta = root.appendingPathComponent("delta", isDirectory: true)
        for directory in [alpha, beta, gamma, delta] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        let alphaLink = root.appendingPathComponent("alpha-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alphaLink, withDestinationURL: alpha)

        let records = [
            history(path: alpha.path + "/.", modified: 100, id: "alpha-1"),
            history(path: alphaLink.path, modified: 200, id: "alpha-2"),
            history(path: beta.path, modified: 300, id: "beta-1"),
            history(path: beta.path, modified: 250, id: "beta-2"),
            history(path: gamma.path, modified: 150, id: "gamma"),
            history(path: delta.path, modified: 150, id: "delta"),
            history(path: root.appendingPathComponent("missing").path, modified: 1_000, id: "missing"),
            history(path: "relative/path", modified: 2_000, id: "relative"),
        ]

        let ranked = AgentCommonProjectDirectories.ranked(from: records)

        #expect(ranked == [
            AgentCommonProjectDirectory(path: beta.path, runCount: 2),
            AgentCommonProjectDirectory(path: alpha.path, runCount: 2),
            AgentCommonProjectDirectory(path: delta.path, runCount: 1),
            AgentCommonProjectDirectory(path: gamma.path, runCount: 1),
        ])
    }

    @Test
    func limitsResultsToFive() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let records = try (0..<7).map { index in
            let directory = root.appendingPathComponent("project-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            return history(
                path: directory.path,
                modified: TimeInterval(index),
                id: "session-\(index)"
            )
        }

        let ranked = AgentCommonProjectDirectories.ranked(from: records)

        #expect(ranked.count == 5)
        #expect(ranked.map(\.path) == (2...6).reversed().map {
            root.appendingPathComponent("project-\($0)").path
        })
    }

    @Test
    func respectsLargerLimitsAndCachesRepeatedRawPathAggregation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        var records: [AgentSessionHistoryRecord] = []
        for index in 0..<8 {
            let directory = root.appendingPathComponent("workspace-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            // Repeat identical raw directory paths so the per-path cache aggregates counts accurately.
            for run in 0..<(index + 1) {
                records.append(history(
                    path: directory.path,
                    modified: TimeInterval(index * 10 + run),
                    id: "ws-\(index)-\(run)"
                ))
            }
        }

        let ranked = AgentCommonProjectDirectories.ranked(from: records, limit: 20)

        #expect(ranked.count == 8)
        #expect(ranked.map(\.runCount) == [8, 7, 6, 5, 4, 3, 2, 1])
        #expect(ranked.first?.path == root.appendingPathComponent("workspace-7").path)
        #expect(ranked.last?.path == root.appendingPathComponent("workspace-0").path)
    }

    @Test
    func excludesBotWorkspacesAndCoordinatorExecutionsWhileKeepingUserBotNamedRepos() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let userBotRepo = root.appendingPathComponent("Projects/my-bot-app", isDirectory: true)
        let daemonBotDir = root.appendingPathComponent(".adeck/daemon/bot/Assistant/Session1", isDirectory: true)
        let daemonWorktreeDir = root.appendingPathComponent(".adeck/daemon/worktrees/wt-1", isDirectory: true)
        try FileManager.default.createDirectory(at: userBotRepo, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: daemonBotDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: daemonWorktreeDir, withIntermediateDirectories: true)

        let records: [AgentSessionHistoryRecord] = [
            history(path: userBotRepo.path, modified: 100, id: "user-run"),
            AgentSessionHistoryRecord(
                record: AgentSessionRecord(
                    id: "bot-coord",
                    source: AgentSource(id: "agy", displayName: "Antigravity", colorHex: nil),
                    title: "You are AdeckDaemon Coordinator for isolated session s1",
                    transcriptPath: "/tmp/bot-coord.jsonl",
                    lastModified: Date(timeIntervalSince1970: 200),
                    isRunning: false
                ),
                directoryPath: userBotRepo.path
            ),
            history(path: daemonBotDir.path, modified: 300, id: "daemon-bot-ws"),
            history(path: daemonWorktreeDir.path, modified: 400, id: "daemon-wt-ws"),
        ]

        let ranked = AgentCommonProjectDirectories.ranked(from: records)
        #expect(ranked.count == 1)
        #expect(ranked[0].path == userBotRepo.resolvingSymlinksInPath().path)
        #expect(ranked[0].runCount == 1)
    }

    private func history(path: String, modified: TimeInterval, id: String) -> AgentSessionHistoryRecord {
        AgentSessionHistoryRecord(
            record: AgentSessionRecord(
                id: id,
                source: AgentSource(id: "claude", displayName: "Claude", colorHex: nil),
                title: id,
                transcriptPath: "/tmp/\(id).jsonl",
                lastModified: Date(timeIntervalSince1970: modified),
                isRunning: false
            ),
            directoryPath: path
        )
    }
}
