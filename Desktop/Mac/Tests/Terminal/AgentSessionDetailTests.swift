import AppKit
import Foundation
import SQLite3
import SwiftUI
import Testing
@testable import Adeck
import AdeckCore

@Suite
struct AgentSessionDetailTests {
    @MainActor
    @Test
    func transcriptWatcherFiltersUnrelatedSiblingEvents() {
        #expect(AgentSessionTranscriptWatcher.shouldReload(
            targetPath: "/tmp/sessions/target.jsonl",
            eventPath: "/tmp/sessions/target.jsonl",
            flags: UInt32(kFSEventStreamEventFlagItemModified)
        ))
        #expect(!AgentSessionTranscriptWatcher.shouldReload(
            targetPath: "/tmp/sessions/target.jsonl",
            eventPath: "/tmp/sessions/other.jsonl",
            flags: UInt32(kFSEventStreamEventFlagItemModified)
        ))
    }

    @MainActor
    @Test
    func transcriptWatcherReloadsAfterDroppedAndRootEvents() {
        for flags in [
            kFSEventStreamEventFlagMustScanSubDirs,
            kFSEventStreamEventFlagUserDropped,
            kFSEventStreamEventFlagKernelDropped,
            kFSEventStreamEventFlagRootChanged,
            kFSEventStreamEventFlagEventIdsWrapped,
        ] {
            #expect(AgentSessionTranscriptWatcher.shouldReload(
                targetPath: "/tmp/sessions/target.jsonl",
                eventPath: "/tmp/sessions/unrelated.tmp",
                flags: UInt32(flags)
            ))
        }
    }

    @Test
    func hookSessionRecordUsesProviderIdentity() {
        var session = SessionSnapshot()
        session.source = "traecli"
        session.providerSessionId = "provider-session"
        session.lastUserPrompt = "Fix Current Agent"

        let record = AgentSessionRecord(
            hookSession: session,
            sessionId: "internal-routing-key"
        )

        #expect(record.id == "provider-session")
        #expect(record.source.id == "traecli")
    }

    @Test
    func currentAgentReusesMatchingHistoryRecordForDetails() {
        let source = AgentSource(id: "traecli", displayName: "TraeCli", colorHex: nil)
        let live = AgentSessionRecord(
            id: "session-1",
            source: source,
            title: "Live prompt",
            transcriptPath: "",
            lastModified: Date(timeIntervalSince1970: 200),
            isRunning: true
        )
        let history = AgentSessionRecord(
            id: "session-1",
            source: source,
            title: "History title",
            transcriptPath: "/tmp/rollout-session-1.jsonl",
            lastModified: Date(timeIntervalSince1970: 100),
            isRunning: false,
            titleIsSummary: true
        )

        let resolved = CurrentAgentResolver.displayRecord(live: live, recorded: history)

        #expect(resolved?.id == history.id)
        #expect(resolved?.title == history.title)
        #expect(resolved?.transcriptPath == history.transcriptPath)
        #expect(resolved?.isRunning == true)
        #expect(resolved?.lastModified == live.lastModified)
    }

    @Test
    func pathlessCurrentAgentWaitsForItsHistoryRecord() {
        let source = AgentSource(id: "traecli", displayName: "TraeCli", colorHex: nil)
        let live = AgentSessionRecord(
            id: "session-1",
            source: source,
            title: "Live prompt",
            transcriptPath: "",
            lastModified: Date(),
            isRunning: true
        )

        #expect(CurrentAgentResolver.displayRecord(live: live, recorded: nil) == nil)

        // When bound to a live terminal surface, a pathless record remains clickable
        // so the user can immediately open the visual Agent composer.
        let liveSurfaceBound = live.withLiveSurfaceID("surface-uuid-1")
        let resolvedLive = CurrentAgentResolver.displayRecord(live: liveSurfaceBound, recorded: nil)
        #expect(resolvedLive?.id == "session-1")
        #expect(resolvedLive?.boundLiveSurfaceID == "surface-uuid-1")
    }

    @Test
    func foregroundFallbackResolvesRestoredResumedAndEmptyLiveAgents() {
        let claude = AgentSource(id: "claude", displayName: "Claude Code", colorHex: nil)
        let codex = AgentSource(id: "codex", displayName: "Codex", colorHex: nil)

        let olderClaude = AgentSessionRecord(
            id: "claude-older",
            source: claude,
            title: "Older Claude task",
            transcriptPath: "/tmp/claude-older.jsonl",
            lastModified: Date(timeIntervalSince1970: 100),
            isRunning: false,
            titleIsSummary: true
        )
        let latestClaude = AgentSessionRecord(
            id: "claude-latest",
            source: claude,
            title: "Latest Claude task",
            transcriptPath: "/tmp/claude-latest.jsonl",
            lastModified: Date(timeIntervalSince1970: 300),
            isRunning: false,
            titleIsSummary: true
        )
        let codexResumed = AgentSessionRecord(
            id: "codex-resumed-1",
            source: codex,
            title: "Restored Codex thread",
            transcriptPath: "/tmp/codex-resumed-1.jsonl",
            lastModified: Date(timeIntervalSince1970: 200),
            isRunning: false,
            titleIsSummary: true
        )
        let dirSessions = [olderClaude, latestClaude, codexResumed]

        // 1. Explicit `--resume <id>` from live argv resolves immediately to the history record.
        let argvResume = AgentLaunchFlagsExtractor.extract(
            executablePath: "/usr/local/bin/codex",
            arguments: ["codex", "resume", "codex-resumed-1"]
        )
        let fromArgv = CurrentAgentResolver.resolveForegroundFallbackRecord(
            source: codex,
            surfaceID: "surf-codex",
            extractedInvocation: argvResume,
            restoredAgentID: nil,
            restoredSessionID: nil,
            restoredTitle: nil,
            directorySessions: dirSessions
        )
        #expect(fromArgv.record?.id == "codex-resumed-1")
        #expect(fromArgv.record?.title == "Restored Codex thread")
        #expect(fromArgv.record?.transcriptPath == "/tmp/codex-resumed-1.jsonl")
        #expect(fromArgv.record?.boundLiveSurfaceID == "surf-codex")
        #expect(!fromArgv.needsDiskLookup)

        // 2. Adeck restoredAgentSession hint resolves even when argv had no explicit session ID.
        let fromRestoredHint = CurrentAgentResolver.resolveForegroundFallbackRecord(
            source: claude,
            surfaceID: "surf-restored",
            extractedInvocation: nil,
            restoredAgentID: "claude",
            restoredSessionID: "claude-older",
            restoredTitle: "Saved title",
            directorySessions: dirSessions
        )
        #expect(fromRestoredHint.record?.id == "claude-older")
        #expect(fromRestoredHint.record?.title == "Older Claude task")
        #expect(fromRestoredHint.record?.boundLiveSurfaceID == "surf-restored")
        #expect(!fromRestoredHint.needsDiskLookup)

        // 3. `--continue` / `resume --last` surfaces the most recent session for that Agent.
        let continueInvocation = AgentLaunchFlagsExtractor.extract(
            executablePath: "/usr/local/bin/claude",
            arguments: ["claude", "--continue"]
        )
        #expect(continueInvocation?.resumesLatestSession == true)
        let fromContinue = CurrentAgentResolver.resolveForegroundFallbackRecord(
            source: claude,
            surfaceID: "surf-continue",
            extractedInvocation: continueInvocation,
            restoredAgentID: nil,
            restoredSessionID: nil,
            restoredTitle: nil,
            directorySessions: dirSessions
        )
        #expect(fromContinue.record?.id == "claude-latest")
        #expect(fromContinue.record?.boundLiveSurfaceID == "surf-continue")

        let codexLastInvocation = AgentLaunchFlagsExtractor.extract(
            executablePath: "/usr/local/bin/codex",
            arguments: ["codex", "resume", "--last"]
        )
        #expect(codexLastInvocation?.resumesLatestSession == true)
        #expect(codexLastInvocation?.sessionIDFromArgv == nil)

        // Codex `-c` is `--config`, never `--continue`.
        let codexConfigFlag = AgentLaunchFlagsExtractor.extract(
            executablePath: "/usr/local/bin/codex",
            arguments: ["codex", "-c", "model=gpt-5"]
        )
        #expect(codexConfigFlag?.resumesLatestSession == false)

        // OpenCode `-s <id>` captures the resumed session ID, while Codex `-s` remains `--sandbox`.
        let openCodeShortSession = AgentLaunchFlagsExtractor.extract(
            executablePath: "/usr/local/bin/opencode",
            arguments: ["opencode", "-s", "ses_abc123"]
        )
        #expect(openCodeShortSession?.sessionIDFromArgv == "ses_abc123")
        let codexShortSandbox = AgentLaunchFlagsExtractor.extract(
            executablePath: "/usr/local/bin/codex",
            arguments: ["codex", "-s", "read-only"]
        )
        #expect(codexShortSandbox?.sessionIDFromArgv == nil)

        // `--continue` before History has been scanned still returns a clickable pending record and requests background lookup.
        let fromContinueBeforeScan = CurrentAgentResolver.resolveForegroundFallbackRecord(
            source: claude,
            surfaceID: "surf-continue-empty",
            extractedInvocation: continueInvocation,
            restoredAgentID: nil,
            restoredSessionID: nil,
            restoredTitle: nil,
            directorySessions: []
        )
        #expect(fromContinueBeforeScan.record?.isPendingLiveSurface == true)
        #expect(fromContinueBeforeScan.record?.boundLiveSurfaceID == "surf-continue-empty")
        #expect(fromContinueBeforeScan.needsDiskLookup == true)

        // 4. Directly-launched empty Agent returns a clickable pending live surface record.
        let freshInvocation = AgentLaunchFlagsExtractor.extract(
            executablePath: "/usr/local/bin/claude",
            arguments: ["claude"]
        )
        let fromFresh = CurrentAgentResolver.resolveForegroundFallbackRecord(
            source: claude,
            surfaceID: "surf-fresh",
            extractedInvocation: freshInvocation,
            restoredAgentID: nil,
            restoredSessionID: nil,
            restoredTitle: nil,
            directorySessions: dirSessions
        )
        #expect(fromFresh.record?.isPendingLiveSurface == true)
        #expect(fromFresh.record?.boundLiveSurfaceID == "surf-fresh")
        #expect(fromFresh.record?.shortID == "")
        #expect(!fromFresh.needsDiskLookup)
    }

    @Test
    func sessionHistoryFiltersAgentDirectoryAndSearchIndependently() {
        let trae = AgentSource(id: "traecli", displayName: "TraeCli", colorHex: nil)
        let claude = AgentSource(id: "claude", displayName: "Claude", colorHex: nil)
        let records = [
            historyRecord(id: "one", source: trae, directory: "/repo/one", modified: 300),
            historyRecord(id: "two", source: trae, directory: "/repo/two", modified: 200),
            historyRecord(id: "three", source: claude, directory: "/repo/one", modified: 100),
        ]

        #expect(AgentSessionHistoryFilter.records(
            from: records,
            agentID: "traecli",
            directoryPath: nil,
            matchingIDs: nil,
            limit: 30
        ).map(\.record.id) == ["one", "two"])
        #expect(AgentSessionHistoryFilter.records(
            from: records,
            agentID: nil,
            directoryPath: "/repo/one",
            matchingIDs: nil,
            limit: 30
        ).map(\.record.id) == ["one", "three"])
        #expect(AgentSessionHistoryFilter.records(
            from: records,
            agentID: "traecli",
            directoryPath: "/repo/one",
            matchingIDs: [records[0].id],
            limit: 30
        ).map(\.record.id) == ["one"])
    }

    @Test
    func historyListsExcludeRunningAndLiveSessions() {
        let claude = AgentSource(id: "claude", displayName: "Claude", colorHex: nil)
        let cursor = AgentSource(id: "cursor-cli", displayName: "Cursor", colorHex: nil)
        let running = AgentSessionRecord(
            id: "running-1",
            source: claude,
            title: "Running",
            transcriptPath: "/transcripts/running-1.jsonl",
            lastModified: Date(timeIntervalSince1970: 500),
            isRunning: true
        )
        let liveIdle = AgentSessionRecord(
            id: "live-idle-2",
            source: cursor,
            title: "Live Idle",
            transcriptPath: "/transcripts/live-idle-2.jsonl",
            lastModified: Date(timeIntervalSince1970: 400),
            isRunning: false
        )
        let current = AgentSessionRecord(
            id: "current-3",
            source: claude,
            title: "Current Pane",
            transcriptPath: "/transcripts/current-3.jsonl",
            lastModified: Date(timeIntervalSince1970: 300),
            isRunning: false
        )
        let ended = AgentSessionRecord(
            id: "ended-4",
            source: claude,
            title: "Finished",
            transcriptPath: "/transcripts/ended-4.jsonl",
            lastModified: Date(timeIntervalSince1970: 200),
            isRunning: false
        )

        let sidebarFiltered = AgentHistorySidebarModel.excludingRunningSessions(
            [running, liveIdle, current, ended],
            liveSessionIDs: ["live-idle-2"],
            currentAgentID: "current-3"
        )
        #expect(sidebarFiltered.map(\.id) == ["ended-4"])

        let historyItems = [running, liveIdle, ended].map {
            AgentSessionHistoryRecord(record: $0, directoryPath: "/repo")
        }
        let windowFiltered = AgentSessionHistoryFilter.records(
            from: historyItems,
            agentID: nil,
            directoryPath: nil,
            matchingIDs: nil,
            excludingIDs: ["live-idle-2"],
            limit: 30
        )
        #expect(windowFiltered.map(\.record.id) == ["ended-4"])
    }

    @Test
    func historyListsAndIndexCacheExcludeBotExecutionsWhileKeepingNormalRepos() throws {
        let agy = AgentSource(id: "agy", displayName: "Antigravity", colorHex: nil)
        let claude = AgentSource(id: "claude", displayName: "Claude", colorHex: nil)
        let opencode = AgentSource(id: "opencode", displayName: "OpenCode", colorHex: nil)
        let userRepo = "/Users/dev/Projects/my-bot-app"

        let normalRecord = AgentSessionRecord(
            id: "normal-1",
            source: agy,
            title: "Show keyboard shortcuts",
            transcriptPath: "/Users/dev/.gemini/antigravity-cli/brain/normal-1/.system_generated/logs/transcript.jsonl",
            lastModified: Date(timeIntervalSince1970: 500),
            isRunning: false
        )
        let botCoordinatorTitle = AgentSessionRecord(
            id: "bot-coord-title",
            source: agy,
            title: "You are AdeckDaemon Coordinator for isolated session s1 (key: mac:123)",
            transcriptPath: "/Users/dev/.gemini/antigravity-cli/brain/bot-coord-title/.system_generated/logs/transcript.jsonl",
            lastModified: Date(timeIntervalSince1970: 600),
            isRunning: false
        )
        let botRenamedCoordinator = AgentSessionRecord(
            id: "bot-coord-renamed",
            source: claude,
            title: "Custom Alias",
            transcriptPath: "/Users/dev/.claude/projects/repo/bot-coord-renamed.jsonl",
            lastModified: Date(timeIntervalSince1970: 590),
            isRunning: false,
            defaultTitle: "You are AdeckDaemon Coordinator for isolated session s2"
        )
        let botRuntimeTranscript = AgentSessionRecord(
            id: "bot-runtime-home",
            source: claude,
            title: "Background check",
            transcriptPath: "/Users/dev/.adeck/daemon/runtime-homes/abc/coord-claude/state/projects/sess.jsonl",
            lastModified: Date(timeIntervalSince1970: 580),
            isRunning: false
        )
        let botOpenCodeTranscript = AgentSessionRecord(
            id: "bot-opencode",
            source: opencode,
            title: "Automated check",
            transcriptPath: "/Users/dev/.adeck/daemon-debug/runtime-homes/abc/opencode.db#bot-opencode",
            lastModified: Date(timeIntervalSince1970: 570),
            isRunning: false
        )

        // 1. Right sidebar "History Session" excludes Bot records inside a user repo named "my-bot-app".
        let sidebarFiltered = AgentHistorySidebarModel.excludingRunningSessions(
            [normalRecord, botCoordinatorTitle, botRenamedCoordinator, botRuntimeTranscript, botOpenCodeTranscript],
            liveSessionIDs: [],
            currentAgentID: nil,
            directoryPath: userRepo
        )
        #expect(sidebarFiltered.map(\.id) == ["normal-1"])

        // Managed Bot workspace itself yields zero sidebar history sessions.
        let botWorkspaceSidebar = AgentHistorySidebarModel.excludingRunningSessions(
            [normalRecord],
            liveSessionIDs: [],
            currentAgentID: nil,
            directoryPath: "/Users/dev/.adeck/daemon/bot/Assistant/Session1-270102-10_00_00"
        )
        #expect(botWorkspaceSidebar.isEmpty)

        // 2. Standalone History window excludes Bot records across directories while keeping "my-bot-app".
        let historyItems = [
            AgentSessionHistoryRecord(record: normalRecord, directoryPath: userRepo),
            AgentSessionHistoryRecord(record: botCoordinatorTitle, directoryPath: userRepo),
            AgentSessionHistoryRecord(record: botRuntimeTranscript, directoryPath: userRepo),
            AgentSessionHistoryRecord(
                record: AgentSessionRecord(
                    id: "bot-ws-dir",
                    source: claude,
                    title: "Daily summary",
                    transcriptPath: "/Users/dev/.claude/projects/bot/bot-ws-dir.jsonl",
                    lastModified: Date(timeIntervalSince1970: 560),
                    isRunning: false
                ),
                directoryPath: "/Users/dev/.adeck/daemon/bot/Assistant/Session1-270102-10_00_00"
            ),
            AgentSessionHistoryRecord(
                record: AgentSessionRecord(
                    id: "bot-worktree-dir",
                    source: claude,
                    title: "Worktree run",
                    transcriptPath: "/Users/dev/.claude/projects/wt/bot-worktree-dir.jsonl",
                    lastModified: Date(timeIntervalSince1970: 550),
                    isRunning: false
                ),
                directoryPath: "/Users/dev/.adeck/daemon/worktrees/wt-1"
            ),
        ]
        let windowFiltered = AgentSessionHistoryFilter.records(
            from: historyItems,
            agentID: nil,
            directoryPath: nil,
            matchingIDs: nil,
            limit: 30
        )
        #expect(windowFiltered.map(\.record.id) == ["normal-1"])

        // 3. Stale Bot rows already cached in index.sqlite are filtered on read immediately.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let db = AdeckIndexDatabase(url: tempDir.appendingPathComponent("index.sqlite"))
        let normalizedRepo = CwdMatch.normalize(userRepo)
        db.reconcileCatalogSessions(
            normalizedCwd: normalizedRepo,
            sourceID: "agy",
            rows: [
                AdeckIndexDatabase.SessionCatalogRow(
                    sourceID: "agy",
                    sessionID: normalRecord.id,
                    directoryPath: userRepo,
                    normalizedCwd: normalizedRepo,
                    title: normalRecord.title,
                    titleIsSummary: false,
                    transcriptPath: normalRecord.transcriptPath,
                    lastModified: normalRecord.lastModified.timeIntervalSince1970,
                    subagentCount: nil,
                    hasConversation: true,
                    previewUser: nil,
                    previewAssistant: nil
                ),
                AdeckIndexDatabase.SessionCatalogRow(
                    sourceID: "agy",
                    sessionID: botCoordinatorTitle.id,
                    directoryPath: userRepo,
                    normalizedCwd: normalizedRepo,
                    title: botCoordinatorTitle.title,
                    titleIsSummary: false,
                    transcriptPath: botCoordinatorTitle.transcriptPath,
                    lastModified: botCoordinatorTitle.lastModified.timeIntervalSince1970,
                    subagentCount: nil,
                    hasConversation: true,
                    previewUser: nil,
                    previewAssistant: nil
                ),
            ],
            pruneMissing: true
        )
        let cachedForDir = AgentSessionScanner.cachedSessions(cwd: userRepo, indexDatabase: db)
        #expect(cachedForDir.map(\.id) == ["normal-1"])
        let cachedGlobal = AgentSessionScanner.cachedSessionHistory(indexDatabase: db)
        #expect(cachedGlobal.map(\.record.id) == ["normal-1"])
    }

    @Test
    func sessionHistoryUsesThirtyRowMinimumAndFiftyRowPages() {
        let source = AgentSource(id: "traecli", displayName: "TraeCli", colorHex: nil)
        let records = (0..<100).map { index in
            historyRecord(
                id: "session-\(index)",
                source: source,
                directory: "/repo",
                modified: TimeInterval(100 - index)
            )
        }

        #expect(AgentSessionHistoryFilter.initialLimit(for: 200) == 30)
        #expect(AgentSessionHistoryFilter.initialLimit(for: 2_000) == 33)
        #expect(AgentSessionHistoryFilter.records(
            from: records,
            agentID: nil,
            directoryPath: nil,
            matchingIDs: nil,
            limit: 30
        ).count == 30)
        #expect(AgentSessionHistoryFilter.records(
            from: records,
            agentID: nil,
            directoryPath: nil,
            matchingIDs: nil,
            limit: 30 + AgentSessionHistoryFilter.pageIncrement
        ).count == 80)
    }

    @Test
    func sessionHistoryKeepsMissingDirectoryPath() {
        let source = AgentSource(id: "traecli", displayName: "TraeCli", colorHex: nil)
        let missing = historyRecord(
            id: "missing",
            source: source,
            directory: "/path/that/does/not/exist",
            modified: 100
        )

        #expect(missing.directoryPath == "/path/that/does/not/exist")
        #expect(!missing.directoryExists)
    }

    @Test
    func traeCliHistoryStopsReadingAfterPayloadCwd() throws {
        let cwd = "/Users/example/quoted-\"folder\\name"
        let cwdData = try JSONSerialization.data(withJSONObject: cwd, options: [.fragmentsAllowed])
        let encodedCwd = try #require(String(data: cwdData, encoding: .utf8))
        let metadata = Data(
            ("{\"type\":\"session_meta\",\"payload\":{\"cwd\":"
                + encodedCwd
                + ",\"base_instructions\":{\"text\":\""
                + String(repeating: "x", count: (1 << 20) + 4096)
                + "\"}}}\n").utf8
        )
        var offset = 0
        var readCount = 0

        let parsed = CodexSessionProvider.scanFirstLineCwd { requestedBytes in
            readCount += 1
            let end = min(offset + requestedBytes, metadata.count)
            defer { offset = end }
            return metadata[offset..<end]
        }

        #expect(metadata.count > 1 << 20)
        #expect(parsed == cwd)
        #expect(readCount == 1)
        #expect(offset == 4 * 1024)
    }

    @Test
    func traeCliHistoryFindsPayloadCwdAcrossChunksWithoutUsingNestedCwd() {
        let cwd = "/Users/example/across-chunks"
        let metadata = Data(
            ("{\"metadata\":{\"cwd\":\"/wrong/nested/path\"},"
                + "\"padding\":\""
                + String(repeating: "x", count: (4 * 1024) + 100)
                + "\",\"payload\":{\"cwd\":\"\(cwd)\"},"
                + "\"base_instructions\":\"unread\"}\n").utf8
        )
        var offset = 0
        var readCount = 0

        let parsed = CodexSessionProvider.scanFirstLineCwd { requestedBytes in
            readCount += 1
            let end = min(offset + requestedBytes, metadata.count)
            defer { offset = end }
            return metadata[offset..<end]
        }

        #expect(parsed == cwd)
        #expect(readCount == 2)
        #expect(offset == 8 * 1024)
    }

    @Test
    func traeCliHistoryStopsMalformedFirstLineAtSixteenMegabytes() {
        var bytesRequested = 0
        var largestRead = 0

        let parsed = CodexSessionProvider.scanFirstLineCwd { requestedBytes in
            bytesRequested += requestedBytes
            largestRead = max(largestRead, requestedBytes)
            return Data(repeating: UInt8(ascii: "x"), count: requestedBytes)
        }

        #expect(parsed == nil)
        #expect(largestRead == 4 * 1024)
        #expect(bytesRequested == 16 * 1024 * 1024)
    }

    @Test
    func codexHistoryReadsLegacyTopLevelCwd() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("rollout.jsonl")
        let cwd = "/Users/example/legacy-session"
        try "{\"type\":\"session_meta\",\"cwd\":\"\(cwd)\"}\n"
            .write(to: transcript, atomically: true, encoding: .utf8)

        #expect(CodexSessionProvider.firstLineCwd(path: transcript.path) == cwd)
        try FileManager.default.removeItem(at: transcript)
        #expect(CodexSessionProvider.firstLineCwd(path: transcript.path) == cwd)
    }

    @Test
    func traeCliHistoryRetriesIncompleteMetadataAfterFileGrows() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("rollout.jsonl")
        try "{\"type\":\"session_meta\",\"payload\":"
            .write(to: transcript, atomically: true, encoding: .utf8)

        #expect(CodexSessionProvider.firstLineCwd(path: transcript.path) == nil)

        let cwd = "/Users/example/growing-session"
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"cwd\":\"\(cwd)\"}}\n".utf8))
        try handle.close()

        #expect(CodexSessionProvider.firstLineCwd(path: transcript.path) == cwd)
    }

    @Test
    func scanCoordinatorDeduplicatesConcurrentScansAndHonorsInvalidation() {
        let coordinator = AgentSessionScanCoordinator(freshnessWindow: 5.0)
        let key = AgentSessionScanCoordinator.Key(
            normalizedCwd: "/Users/example/project",
            limit: 50,
            filterEmptySessions: false
        )
        let source = AgentSource(id: "codex", displayName: "Codex", colorHex: nil)
        let expected = AgentSessionRecord(
            id: "sess-1",
            source: source,
            title: "First",
            transcriptPath: "/tmp/sess-1.jsonl",
            lastModified: Date(),
            isRunning: false
        )

        let countLock = NSLock()
        var invocations = 0
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let group = DispatchGroup()
        var results: [[AgentSessionRecord]] = [[], []]

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            results[0] = coordinator.run(key: key) {
                countLock.lock()
                invocations += 1
                countLock.unlock()
                entered.signal()
                _ = release.wait(timeout: .now() + 2.0)
                return [expected]
            }
            group.leave()
        }

        _ = entered.wait(timeout: .now() + 2.0)
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            results[1] = coordinator.run(key: key) {
                countLock.lock()
                invocations += 1
                countLock.unlock()
                return []
            }
            group.leave()
        }

        Thread.sleep(forTimeInterval: 0.05)
        release.signal()
        _ = group.wait(timeout: .now() + 2.0)

        #expect(invocations == 1)
        #expect(results[0].map(\.id) == ["sess-1"])
        #expect(results[1].map(\.id) == ["sess-1"])

        // Cached hit within freshness window does not re-run work.
        let cached = coordinator.run(key: key) {
            countLock.lock()
            invocations += 1
            countLock.unlock()
            return []
        }
        #expect(invocations == 1)
        #expect(cached.map(\.id) == ["sess-1"])

        // Invalidation forces a fresh scan on the next call.
        coordinator.invalidate(normalizedCwd: key.normalizedCwd)
        let refreshed = coordinator.run(key: key) {
            countLock.lock()
            invocations += 1
            countLock.unlock()
            return []
        }
        #expect(invocations == 2)
        #expect(refreshed.isEmpty)
    }

    @Test
    func codexRolloutScannerTracksDirectoryChangesViaDaemon() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cwdA = "/Users/example/repo-a"
        let cwdB = "/Users/example/repo-b"
        let provider = CodexSessionProvider(
            source: AgentSource(id: "codex", displayName: "Codex", colorHex: "#10A37F"),
            base: directory.path
        )

        let first = directory.appendingPathComponent("rollout-2026-12-17T01-00-00-a.jsonl")
        try "{\"type\":\"session_meta\",\"payload\":{\"cwd\":\"\(cwdA)\"}}\n"
            .write(to: first, atomically: true, encoding: .utf8)
        let other = directory.appendingPathComponent("rollout-2026-12-17T01-00-01-b.jsonl")
        try "{\"type\":\"session_meta\",\"payload\":{\"cwd\":\"\(cwdB)\"}}\n"
            .write(to: other, atomically: true, encoding: .utf8)

        let initialMatches = try #require(provider.scanSessions(cwd: cwdA, limit: 10))
            .map { URL(fileURLWithPath: $0.transcriptPath).lastPathComponent }
        #expect(initialMatches == [first.lastPathComponent])

        // Creating a new rollout shows up immediately on the next daemon scan.
        let second = directory.appendingPathComponent("rollout-2026-12-17T01-00-02-c.jsonl")
        try "{\"type\":\"session_meta\",\"payload\":{\"cwd\":\"\(cwdA)\"}}\n"
            .write(to: second, atomically: true, encoding: .utf8)

        let updatedMatches = Set(
            try #require(provider.scanSessions(cwd: cwdA, limit: 10))
                .map { URL(fileURLWithPath: $0.transcriptPath).lastPathComponent }
        )
        #expect(updatedMatches == [first.lastPathComponent, second.lastPathComponent])

        // Deleting a rollout removes it on the next daemon scan.
        try FileManager.default.removeItem(at: first)
        let afterDelete = try #require(provider.scanSessions(cwd: cwdA, limit: 10))
            .map { URL(fileURLWithPath: $0.transcriptPath).lastPathComponent }
        #expect(afterDelete == [second.lastPathComponent])
    }

    @Test
    func batchOperationsCandidatePathAvoidsSyntheticFragments() {
        #expect(
            AgentHistoryBatchOperations.candidateFilePath(for: "/tmp/nonexistent/db.sqlite#session-123")
                == "/tmp/nonexistent/db.sqlite"
        )
        #expect(AgentHistoryBatchOperations.candidateFilePath(for: "   ") == nil)
        #expect(!AgentHistoryBatchOperations.hasDeletableTranscriptPath("/tmp/db.sqlite#session-123"))
        #expect(AgentHistoryBatchOperations.hasDeletableTranscriptPath("/tmp/rollout.jsonl"))
    }

    @Test
    func claudeProjectDirectoryEncodingReplacesPunctuation() {
        #expect(
            AgentPathEncoding.claudeProjectDir("/Users/jane.doe/sample_app/")
                == "-Users-jane-doe-sample-app"
        )
    }

    @Test
    func claudeProviderFindsHistoryImportedFromAnotherUserHome() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let projectsBase = directory.appendingPathComponent("projects", isDirectory: true)
        let importedProject = projectsBase.appendingPathComponent(
            "-Users-jane-doe-sampleapp",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: importedProject,
            withIntermediateDirectories: true
        )

        let expectedID = "b1110e7f-d732-42ee-9a0b-8356d990ee1d"
        let matchingTranscript = importedProject.appendingPathComponent("\(expectedID).jsonl")
        try """
        {"type":"user","cwd":"/Users/jane.doe/sampleapp","message":{"content":"Imported prompt"}}

        """.write(to: matchingTranscript, atomically: true, encoding: .utf8)
        try """
        {"type":"user","cwd":"/Users/someone.else/not-sampleapp","message":{"content":"Wrong project"}}

        """.write(
            to: importedProject.appendingPathComponent("wrong-project.jsonl"),
            atomically: true,
            encoding: .utf8
        )

        let provider = ClaudeSessionProvider(
            source: AgentSource(id: "claude", displayName: "Claude", colorHex: nil),
            projectsBase: projectsBase,
            currentHome: URL(fileURLWithPath: "/Users/local.user", isDirectory: true)
        )
        let records = provider.sessions(cwd: "/Users/local.user/sampleapp", limit: 10)

        #expect(records.map(\.id) == [expectedID])
        #expect(records.first?.title == "Imported prompt")
        #expect(records.first?.transcriptPath == matchingTranscript.path)
    }

    @Test
    func importedClaudeHistoryRequiresMatchingHomeRelativePath() {
        #expect(CwdMatch.matchesUserHomeRelativePath(
            recorded: "/Users/jane.doe/sampleapp",
            current: "/Users/dev/sampleapp/",
            currentHome: "/Users/dev"
        ))
        #expect(!CwdMatch.matchesUserHomeRelativePath(
            recorded: "/Users/jane.doe/projects/sampleapp",
            current: "/Users/dev/sampleapp",
            currentHome: "/Users/dev"
        ))
        #expect(!CwdMatch.matchesUserHomeRelativePath(
            recorded: "/Volumes/work/sampleapp",
            current: "/Users/dev/sampleapp",
            currentHome: "/Users/dev"
        ))
    }

    @Test
    func emptySessionDetectionRequiresReadableConversationText() {
        #expect(!AgentSessionContent.hasConversation([]))
        #expect(!AgentSessionContent.hasConversation([
            ConversationMessage(isUser: true, text: " \n\t "),
            ConversationMessage(isUser: false, text: ""),
        ]))
        #expect(AgentSessionContent.hasConversation([
            ConversationMessage(isUser: true, text: "User request"),
        ]))
        #expect(AgentSessionContent.hasConversation([
            ConversationMessage(isUser: false, text: "Agent result"),
        ]))
    }

    @Test
    func conversationTurnsGroupPromptWithFollowingAgentResponses() {
        let firstDate = Date(timeIntervalSince1970: 100)
        let secondDate = Date(timeIntervalSince1970: 200)
        let firstPrompt = ConversationMessage(
            isUser: true,
            text: "First prompt",
            turnID: "turn-1",
            timestamp: firstDate
        )
        let firstResponse = ConversationMessage(
            isUser: false,
            text: "Planning",
            turnID: "turn-1",
            timestamp: firstDate.addingTimeInterval(1)
        )
        let secondResponse = ConversationMessage(
            isUser: false,
            text: "Finished",
            turnID: "turn-1",
            timestamp: firstDate.addingTimeInterval(2)
        )
        let secondPrompt = ConversationMessage(
            isUser: true,
            text: "Second prompt",
            turnID: "turn-2",
            timestamp: secondDate
        )
        let thirdResponse = ConversationMessage(
            isUser: false,
            text: "Second result",
            turnID: "turn-2",
            timestamp: secondDate.addingTimeInterval(1)
        )
        let firstTool = AgentToolUse(
            id: "tool-1",
            name: "apply_patch",
            input: "{}",
            output: "done",
            status: .completed,
            turnID: "turn-1",
            timestamp: firstDate.addingTimeInterval(1)
        )
        let secondTool = AgentToolUse(
            id: "tool-2",
            name: "exec_command",
            input: "{}",
            output: "done",
            status: .completed,
            turnID: "turn-2",
            timestamp: secondDate.addingTimeInterval(1)
        )
        let mismatchedTool = AgentToolUse(
            id: "tool-3",
            name: "read_file",
            input: "{}",
            output: "done",
            status: .completed,
            turnID: "unknown-turn",
            timestamp: firstDate.addingTimeInterval(1)
        )
        let firstDiff = AgentCodeDiff(
            id: "diff-1",
            toolName: "apply_patch",
            filePath: "First.swift",
            patch: "+first",
            additions: 1,
            deletions: 0,
            turnID: "turn-1",
            timestamp: firstDate.addingTimeInterval(1)
        )

        let turns = AgentConversationTurnBuilder.build(detail: AgentSessionDetail(
            messages: [
                firstPrompt,
                firstResponse,
                secondResponse,
                secondPrompt,
                thirdResponse,
            ],
            tools: [firstTool, secondTool, mismatchedTool],
            diffs: [firstDiff]
        ))

        #expect(turns.count == 2)
        #expect(turns[0].turnID == "turn-1")
        #expect(turns[0].prompt?.text == "First prompt")
        #expect(turns[0].responses.map(\.text) == ["Planning", "Finished"])
        #expect(turns[0].tools.map(\.id) == ["tool-1"])
        #expect(turns[0].diffs.map(\.id) == ["diff-1"])
        #expect(turns[1].turnID == "turn-2")
        #expect(turns[1].prompt?.text == "Second prompt")
        #expect(turns[1].responses.map(\.text) == ["Second result"])
        #expect(turns[1].tools.map(\.id) == ["tool-2"])
        #expect(turns[1].diffs.isEmpty)
    }

    @Test
    func conversationTurnsHaveUniqueDisplayIDsWhenTurnIDRepeats() {
        let firstDate = Date(timeIntervalSince1970: 100)
        let secondDate = Date(timeIntervalSince1970: 200)
        let messages = [
            ConversationMessage(
                isUser: true,
                text: "First prompt",
                turnID: "repeated-turn",
                timestamp: firstDate
            ),
            ConversationMessage(
                isUser: false,
                text: "First response",
                turnID: "repeated-turn",
                timestamp: firstDate.addingTimeInterval(1)
            ),
            ConversationMessage(
                isUser: true,
                text: "Injected follow-up",
                turnID: "repeated-turn",
                timestamp: secondDate
            ),
            ConversationMessage(
                isUser: false,
                text: "Second response",
                turnID: "repeated-turn",
                timestamp: secondDate.addingTimeInterval(1)
            ),
        ]

        let turns = AgentConversationTurnBuilder.build(detail: AgentSessionDetail(
            messages: messages,
            tools: [],
            diffs: []
        ))

        #expect(turns.count == 2)
        #expect(Set(turns.map(\.id)).count == turns.count)
        #expect(turns.map(\.turnID) == ["repeated-turn", "repeated-turn"])
        #expect(turns.map(\.id) == ["repeated-turn:0", "repeated-turn:1"])
    }

    @Test
    func timelineOrdersMessagesToolsAndDiffsByTimestamp() {
        let start = Date(timeIntervalSince1970: 100)
        let prompt = ConversationMessage(
            isUser: true,
            text: "Start",
            timestamp: start
        )
        let response = ConversationMessage(
            isUser: false,
            text: "Done",
            timestamp: start.addingTimeInterval(3)
        )
        let tool = AgentToolUse(
            id: "tool-1",
            name: "apply_patch",
            input: "{}",
            output: "done",
            status: .completed,
            turnID: nil,
            timestamp: start.addingTimeInterval(1)
        )
        let diff = AgentCodeDiff(
            id: "diff-1",
            toolName: "apply_patch",
            filePath: "File.swift",
            patch: "+change",
            additions: 1,
            deletions: 0,
            turnID: nil,
            timestamp: start.addingTimeInterval(2)
        )
        let turn = AgentConversationTurn(
            id: "turn-1",
            turnID: nil,
            prompt: prompt,
            responses: [response],
            tools: [tool],
            diffs: [diff],
            startedAt: start
        )

        let events = AgentTimelineBuilder.build(turn: turn)

        #expect(events.map(\.id) == [
            "message:\(prompt.id.uuidString)",
            "tool:tool-1",
            "diff:diff-1",
            "message:\(response.id.uuidString)",
        ])
    }

    @Test
    func timelineKeepsStableSemanticOrderWithoutTimestamps() {
        let prompt = ConversationMessage(isUser: true, text: "Start")
        let response = ConversationMessage(isUser: false, text: "Done")
        let tool = AgentToolUse(
            id: "tool-1",
            name: "read_file",
            input: "{}",
            output: nil,
            status: .completed,
            turnID: nil,
            timestamp: nil
        )
        let diff = AgentCodeDiff(
            id: "diff-1",
            toolName: "apply_patch",
            filePath: "File.swift",
            patch: "+change",
            additions: 1,
            deletions: 0,
            turnID: nil,
            timestamp: nil
        )
        let turn = AgentConversationTurn(
            id: "turn-1",
            turnID: nil,
            prompt: prompt,
            responses: [response],
            tools: [tool],
            diffs: [diff],
            startedAt: nil
        )

        let events = AgentTimelineBuilder.build(turn: turn)

        #expect(events.map(\.id) == [
            "message:\(prompt.id.uuidString)",
            "tool:tool-1",
            "diff:diff-1",
            "message:\(response.id.uuidString)",
        ])
    }

    @Test
    func stableIDsLetRepeatedParsesOfAnUnchangedTranscriptCompareEqual() {
        let stamp = Date(timeIntervalSince1970: 100)
        // Mimics two reads of the same transcript: same content, fresh random ids.
        func parse() -> [ConversationMessage] {
            ConversationMessage.withStableIDs([
                ConversationMessage(isUser: true, text: "Prompt", turnID: "t1", timestamp: stamp),
                ConversationMessage(isUser: false, text: "Done", turnID: "t1", timestamp: stamp),
                ConversationMessage(isUser: false, text: "Done", turnID: "t1", timestamp: stamp),
                ConversationMessage(isUser: false, text: "Untimed"),
            ])
        }

        let first = parse()
        let second = parse()

        #expect(first == second)
        #expect(
            AgentSessionDetail(messages: first, tools: [], diffs: [])
                == AgentSessionDetail(messages: second, tools: [], diffs: [])
        )
        // Repeated content must still get distinct identities for ForEach.
        #expect(Set(first.map(\.id)).count == first.count)
    }

    @Test
    func stableIDsChangeWhenContentChanges() {
        let stamp = Date(timeIntervalSince1970: 100)
        let base = ConversationMessage(isUser: true, text: "Prompt", turnID: "t1", timestamp: stamp)
        let variants = [
            ConversationMessage(isUser: true, text: "Prompt edited", turnID: "t1", timestamp: stamp),
            ConversationMessage(isUser: false, text: "Prompt", turnID: "t1", timestamp: stamp),
            ConversationMessage(isUser: true, text: "Prompt", turnID: "t2", timestamp: stamp),
            ConversationMessage(isUser: true, text: "Prompt", turnID: "t1", timestamp: nil),
        ]

        let baseID = ConversationMessage.withStableIDs([base])[0].id
        for variant in variants {
            #expect(ConversationMessage.withStableIDs([variant])[0].id != baseID)
        }
    }

    @Test
    func conversationMessageCharacterCountMatchesTextLength() {
        for text in ["", "ascii text", "中文内容", "emoji 👨‍👩‍👧‍👦 family"] {
            #expect(ConversationMessage(isUser: true, text: text).characterCount == text.count)
        }
    }

    @Test
    func transcriptDisplayPreviewStopsAtLimitWithoutCopyingTheRest() throws {
        #expect(AgentTranscriptDisplay.preview("short", limit: 400) == "short")
        #expect(AgentTranscriptDisplay.preview("", limit: 400) == "")

        let huge = String(repeating: "a", count: 100_000)
        let preview = AgentTranscriptDisplay.preview(huge, limit: 400)
        #expect(preview.hasSuffix("…"))
        #expect(preview.dropLast().count == 400)
        #expect(!preview.contains(String(repeating: "a", count: 401)))

        let needle = "UNIQUE-MATCH"
        let focusedSource = String(repeating: "x", count: 50_000) + needle + String(repeating: "y", count: 50_000)
        let pattern = try AgentSessionSearchPattern(query: needle, options: AgentSessionSearchOptions())
        let focused = AgentTranscriptDisplay.preview(
            focusedSource,
            limit: 400,
            focusing: pattern
        )
        #expect(focused.contains(needle))
        #expect(focused.count <= 402)
    }

    @Test
    func sessionPreviewPayloadRoundTripsRecordAndSearchOptions() throws {
        let record = AgentSessionRecord(
            id: "session-1",
            source: AgentSource(id: "claude", displayName: "Claude", colorHex: "#D0804C"),
            title: "Fix hang",
            transcriptPath: "/tmp/rollout.jsonl",
            lastModified: Date(timeIntervalSince1970: 1_700_000_000),
            isRunning: true,
            titleIsSummary: true
        )
        var options = AgentSessionSearchOptions()
        options.matchCase = true
        options.useRegularExpression = true
        let payload = AgentSessionPreviewProcess.Payload(
            record: record,
            searchQuery: "TODO",
            searchOptions: options
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(
            AgentSessionPreviewProcess.Payload.self,
            from: encoder.encode(payload)
        )

        #expect(decoded.record.id == record.id)
        #expect(decoded.record.source.id == "claude")
        #expect(decoded.record.transcriptPath == record.transcriptPath)
        #expect(decoded.record.isRunning)
        #expect(decoded.record.titleIsSummary)
        #expect(decoded.searchQuery == "TODO")
        #expect(decoded.searchOptions.matchCase)
        #expect(decoded.searchOptions.useRegularExpression)
        #expect(!decoded.searchOptions.matchWholeWord)
    }

    @Test
    func sessionPreviewSpawnsSiblingOnlyWhenConfigEnabled() {
        #expect(
            !AgentSessionPreviewProcess.shouldSpawnProcess(
                isPreviewInstance: false,
                isolatedPreviewEnabled: false
            )
        )
        #expect(
            AgentSessionPreviewProcess.shouldSpawnProcess(
                isPreviewInstance: false,
                isolatedPreviewEnabled: true
            )
        )
        #expect(
            !AgentSessionPreviewProcess.shouldSpawnProcess(
                isPreviewInstance: true,
                isolatedPreviewEnabled: true
            )
        )
    }

    @Test
    func previewChildTreatsReparentingAsParentExit() {
        #expect(IsolatedPreviewHost.parentProcessDidExit(originalParent: 42, currentParent: 1))
        #expect(!IsolatedPreviewHost.parentProcessDidExit(originalParent: 42, currentParent: 42))
    }

    @Test
    @MainActor
    func closingSessionDetailsIsSafeWhenNoPreviewIsOpen() {
        IsolatedPreviewHost.closeSessionDetails(sessionIDs: ["missing-session", ""])
    }

    @Test
    func sessionContentSignatureIgnoresFullTextAndChangesWithLength() {
        let short = AgentSessionDetail(
            messages: [ConversationMessage(isUser: false, text: "Done")],
            tools: [],
            diffs: []
        )
        let same = AgentSessionDetail(
            messages: [ConversationMessage(
                id: short.messages[0].id,
                isUser: false,
                text: "Done"
            )],
            tools: [],
            diffs: []
        )
        let longer = AgentSessionDetail(
            messages: [ConversationMessage(
                id: short.messages[0].id,
                isUser: false,
                text: "Done now"
            )],
            tools: [],
            diffs: []
        )

        #expect(
            AgentSessionContentSignature.value(for: short)
                == AgentSessionContentSignature.value(for: same)
        )
        #expect(
            AgentSessionContentSignature.value(for: short)
                != AgentSessionContentSignature.value(for: longer)
        )
    }

    @Test
    func searchDocumentIncludesPromptsAndAllResponses() {
        let messages = [
            ConversationMessage(isUser: true, text: "User request"),
            ConversationMessage(isUser: false, text: "Hidden planning detail"),
            ConversationMessage(isUser: false, text: "Final result"),
        ]

        let document = AgentConversationSearch.document(for: messages)

        #expect(document.contains("User request"))
        #expect(document.contains("Final result"))
        #expect(document.contains("Hidden planning detail"))
    }

    @Test
    func previewSearchOnlyMatchesCurrentlyVisibleContent() {
        let intermediate = ConversationMessage(
            isUser: false,
            text: "Intermediate PreviewSearch note"
        )
        let finalResponse = ConversationMessage(
            isUser: false,
            text: "PreviewSearch complete"
        )
        let tool = AgentToolUse(
            id: "tool-1",
            name: "exec_command",
            input: "cat PreviewSearch.swift",
            output: "PreviewSearch output",
            status: .completed,
            turnID: "turn-1",
            timestamp: nil
        )
        let diffs: [AgentCodeDiff] = (1...7).map { idx in
            AgentCodeDiff(
                id: "diff-\(idx)",
                toolName: "apply_patch",
                filePath: idx == 1 || idx == 7
                    ? "Sources/PreviewSearch\(idx).swift"
                    : "Sources/Other\(idx).swift",
                patch: "+let previewSearch = \(idx)",
                additions: 1,
                deletions: 0,
                turnID: "turn-1",
                timestamp: nil
            )
        }
        let turn = AgentConversationTurn(
            id: "turn-1",
            turnID: "turn-1",
            prompt: ConversationMessage(isUser: true, text: "Investigate PreviewSearch"),
            responses: [intermediate, finalResponse],
            tools: [tool],
            diffs: diffs,
            startedAt: nil
        )

        // Default collapsed state: matches visible prompt, ALL chronological assistant messages
        // (both intermediate prose and final reply stay inline without being hidden), and the
        // visible changed file name (diff-1). Collapsed tool rows/details, diff patches, and
        // the 7th collapsed diff file remain excluded until expanded.
        let collapsed = AgentPreviewSearch.search(
            turns: [turn],
            query: "PreviewSearch",
            options: AgentSessionSearchOptions()
        )
        #expect(collapsed?.totalMatches == 4)
        #expect(collapsed?.summaries["turn-1"]?.promptMatches == 1)
        #expect(collapsed?.summaries["turn-1"]?.responseMatches == 2)
        #expect(collapsed?.summaries["turn-1"]?.toolMatches == 0)
        #expect(collapsed?.summaries["turn-1"]?.diffMatches == 1)
        #expect(collapsed?.matches.map(\.targetID) == [
            AgentPreviewSearchTarget.prompt(turnID: "turn-1"),
            AgentPreviewSearchTarget.assistantMessage(turnID: "turn-1", ordinal: 0, isLast: false),
            AgentPreviewSearchTarget.response(turnID: "turn-1"),
            AgentPreviewSearchTarget.diffName(turnID: "turn-1", diffID: "diff-1"),
        ])

        // Expanding the work/tool group reveals the tool summary row without expanding Input/Output.
        var workExpandedState = AgentPreviewExpansionState()
        workExpandedState.expandedWorkTurnIDs.insert("turn-1")
        let workExpanded = AgentPreviewSearch.search(
            turns: [turn],
            query: "PreviewSearch",
            options: AgentSessionSearchOptions(),
            expansionState: workExpandedState
        )
        #expect(workExpanded?.totalMatches == 5)
        #expect(workExpanded?.summaries["turn-1"]?.responseMatches == 2)
        #expect(workExpanded?.summaries["turn-1"]?.toolMatches == 1)

        // Expanding the tool row and the diff card reveals tool Input/Output and the 7th diff file,
        // while diff patches remain excluded because patches are not rendered in the preview UI.
        var fullyExpandedState = workExpandedState
        fullyExpandedState.expandedToolIDs.insert("tool-1")
        fullyExpandedState.expandedDiffCardTurnIDs.insert("turn-1")
        let fullyExpanded = AgentPreviewSearch.search(
            turns: [turn],
            query: "PreviewSearch",
            options: AgentSessionSearchOptions(),
            expansionState: fullyExpandedState
        )
        #expect(fullyExpanded?.totalMatches == 8)
        #expect(fullyExpanded?.summaries["turn-1"]?.toolMatches == 3)
        #expect(fullyExpanded?.summaries["turn-1"]?.diffMatches == 2)
    }

    @Test
    func codexTurnTimelineInterleavesRepliesAndToolGroupsChronologically() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let prompt = ConversationMessage(isUser: true, text: "Check git status and fix", timestamp: t0)
        let msgX = ConversationMessage(isUser: false, text: "First checking status (X).", timestamp: t0.addingTimeInterval(1))
        let tool1 = AgentToolUse(id: "tool-1", name: "Bash", input: "git status", output: "clean", status: .completed, turnID: "turn-chron", timestamp: t0.addingTimeInterval(2))
        let tool2 = AgentToolUse(id: "tool-2", name: "Read", input: "App.swift", output: "ok", status: .completed, turnID: "turn-chron", timestamp: t0.addingTimeInterval(3))
        let msgY = ConversationMessage(isUser: false, text: "Now editing file (Y).", timestamp: t0.addingTimeInterval(4))
        let tool3 = AgentToolUse(id: "tool-3", name: "Edit", input: "App.swift", output: "edited", status: .completed, turnID: "turn-chron", timestamp: t0.addingTimeInterval(5))
        let msgZ = ConversationMessage(isUser: false, text: "All done (Z).", timestamp: t0.addingTimeInterval(6))

        let turn = AgentConversationTurn(
            id: "turn-chron",
            turnID: "turn-chron",
            prompt: prompt,
            responses: [msgX, msgY, msgZ],
            tools: [tool1, tool2, tool3],
            diffs: [],
            startedAt: t0
        )

        let blocks = CodexTurnTimelineBuilder.build(turn: turn, isTurnRunning: false)
        #expect(blocks.count == 5)
        if case .assistantMessage(let id0, let m0, let ord0, let isLast0) = blocks[0] {
            #expect(id0 == "turn-chron:msg:0")
            #expect(m0.text == "First checking status (X).")
            #expect(ord0 == 0 && !isLast0)
        } else {
            Issue.record("Expected assistantMessage X at index 0")
        }
        if case .toolGroup(let gid0, _, let tools0, _, _) = blocks[1] {
            #expect(gid0 == "turn-chron:tools:0")
            #expect(tools0.map(\.id) == ["tool-1", "tool-2"])
        } else {
            Issue.record("Expected toolGroup [tool-1, tool-2] at index 1")
        }
        if case .assistantMessage(let id1, let m1, let ord1, let isLast1) = blocks[2] {
            #expect(id1 == "turn-chron:msg:1")
            #expect(m1.text == "Now editing file (Y).")
            #expect(ord1 == 1 && !isLast1)
        } else {
            Issue.record("Expected assistantMessage Y at index 2")
        }
        if case .toolGroup(let gid1, _, let tools1, _, _) = blocks[3] {
            #expect(gid1 == "turn-chron:tools:1")
            #expect(tools1.map(\.id) == ["tool-3"])
        } else {
            Issue.record("Expected toolGroup [tool-3] at index 3")
        }
        if case .assistantMessage(let id2, let m2, let ord2, let isLast2) = blocks[4] {
            #expect(id2 == "turn-chron:msg:2")
            #expect(m2.text == "All done (Z).")
            #expect(ord2 == 2 && isLast2)
        } else {
            Issue.record("Expected assistantMessage Z at index 4")
        }
    }

    @Test
    func previewSearchRespectsCollapsedPreviewTruncationAndMarkdownCountOverrides() {
        let hiddenTailPrompt = (1...12).map { "prompt line \($0)" }.joined(separator: "\n")
            + "\nHIDDEN_NEEDLE"
        let turn = AgentConversationTurn(
            id: "turn-trunc",
            turnID: "turn-trunc",
            prompt: ConversationMessage(isUser: true, text: hiddenTailPrompt),
            responses: [ConversationMessage(isUser: false, text: "Alpha **Alpha** [Alpha](https://Alpha.example)")],
            tools: [],
            diffs: [],
            startedAt: nil
        )

        // Collapsed prompt truncates at 10 lines, so text beyond line 10 is not matched.
        let hiddenResult = AgentPreviewSearch.search(
            turns: [turn],
            query: "HIDDEN_NEEDLE",
            options: AgentSessionSearchOptions()
        )
        #expect(hiddenResult?.totalMatches == 0)

        // Expanding the prompt makes the tail text visible and searchable.
        var expandedPrompt = AgentPreviewExpansionState()
        expandedPrompt.expandedPromptTurnIDs.insert("turn-trunc")
        let revealedResult = AgentPreviewSearch.search(
            turns: [turn],
            query: "HIDDEN_NEEDLE",
            options: AgentSessionSearchOptions(),
            expansionState: expandedPrompt
        )
        #expect(revealedResult?.totalMatches == 1)

        // Rendered markdown match count overrides raw markdown match count (e.g., skipping URL).
        let responseTarget = AgentPreviewSearchTarget.response(turnID: "turn-trunc")
        let overridden = AgentPreviewSearch.search(
            turns: [turn],
            query: "Alpha",
            options: AgentSessionSearchOptions(),
            markdownMatchCounts: [responseTarget: 3]
        )
        #expect(overridden?.totalMatches == 3)
        #expect(overridden?.matches.map(\.localIndex) == [0, 1, 2])
        #expect(overridden?.matches.allSatisfy(\.isMarkdownTarget) == true)
    }

    @Test
    func claudeTranscriptOmitsInternalTaskNotification() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("session.jsonl")
        let lines = [
            #"{"type":"user","uuid":"internal","message":{"role":"user","content":"<task-notification>\n<summary>Explore completed</summary>\n<result>Internal report</result>\n</task-notification>"}}"#,
            #"{"type":"user","uuid":"prompt-1","timestamp":"2026-11-09T10:00:00.000Z","message":{"role":"user","content":"Explain the result clearly"}}"#,
            #"{"type":"assistant","timestamp":"2026-11-09T10:00:01.000Z","message":{"role":"assistant","content":[{"type":"text","text":"The background analysis completed successfully."}]}}"#,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.claudeConversation(path: transcript.path)

        #expect(TranscriptParser.claudeTitle(path: transcript.path) == "Explain the result clearly")
        #expect(messages.map(\.isUser) == [true, false])
        #expect(messages.map(\.text) == [
            "Explain the result clearly",
            "The background analysis completed successfully.",
        ])
    }

    @Test
    func claudeTranscriptPreservesHumanTaskNotificationQuote() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("session.jsonl")
        let line = #"{"type":"user","uuid":"prompt-1","origin":{"kind":"human"},"promptSource":"typed","turnOrigin":"human","message":{"role":"user","content":"<task-notification> is visible when I type it"}}"#
        try line.write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.claudeConversation(path: transcript.path)

        #expect(TranscriptParser.claudeTitle(path: transcript.path) == "<task-notification> is visible when I type it")
        #expect(messages.map(\.text) == ["<task-notification> is visible when I type it"])
    }

    @Test
    func claudeTranscriptIncludesQueuedFollowUpPromptAndAttributesToolsAndDiffs() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("session.jsonl")
        let lines = [
            #"{"type":"user","uuid":"u1","promptId":"p1","timestamp":"2026-12-06T14:31:21.749Z","origin":{"kind":"human"},"promptSource":"typed","turnOrigin":"human","message":{"role":"user","content":"First task"}}"#,
            #"{"type":"assistant","uuid":"a1","timestamp":"2026-12-06T14:32:00.000Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Write","input":{"file_path":"/tmp/first.txt","content":"a\n"}}]}}"#,
            #"{"type":"user","uuid":"tr1","promptId":"p1","timestamp":"2026-12-06T14:32:01.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]},"toolUseResult":{"type":"create","filePath":"/tmp/first.txt","content":"a\n"}}"#,
            #"{"type":"user","uuid":"u2","promptId":"p2","timestamp":"2026-12-06T14:39:08.012Z","origin":{"kind":"human"},"promptSource":"queued","turnOrigin":"human","message":{"role":"user","content":"这个叫拔萝卜"}}"#,
            #"{"type":"assistant","uuid":"a2","timestamp":"2026-12-06T14:40:30.485Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"t2","name":"Write","input":{"file_path":"/tmp/second.txt","content":"b\n"}}]}}"#,
            #"{"type":"user","uuid":"tr2","promptId":"p2","timestamp":"2026-12-06T14:40:30.633Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t2","content":"ok"}]},"toolUseResult":{"type":"create","filePath":"/tmp/second.txt","content":"b\n"}}"#,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.claudeConversation(path: transcript.path)
        let tools = AgentToolUseParser.parseClaudeLike(path: transcript.path)
        let diffs = AgentTranscriptDiffParser.parseClaudeLike(path: transcript.path)
        let turns = AgentConversationTurnBuilder.build(detail: AgentSessionDetail(
            messages: messages,
            tools: tools,
            diffs: diffs,
            tokenUsage: nil,
            turnTimings: []
        ))

        #expect(messages.map(\.text) == ["First task", "这个叫拔萝卜"])
        #expect(turns.count == 2)
        #expect(turns[0].prompt?.text == "First task")
        #expect(turns[0].tools.map(\.id) == ["t1"])
        #expect(turns[0].diffs.map(\.filePath) == ["/tmp/first.txt"])
        #expect(turns[1].prompt?.text == "这个叫拔萝卜")
        #expect(turns[1].tools.map(\.id) == ["t2"])
        #expect(turns[1].diffs.map(\.filePath) == ["/tmp/second.txt"])
    }

    @Test
    func codexToolUsePairsCallWithOutput() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("rollout.jsonl")
        let lines = [
            """
            {"timestamp":"2026-07-29T09:59:59.000Z","type":"turn_context","payload":{"turn_id":"turn-1"}}
            """,
            """
            {"timestamp":"2026-07-29T10:00:00.000Z","type":"response_item","payload":{"type":"function_call","name":"apply_patch","arguments":"{\\"path\\":\\"file.swift\\"}","call_id":"call-1"}}
            """,
            """
            {"timestamp":"2026-07-29T10:00:01.000Z","type":"response_item","payload":{"type":"function_call_output","call_id":"call-1","output":"updated"}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let tools = AgentToolUseParser.parseCodex(path: transcript.path)

        #expect(tools.count == 1)
        #expect(tools[0].name == "apply_patch")
        #expect(tools[0].input.contains("file.swift"))
        #expect(tools[0].output == "updated")
        #expect(tools[0].status == .completed)
        #expect(tools[0].turnID == "turn-1")
    }

    @Test
    func traeCliHistoryMutationProvidesConversationAndTools() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("rollout.jsonl")
        let lines = [
            """
            {"timestamp":"2026-09-17T04:26:58.539Z","type":"history_mutation","payload":{"operation":"append","turn_id":"turn-1","items":[{"type":"message","role":"user","content":[{"type":"input_text","text":"Summarize this directory"}]}]}}
            """,
            """
            {"timestamp":"2026-09-17T04:27:00.000Z","type":"history_mutation","payload":{"operation":"append","turn_id":"turn-1","items":[{"type":"message","role":"assistant","phase":"commentary","content":[{"type":"output_text","text":"I will inspect the files."}]},{"type":"function_call","name":"exec","arguments":"{\\"cmd\\":\\"rg --files\\"}","call_id":"call-1"}]}}
            """,
            """
            {"timestamp":"2026-09-17T04:27:01.000Z","type":"history_mutation","payload":{"operation":"append","turn_id":"turn-1","items":[{"type":"function_call_output","call_id":"call-1","output":[{"type":"input_text","text":"file.txt"}]},{"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"The directory contains one file."}]}]}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.codexConversation(path: transcript.path)
        let tools = AgentToolUseParser.parseCodex(path: transcript.path)

        #expect(TranscriptParser.codexTitle(path: transcript.path) == "Summarize this directory")
        #expect(messages.map(\.isUser) == [true, false, false])
        #expect(messages.map(\.text) == [
            "Summarize this directory",
            "I will inspect the files.",
            "The directory contains one file.",
        ])
        #expect(messages.allSatisfy { $0.turnID == "turn-1" })
        // `try #require` stops the test instead of trapping the whole test host
        // on an out-of-range index when no tool was parsed.
        let tool = try #require(tools.first)
        #expect(tools.count == 1)
        #expect(tool.name == "exec")
        #expect(tool.output?.contains("file.txt") == true)
        #expect(tool.status == .completed)
        #expect(tool.turnID == "turn-1")
    }

    @Test
    func codexPaginatedHistoryProvidesConversation() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("rollout.jsonl")
        let lines = [
            """
            {"timestamp":"2026-09-18T12:51:54.000Z","type":"session_meta","payload":{"id":"thread-1","cwd":"/tmp","cli_version":"0.153.4","history_mode":"paginated"}}
            """,
            """
            {"timestamp":"2026-09-18T12:51:58.251Z","type":"response_item","payload":{"type":"message","role":"developer","content":[{"type":"input_text","text":"<skills_instructions>"}],"internal_chat_message_metadata_passthrough":{"turn_id":"turn-1","content_item_kinds":["host_skills.instructions"]}}}
            """,
            """
            {"timestamp":"2026-09-18T12:51:58.251Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>"}],"internal_chat_message_metadata_passthrough":{"turn_id":"turn-1","content_item_kinds":["environments.environment_context"]}}}
            """,
            """
            {"timestamp":"2026-09-18T12:51:58.253Z","type":"turn_context","payload":{"turn_id":"turn-1","cwd":"/tmp"}}
            """,
            """
            {"timestamp":"2026-09-18T12:51:58.789Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"What is 2+2?"}],"internal_chat_message_metadata_passthrough":{"turn_id":"turn-1","content_item_kinds":["user.text"]}}}
            """,
            """
            {"timestamp":"2026-09-18T12:51:58.789Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"turn-1","item":{"type":"UserMessage","content":[{"type":"text","text":"What is 2+2?","text_elements":[]}]}}}
            """,
            """
            {"timestamp":"2026-09-18T12:52:03.121Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"turn-1","item":{"type":"AgentMessage","content":[{"type":"Text","text":"4"}],"phase":"final_answer"}}}
            """,
            """
            {"timestamp":"2026-09-18T12:52:03.122Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"4"}],"phase":"final_answer"}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.codexConversation(path: transcript.path)

        #expect(TranscriptParser.codexTitle(path: transcript.path) == "What is 2+2?")
        #expect(messages.map(\.isUser) == [true, false])
        #expect(messages.map(\.text) == ["What is 2+2?", "4"])
        #expect(messages.allSatisfy { $0.turnID == "turn-1" })
    }

    @Test
    func codexConversationStreamsEntireLargeRollout() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("rollout.jsonl")
        let filler = String(repeating: "x", count: (8 * 1024 * 1024) + 1024)
        let lines = [
            """
            {"timestamp":"2026-09-18T12:00:00.000Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"turn-1","item":{"type":"UserMessage","content":[{"type":"text","text":"Early prompt"}]}}}
            """,
            """
            {"timestamp":"2026-09-18T12:00:01.000Z","type":"response_item","payload":{"type":"custom_tool_call_output","output":"\(filler)"}}
            """,
            """
            {"timestamp":"2026-09-18T12:00:02.000Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"turn-2","item":{"type":"UserMessage","content":[{"type":"text","text":"Late prompt"}]}}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        var messages = TranscriptParser.codexConversation(path: transcript.path)
        #expect(messages.map(\.text) == ["Early prompt", "Late prompt"])

        let handle = try FileHandle(forWritingTo: transcript)
        handle.seekToEndOfFile()
        handle.write(Data("""
        \n{"timestamp":"2026-09-18T12:00:03.000Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"turn-3","item":{"type":"UserMessage","content":[{"type":"text","text":"Appended prompt"}]}}}\n
        """.utf8))
        handle.closeFile()
        messages = TranscriptParser.codexConversation(path: transcript.path)

        #expect(messages.map(\.text) == ["Early prompt", "Late prompt", "Appended prompt"])
    }

    @Test
    func codexLifecycleProvidesTurnTimingAndNewestFirstOrder() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("rollout.jsonl")
        let lines = [
            """
            {"timestamp":"2026-09-18T12:00:00.100Z","type":"event_msg","payload":{"type":"task_started","turn_id":"turn-1","started_at":1789732800}}
            """,
            """
            {"timestamp":"2026-09-18T12:00:00.200Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"turn-1","item":{"type":"UserMessage","content":[{"type":"text","text":"First prompt"}]}}}
            """,
            """
            {"timestamp":"2026-09-18T12:00:01.650Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-1","completed_at":1789732801,"duration_ms":1550}}
            """,
            """
            {"timestamp":"2026-09-18T12:01:00.000Z","type":"event_msg","payload":{"type":"task_started","turn_id":"turn-2","started_at":1789732860}}
            """,
            """
            {"timestamp":"2026-09-18T12:01:00.100Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"turn-2","item":{"type":"UserMessage","content":[{"type":"text","text":"Second prompt"}]}}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let parsed = TranscriptParser.codexTranscript(path: transcript.path)
        let turns = AgentConversationTurnBuilder.build(detail: AgentSessionDetail(
            messages: ConversationMessage.withStableIDs(parsed.messages),
            tools: [],
            diffs: [],
            turnTimings: parsed.turnTimings
        ))
        let displayed = AgentConversationTurnOrder.newestFirst(turns)

        #expect(turns.count == 2)
        #expect(turns[0].startedAt == Date(timeIntervalSince1970: 1_789_732_800.1))
        #expect(turns[0].endedAt == Date(timeIntervalSince1970: 1_789_732_801.65))
        #expect(turns[0].duration == 1.55)
        #expect(turns[1].startedAt == Date(timeIntervalSince1970: 1_789_732_860))
        #expect(turns[1].endedAt == nil)
        #expect(turns[1].duration == nil)
        #expect(displayed.map { $0.prompt?.text } == ["Second prompt", "First prompt"])
    }

    @Test
    func codexResponseItemsAreLastResortConversation() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("rollout.jsonl")
        let lines = [
            """
            {"timestamp":"2026-09-18T12:51:58.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>\\n  <cwd>/tmp</cwd>"}]}}
            """,
            """
            {"timestamp":"2026-09-18T12:51:59.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"List the files"}]}}
            """,
            """
            {"timestamp":"2026-09-18T12:52:00.000Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"There are two files."}]}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.codexConversation(path: transcript.path)

        #expect(TranscriptParser.codexTitle(path: transcript.path) == "List the files")
        #expect(messages.map(\.text) == ["List the files", "There are two files."])
    }

    @Test
    func contributionSnapshotsRestoreDeletionDiff() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let states = directory.appendingPathComponent("turn-snapshots", isDirectory: true)
        let blobs = directory.appendingPathComponent("snapshot-blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: states, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)

        let beforeBlob = "before-blob"
        let afterBlob = "after-blob"
        try "let kept = true\nlet removed = true\n"
            .write(to: blobs.appendingPathComponent(beforeBlob), atomically: true, encoding: .utf8)
        try "let kept = true\n"
            .write(to: blobs.appendingPathComponent(afterBlob), atomically: true, encoding: .utf8)

        let sessionID = "session-1"
        let state: [String: Any] = [
            "turnId": "turn-1",
            "toolSpans": [
                "tool-1": [
                    "toolName": "apply_patch",
                    "startedAt": "2026-07-29T10:00:00.000Z",
                    "roots": [
                        "/repo": [
                            "before": [
                                "files": [
                                    "Sources/File.swift": [
                                        "exists": true,
                                        "blobId": beforeBlob,
                                    ],
                                ],
                            ],
                            "after": [
                                "files": [
                                    "Sources/File.swift": [
                                        "exists": true,
                                        "blobId": afterBlob,
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: state)
        try data.write(to: states.appendingPathComponent("\(sessionID)-turn-1.json"))

        let diffs = AgentContributionDiffLoader.load(sessionId: sessionID, logDirectory: directory)

        #expect(diffs.count == 1)
        #expect(diffs[0].filePath == "Sources/File.swift")
        #expect(diffs[0].patch.contains("-let removed = true"))
        #expect(diffs[0].additions == 0)
        #expect(diffs[0].deletions == 1)
        #expect(diffs[0].turnID == "turn-1")
    }

    @Test
    func contributionSnapshotsMergeRepeatedChangesToSameFileWithinTurn() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let states = directory.appendingPathComponent("turn-snapshots", isDirectory: true)
        let blobs = directory.appendingPathComponent("snapshot-blobs", isDirectory: true)
        try FileManager.default.createDirectory(at: states, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: blobs, withIntermediateDirectories: true)

        let beforeBlob = "before-blob"
        let middleBlob = "middle-blob"
        let afterBlob = "after-blob"
        try "let value = 1\n"
            .write(to: blobs.appendingPathComponent(beforeBlob), atomically: true, encoding: .utf8)
        try "let value = 2\n"
            .write(to: blobs.appendingPathComponent(middleBlob), atomically: true, encoding: .utf8)
        try "let value = 3\nlet added = true\n"
            .write(to: blobs.appendingPathComponent(afterBlob), atomically: true, encoding: .utf8)

        let sessionID = "session-1"
        let state: [String: Any] = [
            "turnId": "turn-1",
            "toolSpans": [
                "tool-2": contributionToolSpan(
                    startedAt: "2026-07-29T10:00:02.000Z",
                    beforeBlob: middleBlob,
                    afterBlob: afterBlob
                ),
                "tool-1": contributionToolSpan(
                    startedAt: "2026-07-29T10:00:01.000Z",
                    beforeBlob: beforeBlob,
                    afterBlob: middleBlob
                ),
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: state)
        try data.write(to: states.appendingPathComponent("\(sessionID)-turn-1.json"))

        let diffs = AgentContributionDiffLoader.load(sessionId: sessionID, logDirectory: directory)

        #expect(diffs.count == 1)
        #expect(diffs[0].filePath == "Sources/File.swift")
        #expect(diffs[0].patch.contains("-let value = 1"))
        #expect(diffs[0].patch.contains("+let value = 3"))
        #expect(diffs[0].patch.contains("+let added = true"))
        #expect(!diffs[0].patch.contains("let value = 2"))
        #expect(diffs[0].additions == 2)
        #expect(diffs[0].deletions == 1)
        #expect(diffs[0].turnID == "turn-1")
    }

    @Test
    func transcriptDisplayNeedsExpansionForLongCharactersOrLineCount() {
        #expect(!AgentTranscriptDisplay.needsExpansion("short single line"))
        #expect(!AgentTranscriptDisplay.needsExpansion(Array(repeating: "line", count: 10).joined(separator: "\n")))
        #expect(AgentTranscriptDisplay.needsExpansion(Array(repeating: "line", count: 11).joined(separator: "\n")))
        #expect(AgentTranscriptDisplay.needsExpansion(String(repeating: "a", count: 500)))
    }

    @Test
    func codexTranscriptExtractsFileChangeDiffsAndSkipsFailedChanges() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("rollout.jsonl")
        let lines = [
            """
            {"timestamp":"2026-11-17T12:00:00.000Z","type":"turn_context","payload":{"turn_id":"turn-1"}}
            """,
            """
            {"timestamp":"2026-11-17T12:00:01.000Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"turn-1","item":{"type":"FileChange","id":"fc-1","status":"completed","changes":{"/repo/Sources/App.swift":{"type":"update","unified_diff":"@@ -10,3 +10,3 @@\\n let a = 1\\n-let b = 2\\n+let b = 3\\n let c = 4","move_path":null},"/repo/Sources/New.swift":{"type":"add","content":"let created = true\\n"},"/repo/Sources/Old.swift":{"type":"delete","content":"let old = true\\n"}}}}}
            """,
            """
            {"timestamp":"2026-11-17T12:00:02.000Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"turn-1","item":{"type":"FileChange","id":"fc-failed","status":"failed","changes":{"/repo/Sources/Ignored.swift":{"type":"add","content":"ignored\\n"}}}}}
            """,
            """
            {"timestamp":"2026-11-17T12:00:03.000Z","type":"response_item","payload":{"type":"custom_tool_call","name":"apply_patch","call_id":"call-dup","input":"*** Begin Patch\\n*** Add File: /repo/Sources/New.swift\\n+let created = true\\n*** End Patch"}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let diffs = AgentTranscriptDiffParser.parseCodex(path: transcript.path)

        #expect(diffs.count == 3)
        #expect(diffs.map(\.filePath) == [
            "/repo/Sources/App.swift",
            "/repo/Sources/New.swift",
            "/repo/Sources/Old.swift",
        ])
        #expect(diffs[0].additions == 1)
        #expect(diffs[0].deletions == 1)
        #expect(diffs[0].turnID == "turn-1")
        #expect(DiffReviewDocument(patch: diffs[0].patch).hunks.count == 1)
        #expect(diffs[1].additions == 1)
        #expect(diffs[1].deletions == 0)
        #expect(diffs[1].patch.contains("--- /dev/null"))
        #expect(diffs[2].additions == 0)
        #expect(diffs[2].deletions == 1)
        #expect(diffs[2].patch.contains("+++ /dev/null"))
    }

    @Test
    func codexTranscriptFallsBackToApplyPatchWhenNoFileChangeEmitted() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("rollout.jsonl")
        let patch = """
        *** Begin Patch
        *** Update File: /repo/Sources/Foo.swift
        @@
         let kept = 1
        -let old = 2
        +let fresh = 3
        *** Add File: /repo/Sources/Bar.swift
        +struct Bar {}
        *** End Patch
        """
        let patchJSON = try String(
            data: JSONSerialization.data(withJSONObject: patch, options: [.fragmentsAllowed]),
            encoding: .utf8
        )!
        let failedPatch = "*** Begin Patch\n*** Add File: /repo/Sources/Failed.swift\n+nope\n*** End Patch"
        let failedPatchJSON = try String(
            data: JSONSerialization.data(withJSONObject: failedPatch, options: [.fragmentsAllowed]),
            encoding: .utf8
        )!
        let lines = [
            """
            {"timestamp":"2026-11-17T12:00:00.000Z","type":"turn_context","payload":{"turn_id":"turn-1"}}
            """,
            """
            {"timestamp":"2026-11-17T12:00:01.000Z","type":"response_item","payload":{"type":"custom_tool_call","name":"apply_patch","call_id":"call-1","input":\(patchJSON)}}
            """,
            """
            {"timestamp":"2026-11-17T12:00:02.000Z","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"call-1","output":"Exit code: 0\\nOutput:\\nSuccess."}}
            """,
            """
            {"timestamp":"2026-11-17T12:00:03.000Z","type":"response_item","payload":{"type":"custom_tool_call","name":"apply_patch","call_id":"call-2","input":\(failedPatchJSON)}}
            """,
            """
            {"timestamp":"2026-11-17T12:00:04.000Z","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"call-2","output":"Exit code: 1\\nOutput:\\napply_patch verification failed"}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let diffs = AgentTranscriptDiffParser.parseCodex(path: transcript.path)

        #expect(diffs.count == 2)
        #expect(diffs.map(\.filePath) == ["/repo/Sources/Foo.swift", "/repo/Sources/Bar.swift"])
        #expect(diffs[0].additions == 1)
        #expect(diffs[0].deletions == 1)
        #expect(diffs[0].turnID == "turn-1")
        #expect(DiffReviewDocument(patch: diffs[0].patch).hunks.count == 1)
        #expect(diffs[1].additions == 1)
        #expect(DiffReviewDocument(patch: diffs[1].patch).hunks.count == 1)
    }

    @Test
    func claudeTranscriptExtractsStructuredPatchAndCreatedFileDiffs() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("session.jsonl")
        let lines = [
            """
            {"type":"user","promptId":"prompt-1","timestamp":"2026-11-24T10:00:00.000Z","message":{"role":"user","content":"Update script"}}
            """,
            """
            {"type":"assistant","timestamp":"2026-11-24T10:00:01.000Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"tool-edit","name":"Edit","input":{"file_path":"/repo/build.sh","old_string":"old","new_string":"new"}},{"type":"tool_use","id":"tool-write","name":"Write","input":{"file_path":"/repo/note.md","content":"hello\\nworld\\n"}},{"type":"tool_use","id":"tool-err","name":"Edit","input":{"file_path":"/repo/fail.sh","old_string":"a","new_string":"b"}}]}}
            """,
            """
            {"type":"user","promptId":"prompt-1","timestamp":"2026-11-24T10:00:02.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tool-edit","content":"ok"}]},"toolUseResult":{"filePath":"/repo/build.sh","oldString":"old","newString":"new","structuredPatch":[{"oldStart":4,"oldLines":3,"newStart":4,"newLines":3,"lines":[" top","-old","+new"," bottom"]}]}}
            """,
            """
            {"type":"user","promptId":"prompt-1","timestamp":"2026-11-24T10:00:03.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tool-write","content":"created"}]},"toolUseResult":{"type":"create","filePath":"/repo/note.md","content":"hello\\nworld\\n","originalFile":null,"structuredPatch":[]}}
            """,
            """
            {"type":"user","promptId":"prompt-1","timestamp":"2026-11-24T10:00:04.000Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tool-err","is_error":true,"content":"failed"}]}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let diffs = AgentTranscriptDiffParser.parseClaudeLike(path: transcript.path)

        #expect(diffs.count == 2)
        #expect(diffs[0].filePath == "/repo/build.sh")
        #expect(diffs[0].turnID == "prompt-1")
        #expect(diffs[0].additions == 1)
        #expect(diffs[0].deletions == 1)
        #expect(DiffReviewDocument(patch: diffs[0].patch).hunks.count == 1)
        #expect(diffs[1].filePath == "/repo/note.md")
        #expect(diffs[1].turnID == "prompt-1")
        #expect(diffs[1].additions == 2)
        #expect(diffs[1].deletions == 0)
        #expect(diffs[1].patch.contains("--- /dev/null"))
    }

    @Test
    func cursorTranscriptExtractsStrReplaceAndWriteDiffsAcrossTurns() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("cursor.jsonl")
        let lines = [
            """
            {"role":"user","message":{"content":[{"type":"text","text":"Fix bug"}]}}
            """,
            """
            {"role":"assistant","message":{"content":[{"type":"tool_use","name":"StrReplace","input":{"path":"/repo/File.swift","old_string":"let a = 1\\nlet b = 2","new_string":"let a = 1\\nlet b = 3"}},{"type":"tool_use","name":"Write","input":{"path":"/repo/New.swift","contents":"let x = 42\\n"}},{"type":"text","text":"Done"}]}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.cursorConversation(path: transcript.path)
        let tools = AgentToolUseParser.parseClaudeLike(path: transcript.path, isCursor: true)
        let diffs = AgentTranscriptDiffParser.parseClaudeLike(path: transcript.path, isCursor: true)
        let turns = AgentConversationTurnBuilder.build(detail: AgentSessionDetail(
            messages: messages,
            tools: tools,
            diffs: diffs
        ))

        #expect(turns.count == 1)
        #expect(turns[0].tools.count == 2)
        #expect(turns[0].diffs.count == 2)
        #expect(turns[0].diffs[0].filePath == "/repo/File.swift")
        #expect(turns[0].diffs[0].additions == 1)
        #expect(turns[0].diffs[0].deletions == 1)
        #expect(DiffReviewDocument(patch: turns[0].diffs[0].patch).hunks.count == 1)
        #expect(turns[0].diffs[1].filePath == "/repo/New.swift")
        #expect(turns[0].diffs[1].additions == 1)
    }

    @Test
    func cursorTranscriptExtractsDynamicDeleteAndIgnoresExternalMCPDelete() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("cursor-delete.jsonl")
        let lines = [
            """
            {"role":"user","message":{"content":[{"type":"text","text":"Remove obsolete files"}]}}
            """,
            """
            {"role":"assistant","message":{"content":[{"type":"tool_use","name":"CallDynamicTool","input":{"namespace":"cursor","toolName":"Delete","arguments":{"path":"/repo/OldA.kt"}}},{"type":"tool_use","name":"Delete","input":{"path":"/repo/OldB.kt"}},{"type":"tool_use","name":"CallDynamicTool","input":{"namespace":"lark-drive","toolName":"Delete","arguments":{"path":"/remote/Doc.md"}}},{"type":"tool_use","name":"StrReplace","input":{"path":"/repo/Keep.kt","old_string":"val x = 1","new_string":"val x = 2"}},{"type":"text","text":"Removed"}]}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let diffs = AgentTranscriptDiffParser.parseClaudeLike(path: transcript.path, isCursor: true)
        #expect(diffs.count == 3)
        #expect(diffs[0].filePath == "/repo/OldA.kt")
        #expect(diffs[0].toolName == "Delete")
        #expect(diffs[0].isDeleted)
        #expect(diffs[0].diffReviewEntry.status == .deleted)
        #expect(diffs[0].patch.contains("+++ /dev/null"))

        #expect(diffs[1].filePath == "/repo/OldB.kt")
        #expect(diffs[1].isDeleted)

        #expect(diffs[2].filePath == "/repo/Keep.kt")
        #expect(!diffs[2].isDeleted)
        #expect(diffs[2].additions == 1)
        #expect(diffs[2].deletions == 1)
    }

    @Test
    func mergedByFilePreservesDeletedStatusAfterEarlierEdit() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("cursor-edit-then-delete.jsonl")
        let lines = [
            """
            {"role":"user","message":{"content":[{"type":"text","text":"Edit then delete"}]}}
            """,
            """
            {"role":"assistant","message":{"content":[{"type":"tool_use","name":"StrReplace","input":{"path":"/repo/Temp.kt","old_string":"a","new_string":"b"}},{"type":"tool_use","name":"CallDynamicTool","input":{"namespace":"cursor","toolName":"Delete","arguments":{"path":"/repo/Temp.kt"}}}]}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let diffs = AgentTranscriptDiffParser.parseClaudeLike(path: transcript.path, isCursor: true)
        let merged = AgentCodeDiff.mergedByFile(diffs)
        #expect(merged.count == 1)
        #expect(merged[0].filePath == "/repo/Temp.kt")
        #expect(merged[0].isDeleted)
        #expect(merged[0].diffReviewStatus == .deleted)
    }

    @Test
    func detailLoaderMergeDiffsDeduplicatesSnapshotCoverage() {
        let snapshot = AgentCodeDiff(
            id: "snap-1",
            toolName: "apply_patch",
            filePath: "/repo/Sources/A.swift",
            patch: "+snap",
            additions: 1,
            deletions: 0,
            turnID: "turn-1",
            timestamp: Date(timeIntervalSince1970: 10)
        )
        let duplicateTranscript = AgentCodeDiff(
            id: "tr-1",
            toolName: "apply_patch",
            filePath: "/repo/Sources/A.swift",
            patch: "+tr",
            additions: 1,
            deletions: 0,
            turnID: "turn-1",
            timestamp: Date(timeIntervalSince1970: 11)
        )
        let extraTranscript = AgentCodeDiff(
            id: "tr-2",
            toolName: "apply_patch",
            filePath: "/repo/Sources/B.swift",
            patch: "+b",
            additions: 1,
            deletions: 0,
            turnID: "turn-1",
            timestamp: Date(timeIntervalSince1970: 12)
        )

        let merged = AgentSessionDetailLoader.mergeDiffs(
            snapshot: [snapshot],
            transcript: [duplicateTranscript, extraTranscript]
        )

        #expect(merged.map(\.id) == ["snap-1", "tr-2"])
    }

    @Test
    func cursorTranscriptPreservesPromptImageAttachmentsPerTurn() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("cursor-images.jsonl")
        let firstPrompt = """
        [Image]
        <image_files>
        The following images were provided by the user:
        1. /tmp/first image.png
        2. /tmp/second.jpg
        2. /tmp/duplicate-ignored.jpg
        3. relative.png
        bad line
        </image_files>
        <timestamp>2026-12-08T12:00:00Z</timestamp>
        <user_query>
        Compare [Image #1] and [Image #2], but keep [Image #3].
        </user_query>
        """
        let secondPrompt = """
        <image_files>
        7. /tmp/later.webp
        </image_files>
        <user_query>Inspect [Image #7]</user_query>
        """
        let rows: [[String: Any]] = [
            [
                "role": "user",
                "promptId": "prompt-1",
                "message": ["content": [["type": "text", "text": firstPrompt]]],
            ],
            [
                "role": "assistant",
                "message": ["content": [["type": "text", "text": "First response"]]],
            ],
            [
                "role": "user",
                "promptId": "prompt-2",
                "message": ["content": [["type": "text", "text": secondPrompt]]],
            ],
        ]
        let data = try rows.map { row in
            let encoded = try JSONSerialization.data(withJSONObject: row)
            return try #require(String(data: encoded, encoding: .utf8))
        }.joined(separator: "\n")
        try data.write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.cursorConversation(path: transcript.path)
        #expect(messages.count == 3)
        #expect(messages[0].text == "Compare [Image #1] and [Image #2], but keep [Image #3].")
        #expect(messages[0].imageAttachments.map(\.ordinal) == [1, 2])
        #expect(messages[0].imageAttachments.compactMap { $0.fileURL?.path } == [
            "/tmp/first image.png",
            "/tmp/second.jpg",
        ])
        #expect(messages[1].imageAttachments.isEmpty)
        #expect(messages[2].text == "Inspect [Image #7]")
        #expect(messages[2].imageAttachments.map(\.ordinal) == [7])

        let turns = AgentConversationTurnBuilder.build(detail: AgentSessionDetail(
            messages: messages,
            tools: [],
            diffs: []
        ))
        #expect(turns.count == 2)
        #expect(turns[0].prompt?.imageAttachments.map(\.ordinal) == [1, 2])
        #expect(turns[1].prompt?.imageAttachments.map(\.ordinal) == [7])
    }

    @Test
    func cursorPromptAttachmentParserRejectsIncompleteAndCapsDeclarations() {
        #expect(CursorPromptAttachmentParser.attachments(
            in: "<image_files>\n1. /tmp/incomplete.png"
        ).isEmpty)

        let lines = (1...(CursorPromptAttachmentParser.maxAttachments + 8))
            .map { "\($0). /tmp/image-\($0).png" }
            .joined(separator: "\n")
        let attachments = CursorPromptAttachmentParser.attachments(
            in: "<image_files>\n\(lines)\n</image_files>"
        )
        #expect(attachments.count == CursorPromptAttachmentParser.maxAttachments)
        #expect(attachments.first?.ordinal == 1)
        #expect(attachments.last?.ordinal == CursorPromptAttachmentParser.maxAttachments)
    }

    @Test
    func conversationStableIDsIncludeAndPreserveImageAttachments() {
        let first = ConversationImageAttachment(
            ordinal: 1,
            source: .file(URL(fileURLWithPath: "/tmp/first.png"))
        )
        let changedPath = ConversationImageAttachment(
            ordinal: 1,
            source: .file(URL(fileURLWithPath: "/tmp/changed.png"))
        )
        let message = ConversationMessage(
            isUser: true,
            text: "Inspect [Image #1]",
            imageAttachments: [first]
        )
        let stable = ConversationMessage.withStableIDs([message])[0]
        let repeated = ConversationMessage.withStableIDs([message])[0]
        let changed = ConversationMessage.withStableIDs([
            ConversationMessage(
                isUser: true,
                text: message.text,
                imageAttachments: [changedPath]
            ),
        ])[0]

        #expect(stable == repeated)
        #expect(stable.imageAttachments == [first])
        #expect(stable.id != changed.id)
    }

    @Test
    func promptImagePresentationReplacesOnlyResolvedExactMarkers() {
        let source = "Compare [Image #1], [Image #2], [Image #1], [Image #3], and [Image #x]."
        let displayed = AgentPromptImagePresentation.displayText(
            source,
            resolvedOrdinals: [1, 3],
            imageLabel: { "Image \($0)" }
        )
        #expect(displayed == "Compare Image 1, [Image #2], Image 1, Image 3, and [Image #x].")
        #expect(AgentPromptImagePresentation.displayText(
            source,
            resolvedOrdinals: [],
            imageLabel: { "Image \($0)" }
        ) == source)
        #expect(AgentPromptImagePresentation.displayText(
            "[Image #1]",
            resolvedOrdinals: [1],
            imageLabel: { "Image \($0)" }
        ) == "Image 1")
    }

    @Test
    func osc7501SyntheticSessionNeverLeaksPrefixIntoTitleOrShortID() {
        var snapshot = SessionSnapshot()
        snapshot.source = "agy"
        snapshot.telemetryOrigin = .osc7501
        snapshot.cwd = "/Users/dev/workspace/adeck"

        let syntheticKey = "osc7501:A1B2C3D4-E5F6-7890-ABCD-EF1234567890"
        let record = AgentSessionRecord(hookSession: snapshot, sessionId: syntheticKey)

        #expect(record.isSyntheticOSC7501)
        #expect(record.isSyntheticSessionID)
        #expect(record.shortID.isEmpty)
        #expect(record.boundLiveSurfaceID == "A1B2C3D4-E5F6-7890-ABCD-EF1234567890")
        #expect(record.title == String(localized: "New Session"))
        #expect(!record.title.contains("osc7501"))
        #expect(snapshot.displayTitle(sessionId: syntheticKey) == "adeck")
    }

    @Test
    func composerInjectedImageLinesBecomeAttachmentsAndHideRawPaths() {
        let zhPath = "/var/folders/70/8djm9jfn717d61jc8hx7stj00000gn/T/adeck-composer-attachments/pasted-fe63ef2d.png"
        let zhPrompt = "这个是啥情况?\n\n附加图片：\(zhPath)"
        let userMsg = ConversationMessage(isUser: true, text: zhPrompt)

        #expect(userMsg.imageAttachments.count == 1)
        #expect(userMsg.imageAttachments[0].ordinal == 1)
        #expect(userMsg.imageAttachments[0].fileURL?.path == zhPath)

        // When thumbnail is resolved, strip the raw path line completely from bubble text.
        let resolvedDisplay = AgentPromptImagePresentation.displayText(
            userMsg.text,
            resolvedOrdinals: [1],
            attachments: userMsg.imageAttachments,
            imageLabel: { "Image \($0)" }
        )
        #expect(resolvedDisplay == "这个是啥情况?")

        // When temp file is missing/expired, show a compact localized marker instead of the raw temp path.
        let fallbackDisplay = AgentPromptImagePresentation.displayText(
            userMsg.text,
            resolvedOrdinals: [],
            attachments: userMsg.imageAttachments,
            imageLabel: { "Image \($0)" }
        )
        #expect(fallbackDisplay == "这个是啥情况?\n\n[Image 1]")
        #expect(!fallbackDisplay.contains("/var/folders/"))

        // Single-line sidebar preview must also strip composer attachment lines.
        #expect(AgentSessionPreviewCache.normalizeSingleLine(zhPrompt) == "这个是啥情况?")

        // English plain & annotated composer image lines are extracted identically.
        let enPrompt = "Please review\n\nAttached image: /tmp/a.png\nAttached annotated image: /tmp/b.jpg"
        let enMsg = ConversationMessage(isUser: true, text: enPrompt)
        #expect(enMsg.imageAttachments.count == 2)
        #expect(enMsg.imageAttachments.map(\.ordinal) == [1, 2])
        #expect(enMsg.imageAttachments[0].fileURL?.path == "/tmp/a.png")
        #expect(enMsg.imageAttachments[1].fileURL?.path == "/tmp/b.jpg")
        #expect(AgentPromptImagePresentation.displayText(
            enMsg.text,
            resolvedOrdinals: [1, 2],
            attachments: enMsg.imageAttachments,
            imageLabel: { "Image \($0)" }
        ) == "Please review")

        // Assistant messages must not turn plain text paths into user prompt attachments.
        let assistantMsg = ConversationMessage(isUser: false, text: zhPrompt)
        #expect(assistantMsg.imageAttachments.isEmpty)
    }

    @Test
    func composerInjectedFileRefsBecomeChipsAndPreserveInlineMentions() {
        let pdf1 = "/Users/dev/Documents/attachments/F/1/示例方案-年度计划A.pdf"
        let pdf2 = "/Users/dev/Documents/attachments/F/0/示例方案-年度计划B.pdf"
        let prompt = "帮我看看这两份文档，哪个更合适？\n\n@\(pdf1) @\(pdf2)"

        let extracted = AgentComposerPromptFileExtractor.extract(from: prompt)
        #expect(extracted.cleanedText == "帮我看看这两份文档，哪个更合适？")
        #expect(extracted.files.count == 2)
        #expect(extracted.files[0].displayName == "示例方案-年度计划A.pdf")
        #expect(extracted.files[0].subtitle == "/Users/dev/Documents/attachments/F/1")
        #expect(!extracted.files[0].isDirectory)
        #expect(extracted.files[1].displayName == "示例方案-年度计划B.pdf")
        #expect(AgentSessionPreviewCache.normalizeSingleLine(prompt) == "帮我看看这两份文档，哪个更合适？")

        // Quoted paths with spaces and directories (trailing slash) parse cleanly.
        let quotedPrompt = "@\"/Users/dev/My Docs/report 1.pdf\" @/Users/dev/folder/"
        let quoted = AgentComposerPromptFileExtractor.extract(from: quotedPrompt)
        #expect(quoted.cleanedText.isEmpty)
        #expect(quoted.files.count == 2)
        #expect(quoted.files[0].displayName == "report 1.pdf")
        #expect(quoted.files[0].subtitle == "/Users/dev/My Docs")
        #expect(!quoted.files[0].isDirectory)
        #expect(quoted.files[1].displayName == "folder")
        #expect(quoted.files[1].subtitle == "/Users/dev")
        #expect(quoted.files[1].isDirectory)

        // Workspace-relative paths resolve against workingDirectory.
        let rel = AgentComposerPromptFileExtractor.extract(from: "Review this\n\n@App/macos/Sources/Foo.swift")
        #expect(rel.cleanedText == "Review this")
        #expect(rel.files.count == 1)
        #expect(rel.files[0].subtitle == "App/macos/Sources")
        #expect(rel.files[0].resolvedURL(workingDirectory: "/repo")?.path == "/repo/App/macos/Sources/Foo.swift")

        // Plain @mentions, emails, URLs, and mixed prose lines stay untouched.
        let mentions = "Ask @alice about this\n@team\n@https://example.com/a.pdf\nCheck @App/foo.swift please"
        let untouched = AgentComposerPromptFileExtractor.extract(from: mentions)
        #expect(untouched.files.isEmpty)
        #expect(untouched.cleanedText == mentions)

        // Context target parser round-trips file attachment descriptors.
        let target = WincConversationContextTarget.parse("file_attachment\tt1\t\(pdf1)", hoveredCode: nil)
        #expect(target == .fileAttachment(turnID: "t1", attachmentID: pdf1))
    }

    @Test
    func promptImageThumbnailLoaderBoundsValidImagesAndRejectsInvalidFiles() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let valid = directory.appendingPathComponent("valid.png")
        let corrupt = directory.appendingPathComponent("corrupt.png")
        let missing = directory.appendingPathComponent("missing.png")
        let folder = directory.appendingPathComponent("folder.png", isDirectory: true)

        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 64,
            pixelsHigh: 32,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        for x in 0..<64 {
            for y in 0..<32 {
                bitmap.setColor(
                    NSColor(deviceRed: 0.1, green: 0.4, blue: 0.9, alpha: 1),
                    atX: x,
                    y: y
                )
            }
        }
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: valid)
        try Data("not an image".utf8).write(to: corrupt)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)

        let thumbnail = await AgentPromptImageThumbnailLoader.thumbnail(
            for: valid,
            maxPixelSize: 24
        )
        #expect(thumbnail != nil)
        #expect((thumbnail?.pixelWidth ?? 0) <= 24)
        #expect((thumbnail?.pixelHeight ?? 0) <= 24)
        #expect(await AgentPromptImageThumbnailLoader.thumbnail(for: corrupt) == nil)
        #expect(await AgentPromptImageThumbnailLoader.thumbnail(for: missing) == nil)
        #expect(await AgentPromptImageThumbnailLoader.thumbnail(for: folder) == nil)
    }

    @Test
    func claudeDirectAndQueuedImagePromptsPreserveEmbeddedAttachments() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("claude-images.jsonl")
        let png = try testPNGData(width: 32, height: 16)
        let encoded = png.base64EncodedString()
        let imageBlock: [String: Any] = [
            "type": "image",
            "source": [
                "type": "base64",
                "media_type": "image/png",
                "data": encoded,
            ],
        ]
        let rows: [[String: Any]] = [
            [
                "type": "user",
                "uuid": "direct-turn",
                "origin": ["kind": "human"],
                "imagePasteIds": [3],
                "message": [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": "Inspect this"],
                        imageBlock,
                    ],
                ],
            ],
            [
                "type": "attachment",
                "renderedRole": "system",
                "uuid": "queued-turn",
                "attachment": [
                    "type": "queued_command",
                    "commandMode": "prompt",
                    "humanTurn": true,
                    "origin": ["kind": "human"],
                    "imagePasteIds": [7],
                    "prompt": [imageBlock],
                ],
            ],
            [
                "type": "assistant",
                "uuid": "assistant-after-queue",
                "message": [
                    "role": "assistant",
                    "content": [[
                        "type": "tool_use",
                        "id": "tool-after-queue",
                        "name": "Read",
                        "input": ["file_path": "/tmp/file"],
                    ]],
                ],
            ],
        ]
        try jsonLines(rows).write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.claudeConversation(path: transcript.path)
        #expect(messages.count == 2)
        #expect(messages[0].text == "Inspect this")
        #expect(messages[0].imageAttachments.map(\.ordinal) == [3])
        #expect(messages[1].text.isEmpty)
        #expect(messages[1].turnID == "queued-turn")
        #expect(messages[1].imageAttachments.map(\.ordinal) == [7])
        guard case .embedded(let data, let mediaType, let digest) = messages[0].imageAttachments[0].source else {
            Issue.record("Expected embedded Claude image")
            return
        }
        #expect(data == png)
        #expect(mediaType == "image/png")
        #expect(digest == AgentPromptEmbeddedImageValidator.digest(png))
        #expect(AgentSessionContent.hasConversation([messages[1]]))

        let tools = AgentToolUseParser.parseClaudeLike(path: transcript.path)
        #expect(tools.count == 1)
        #expect(tools[0].turnID == "queued-turn")

        let thumbnail = await AgentPromptImageThumbnailLoader.thumbnail(
            for: messages[0].imageAttachments[0],
            maxPixelSize: 20
        )
        #expect(thumbnail != nil)
        #expect((thumbnail?.pixelWidth ?? 0) <= 20)
    }

    @Test
    func claudeRejectsNestedMalformedAndAmbiguouslyNumberedImages() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("claude-invalid-images.jsonl")
        let png = try testPNGData(width: 8, height: 8)
        let imageBlock: [String: Any] = [
            "type": "image",
            "source": [
                "type": "base64",
                "media_type": "image/png",
                "data": png.base64EncodedString(),
            ],
        ]
        let rows: [[String: Any]] = [
            [
                "type": "user",
                "uuid": "ambiguous",
                "origin": ["kind": "human"],
                "imagePasteIds": [1, 1],
                "message": [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": "Keep the text"],
                        imageBlock,
                        imageBlock,
                    ],
                ],
            ],
            [
                "type": "user",
                "uuid": "tool-result",
                "message": [
                    "role": "user",
                    "content": [[
                        "type": "tool_result",
                        "content": [imageBlock],
                    ]],
                ],
                "toolUseResult": ["type": "image"],
            ],
            [
                "type": "api-request-blob",
                "uuid": "blob",
                "message": ["role": "user", "content": [imageBlock]],
            ],
        ]
        try jsonLines(rows).write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.claudeConversation(path: transcript.path)
        #expect(messages.count == 1)
        #expect(messages[0].text == "Keep the text")
        #expect(messages[0].imageAttachments.isEmpty)
    }

    @Test
    func codexAndTraeRolloutImagesPreserveOrdinalsCwdAndEnrichment() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let worktree = directory.appendingPathComponent("worktree", isDirectory: true)
        try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
        let transcript = directory.appendingPathComponent("rollout.jsonl")
        let rows: [[String: Any]] = [
            ["type": "session_meta", "payload": ["cwd": directory.path]],
            ["type": "turn_context", "payload": ["turn_id": "turn-1", "cwd": worktree.path]],
            [
                "type": "history_mutation",
                "payload": [
                    "operation": "append",
                    "turn_id": "turn-1",
                    "items": [[
                        "type": "message",
                        "role": "user",
                        "content": [["type": "input_text", "text": "Compare images"]],
                    ]],
                ],
            ],
            [
                "type": "event_msg",
                "payload": [
                    "type": "item_completed",
                    "turn_id": "turn-1",
                    "item": [
                        "type": "UserMessage",
                        "content": [
                            ["type": "text", "text": "Compare images"],
                            ["type": "image", "image_url": "https://example.invalid/remote.png"],
                            ["type": "local_image", "path": "relative.png"],
                            ["type": "local_image", "path": "/tmp/absolute.png"],
                        ],
                    ],
                ],
            ],
        ]
        try jsonLines(rows).write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.codexTranscript(path: transcript.path).messages
        #expect(messages.count == 1)
        #expect(messages[0].text == "Compare images")
        #expect(messages[0].imageAttachments.map(\.ordinal) == [2, 3])
        #expect(messages[0].imageAttachments.compactMap { $0.fileURL?.path } == [
            worktree.appendingPathComponent("relative.png").standardizedFileURL.path,
            "/tmp/absolute.png",
        ])
    }

    @Test
    func codexCanonicalImageFrameIsStrictAndSupportsImageOnlyTurns() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("response-images.jsonl")
        let content: [[String: Any]] = [
            ["type": "input_text", "text": "<image name=[Image #4] path=\"/tmp/four.png\">"],
            ["type": "input_image", "image_url": "data:image/png;base64,AAAA"],
            ["type": "input_text", "text": "</image>"],
        ]
        let rows: [[String: Any]] = [[
            "type": "response_item",
            "payload": [
                "type": "message",
                "role": "user",
                "content": content,
                "internal_chat_message_metadata_passthrough": [
                    "turn_id": "turn-image-only",
                    "content_item_kinds": ["user.image"],
                ],
            ],
        ]]
        try jsonLines(rows).write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.codexTranscript(path: transcript.path).messages
        #expect(messages.count == 1)
        #expect(messages[0].text == "[Image #4]")
        #expect(messages[0].imageAttachments.map(\.ordinal) == [4])
        #expect(messages[0].imageAttachments.first?.fileURL?.path == "/tmp/four.png")
    }

    @Test
    func embeddedImageValidationIsStrictAndStable() throws {
        let png = try testPNGData(width: 10, height: 5)
        let encoded = png.base64EncodedString()
        let source = try #require(AgentPromptEmbeddedImageValidator.decodeSource(
            encoded: encoded,
            mediaType: "image/png"
        ))
        guard case .embedded(let decoded, let mediaType, let digest) = source else {
            Issue.record("Expected embedded source")
            return
        }
        #expect(decoded == png)
        #expect(mediaType == "image/png")
        #expect(digest == AgentPromptEmbeddedImageValidator.digest(png))
        #expect(AgentPromptEmbeddedImageValidator.decodeSource(
            encoded: " \(encoded)",
            mediaType: "image/png"
        ) == nil)
        #expect(AgentPromptEmbeddedImageValidator.decodeSource(
            encoded: encoded,
            mediaType: "image/jpeg"
        ) == nil)
        #expect(AgentPromptEmbeddedImageValidator.decodeSource(
            encoded: encoded,
            mediaType: "image/svg+xml"
        ) == nil)

        let first = ConversationMessage.withStableIDs([
            ConversationMessage(
                isUser: true,
                text: "Image",
                imageAttachments: [ConversationImageAttachment(ordinal: 1, source: source)]
            ),
        ])[0]
        let second = ConversationMessage.withStableIDs([
            ConversationMessage(
                isUser: true,
                text: "Image",
                imageAttachments: [ConversationImageAttachment(ordinal: 2, source: source)]
            ),
        ])[0]
        #expect(first.id != second.id)
    }

    @Test
    func embeddedImageMaterializerWritesVerifiedPrivatePreviewFile() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = try testPNGData(width: 12, height: 6)
        let digest = AgentPromptEmbeddedImageValidator.digest(png)
        let attachment = ConversationImageAttachment(
            ordinal: 5,
            source: .embedded(data: png, mediaType: "image/png", digest: digest)
        )
        let materializer = AgentPromptImageMaterializer(rootURL: directory)
        let first = await materializer.previewURL(for: attachment, displayName: "Pasted image 5")
        let second = await materializer.previewURL(for: attachment, displayName: "Pasted image 5")
        let url = try #require(first)

        #expect(first == second)
        #expect(try Data(contentsOf: url) == png)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        try Data("tampered".utf8).write(to: url)
        let repaired = await materializer.previewURL(for: attachment, displayName: "Pasted image 5")
        #expect(repaired == url)
        #expect(try Data(contentsOf: url) == png)

        try FileManager.default.removeItem(at: url)
        let external = directory.appendingPathComponent("external")
        try Data("external".utf8).write(to: external)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: external)
        let replacedSymlink = await materializer.previewURL(for: attachment, displayName: "Pasted image 5")
        #expect(replacedSymlink == url)
        #expect(try Data(contentsOf: url) == png)
        #expect(try Data(contentsOf: external) == Data("external".utf8))
    }

    private func jsonLines(_ rows: [[String: Any]]) throws -> String {
        try rows.map { row in
            let encoded = try JSONSerialization.data(withJSONObject: row)
            return try #require(String(data: encoded, encoding: .utf8))
        }.joined(separator: "\n") + "\n"
    }

    private func testPNGData(width: Int, height: Int) throws -> Data {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let color = NSColor(deviceRed: 0.2, green: 0.5, blue: 0.9, alpha: 1)
        for x in 0..<width {
            for y in 0..<height {
                bitmap.setColor(color, atX: x, y: y)
            }
        }
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }

    private func contributionToolSpan(
        startedAt: String,
        beforeBlob: String,
        afterBlob: String
    ) -> [String: Any] {
        [
            "toolName": "apply_patch",
            "startedAt": startedAt,
            "roots": [
                "/repo": [
                    "before": [
                        "files": [
                            "Sources/File.swift": [
                                "exists": true,
                                "blobId": beforeBlob,
                            ],
                        ],
                    ],
                    "after": [
                        "files": [
                            "Sources/File.swift": [
                                "exists": true,
                                "blobId": afterBlob,
                            ],
                        ],
                    ],
                ],
            ],
        ]
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-session-detail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func historyRecord(
        id: String,
        source: AgentSource,
        directory: String,
        modified: TimeInterval
    ) -> AgentSessionHistoryRecord {
        AgentSessionHistoryRecord(
            record: AgentSessionRecord(
                id: id,
                source: source,
                title: id,
                transcriptPath: "/transcripts/\(id).jsonl",
                lastModified: Date(timeIntervalSince1970: modified),
                isRunning: false
            ),
            directoryPath: directory
        )
    }

    // MARK: - Subagent Tree Scanning (Phase 1: Claude, Codex, Cursor, TraeCli)

    @Test
    func claudeMultiLevelSubagentTreeParsing() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "claude-sess-1"
        let parentTranscript = root.appendingPathComponent("\(sessionID).jsonl")
        try "{}\n".write(to: parentTranscript, atomically: true, encoding: .utf8)

        let subagentsDir = root
            .appendingPathComponent(sessionID, isDirectory: true)
            .appendingPathComponent("subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: subagentsDir, withIntermediateDirectories: true)

        // Depth 1: android developer
        let devMeta = """
        {"agentType":"hfl-android-developer","name":"hfl-android-developer","description":"Reviewing NleEngine.kt changes","spawnDepth":1,"finished":false}
        """
        try devMeta.write(to: subagentsDir.appendingPathComponent("agent-dev1.meta.json"), atomically: true, encoding: .utf8)
        let devJSONL = """
        {"timestamp":"2026-12-03T10:00:00Z","type":"user","message":{"role":"user","content":"Review NleEngine.kt"}}
        {"timestamp":"2026-12-03T10:05:28Z","type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","name":"Read","input":{"file_path":"/repo/NleEngine.kt"}}],"usage":{"input_tokens":80,"output_tokens":33}}}
        """
        try devJSONL.write(to: subagentsDir.appendingPathComponent("agent-dev1.jsonl"), atomically: true, encoding: .utf8)

        // Depth 2: Explore child of dev1
        let expMeta = """
        {"agentType":"Explore","description":"Reading EditorPack request gating","parentAgentId":"dev1","spawnDepth":2,"finished":true}
        """
        try expMeta.write(to: subagentsDir.appendingPathComponent("agent-exp1.meta.json"), atomically: true, encoding: .utf8)
        let expJSONL = """
        {"timestamp":"2026-12-03T10:01:00Z","type":"user","message":{"role":"user","content":"Check EditorPack"}}
        {"timestamp":"2026-12-03T10:03:57Z","type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Done"}],"usage":{"input_tokens":300,"output_tokens":206}}}
        """
        try expJSONL.write(to: subagentsDir.appendingPathComponent("agent-exp1.jsonl"), atomically: true, encoding: .utf8)

        // Depth 3: stopped grandchild of exp1
        let deepMeta = """
        {"agentType":"Explore","description":"Checking class existence","parentAgentId":"exp1","spawnDepth":3,"finished":true,"stoppedByUser":true}
        """
        try deepMeta.write(to: subagentsDir.appendingPathComponent("agent-deep1.meta.json"), atomically: true, encoding: .utf8)
        let deepJSONL = """
        {"timestamp":"2026-12-03T10:02:00Z","type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Aborted"}],"usage":{"output_tokens":42}}}
        """
        try deepJSONL.write(to: subagentsDir.appendingPathComponent("agent-deep1.jsonl"), atomically: true, encoding: .utf8)

        let record = AgentSessionRecord(
            id: sessionID,
            source: AgentSource(id: "claude", displayName: "Claude Code", colorHex: "#D97757"),
            title: "Audit",
            transcriptPath: parentTranscript.path,
            lastModified: Date(),
            isRunning: true
        )

        #expect(AgentSubagentScanner.quickCount(for: record) == 3)

        let tree = AgentSubagentScanner.subagentTree(for: record)
        #expect(tree.count == 1)
        let devNode = try #require(tree.first)
        #expect(devNode.id == "dev1")
        #expect(devNode.displayName == "hfl-android-developer")
        #expect(devNode.status == .running)
        #expect(devNode.inputTokens == 80)
        #expect(devNode.outputTokens == 33)
        #expect(devNode.children.count == 1)

        let expNode = try #require(devNode.children.first)
        #expect(expNode.id == "exp1")
        #expect(expNode.agentType == "Explore")
        #expect(expNode.status == .completed)
        #expect(expNode.inputTokens == 300)
        #expect(expNode.outputTokens == 206)
        #expect(expNode.formattedDuration() == "2m 57s")
        #expect(expNode.children.count == 1)

        let deepNode = try #require(expNode.children.first)
        #expect(deepNode.id == "deep1")
        #expect(deepNode.status == .stopped)
        #expect(deepNode.outputTokens == 42)
    }

    @Test
    func codexAndTraeCliRolloutSubagentDiscoveryAndHierarchy() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let parentID = "019d61d5-1111-7000-8000-000000000001"
        let childID = "019d61d5-2222-7000-8000-000000000002"
        let grandChildID = "019d61d5-3333-7000-8000-000000000003"

        let parentFile = root.appendingPathComponent("rollout-2026-12-03T10-00-00-\(parentID).jsonl")
        try """
        {"timestamp":"2026-12-03T10:00:00Z","type":"session_meta","payload":{"id":"\(parentID)","source":"cli","cwd":"/repo"}}
        """.write(to: parentFile, atomically: true, encoding: .utf8)

        let childFile = root.appendingPathComponent("rollout-2026-12-03T10-00-10-\(childID).jsonl")
        try """
        {"timestamp":"2026-12-03T10:00:10Z","type":"session_meta","payload":{"id":"\(childID)","cwd":"/repo","source":{"subagent":{"thread_spawn":{"parent_thread_id":"\(parentID)","depth":1,"agent_nickname":"Planck","agent_role":"explorer"}}},"agent_nickname":"Planck","agent_role":"explorer"}}
        {"timestamp":"2026-12-03T10:00:11Z","type":"event_msg","payload":{"type":"user_message","message":"Inspect parser architecture"}}
        {"timestamp":"2026-12-03T10:01:10Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"output_tokens":240,"total_tokens":1240}}}}
        {"timestamp":"2026-12-03T10:01:15Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"t1"}}
        """.write(to: childFile, atomically: true, encoding: .utf8)

        let grandChildFile = root.appendingPathComponent("rollout-2026-12-03T10-00-20-\(grandChildID).jsonl")
        try """
        {"timestamp":"2026-12-03T10:00:20Z","type":"session_meta","payload":{"id":"\(grandChildID)","cwd":"/repo","source":{"subagent":{"thread_spawn":{"parent_thread_id":"\(childID)","depth":2,"agent_nickname":"Euler","agent_role":"worker"}}}}}
        {"timestamp":"2026-12-03T10:00:25Z","type":"event_msg","payload":{"type":"turn_aborted"}}
        """.write(to: grandChildFile, atomically: true, encoding: .utf8)

        // Parent is NOT a subagent rollout; child and grandchild ARE.
        #expect(CodexRolloutSubagentMeta.parse(path: parentFile.path) == nil)
        let parsedChild = try #require(CodexRolloutSubagentMeta.parse(path: childFile.path))
        #expect(parsedChild.parentThreadId == parentID)
        #expect(parsedChild.agentNickname == "Planck")
        #expect(parsedChild.agentRole == "explorer")

        let record = AgentSessionRecord(
            id: parentID,
            source: AgentSource(id: "codex", displayName: "Codex", colorHex: "#10A37F"),
            title: "Codex Audit",
            transcriptPath: parentFile.path,
            lastModified: Date(),
            isRunning: false
        )

        let tree = AgentSubagentScanner.subagentTree(for: record)
        #expect(tree.count == 1)
        let childNode = try #require(tree.first)
        #expect(childNode.id == childID)
        #expect(childNode.displayName == "Planck · explorer")
        #expect(childNode.description == "Inspect parser architecture")
        #expect(childNode.status == .completed)
        #expect(childNode.outputTokens == 240)
        #expect(childNode.formattedDuration() == "1m 5s")

        #expect(childNode.children.count == 1)
        let grandNode = try #require(childNode.children.first)
        #expect(grandNode.id == grandChildID)
        #expect(grandNode.status == .stopped)
    }

    @Test
    func cursorSubagentCorrelationAndTurnEndedStatus() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let sessionID = "cursor-sess-1"
        let sessionDir = root.appendingPathComponent(sessionID, isDirectory: true)
        let subDir = sessionDir.appendingPathComponent("subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let parentTranscript = sessionDir.appendingPathComponent("\(sessionID).jsonl")
        let parentJSONL = """
        {"role":"assistant","message":{"content":[{"type":"tool_use","name":"CallDynamicTool","input":{"namespace":"cursor","toolName":"Task","arguments":{"description":"Trace NLE publishing paths","subagent_type":"explore","prompt":"Find all NLE publisher call sites in the repo"}}}]}}
        """
        try parentJSONL.write(to: parentTranscript, atomically: true, encoding: .utf8)

        let subFile = subDir.appendingPathComponent("cursor-sub-1.jsonl")
        let subJSONL = """
        {"role":"user","message":{"content":[{"type":"text","text":"<timestamp>Thursday, Dec 3, 2026, 10:00 AM (UTC+8)</timestamp>\\n<user_query>\\nFind all NLE publisher call sites in the repo\\n</user_query>"}]}}
        {"role":"assistant","message":{"content":[{"type":"tool_use","name":"Grep","input":{"pattern":"NLEPublisher"}}]}}
        {"type":"turn_ended","status":"success"}
        """
        try subJSONL.write(to: subFile, atomically: true, encoding: .utf8)

        let record = AgentSessionRecord(
            id: sessionID,
            source: AgentSource(id: "cursor", displayName: "Cursor", colorHex: "#3B82F6"),
            title: "Cursor Session",
            transcriptPath: parentTranscript.path,
            lastModified: Date(),
            isRunning: false
        )

        #expect(AgentSubagentScanner.quickCount(for: record) == 1)
        let tree = AgentSubagentScanner.subagentTree(for: record)
        #expect(tree.count == 1)
        let node = try #require(tree.first)
        #expect(node.id == "cursor-sub-1")
        #expect(node.agentType == "explore")
        #expect(node.description == "Trace NLE publishing paths")
        #expect(node.status == .completed)
        #expect(node.transcriptPath == subFile.path)
    }

    @Test
    func turnSubagentCorrelatorAndDiffStatsAcrossCursorClaudeCodexAndAgy() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Cursor parent + 2 subagents (one with edits, one resumed in turn 2)
        let sessionID = "cursor-multi-1"
        let sessionDir = root.appendingPathComponent(sessionID, isDirectory: true)
        let subDir = sessionDir.appendingPathComponent("subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let parentTranscript = sessionDir.appendingPathComponent("\(sessionID).jsonl")
        let parentJSONL = """
        {"role":"user","message":{"content":[{"type":"text","text":"<user_query>Implement feature on Android and iOS</user_query>"}]}}
        {"role":"assistant","message":{"content":[{"type":"tool_use","name":"CallDynamicTool","input":{"namespace":"cursor","toolName":"Task","arguments":{"description":"Android Recording insert clip","subagent_type":"hfl-android-developer","prompt":"Task: Implement Android edit_m3u8 Recording clip insertion"}}},{"type":"tool_use","name":"CallDynamicTool","input":{"namespace":"cursor","toolName":"Task","arguments":{"description":"iOS Recording insert clip","subagent_type":"hfl-ios-developer","prompt":"Task: Implement iOS edit_m3u8 Recording clip insertion"}}}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"Both platforms updated."}]}}
        {"role":"user","message":{"content":[{"type":"text","text":"<user_query>Follow up on Android edge case</user_query>"}]}}
        {"role":"assistant","message":{"content":[{"type":"tool_use","name":"CallDynamicTool","input":{"namespace":"cursor","toolName":"Task","arguments":{"description":"Verify Android fallback","subagent_type":"hfl-android-developer","resume":"sub-android","prompt":"Check fallback"}}},{"type":"tool_use","name":"CallDynamicTool","input":{"namespace":"cursor","toolName":"Task","arguments":{"description":"Verify Android fallback pass 2","subagent_type":"hfl-android-developer","resume":"sub-android","prompt":"Double check"}}}]}}
        {"role":"assistant","message":{"content":[{"type":"text","text":"Verified."}]}}
        """
        try parentJSONL.write(to: parentTranscript, atomically: true, encoding: .utf8)

        let androidSubFile = subDir.appendingPathComponent("sub-android.jsonl")
        let androidSubJSONL = """
        {"role":"user","message":{"content":[{"type":"text","text":"<timestamp>Tuesday, Dec 22, 2026, 2:53 PM (UTC+8)</timestamp>\\n<user_query>\\nTask: Implement Android edit_m3u8 Recording clip insertion\\n</user_query>"}]}}
        {"role":"assistant","message":{"content":[{"type":"tool_use","name":"StrReplace","input":{"path":"HighlightListVM.kt","old_string":"oldLine","new_string":"newLine1\\nnewLine2\\nnewLine3"}}]}}
        {"type":"turn_ended","status":"success"}
        """
        try androidSubJSONL.write(to: androidSubFile, atomically: true, encoding: .utf8)

        let iosSubFile = subDir.appendingPathComponent("sub-ios.jsonl")
        let iosSubJSONL = """
        {"role":"user","message":{"content":[{"type":"text","text":"<timestamp>Tuesday, Dec 22, 2026, 2:53 PM (UTC+8)</timestamp>\\n<user_query>\\nTask: Implement iOS edit_m3u8 Recording clip insertion\\n</user_query>"}]}}
        {"role":"assistant","message":{"content":[{"type":"tool_use","name":"StrReplace","input":{"path":"HighlightsListVM.swift","old_string":"a\\nb","new_string":"a\\nb\\nc"}}]}}
        {"type":"turn_ended","status":"success"}
        """
        try iosSubJSONL.write(to: iosSubFile, atomically: true, encoding: .utf8)

        let record = AgentSessionRecord(
            id: sessionID,
            source: AgentSource(id: "cursor", displayName: "Cursor", colorHex: "#3B82F6"),
            title: "Dual Platform Feature",
            transcriptPath: parentTranscript.path,
            lastModified: Date(),
            isRunning: false
        )

        let tree = AgentSubagentScanner.subagentTree(for: record)
        #expect(tree.count == 2)
        let androidNode = try #require(tree.first(where: { $0.id == "sub-android" }))
        let iosNode = try #require(tree.first(where: { $0.id == "sub-ios" }))
        #expect(androidNode.diffSummary.fileCount == 1)
        #expect(androidNode.diffSummary.additions == 3)
        #expect(androidNode.diffSummary.deletions == 1)
        #expect(iosNode.diffSummary.fileCount == 1)
        #expect(iosNode.diffSummary.additions == 1)
        #expect(iosNode.diffSummary.deletions == 0)

        let detail = AgentSessionDetailLoader.load(record: record)
        let turns = AgentConversationTurnBuilder.build(detail: detail)
        #expect(turns.count == 2)

        let correlated = AgentTurnSubagentCorrelator.correlate(turns: turns, subagentNodes: tree)
        let turn1Runs = try #require(correlated[turns[0].id])
        #expect(turn1Runs.count == 2)
        #expect(turn1Runs[0].subagentID == "sub-android")
        #expect(turn1Runs[0].diffSummary == androidNode.diffSummary)
        #expect(turn1Runs[1].subagentID == "sub-ios")
        #expect(turn1Runs[1].diffSummary == iosNode.diffSummary)

        // Turn 2 resumed sub-android twice -> deduplicated with invocationCount == 2 & latest description.
        let turn2Runs = try #require(correlated[turns[1].id])
        #expect(turn2Runs.count == 1)
        #expect(turn2Runs[0].subagentID == "sub-android")
        #expect(turn2Runs[0].invocationCount == 2)
        #expect(turn2Runs[0].isResumed == true)
        #expect(turn2Runs[0].description == "Verify Android fallback pass 2")

        // Tool group summary line recognizes Cursor's wrapped Task tool as subagents.
        let summary = CodexInlineToolGroupSection.summaryLine(
            tools: turns[0].tools,
            duration: nil,
            isRunning: false
        )
        #expect(summary.contains(String(format: String(localized: "%lld subagents"), Int64(2))))

        // Merged diffs loader combines both subagents cleanly.
        let merged = AgentSubagentDiffSummaryCache.mergedDiffs(
            for: [androidNode, iosNode],
            fallbackLastModified: record.lastModified
        )
        #expect(merged.count == 2)

        // 2. Claude `Agent` output agentId + Agy `invoke_subagent` conversationId + Codex `spawn_agent` agent_id
        let claudeSource = AgentSource(id: "claude", displayName: "Claude Code", colorHex: "#D97706")
        let syntheticNodes = [
            AgentSubagentNode(
                id: "aeb1cc212a02dbf6d",
                parentID: nil,
                depth: 1,
                agentType: "researcher",
                name: nil,
                description: "Investigate recovery",
                status: .completed,
                startedAt: Date(),
                endedAt: Date(),
                lastActivity: Date(),
                inputTokens: 0,
                outputTokens: 0,
                currentActivity: nil,
                transcriptPath: "/tmp/claude-sub.jsonl",
                source: claudeSource
            ),
            AgentSubagentNode(
                id: "conv-agy-123",
                parentID: nil,
                depth: 1,
                agentType: "self",
                name: "Verifier",
                description: "Verify build",
                status: .completed,
                startedAt: Date(),
                endedAt: Date(),
                lastActivity: Date(),
                inputTokens: 0,
                outputTokens: 0,
                currentActivity: nil,
                transcriptPath: "/tmp/agy-sub.jsonl",
                source: claudeSource
            ),
            AgentSubagentNode(
                id: "codex-thread-9",
                parentID: nil,
                depth: 1,
                agentType: "explorer",
                name: "Planck",
                description: "Scan files",
                status: .running,
                startedAt: Date(),
                endedAt: nil,
                lastActivity: Date(),
                inputTokens: 0,
                outputTokens: 0,
                currentActivity: nil,
                transcriptPath: "/tmp/codex-sub.jsonl",
                source: claudeSource
            ),
        ]
        let syntheticTurn = AgentConversationTurn(
            id: "turn-mixed",
            turnID: "turn-mixed",
            prompt: nil,
            responses: [],
            tools: [
                AgentToolUse(
                    id: "t1",
                    name: "Agent",
                    input: #"{"description":"Investigate recovery","subagent_type":"researcher"}"#,
                    output: "Async agent launched successfully. agentId: aeb1cc212a02dbf6d",
                    status: .completed,
                    turnID: "turn-mixed",
                    timestamp: Date()
                ),
                AgentToolUse(
                    id: "t2",
                    name: "invoke_subagent",
                    input: #"{"Role":"Verifier","TypeName":"self","Prompt":"Verify build"}"#,
                    output: #"{"conversationId":"conv-agy-123"}"#,
                    status: .completed,
                    turnID: "turn-mixed",
                    timestamp: Date()
                ),
                AgentToolUse(
                    id: "t3",
                    name: "spawn_agent",
                    input: #"{"message":"Scan files"}"#,
                    output: #"{"agent_id":"codex-thread-9"}"#,
                    status: .running,
                    turnID: "turn-mixed",
                    timestamp: Date()
                ),
            ],
            diffs: [],
            startedAt: Date(),
            endedAt: nil
        )
        let mixedRuns = try #require(
            AgentTurnSubagentCorrelator.correlate(turns: [syntheticTurn], subagentNodes: syntheticNodes)["turn-mixed"]
        )
        #expect(mixedRuns.map(\.subagentID) == ["aeb1cc212a02dbf6d", "conv-agy-123", "codex-thread-9"])
    }

    @Test @MainActor
    func conversationBuilderEmitsSubagentsCardAndWireActionsRoundTrip() throws {
        let turn = AgentConversationTurn(
            id: "turn-18",
            turnID: "turn-18",
            prompt: nil,
            responses: [],
            tools: [],
            diffs: [],
            startedAt: Date(),
            endedAt: Date()
        )
        let runs: [String: [AgentTurnSubagentRun]] = [
            "turn-18": [
                AgentTurnSubagentRun(
                    id: "turn-18:sub:s1",
                    subagentID: "s1",
                    displayName: "hfl-android-developer",
                    description: "Android edit_m3u8 insert",
                    status: .completed,
                    durationText: "16m 43s",
                    diffSummary: AgentSubagentDiffSummary(fileCount: 3, additions: 140, deletions: 10),
                    invocationCount: 1,
                    transcriptPath: "/tmp/s1.jsonl",
                    isResumed: false
                ),
                AgentTurnSubagentRun(
                    id: "turn-18:sub:s2",
                    subagentID: "s2",
                    displayName: "hfl-ios-developer",
                    description: "iOS edit_m3u8 insert",
                    status: .running,
                    durationText: "14m 23s",
                    diffSummary: AgentSubagentDiffSummary(fileCount: 2, additions: 80, deletions: 4),
                    invocationCount: 2,
                    transcriptPath: "/tmp/s2.jsonl",
                    isResumed: true
                ),
            ]
        ]

        let doc = AgentSessionConversationBuilder.buildDocument(
            turns: [turn],
            hiddenTurnCount: 0,
            isLoadingEarlierTurns: false,
            isSessionRunning: false,
            isSessionWaitingAttention: false,
            workingDirectory: nil,
            palette: CodexThreadPalette.forScheme(.dark),
            expansionState: AgentPreviewExpansionState(),
            copiedPromptTurnID: nil,
            materializedImageURLs: [:],
            turnSubagentRuns: runs
        )

        let cardItem = try #require(doc.items.first(where: { $0.id == "turn-18:subagents" }))
        guard case .subagentsCard(
            _,
            let runningLabel,
            _,
            let additions,
            let deletions,
            let hasDiffStats,
            let viewDiffLabel,
            _,
            let wireRuns
        ) = cardItem.payload else {
            Issue.record("Expected .subagentsCard payload")
            return
        }
        #expect(!runningLabel.isEmpty)
        #expect(additions == 220)
        #expect(deletions == 14)
        #expect(hasDiffStats == true)
        #expect(!viewDiffLabel.isEmpty)
        #expect(wireRuns.count == 2)
        #expect(wireRuns[0].displayName == "hfl-android-developer")
        #expect(wireRuns[1].displayName == "hfl-ios-developer ×2")

        let wireData = doc.encodeWireData()
        #expect(wireData.starts(with: [0x57, 0x43, 0x56, 0x31]))

        #expect(
            WincConversationAction.parse(kind: WINC_ACTION_CONV_ACTION, payload: "open_subagent\tturn-18\ts1")
                == .openSubagent(turnID: "turn-18", subagentID: "s1")
        )
        #expect(
            WincConversationAction.parse(kind: WINC_ACTION_CONV_ACTION, payload: "open_subagent_diff\tturn-18\ts1")
                == .openSubagentDiff(turnID: "turn-18", subagentID: "s1")
        )
        #expect(
            WincConversationAction.parse(kind: WINC_ACTION_CONV_ACTION, payload: "open_turn_subagents_diff\tturn-18")
                == .openTurnSubagentsDiff(turnID: "turn-18")
        )
        #expect(
            WincConversationAction.parse(kind: WINC_ACTION_CONV_ACTION, payload: "toggle_subagents_card\tturn-18")
                == .toggleSubagentsCard(turnID: "turn-18")
        )
        #expect(
            WincConversationContextTarget.parse("subagent_run\tturn-18\ts1", hoveredCode: nil)
                == .subagentRun(turnID: "turn-18", subagentID: "s1")
        )
    }

    @MainActor
    @Test
    func transcriptWatcherReloadMatchesExtraWatchedDirectories() {
        #expect(
            AgentSessionTranscriptWatcher.shouldReload(
                targetPath: "/tmp/sessions/main.jsonl",
                extraWatchedDirectories: ["/tmp/sessions/main/subagents"],
                eventPath: "/tmp/sessions/main/subagents/agent-1.jsonl",
                flags: 0
            )
        )
        #expect(
            !AgentSessionTranscriptWatcher.shouldReload(
                targetPath: "/tmp/sessions/main.jsonl",
                extraWatchedDirectories: ["/tmp/sessions/main/subagents"],
                eventPath: "/tmp/sessions/other/subagents/agent-1.jsonl",
                flags: 0
            )
        )
    }

    @Test
    func sessionRowPresentationPrefersLivePromptAndActivityAndAvoidsZeroSecondFutureLabel() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(AgentRelativeTime.string(from: now, relativeTo: now) == String(localized: "Just now"))
        #expect(
            AgentRelativeTime.string(from: now.addingTimeInterval(2), relativeTo: now)
                == String(localized: "Just now")
        )
        #expect(
            AgentRelativeTime.string(from: now.addingTimeInterval(-120), relativeTo: now)
                != String(localized: "Just now")
        )

        // Summary title + live prompt should show the prompt underneath.
        #expect(
            AgentSessionRowPresentation.displayUserPrompt(
                title: "郑同学财经制作套路",
                titleIsSummary: true,
                livePrompt: "你看看帮我用ferry-video尝试做一个",
                cachedPrompt: nil
            ) == "你看看帮我用ferry-video尝试做一个"
        )
        // Non-summary title that duplicates the exact same prompt avoids repeating it.
        #expect(
            AgentSessionRowPresentation.displayUserPrompt(
                title: "你看看帮我用ferry-video尝试做一个",
                titleIsSummary: false,
                livePrompt: "你看看帮我用ferry-video尝试做一个",
                cachedPrompt: nil
            ) == nil
        )

        let thinkingSummary = AgentLiveSessionSummary(
            status: .processing,
            userPrompt: "你看看帮我用ferry-video尝试做一个"
        )
        let thinkingActivity = AgentSessionRowPresentation.activity(
            liveSummary: thinkingSummary,
            isRunningFallback: true
        )
        #expect(thinkingActivity?.kind == .thinking)
        #expect(thinkingActivity?.text == String(localized: "Thinking"))

        let toolSummary = AgentLiveSessionSummary(
            status: .running,
            userPrompt: "Run tests",
            currentTool: "Bash",
            toolDescription: "swift test"
        )
        let toolActivity = AgentSessionRowPresentation.activity(
            liveSummary: toolSummary,
            isRunningFallback: true
        )
        #expect(toolActivity?.kind == .tool)
        #expect(toolActivity?.text == "swift test")

        let approvalSummary = AgentLiveSessionSummary(
            status: .waitingApproval,
            currentTool: "Bash"
        )
        let approvalActivity = AgentSessionRowPresentation.activity(
            liveSummary: approvalSummary,
            isRunningFallback: false
        )
        #expect(approvalActivity?.kind == .waitingApproval)
        #expect(approvalActivity?.text.contains("Bash") == true)

        let questionSummary = AgentLiveSessionSummary(
            status: .waitingQuestion,
            currentTool: "ask_question",
            toolDescription: "Which deployment target? (+1)"
        )
        let questionActivity = AgentSessionRowPresentation.activity(
            liveSummary: questionSummary,
            isRunningFallback: false
        )
        #expect(questionActivity?.kind == .waitingQuestion)
        #expect(questionActivity?.text.contains("Which deployment target? (+1)") == true)
    }

    @Test
    @MainActor
    func surfacesAskQuestionContentInToolSummaryAndConversationBuilder() throws {
        let askInput = """
        {
          "questions": [
            {
              "question": "「定时任务管理页承接位置」与「Agent 一级入口」具体指哪一处？",
              "options": ["两者都做", "仅在设置中承接"]
            },
            {
              "question": "左侧栏 Bots 区域去掉会话历史后的交互方式确认：",
              "options": ["点击图标进入二级页", "保留折叠区"]
            }
          ]
        }
        """
        let askTool = AgentToolUse(
            id: "tool-ask-1",
            name: "ask_question",
            input: askInput,
            output: nil,
            status: .running,
            turnID: "turn-ask",
            timestamp: Date()
        )

        let parsed = AgentQuestionToolParser.parse(tool: askTool)
        #expect(parsed.count == 2)
        #expect(parsed[0].question == "「定时任务管理页承接位置」与「Agent 一级入口」具体指哪一处？")
        #expect(parsed[0].options.map(\.label) == ["两者都做", "仅在设置中承接"])
        #expect(parsed[1].options.map(\.label) == ["点击图标进入二级页", "保留折叠区"])

        let summary = CodexToolSummaryExtractor.summary(for: askTool)
        #expect(summary.title == String(localized: "Ask question"))
        #expect(summary.subtitle == "「定时任务管理页承接位置」与「Agent 一级入口」具体指哪一处？ (+1)")
        #expect(summary.subtitle?.contains("\"questions\": [") != true)

        let turn = AgentConversationTurn(
            id: "turn-ask",
            turnID: "turn-ask",
            prompt: ConversationMessage(isUser: true, text: "重构定时任务功能", turnID: "turn-ask"),
            responses: [],
            tools: [askTool],
            diffs: [],
            startedAt: Date()
        )

        // Live composer view: waiting status row surfaces the active question text.
        let liveDoc = AgentSessionConversationBuilder.buildDocument(
            turns: [turn],
            hiddenTurnCount: 0,
            isLoadingEarlierTurns: false,
            isSessionRunning: false,
            isSessionWaitingAttention: true,
            workingDirectory: nil,
            palette: CodexThreadPalette.forScheme(.dark),
            expansionState: AgentPreviewExpansionState(),
            copiedPromptTurnID: nil,
            materializedImageURLs: [:],
            hasLiveComposer: true
        )
        let waitingItem = try #require(liveDoc.items.first(where: { $0.id == "turn-ask:status-waiting" }))
        guard case let .statusRow(kind, text) = waitingItem.payload else {
            Issue.record("Expected statusRow for waiting attention")
            return
        }
        #expect(kind == 1)
        #expect(text.contains("「定时任务管理页承接位置」与「Agent 一级入口」具体指哪一处？ (+1)"))
        #expect(liveDoc.items.contains(where: { $0.id == "turn-ask:pending-questions" }) == false)

        // Read-only view (no live composer): renders full pending questions & options inline.
        let readOnlyDoc = AgentSessionConversationBuilder.buildDocument(
            turns: [turn],
            hiddenTurnCount: 0,
            isLoadingEarlierTurns: false,
            isSessionRunning: false,
            isSessionWaitingAttention: true,
            workingDirectory: nil,
            palette: CodexThreadPalette.forScheme(.dark),
            expansionState: AgentPreviewExpansionState(),
            copiedPromptTurnID: nil,
            materializedImageURLs: [:],
            hasLiveComposer: false
        )
        let inlineQuestions = try #require(readOnlyDoc.items.first(where: { $0.id == "turn-ask:pending-questions" }))
        guard case let .assistantMarkdown(markdown, _, _, _, _) = inlineQuestions.payload else {
            Issue.record("Expected assistantMarkdown payload for read-only pending questions")
            return
        }
        #expect(markdown.contains("「定时任务管理页承接位置」与「Agent 一级入口」具体指哪一处？"))
        #expect(markdown.contains("两者都做"))
        #expect(markdown.contains("左侧栏 Bots 区域去掉会话历史后的交互方式确认："))
    }

    @Test
    func transcriptUpdateDeltaCountsNewPromptsRepliesAndToolActivity() {
        let p1 = ConversationMessage(isUser: true, text: "First prompt", turnID: "t1")
        let r1 = ConversationMessage(isUser: false, text: "First answer", turnID: "t1")
        let detail1 = AgentSessionDetail(messages: [p1, r1], tools: [], diffs: [])
        let turns1 = AgentConversationTurnBuilder.build(detail: detail1)

        // Unchanged snapshot produces no delta.
        #expect(
            AgentTranscriptUpdateDelta.compute(
                previousTurns: turns1,
                previousDetail: detail1,
                nextTurns: turns1,
                nextDetail: detail1
            ) == .none
        )

        // User submits a new prompt in the terminal -> 1 new user message.
        let p2 = ConversationMessage(isUser: true, text: "Follow-up question", turnID: "t2")
        let detail2 = AgentSessionDetail(messages: [p1, r1, p2], tools: [], diffs: [])
        let turns2 = AgentConversationTurnBuilder.build(detail: detail2)
        let promptDelta = AgentTranscriptUpdateDelta.compute(
            previousTurns: turns1,
            previousDetail: detail1,
            nextTurns: turns2,
            nextDetail: detail2
        )
        #expect(promptDelta.newUserMessageCount == 1)
        #expect(promptDelta.newAssistantMessageCount == 0)
        #expect(promptDelta.newMessageCount == 1)

        // Agent runs a tool before replying -> activity without inflating message count.
        let tool = AgentToolUse(
            id: "tool-1",
            name: "read_file",
            input: "{}",
            output: nil,
            status: .running,
            turnID: "t2",
            timestamp: nil
        )
        let detail3 = AgentSessionDetail(messages: [p1, r1, p2], tools: [tool], diffs: [])
        let turns3 = AgentConversationTurnBuilder.build(detail: detail3)
        let toolDelta = AgentTranscriptUpdateDelta.compute(
            previousTurns: turns2,
            previousDetail: detail2,
            nextTurns: turns3,
            nextDetail: detail3
        )
        #expect(toolDelta.newMessageCount == 0)
        #expect(toolDelta.hasLatestTurnActivity == true)
        #expect(toolDelta.hasAnyUpdate == true)

        // Agent writes its final reply on the latest turn -> 1 new assistant message.
        let r2 = ConversationMessage(isUser: false, text: "Here is how stage 2 works", turnID: "t2")
        let detail4 = AgentSessionDetail(messages: [p1, r1, p2, r2], tools: [tool], diffs: [])
        let turns4 = AgentConversationTurnBuilder.build(detail: detail4)
        let replyDelta = AgentTranscriptUpdateDelta.compute(
            previousTurns: turns3,
            previousDetail: detail3,
            nextTurns: turns4,
            nextDetail: detail4
        )
        #expect(replyDelta.newUserMessageCount == 0)
        #expect(replyDelta.newAssistantMessageCount == 1)
        #expect(replyDelta.newMessageCount == 1)
    }

    @Test
    func transcriptFollowStateFollowsAtBottomAndShowsIndicatorWhenScrolledUp() {
        var state = AgentTranscriptFollowState()

        // Parked at the bottom -> auto-follow without showing a floating pill.
        state.updateScrollGeometry(
            AgentTranscriptScrollMetrics(
                contentHeight: 2000,
                visibleMaxY: 2000,
                visibleHeight: 600,
                bottomInset: 0
            ),
            hasCompletedInitialScroll: true
        )
        let incomingPrompt = AgentTranscriptUpdateDelta(
            newUserMessageCount: 1,
            newAssistantMessageCount: 0,
            hasLatestTurnActivity: false
        )
        #expect(state.handleIncomingUpdate(incomingPrompt, isSearchActive: false) == true)
        #expect(state.floatingIndicator(isSessionRunning: true, isSearchActive: false) == .hidden)
        state.finishProgrammaticScrollGrace()

        // User scrolls up to read earlier messages -> never auto-scroll, show jump button.
        state.updateScrollGeometry(
            AgentTranscriptScrollMetrics(
                contentHeight: 2400,
                visibleMaxY: 1400,
                visibleHeight: 600,
                bottomInset: 0
            ),
            hasCompletedInitialScroll: true
        )
        #expect(state.isPinnedToBottom == false)
        #expect(state.floatingIndicator(isSessionRunning: false, isSearchActive: false) == .jumpToBottom)
        #expect(state.floatingIndicator(isSessionRunning: true, isSearchActive: false) == .working)

        // Tool activity arrives while scrolled up -> activity pill, no forced scroll.
        let toolActivity = AgentTranscriptUpdateDelta(
            newUserMessageCount: 0,
            newAssistantMessageCount: 0,
            hasLatestTurnActivity: true
        )
        #expect(state.handleIncomingUpdate(toolActivity, isSearchActive: false) == false)
        #expect(state.floatingIndicator(isSessionRunning: true, isSearchActive: false) == .newActivity)

        // New user prompt and reply arrive while scrolled up -> unread count pill.
        #expect(state.handleIncomingUpdate(incomingPrompt, isSearchActive: false) == false)
        #expect(state.floatingIndicator(isSessionRunning: true, isSearchActive: false) == .newMessages(1))
        let incomingReply = AgentTranscriptUpdateDelta(
            newUserMessageCount: 0,
            newAssistantMessageCount: 1,
            hasLatestTurnActivity: false
        )
        #expect(state.handleIncomingUpdate(incomingReply, isSearchActive: false) == false)
        #expect(state.floatingIndicator(isSessionRunning: false, isSearchActive: false) == .newMessages(2))

        // Hidden while search is active.
        #expect(state.floatingIndicator(isSessionRunning: false, isSearchActive: true) == .hidden)

        // Manually scrolling back near bottom clears unseen updates and re-pins.
        let cleared = state.updateScrollGeometry(
            AgentTranscriptScrollMetrics(
                contentHeight: 2600,
                visibleMaxY: 2560,
                visibleHeight: 600,
                bottomInset: 0
            ),
            hasCompletedInitialScroll: true
        )
        #expect(cleared == true)
        #expect(state.isPinnedToBottom == true)
        #expect(state.unseenMessageCount == 0)
        #expect(state.floatingIndicator(isSessionRunning: false, isSearchActive: false) == .hidden)
    }

    @Test
    func transcriptFollowStateYieldsImmediatelyWhenUserScrollsUpDuringFollow() {
        var state = AgentTranscriptFollowState()
        state.beginProgrammaticScrollToBottom()
        state.updateScrollGeometry(
            AgentTranscriptScrollMetrics(
                contentHeight: 2000,
                visibleMaxY: 1600,
                visibleHeight: 600,
                bottomInset: 0
            ),
            hasCompletedInitialScroll: true
        )
        // Downward progress stays pinned while programmatic follow runs.
        state.updateScrollGeometry(
            AgentTranscriptScrollMetrics(
                contentHeight: 2000,
                visibleMaxY: 1850,
                visibleHeight: 600,
                bottomInset: 0
            ),
            hasCompletedInitialScroll: true
        )
        #expect(state.isPinnedToBottom == true)
        #expect(state.isProgrammaticScrollInFlight == true)

        // Upward user scroll immediately cancels programmatic follow.
        state.updateScrollGeometry(
            AgentTranscriptScrollMetrics(
                contentHeight: 2000,
                visibleMaxY: 1700,
                visibleHeight: 600,
                bottomInset: 0
            ),
            hasCompletedInitialScroll: true
        )
        #expect(state.isPinnedToBottom == false)
        #expect(state.isProgrammaticScrollInFlight == false)
    }

    @Test
    func claudePlanModePromptWithArgsRendersInConversationAndTitle() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("claude-plan.jsonl")
        let lines = [
            """
            {"type":"user","timestamp":"2026-12-09T08:00:00.000Z","message":{"role":"user","content":"<local-command-caveat>Caveat: local commands</local-command-caveat>"}}
            """,
            """
            {"type":"user","timestamp":"2026-12-09T08:00:01.000Z","message":{"role":"user","content":"<command-name>/plan</command-name><command-message>plan</command-message><command-args></command-args>"}}
            """,
            """
            {"type":"user","timestamp":"2026-12-09T08:00:01.100Z","message":{"role":"user","content":"<local-command-stdout>Turned on plan mode</local-command-stdout>"}}
            """,
            """
            {"type":"user","uuid":"u-plan","promptId":"p-plan","timestamp":"2026-12-09T08:00:02.000Z","message":{"role":"user","content":"<command-name>/plan</command-name>\\n<command-message>plan</command-message>\\n<command-args>Support remote SSH agent status</command-args>"}}
            """,
            """
            {"type":"user","timestamp":"2026-12-09T08:00:02.100Z","message":{"role":"user","content":"<local-command-stdout>Turned on plan mode</local-command-stdout>"}}
            """,
            """
            {"type":"assistant","timestamp":"2026-12-09T08:00:05.000Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Write","input":{"file_path":"/repo/Remote.swift","content":"let ok = true\\n"}}]}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let title = TranscriptParser.claudeTitle(path: transcript.path)
        let messages = TranscriptParser.claudeConversation(path: transcript.path)
        let tools = AgentToolUseParser.parseClaudeLike(path: transcript.path, isCursor: false)
        let diffs = AgentTranscriptDiffParser.parseClaudeLike(path: transcript.path, isCursor: false)
        let turns = AgentConversationTurnBuilder.build(detail: AgentSessionDetail(
            messages: messages,
            tools: tools,
            diffs: diffs
        ))

        #expect(title == "/plan Support remote SSH agent status")
        #expect(messages.count == 1)
        #expect(messages[0].isUser == true)
        #expect(messages[0].text == "/plan Support remote SSH agent status")
        #expect(turns.count == 1)
        #expect(turns[0].prompt?.text == "/plan Support remote SSH agent status")
        #expect(turns[0].tools.count == 1)
        #expect(turns[0].diffs.count == 1)
    }

    @Test
    func conversationTurnBuilderSynthesizesFallbackTurnForToolsOrDiffsWithoutMessages() {
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let detail = AgentSessionDetail(
            messages: [],
            tools: [
                AgentToolUse(
                    id: "tool-1",
                    name: "Write",
                    input: "File.swift",
                    output: nil,
                    status: .completed,
                    turnID: "turn-1",
                    timestamp: timestamp
                )
            ],
            diffs: [
                AgentCodeDiff(
                    id: "diff-1",
                    toolName: "Write",
                    filePath: "/repo/File.swift",
                    patch: "@@ -0,0 +1 @@\n+hello\n",
                    additions: 1,
                    deletions: 0,
                    turnID: "turn-1",
                    timestamp: timestamp.addingTimeInterval(2)
                )
            ]
        )

        let turns = AgentConversationTurnBuilder.build(detail: detail)
        #expect(turns.count == 1)
        #expect(turns[0].prompt == nil)
        #expect(turns[0].tools.count == 1)
        #expect(turns[0].diffs.count == 1)
        #expect(turns[0].duration == 2)
    }

    @Test
    func cursorTranscriptJoinsMultiBlockUserPromptsAndKeepsImageOnlyTurns() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let imagePath = directory.appendingPathComponent("shot.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: imagePath)
        let transcript = directory.appendingPathComponent("cursor-multiblock.jsonl")
        let lines = [
            """
            {"role":"user","message":{"content":[{"type":"text","text":"<system_reminder>Plan mode active</system_reminder>"},{"type":"text","text":"<user_query>Audit multi-agent prompts</user_query>"}]}}
            """,
            """
            {"role":"user","message":{"content":[{"type":"text","text":"<image_files>\\n1. \(imagePath.path)\\n</image_files><user_query></user_query>"}]}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.cursorConversation(path: transcript.path)
        #expect(messages.count == 2)
        #expect(messages[0].text == "Audit multi-agent prompts")
        #expect(messages[1].text.isEmpty)
        #expect(messages[1].imageAttachments.count == 1)
    }

    @Test
    func codexConversationPrefersUserBearingSourceAndTailFiltersInjectedContext() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transcript = directory.appendingPathComponent("codex-plan.jsonl")
        let lines = [
            """
            {"timestamp":"2026-12-09T08:00:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<collaboration_mode># Plan Mode\\nRead-only instructions</collaboration_mode>"}]}}
            """,
            """
            {"timestamp":"2026-12-09T08:00:01.000Z","type":"event_msg","payload":{"type":"agent_message","message":"Working on plan"}}
            """,
            """
            {"timestamp":"2026-12-09T08:00:01.100Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"t1","item":{"type":"UserMessage","id":"u1","content":[{"type":"Text","text":"Design remote SSH agent tracking"}]}}}
            """,
            """
            {"timestamp":"2026-12-09T08:00:02.000Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"t1","item":{"type":"AgentMessage","id":"a1","content":[{"type":"Text","text":"Here is the plan."}]}}}
            """,
        ]
        try lines.joined(separator: "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.codexConversation(path: transcript.path)
        #expect(messages.count == 2)
        #expect(messages[0].isUser == true)
        #expect(messages[0].text == "Design remote SSH agent tracking")
        #expect(messages[1].isUser == false)
        #expect(messages[1].text == "Here is the plan.")
    }

    @Test
    func transcriptParsersPreserveMessagesLongerThanSixThousandCharacters() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let longPrompt = String(repeating: "P", count: 7_500) + "-END-PROMPT"
        let longReply = String(repeating: "R", count: 15_000) + "-END-REPLY"

        // Claude JSONL
        let claudeFile = directory.appendingPathComponent("claude.jsonl")
        let claudeLines = [
            """
            {"type":"user","uuid":"u1","timestamp":"2026-12-10T01:00:00.000Z","message":{"role":"user","content":"\(longPrompt)"}}
            """,
            """
            {"type":"assistant","uuid":"a1","timestamp":"2026-12-10T01:00:05.000Z","message":{"role":"assistant","content":[{"type":"text","text":"\(longReply)"}]}}
            """,
        ]
        try claudeLines.joined(separator: "\n").write(to: claudeFile, atomically: true, encoding: .utf8)
        let claudeMessages = TranscriptParser.claudeConversation(path: claudeFile.path)
        #expect(claudeMessages.count == 2)
        #expect(claudeMessages[0].text == longPrompt)
        #expect(claudeMessages[1].text == longReply)

        // Codex JSONL
        let codexFile = directory.appendingPathComponent("codex.jsonl")
        let codexLines = [
            """
            {"timestamp":"2026-12-10T01:00:00.000Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"t1","item":{"type":"UserMessage","id":"u1","content":[{"type":"Text","text":"\(longPrompt)"}]}}}
            """,
            """
            {"timestamp":"2026-12-10T01:00:05.000Z","type":"event_msg","payload":{"type":"item_completed","turn_id":"t1","item":{"type":"AgentMessage","id":"a1","content":[{"type":"Text","text":"\(longReply)"}]}}}
            """,
        ]
        try codexLines.joined(separator: "\n").write(to: codexFile, atomically: true, encoding: .utf8)
        let codexMessages = TranscriptParser.codexConversation(path: codexFile.path)
        #expect(codexMessages.count == 2)
        #expect(codexMessages[0].text == longPrompt)
        #expect(codexMessages[1].text == longReply)

        // Cursor JSONL
        let cursorFile = directory.appendingPathComponent("cursor.jsonl")
        let cursorLines = [
            """
            {"role":"user","promptId":"p1","timestamp":"2026-12-10T01:00:00.000Z","message":{"content":[{"type":"text","text":"\(longPrompt)"}]}}
            """,
            """
            {"role":"assistant","timestamp":"2026-12-10T01:00:05.000Z","message":{"content":[{"type":"text","text":"\(longReply)"}]}}
            """,
        ]
        try cursorLines.joined(separator: "\n").write(to: cursorFile, atomically: true, encoding: .utf8)
        let cursorMessages = TranscriptParser.cursorConversation(path: cursorFile.path)
        #expect(cursorMessages.count == 2)
        #expect(cursorMessages[0].text == longPrompt)
        #expect(cursorMessages[1].text == longReply)

        // Gemini JSON
        let geminiFile = directory.appendingPathComponent("gemini.json")
        let geminiPayload = """
        {"messages":[{"id":"u1","type":"user","timestamp":"2026-12-10T01:00:00.000Z","content":"\(longPrompt)"},{"id":"a1","type":"gemini","timestamp":"2026-12-10T01:00:05.000Z","content":"\(longReply)"}]}
        """
        try geminiPayload.write(to: geminiFile, atomically: true, encoding: .utf8)
        let geminiMessages = TranscriptParser.geminiConversation(path: geminiFile.path)
        #expect(geminiMessages.count == 2)
        #expect(geminiMessages[0].text == longPrompt)
        #expect(geminiMessages[1].text == longReply)
    }

    @Test
    func transcriptDisplayPreviewMatchesNeedsExpansionForLineLimitsAndMultibyteText() throws {
        // 200 CJK characters = 600 UTF-8 bytes, still below the 480-character limit.
        let chinese = String(repeating: "中", count: 200)
        #expect(!AgentTranscriptDisplay.needsExpansion(chinese, previewLimit: 480, lineLimit: 10))
        #expect(AgentTranscriptDisplay.preview(chinese, limit: 480, lineLimit: 10) == chinese)

        // Exactly at the line limit does not truncate; one line past does.
        let tenLines = (1...10).map { "line \($0)" }.joined(separator: "\n")
        #expect(!AgentTranscriptDisplay.needsExpansion(tenLines, previewLimit: 480, lineLimit: 10))
        #expect(AgentTranscriptDisplay.preview(tenLines, limit: 480, lineLimit: 10) == tenLines)

        let elevenLines = (1...11).map { "line \($0)" }.joined(separator: "\n")
        #expect(AgentTranscriptDisplay.needsExpansion(elevenLines, previewLimit: 480, lineLimit: 10))
        #expect(AgentTranscriptDisplay.preview(elevenLines, limit: 480, lineLimit: 10) == tenLines + "…")

        // CRLF line endings should not leave a dangling CR before the ellipsis.
        let crlfElevenLines = (1...11).map { "line \($0)" }.joined(separator: "\r\n")
        let crlfPreview = AgentTranscriptDisplay.preview(crlfElevenLines, limit: 480, lineLimit: 10)
        #expect(crlfPreview.hasSuffix("line 10…"))
        #expect(!crlfPreview.hasSuffix("\r…"))

        // Search focus reveals a match beyond the collapsed line limit, while an
        // unmatched pattern still falls back to the line-limited preview.
        let manyLines = (1...200).map { "row \($0)" }.joined(separator: "\n")
        let hitPattern = try AgentSessionSearchPattern(query: "row 195", options: AgentSessionSearchOptions())
        let missPattern = try AgentSessionSearchPattern(query: "NO-SUCH-ROW", options: AgentSessionSearchOptions())
        let focusedHit = AgentTranscriptDisplay.preview(
            manyLines,
            limit: 12_000,
            lineLimit: 180,
            focusing: hitPattern
        )
        #expect(focusedHit.contains("row 195"))
        let focusedMiss = AgentTranscriptDisplay.preview(
            manyLines,
            limit: 12_000,
            lineLimit: 180,
            focusing: missPattern
        )
        #expect(focusedMiss.hasSuffix("row 180…"))
        #expect(!focusedMiss.contains("row 181"))
    }

    @Test
    func agyTranscriptParsesMessagesToolsDiffsAndTokenUsage() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-agy-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transcript = dir.appendingPathComponent("transcript.jsonl")
        let lines = [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-10T11:15:11Z","content":"<USER_REQUEST>\nUpdate greeting\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nnow\n</ADDITIONAL_METADATA>"}"#,
            #"{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-10T11:15:12Z","model":"gemini-4-neon-high","input_tokens":1000,"cache_read_tokens":4000,"output_tokens":120,"tool_calls":[{"name":"edit_file","args":{"Path":"\"/tmp/demo.swift\"","Target":"\"let a = 1\"","Replacement":"\"let a = 2\""}}]}"#,
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-10T11:15:13Z","content":"Made 1 replacement in /tmp/demo.swift"}"#,
            #"{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-10T11:15:14Z","model":"gemini-4-neon-high","input_tokens":500,"cache_read_tokens":5000,"output_tokens":40,"content":"Updated the greeting."}"#,
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.agyConversation(path: transcript.path)
        #expect(messages.count == 2)
        #expect(messages[0].isUser == true)
        #expect(messages[0].text == "Update greeting")
        #expect(messages[1].isUser == false)
        #expect(messages[1].text == "Updated the greeting.")

        let tools = AgentToolUseParser.parseAgy(path: transcript.path)
        #expect(tools.count == 1)
        #expect(tools[0].name == "edit_file")
        #expect(tools[0].status == .completed)
        #expect(tools[0].output == "Made 1 replacement in /tmp/demo.swift")

        let diffs = AgentTranscriptDiffParser.parseAgy(path: transcript.path)
        #expect(diffs.count == 1)
        #expect(diffs[0].filePath == "/tmp/demo.swift")
        #expect(diffs[0].additions == 1)
        #expect(diffs[0].deletions == 1)

        let usage = try #require(AgentTokenUsageParser.parseAgy(path: transcript.path))
        #expect(usage.model == "gemini-4-neon-high")
        #expect(usage.inputTokens == 10_500)
        #expect(usage.cachedInputTokens == 9_000)
        #expect(usage.outputTokens == 160)
        #expect(usage.reportsCache == true)
        #expect(usage.callCount == 2)
    }

    @Test
    func transcriptModelsMaterializeBridgedJSONStringsToNativeUTF8AndPrecomputeMergedDiffs() throws {
        let json = #"{"text":"你好世界_bridged_content_1234567890","patch":"diff --git a/demo.swift b/demo.swift\n@@ -1 +1 @@\n-旧\n+新\n"}"#
        let obj = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let bridgedText = try #require(obj["text"] as? String)
        let bridgedPatch = try #require(obj["patch"] as? String)

        // JSONSerialization bridges non-ASCII strings as non-contiguous __NSCFString.
        #expect(bridgedText.isContiguousUTF8 == false)
        #expect(bridgedPatch.isContiguousUTF8 == false)

        let message = ConversationMessage(isUser: false, text: bridgedText)
        #expect(message.text.isContiguousUTF8 == true)

        var tool = AgentToolUse(
            id: "tool-1",
            name: "edit_file",
            input: bridgedText,
            output: nil,
            status: .running,
            turnID: "t1",
            timestamp: nil
        )
        tool.output = bridgedText
        #expect(tool.input.isContiguousUTF8 == true)
        #expect(tool.output?.isContiguousUTF8 == true)

        let diff1 = AgentCodeDiff(
            id: "d1",
            toolName: "edit_file",
            filePath: "/tmp/demo.swift",
            patch: bridgedPatch,
            additions: 1,
            deletions: 1,
            turnID: "t1",
            timestamp: nil
        )
        let diff2 = AgentCodeDiff(
            id: "d2",
            toolName: "edit_file",
            filePath: "/tmp/demo.swift",
            patch: bridgedPatch,
            additions: 2,
            deletions: 0,
            turnID: "t1",
            timestamp: nil
        )
        #expect(diff1.patch.isContiguousUTF8 == true)

        let turn = AgentConversationTurn(
            id: "turn-1",
            turnID: "t1",
            prompt: nil,
            responses: [message],
            tools: [tool],
            diffs: [diff1, diff2],
            startedAt: nil
        )
        #expect(turn.mergedDiffs.count == 1)
        #expect(turn.mergedDiffs[0].additions == 3)
        #expect(turn.mergedDiffs[0].deletions == 1)
    }

    @Test
    func agyTranscriptParsesUserUploadedMediaImagesAndMetadataFallback() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-agy-media-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let img1 = dir.appendingPathComponent("shot1.png").path
        let img2 = dir.appendingPathComponent("shot2.jpg").path
        let img3 = dir.appendingPathComponent("fallback.jpg").path
        let audio = dir.appendingPathComponent("voice.wav").path

        let transcript = dir.appendingPathComponent("transcript.jsonl")
        let lines = [
            #"{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-11T14:35:25Z","content":"<USER_REQUEST>\nWhy is memory high?\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nnow\n</ADDITIONAL_METADATA>","media":[{"mime_type":"image/png","uri":"\#(img1)"},{"mime_type":"image/jpeg","uri":"\#(img2)"},{"mime_type":"audio/wav","uri":"\#(audio)"}]}"#,
            #"{"step_index":1,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-11T14:36:00Z","content":"<USER_REQUEST>\n\n</USER_REQUEST>","media":[{"mime_type":"image/png","uri":"\#(img1)"}]}"#,
            #"{"step_index":2,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-11T14:37:00Z","content":"<USER_REQUEST>\nCheck this screenshot\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nThe user has uploaded 1 image(s):\n- \#(img3)\nYou can embed this image.\n</ADDITIONAL_METADATA>"}"#,
        ]
        try (lines.joined(separator: "\n") + "\n").write(to: transcript, atomically: true, encoding: .utf8)

        let messages = TranscriptParser.agyConversation(path: transcript.path)
        #expect(messages.count == 3)

        #expect(messages[0].text == "Why is memory high?")
        #expect(messages[0].imageAttachments.count == 2)
        #expect(messages[0].imageAttachments.map(\.ordinal) == [1, 2])
        #expect(messages[0].imageAttachments[0].fileURL?.path == URL(fileURLWithPath: img1).standardizedFileURL.path)
        #expect(messages[0].imageAttachments[1].fileURL?.path == URL(fileURLWithPath: img2).standardizedFileURL.path)

        // Image-only user messages are preserved when media is present.
        #expect(messages[1].text.isEmpty)
        #expect(messages[1].imageAttachments.count == 1)

        // Falls back to <ADDITIONAL_METADATA> bullet paths when top-level media is absent.
        #expect(messages[2].text == "Check this screenshot")
        #expect(messages[2].imageAttachments.count == 1)
        #expect(messages[2].imageAttachments[0].fileURL?.path == URL(fileURLWithPath: img3).standardizedFileURL.path)
    }

    @Test
    func toolParsersExtractThinkingStepsInOrderAcrossAgyClaudeAndCodex() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-thinking-parse-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Antigravity PLANNER_RESPONSE thinking + tool calls + final reply thinking
        let agyFile = dir.appendingPathComponent("agy.jsonl")
        let agyLines = [
            #"{"step_index":1,"type":"USER_INPUT","created_at":"2026-12-20T10:00:00Z","content":"Fix login"}"#,
            #"{"step_index":2,"type":"PLANNER_RESPONSE","created_at":"2026-12-20T10:00:02Z","thinking":"Inspecting auth routes first.","tool_calls":[{"name":"read_file","args":{"Path":"\"/tmp/auth.swift\""}}]}"#,
            #"{"step_index":3,"type":"GENERIC","status":"DONE","content":"file body"}"#,
            #"{"step_index":4,"type":"PLANNER_RESPONSE","created_at":"2026-12-20T10:00:05Z","thinking":"Everything looks good, summarizing now.","content":"Done!"}"#,
        ]
        try (agyLines.joined(separator: "\n") + "\n").write(to: agyFile, atomically: true, encoding: .utf8)

        let agyTools = AgentToolUseParser.parseAgy(path: agyFile.path)
        #expect(agyTools.count == 3)
        #expect(agyTools[0].isThinking)
        #expect(agyTools[0].input == "Inspecting auth routes first.")
        #expect(agyTools[1].name == "read_file")
        #expect(agyTools[2].isThinking)
        #expect(agyTools[2].input == "Everything looks good, summarizing now.")

        // Summary line excludes thinking from tool counts when real tools are present.
        let mixedSummary = CodexInlineToolGroupSection.summaryLine(
            tools: agyTools,
            duration: 5,
            isRunning: false
        )
        #expect(mixedSummary.contains("1 read") || mixedSummary.contains("1 次读取"))

        // Pure thinking group shows a Thought summary instead of "1 step".
        let thoughtOnlySummary = CodexInlineToolGroupSection.summaryLine(
            tools: [agyTools[0]],
            duration: nil,
            isRunning: false
        )
        #expect(thoughtOnlySummary == String(localized: "Thought"))

        // 2. Claude assistant thinking + tool_use
        let claudeFile = dir.appendingPathComponent("claude.jsonl")
        let claudeLines = [
            #"{"type":"user","uuid":"u1","timestamp":"2026-12-20T10:01:00Z","message":{"role":"user","content":"Check tests"}}"#,
            #"{"type":"assistant","uuid":"a1","timestamp":"2026-12-20T10:01:02Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"Running the test suite to verify."},{"type":"tool_use","id":"call_1","name":"Bash","input":{"command":"swift test"}}]}}"#,
        ]
        try (claudeLines.joined(separator: "\n") + "\n").write(to: claudeFile, atomically: true, encoding: .utf8)

        let claudeTools = AgentToolUseParser.parseClaudeLike(path: claudeFile.path)
        #expect(claudeTools.count == 2)
        #expect(claudeTools[0].isThinking)
        #expect(claudeTools[0].input == "Running the test suite to verify.")
        #expect(claudeTools[1].name == "Bash")

        // 3. Codex reasoning summary + deduplicated agent_reasoning
        let codexFile = dir.appendingPathComponent("codex.jsonl")
        let codexLines = [
            #"{"timestamp":"2026-12-20T10:02:00Z","type":"turn_context","payload":{"turn_id":"turn-1"}}"#,
            #"{"timestamp":"2026-12-20T10:02:01Z","type":"event_msg","payload":{"type":"agent_reasoning","text":"**Checking build**\n\nInspecting build settings."}}"#,
            #"{"timestamp":"2026-12-20T10:02:02Z","type":"response_item","payload":{"type":"reasoning","id":"rs_1","summary":[{"type":"summary_text","text":"**Checking build**\n\nInspecting build settings."}]}}"#,
            #"{"timestamp":"2026-12-20T10:02:03Z","type":"response_item","payload":{"type":"function_call","call_id":"fc_1","name":"exec_command","arguments":"{\"cmd\":\"ls\"}"}}"#,
        ]
        try (codexLines.joined(separator: "\n") + "\n").write(to: codexFile, atomically: true, encoding: .utf8)

        let codexTools = AgentToolUseParser.parseCodex(path: codexFile.path)
        #expect(codexTools.count == 2)
        #expect(codexTools[0].isThinking)
        #expect(codexTools[0].input == "**Checking build**\n\nInspecting build settings.")
        #expect(codexTools[1].name == "exec_command")

        // 4. Cursor store.db separates reasoning blocks from assistant reply text
        //    and populates tool outputs even when the sibling JSONL flattens reasoning into text.
        let cursorRoot = dir.appendingPathComponent(".cursor", isDirectory: true)
        let sessionID = "2530c608-86e4-4bda-ae72-8ebaf0215dbd"
        let jsonlDir = cursorRoot
            .appendingPathComponent("projects/demo/agent-transcripts/\(sessionID)", isDirectory: true)
        let storeDir = cursorRoot
            .appendingPathComponent("chats/18c68f68bce1f5d62c419588f9d1fb1b/\(sessionID)", isDirectory: true)
        try FileManager.default.createDirectory(at: jsonlDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)

        let cursorJSONL = jsonlDir.appendingPathComponent("\(sessionID).jsonl")
        let flattenedJSONL = [
            #"{"role":"user","message":{"content":[{"type":"text","text":"<user_query>\nCheck clip duration\n</user_query>"}]}}"#,
            #"{"role":"assistant","message":{"content":[{"type":"text","text":"Final answer.\n\n**Investigating A Specific Device**\n\nLeaked reasoning."}]}}"#,
        ]
        try (flattenedJSONL.joined(separator: "\n") + "\n").write(to: cursorJSONL, atomically: true, encoding: .utf8)

        let storeDBURL = storeDir.appendingPathComponent("store.db")
        var db: OpaquePointer?
        #expect(sqlite3_open_v2(storeDBURL.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        defer { if let db { sqlite3_close_v2(db) } }

        let schemaSQL = """
            CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
            CREATE TABLE blobs (id TEXT PRIMARY KEY, data BLOB);
            """
        #expect(sqlite3_exec(db, schemaSQL, nil, nil, nil) == SQLITE_OK)

        func insertBlob(_ id: String, data: Data) {
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "INSERT INTO blobs (id, data) VALUES (?, ?);", -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            _ = id.withCString { sqlite3_bind_text(stmt, 1, $0, -1, transient) }
            _ = data.withUnsafeBytes { ptr in
                sqlite3_bind_blob(stmt, 2, ptr.baseAddress, Int32(data.count), transient)
            }
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }

        func hex32(_ byte: UInt8) -> (String, Data) {
            let bytes = [UInt8](repeating: byte, count: 32)
            let hex = bytes.map { String(format: "%02x", $0) }.joined()
            return (hex, Data(bytes))
        }

        let bSystem = hex32(0x01)
        let bUserInfo = hex32(0x02)
        let bUserQuery = hex32(0x03)
        let bAssistantTool = hex32(0x04)
        let bToolResult = hex32(0x05)
        let bAssistantReply = hex32(0x06)
        let bRoot = hex32(0xAA)

        insertBlob(bSystem.0, data: Data(#"{"role":"system","content":"system prompt"}"#.utf8))
        insertBlob(bUserInfo.0, data: Data(#"{"role":"user","content":"<user_info>\nWorkspace: /tmp\n</user_info>"}"#.utf8))
        insertBlob(bUserQuery.0, data: Data(#"{"role":"user","content":[{"type":"text","text":"<timestamp>Mon</timestamp>\n<user_query>\nCheck clip duration\n</user_query>"}]}"#.utf8))
        insertBlob(bAssistantTool.0, data: Data(#"{"role":"assistant","id":"1","content":[{"type":"reasoning","text":"**Checking Logs**\n\nInspecting logcat first."},{"type":"tool-call","toolCallId":"call_1","toolName":"Shell","args":{"command":"adb logcat -d"}}]}"#.utf8))
        insertBlob(bToolResult.0, data: Data(#"{"role":"tool","id":"call_1","content":[{"type":"tool-result","toolCallId":"call_1","toolName":"Shell","result":"Exit code: 0\nselected=60.082s"}]}"#.utf8))
        insertBlob(bAssistantReply.0, data: Data(#"{"role":"assistant","id":"2","content":[{"type":"reasoning","text":"**Investigating A Specific Device**\n\nI need to verify ClipSelectComponent.kt."},{"type":"text","text":"Final answer."},{"type":"reasoning","text":"","signature":"sig123"}]}"#.utf8))

        var rootBytes = Data()
        for child in [bSystem.1, bUserInfo.1, bUserQuery.1, bAssistantTool.1, bToolResult.1, bAssistantReply.1] {
            rootBytes.append(contentsOf: [0x0A, 0x20])
            rootBytes.append(child)
        }
        insertBlob(bRoot.0, data: rootBytes)

        let metaJSON = #"{"agentId":"\#(sessionID)","latestRootBlobId":"\#(bRoot.0)"}"#
        let metaHex = Data(metaJSON.utf8).map { String(format: "%02x", $0) }.joined()
        var metaStmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "INSERT INTO meta (key, value) VALUES ('0', ?);", -1, &metaStmt, nil) == SQLITE_OK)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = metaHex.withCString { sqlite3_bind_text(metaStmt, 1, $0, -1, transient) }
        #expect(sqlite3_step(metaStmt) == SQLITE_DONE)
        sqlite3_finalize(metaStmt)

        let cursorMessages = TranscriptParser.cursorConversation(path: cursorJSONL.path)
        #expect(cursorMessages.count == 2)
        #expect(cursorMessages[0].isUser)
        #expect(cursorMessages[0].text == "Check clip duration")
        #expect(cursorMessages[0].turnID == "cursor-turn-1")
        #expect(!cursorMessages[1].isUser)
        #expect(cursorMessages[1].text == "Final answer.")
        #expect(!cursorMessages[1].text.contains("Investigating A Specific Device"))
        #expect(cursorMessages[1].turnID == "cursor-turn-1")

        let cursorTools = AgentToolUseParser.parseCursor(path: cursorJSONL.path)
        #expect(cursorTools.count == 3)
        #expect(cursorTools[0].isThinking)
        #expect(cursorTools[0].input == "**Checking Logs**\n\nInspecting logcat first.")
        #expect(cursorTools[0].turnID == "cursor-turn-1")
        #expect(cursorTools[1].name == "Shell")
        #expect(cursorTools[1].output == "Exit code: 0\nselected=60.082s")
        #expect(cursorTools[2].isThinking)
        #expect(cursorTools[2].input == "**Investigating A Specific Device**\n\nI need to verify ClipSelectComponent.kt.")
        #expect(cursorTools[2].turnID == "cursor-turn-1")
    }

    @Test
    func indexDatabaseRecoversAutomaticallyAfterCacheDirectoryIsDeleted() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-index-recovery-test-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = root.appendingPathComponent("dev.adeck.mac", isDirectory: true)
        let dbURL = cacheDir.appendingPathComponent("index.sqlite")
        defer { try? FileManager.default.removeItem(at: root) }

        let db = AdeckIndexDatabase(url: dbURL)
        let initialRow = AdeckIndexDatabase.SessionCatalogRow(
            sourceID: "claude",
            sessionID: "s-1",
            directoryPath: "/tmp/demo",
            normalizedCwd: CwdMatch.normalize("/tmp/demo"),
            title: "Initial session",
            titleIsSummary: true,
            transcriptPath: "/tmp/demo/s-1.jsonl",
            lastModified: 1_700_000_000
        )
        #expect(db.reconcileCatalogSessions(
            normalizedCwd: initialRow.normalizedCwd,
            sourceID: "claude",
            rows: [initialRow],
            pruneMissing: true
        ))
        #expect(FileManager.default.fileExists(atPath: dbURL.path))
        #expect(db.loadCatalogSessions(normalizedCwd: initialRow.normalizedCwd).count == 1)

        // Simulate an external cache cleaner deleting ~/Library/Caches/dev.adeck.mac while running.
        try FileManager.default.removeItem(at: cacheDir)
        #expect(!FileManager.default.fileExists(atPath: dbURL.path))

        // Wait past the 0.5s health-check throttle or trigger reconciliation directly.
        let recoveredRow = AdeckIndexDatabase.SessionCatalogRow(
            sourceID: "agy",
            sessionID: "s-2",
            directoryPath: "/tmp/demo",
            normalizedCwd: CwdMatch.normalize("/tmp/demo"),
            title: "Recovered session",
            titleIsSummary: true,
            transcriptPath: "/tmp/demo/s-2.jsonl",
            lastModified: 1_700_000_100
        )
        Thread.sleep(forTimeInterval: 0.55)
        #expect(db.reconcileCatalogSessions(
            normalizedCwd: recoveredRow.normalizedCwd,
            sourceID: "agy",
            rows: [recoveredRow],
            pruneMissing: true
        ))
        #expect(FileManager.default.fileExists(atPath: dbURL.path))
        let reloaded = db.loadCatalogSessions(normalizedCwd: recoveredRow.normalizedCwd)
        #expect(reloaded.count == 1)
        #expect(reloaded[0].sessionID == "s-2")
    }

    @Test
    func conversationTurnPreviewsMatchCanonicalTurns() {
        let t1 = Date(timeIntervalSince1970: 1_700_000_000)
        let t2 = Date(timeIntervalSince1970: 1_700_000_060)
        let t3 = Date(timeIntervalSince1970: 1_700_000_120)
        let messages: [ConversationMessage] = [
            ConversationMessage(
                id: UUID(),
                isUser: true,
                text: "First\n   multiline   prompt",
                turnID: "turn-1",
                timestamp: t1
            ),
            ConversationMessage(
                id: UUID(),
                isUser: false,
                text: "First reply",
                turnID: "turn-1",
                timestamp: t1.addingTimeInterval(5)
            ),
            ConversationMessage(
                id: UUID(),
                isUser: true,
                text: String(repeating: "a", count: 160),
                turnID: "turn-2",
                timestamp: t2
            ),
            ConversationMessage(
                id: UUID(),
                isUser: false,
                text: "Second reply",
                turnID: "turn-2",
                timestamp: t2.addingTimeInterval(5)
            ),
            ConversationMessage(
                id: UUID(),
                isUser: true,
                text: "Third prompt",
                turnID: nil,
                timestamp: t3
            ),
        ]

        let detail = AgentSessionDetail(messages: messages, tools: [], diffs: [])
        let builtTurns = AgentConversationTurnBuilder.build(detail: detail)
        let count = AgentConversationTurnBuilder.turnCount(messages: messages)
        let previews = AgentConversationTurnBuilder.turnPreviews(messages: messages)

        #expect(count == 3)
        #expect(count == builtTurns.count)
        #expect(previews.map(\.id) == builtTurns.map(\.id))
        #expect(previews.map(\.ordinal) == [1, 2, 3])
        #expect(previews[0].prompt == "First multiline prompt")
        #expect(previews[0].fullPrompt == "First\n   multiline   prompt")
        #expect(previews[1].prompt.hasSuffix("…"))
        #expect(previews[1].fullPrompt == String(repeating: "a", count: 160))
        #expect(previews[2].prompt == "Third prompt")
    }

    @Test
    func indexDatabaseCachesAndInvalidatesSessionTurnCount() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-turn-count-db-test-\(UUID().uuidString)", isDirectory: true)
        let dbURL = root.appendingPathComponent("index.sqlite")
        defer { try? FileManager.default.removeItem(at: root) }

        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        let path = "/tmp/demo/session-turn.jsonl"
        let normCwd = CwdMatch.normalize("/tmp/demo")

        do {
            let db = AdeckIndexDatabase(url: dbURL)
            db.setSessionTurnCount(7, forPath: path, modified: modified)
            db.flushSessionIndex()

            let row = AdeckIndexDatabase.SessionCatalogRow(
                sourceID: "claude",
                sessionID: "sess-turn-1",
                directoryPath: "/tmp/demo",
                normalizedCwd: normCwd,
                title: "Turn Count Test",
                titleIsSummary: true,
                transcriptPath: path,
                lastModified: modified.timeIntervalSince1970
            )
            #expect(db.reconcileCatalogSessions(
                normalizedCwd: normCwd,
                sourceID: "claude",
                rows: [row],
                pruneMissing: true
            ))
            db.updateCatalogMetadata(
                sourceID: "claude",
                sessionID: "sess-turn-1",
                lastModified: modified.timeIntervalSince1970,
                turnCount: 7
            )
            #expect(db.sessionTurnCount(forPath: path, modified: modified) == 7)
            #expect(db.loadCatalogSession(sourceID: "claude", sessionID: "sess-turn-1")?.turnCount == 7)
        }

        // Reopen database from disk to verify persistence and mtime invalidation.
        let reopened = AdeckIndexDatabase(url: dbURL)
        #expect(reopened.sessionTurnCount(forPath: path, modified: modified) == 7)
        #expect(reopened.loadCatalogSession(sourceID: "claude", sessionID: "sess-turn-1")?.turnCount == 7)

        let newer = Date(timeIntervalSince1970: 1_700_000_500)
        #expect(reopened.sessionTurnCount(forPath: path, modified: newer) == nil)
    }

    @Test
    func sessionTurnCacheReadsAndCachesTranscriptTurnCountAndPreviews() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let transcriptURL = dir.appendingPathComponent("session.jsonl")
        let jsonl = """
        {"type":"user","uuid":"u1","timestamp":"2026-12-23T08:00:00.000Z","message":{"role":"user","content":"Check build failure"}}
        {"type":"assistant","uuid":"a1","timestamp":"2026-12-23T08:00:05.000Z","message":{"role":"assistant","content":[{"type":"text","text":"Looking into the build logs."}]}}
        {"type":"user","uuid":"u2","timestamp":"2026-12-23T08:01:00.000Z","message":{"role":"user","content":"Fix the sidebar badge"}}
        {"type":"assistant","uuid":"a2","timestamp":"2026-12-23T08:01:08.000Z","message":{"role":"assistant","content":[{"type":"text","text":"Updated the badge."}]}}
        """
        try jsonl.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let dbURL = dir.appendingPathComponent("index.sqlite")
        let db = AdeckIndexDatabase(url: dbURL)
        let modified = Date(timeIntervalSince1970: 1_700_123_456)
        let record = AgentSessionRecord(
            id: "sess-claude-turns",
            source: AgentSource(id: "claude", displayName: "Claude Code", colorHex: nil),
            title: "Check build failure",
            transcriptPath: transcriptURL.path,
            lastModified: modified,
            isRunning: false
        )

        let count = AgentSessionTurnCache.quickCount(for: record, indexDatabase: db)
        #expect(count == 2)
        #expect(db.sessionTurnCount(forPath: transcriptURL.path, modified: modified) == 2)

        let previews = AgentSessionTurnCache.turnPreviews(for: record, indexDatabase: db)
        try #require(previews.count == 2)
        #expect(previews.map(\.ordinal) == [1, 2])
        #expect(previews[0].prompt == "Check build failure")
        #expect(previews[1].prompt == "Fix the sidebar badge")

        // Expanded sidebar turn preview list orders newest turn at the top.
        let ordered = AgentSessionTurnListView.displayOrdered(previews)
        #expect(ordered.map(\.ordinal) == [2, 1])
        #expect(ordered[0].prompt == "Fix the sidebar badge")
        #expect(ordered[1].prompt == "Check build failure")
    }

    @Test
    func remoteAgentDetailMergeSkipsLiveReplyAlreadyRecordedAsThinkingStep() {
        let thinkingText = "Initial thought assumed flattened Cursor JSONL text was an assistant reply, inspecting store.db next."
        let detail = AgentSessionDetail(
            messages: [
                ConversationMessage(isUser: true, text: "Check Cursor transcript", turnID: "cursor-turn-1"),
            ],
            tools: [
                AgentToolUse(
                    id: "cursor-thinking-1",
                    name: AgentToolUse.thinkingToolName,
                    input: thinkingText,
                    output: nil,
                    status: .completed,
                    turnID: "cursor-turn-1",
                    timestamp: nil
                ),
            ],
            diffs: []
        )
        var snapshot = SessionSnapshot(startTime: Date())
        snapshot.source = "cursor"
        snapshot.lastUserPrompt = "Check Cursor transcript"
        snapshot.lastAssistantMessage = thinkingText

        let merged = RemoteAgentDetailService.mergeLiveSnapshotTail(
            detail: detail,
            liveSnapshot: snapshot
        )
        #expect(merged.messages.filter { !$0.isUser }.isEmpty)

        snapshot.lastAssistantMessage = "Found the issue in store.db."
        let mergedWithReply = RemoteAgentDetailService.mergeLiveSnapshotTail(
            detail: detail,
            liveSnapshot: snapshot
        )
        #expect(mergedWithReply.messages.filter { !$0.isUser }.map(\.text) == ["Found the issue in store.db."])
    }

    @Test
    func remoteAgentDetailMergePreservesInterleavedTurnsAndRejectsStaleReplies() {
        // 1. Disk lags at `[U1]` while live `recentMessages` has `[U1, A1, U2, A2]`.
        let laggingDisk = AgentSessionDetail(
            messages: [
                ConversationMessage(isUser: true, text: "First prompt", turnID: "turn-1"),
            ],
            tools: [],
            diffs: []
        )
        var liveMultiTurn = SessionSnapshot(startTime: Date())
        liveMultiTurn.source = "claude"
        liveMultiTurn.status = .idle
        liveMultiTurn.lastUserPrompt = "Second prompt"
        liveMultiTurn.lastAssistantMessage = "Second answer"
        liveMultiTurn.recentMessages = [
            ChatMessage(isUser: true, text: "First prompt"),
            ChatMessage(isUser: false, text: "First answer"),
            ChatMessage(isUser: true, text: "Second prompt"),
            ChatMessage(isUser: false, text: "Second answer"),
        ]

        let mergedMulti = RemoteAgentDetailService.mergeLiveSnapshotTail(
            detail: laggingDisk,
            liveSnapshot: liveMultiTurn
        )
        #expect(mergedMulti.messages.map { ($0.isUser ? "U:" : "A:") + $0.text } == [
            "U:First prompt",
            "A:First answer",
            "U:Second prompt",
            "A:Second answer",
        ])

        // 2. Scalar fallback when Turn 2 is active and `lastAssistantMessage` still
        // carries Turn 1's reply must not re-append `A1` after `U2`.
        let diskTurn2Started = AgentSessionDetail(
            messages: [
                ConversationMessage(isUser: true, text: "First prompt", turnID: "turn-1"),
                ConversationMessage(isUser: false, text: "First answer", turnID: "turn-1"),
                ConversationMessage(isUser: true, text: "Second prompt", turnID: "turn-2"),
            ],
            tools: [],
            diffs: []
        )
        var scalarActiveTurn2 = SessionSnapshot(startTime: Date())
        scalarActiveTurn2.source = "claude"
        scalarActiveTurn2.status = .processing
        scalarActiveTurn2.turnStartedAt = Date()
        scalarActiveTurn2.turnEndedAt = nil
        scalarActiveTurn2.lastUserPrompt = "Second prompt"
        scalarActiveTurn2.lastAssistantMessage = "First answer"

        let mergedActiveTurn2 = RemoteAgentDetailService.mergeLiveSnapshotTail(
            detail: diskTurn2Started,
            liveSnapshot: scalarActiveTurn2
        )
        #expect(mergedActiveTurn2.messages.map { ($0.isUser ? "U:" : "A:") + $0.text } == [
            "U:First prompt",
            "A:First answer",
            "U:Second prompt",
        ])

        // 3. Repeated verbatim prompts ("继续" twice) preserve separate turns.
        let diskRepeatTurn1 = AgentSessionDetail(
            messages: [
                ConversationMessage(isUser: true, text: "继续", turnID: "turn-1"),
                ConversationMessage(isUser: false, text: "Answer 1", turnID: "turn-1"),
            ],
            tools: [],
            diffs: []
        )
        var liveRepeat = SessionSnapshot(startTime: Date())
        liveRepeat.source = "codex"
        liveRepeat.status = .idle
        liveRepeat.lastUserPrompt = "继续"
        liveRepeat.lastAssistantMessage = "Answer 2"
        liveRepeat.recentMessages = [
            ChatMessage(isUser: true, text: "继续"),
            ChatMessage(isUser: false, text: "Answer 1"),
            ChatMessage(isUser: true, text: "继续"),
            ChatMessage(isUser: false, text: "Answer 2"),
        ]

        let mergedRepeat = RemoteAgentDetailService.mergeLiveSnapshotTail(
            detail: diskRepeatTurn1,
            liveSnapshot: liveRepeat
        )
        #expect(mergedRepeat.messages.map { ($0.isUser ? "U:" : "A:") + $0.text } == [
            "U:继续",
            "A:Answer 1",
            "U:继续",
            "A:Answer 2",
        ])
    }

    @MainActor
    @Test
    func adeckDaemonStoreReconcilesOptimisticMessagesByClientOperationID() {
        let host = AdeckDaemonHostStatus(online: true, supported: true)
        let confirmed1 = AdeckDaemonMessage(
            id: "msg-1",
            runID: nil,
            ordinal: 1,
            role: .user,
            content: "First",
            status: .final,
            revision: 1,
            clientOperationID: "op-1",
            createdAt: "2026-12-26T12:00:00Z",
            updatedAt: "2026-12-26T12:00:00Z"
        )
        let pendingOp2 = AdeckDaemonMessage(
            id: "optimistic-op-2",
            runID: nil,
            ordinal: 2,
            role: .user,
            content: "Second",
            status: .pending,
            revision: 1,
            clientOperationID: "op-2",
            createdAt: "2026-12-26T12:00:05Z",
            updatedAt: "2026-12-26T12:00:05Z"
        )

        // Before daemon snapshot confirms op-2, optimistic bubble stays preserved.
        let laggingSnapshot = AdeckDaemonConversationSnapshot(
            id: "conv-1",
            deviceID: "local",
            title: "Chat",
            version: 1,
            latestEventSequence: 1,
            messages: [confirmed1],
            activeRun: nil,
            actions: [],
            plan: nil,
            adeckDaemonProjectID: nil,
            host: host,
            pinned: false,
            createdAt: "2026-12-26T12:00:00Z",
            updatedAt: "2026-12-26T12:00:00Z"
        )
        let kept = AdeckDaemonStore.reconcileOptimisticMessages(pending: [pendingOp2], into: laggingSnapshot)
        #expect(kept.remaining.map(\.id) == ["optimistic-op-2"])
        #expect(kept.snapshot.messages.map(\.id) == ["msg-1", "optimistic-op-2"])

        // Once daemon returns confirmed op-2, optimistic bubble is absorbed with no duplicate.
        let confirmed2 = AdeckDaemonMessage(
            id: "msg-2",
            runID: nil,
            ordinal: 2,
            role: .user,
            content: "Second",
            status: .final,
            revision: 1,
            clientOperationID: "op-2",
            createdAt: "2026-12-26T12:00:05Z",
            updatedAt: "2026-12-26T12:00:05Z"
        )
        var syncedSnapshot = laggingSnapshot
        syncedSnapshot.messages = [confirmed1, confirmed2]
        let absorbed = AdeckDaemonStore.reconcileOptimisticMessages(pending: [pendingOp2], into: syncedSnapshot)
        #expect(absorbed.remaining.isEmpty)
        #expect(absorbed.snapshot.messages.map(\.id) == ["msg-1", "msg-2"])
    }

    @Test
    func deletedSessionTombstonesPersistAcrossDatabaseReopen() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("index.sqlite")
        do {
            let db = AdeckIndexDatabase(url: dbURL)
            #expect(!db.isSessionDeleted(sourceID: "agy", sessionID: "conv-deleted-1"))
            db.deleteCatalogSessions(
                [(sourceID: "agy", sessionID: "conv-deleted-1")],
                transcriptPaths: ["/tmp/conv-deleted-1/transcript.jsonl"]
            )
            #expect(db.isSessionDeleted(sourceID: "agy", sessionID: "conv-deleted-1"))
            #expect(db.isSessionDeleted(sourceID: "AGY", sessionID: "conv-deleted-1"))
            #expect(!db.isSessionDeleted(sourceID: "agy", sessionID: "conv-live-2"))
        }

        // Reopen database from disk to ensure tombstones survive restarts.
        let reopened = AdeckIndexDatabase(url: dbURL)
        #expect(reopened.isSessionDeleted(sourceID: "agy", sessionID: "conv-deleted-1"))
        #expect(!reopened.isSessionDeleted(sourceID: "agy", sessionID: "conv-live-2"))

        // Tombstones live in durable state.sqlite and survive wiping index.sqlite completely.
        let durableStateURL = dir.appendingPathComponent("durable-state.sqlite")
        let cacheIndexURL = dir.appendingPathComponent("cache-index.sqlite")
        do {
            let stateDB = AdeckStateDatabase(url: durableStateURL)
            let indexDB = AdeckIndexDatabase(url: cacheIndexURL, stateDatabase: stateDB)
            indexDB.deleteCatalogSessions([(sourceID: "claude", sessionID: "sess-gone")])
            #expect(indexDB.isSessionDeleted(sourceID: "claude", sessionID: "sess-gone"))
        }
        try? FileManager.default.removeItem(at: cacheIndexURL)
        let recreatedStateDB = AdeckStateDatabase(url: durableStateURL)
        let recreatedIndexDB = AdeckIndexDatabase(url: cacheIndexURL, stateDatabase: recreatedStateDB)
        #expect(recreatedIndexDB.isSessionDeleted(sourceID: "claude", sessionID: "sess-gone"))

        // Legacy tombstones stored only in index.sqlite migrate once into state.sqlite.
        let legacyStateURL = dir.appendingPathComponent("legacy-state.sqlite")
        let legacyIndexURL = dir.appendingPathComponent("legacy-index.sqlite")
        let legacyIndexOnly = AdeckIndexDatabase(
            url: legacyIndexURL,
            stateDatabase: AdeckStateDatabase(url: dir.appendingPathComponent("throwaway.sqlite"))
        )
        _ = legacyIndexOnly
        if let rawDB = AdeckSQLiteDB.open(url: legacyIndexURL, recreateOnCorruption: false) {
            _ = rawDB.withConnection { conn in
                AdeckSQLiteDB.exec(
                    conn,
                    "INSERT OR REPLACE INTO deleted_sessions (source_id, session_id, deleted_at) VALUES ('codex', 'legacy-del', 1700000000);"
                )
            }
            rawDB.close()
        }
        let migratedState = AdeckStateDatabase(url: legacyStateURL)
        let migratedIndex = AdeckIndexDatabase(url: legacyIndexURL, stateDatabase: migratedState)
        #expect(migratedIndex.isSessionDeleted(sourceID: "codex", sessionID: "legacy-del"))
        try? FileManager.default.removeItem(at: legacyIndexURL)
        let afterPurgeIndex = AdeckIndexDatabase(url: legacyIndexURL, stateDatabase: AdeckStateDatabase(url: legacyStateURL))
        #expect(afterPurgeIndex.isSessionDeleted(sourceID: "codex", sessionID: "legacy-del"))

        // Summary-only Antigravity and shared-SQLite OpenCode sessions are deletable
        // via tombstone without requiring a standalone file path.
        let agySummaryOnly = AgentSessionRecord(
            id: "conv-summary-only",
            source: AgentSource(id: "agy", displayName: "Antigravity", colorHex: nil),
            title: "Summary only",
            transcriptPath: "",
            lastModified: Date(),
            isRunning: false
        )
        let opencodeSynthetic = AgentSessionRecord(
            id: "oc-1",
            source: AgentSource(id: "opencode", displayName: "OpenCode", colorHex: nil),
            title: "OpenCode session",
            transcriptPath: "/tmp/opencode.db#oc-1",
            lastModified: Date(),
            isRunning: false
        )
        let pendingLive = AgentSessionRecord.pendingLiveSurface(
            source: AgentSource(id: "claude", displayName: "Claude Code", colorHex: nil),
            surfaceID: "live-surface-1"
        )
        #expect(AgentHistoryBatchOperations.canDeleteSession(agySummaryOnly))
        #expect(AgentHistoryBatchOperations.canDeleteSession(opencodeSynthetic))
        #expect(!AgentHistoryBatchOperations.canDeleteSession(pendingLive))
    }

    @MainActor
    @Test
    func directorySnapshotCacheRemovesDeletedSessionsAcrossAllDirectories() {
        let cache = AgentHistoryDirectorySnapshotCache(maxEntries: 8)
        let dirA = URL(fileURLWithPath: "/tmp/project-a")
        let dirB = URL(fileURLWithPath: "/tmp/project-b")
        let source = AgentSource(id: "agy", displayName: "Antigravity", colorHex: nil)
        let deleted = AgentSessionRecord(
            id: "conv-shared-delete",
            source: source,
            title: "Deleted",
            transcriptPath: "",
            lastModified: Date(),
            isRunning: false
        )
        let kept = AgentSessionRecord(
            id: "conv-keep",
            source: source,
            title: "Kept",
            transcriptPath: "",
            lastModified: Date(),
            isRunning: false
        )
        let snapshot = AgentHistoryDirectorySnapshotCache.Snapshot(
            sessions: [deleted, kept],
            rowPreviews: [
                deleted.id: AgentSessionRowPreview(userPrompt: "u", assistantPreview: "a"),
                kept.id: AgentSessionRowPreview(userPrompt: "u2", assistantPreview: "a2"),
            ],
            rowTurnCounts: [deleted.id: 3, kept.id: 5],
            metadataLoadedMtimes: [deleted.id: 100, kept.id: 200],
            subProjects: [],
            didScan: true
        )
        cache.store(snapshot, for: dirA, filterEmptySessions: true)
        cache.store(snapshot, for: dirB, filterEmptySessions: false)

        cache.removeSessionsAcrossAllDirectories(ids: [deleted.id])

        let afterA = cache.snapshot(for: dirA, filterEmptySessions: true)
        let afterB = cache.snapshot(for: dirB, filterEmptySessions: false)
        #expect(afterA?.sessions.map(\.id) == [kept.id])
        #expect(afterA?.rowTurnCounts[deleted.id] == nil)
        #expect(afterB?.sessions.map(\.id) == [kept.id])
        #expect(afterB?.rowPreviews[deleted.id] == nil)
    }

    @Test
    func optimisticUserTurnFiltersControlSlashCommandsAndExtractsImageAttachments() {
        // Bare TUI control commands should not create optimistic conversation bubbles.
        #expect(!AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "", hasAttachments: false))
        #expect(!AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "/clear", hasAttachments: false))
        #expect(!AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "/compact", hasAttachments: false))
        #expect(!AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "/model", hasAttachments: false))
        #expect(!AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "/usage", hasAttachments: false))
        #expect(!AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "/context", hasAttachments: false))
        #expect(!AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "/diff", hasAttachments: false))

        // Ordinary prompts, slash commands with arguments, conversational slash commands, and attachment-only sends do create optimistic turns.
        #expect(AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "你好啊", hasAttachments: false))
        #expect(AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "/plan refactor tabs", hasAttachments: false))
        #expect(AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "/grill-me", hasAttachments: false))
        #expect(AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "/grill-me optimize composer UX", hasAttachments: false))
        #expect(AgentOptimisticTurnReconciler.shouldCreateOptimisticTurn(trimmedText: "", hasAttachments: true))

        let imageURL = URL(fileURLWithPath: "/tmp/adeck-optimistic-preview.png")
        let optimistic = AgentOptimisticTurnReconciler.makeOptimisticTurn(
            id: "optimistic::1",
            payload: "看下这张图\n\n附加图片：/tmp/adeck-optimistic-preview.png",
            imageURLs: [imageURL],
            baselineTurns: []
        )
        #expect(optimistic.comparableText == "看下这张图")
        #expect(optimistic.hasImageAttachments)
        #expect(optimistic.turn.prompt?.imageAttachments.count == 1)
        #expect(optimistic.turn.prompt?.imageAttachments.first?.fileURL == imageURL.standardizedFileURL)
    }

    @Test
    func optimisticTurnReconcilerAbsorbsMatchingAndExpandedTurnsAndExpiresStale() {
        let now = Date(timeIntervalSince1970: 1_000)
        let existingTurn = AgentConversationTurn(
            id: "turn-1",
            turnID: "turn-1",
            prompt: ConversationMessage(isUser: true, text: "First prompt", timestamp: now.addingTimeInterval(-30)),
            responses: [ConversationMessage(isUser: false, text: "First answer", timestamp: now.addingTimeInterval(-20))],
            tools: [],
            diffs: [],
            startedAt: now.addingTimeInterval(-30)
        )

        let opt1 = AgentOptimisticTurnReconciler.makeOptimisticTurn(
            id: "optimistic::a",
            payload: "你好啊",
            baselineTurns: [existingTurn],
            now: now
        )
        let opt2 = AgentOptimisticTurnReconciler.makeOptimisticTurn(
            id: "optimistic::b",
            payload: "继续下一步",
            baselineTurns: [existingTurn],
            now: now.addingTimeInterval(1)
        )

        // Before transcript flushes to disk, both optimistic turns stay visible.
        let beforeFlush = AgentOptimisticTurnReconciler.reconcile(
            pending: [opt1, opt2],
            with: [existingTurn],
            isSessionBusy: true,
            now: now.addingTimeInterval(2)
        )
        #expect(beforeFlush.map(\.id) == ["optimistic::a", "optimistic::b"])

        // When real turn 2 ("你好啊") arrives, only opt1 is absorbed while opt2 remains pending.
        let realTurn2 = AgentConversationTurn(
            id: "turn-2",
            turnID: "turn-2",
            prompt: ConversationMessage(isUser: true, text: "你好啊", timestamp: now.addingTimeInterval(1)),
            responses: [],
            tools: [],
            diffs: [],
            startedAt: now.addingTimeInterval(1)
        )
        let afterFirstFlush = AgentOptimisticTurnReconciler.reconcile(
            pending: [opt1, opt2],
            with: [existingTurn, realTurn2],
            isSessionBusy: true,
            now: now.addingTimeInterval(3)
        )
        #expect(afterFirstFlush.map(\.id) == ["optimistic::b"])

        // When real turn 3 arrives (even with CLI-reformatted text), opt2 is absorbed positionally.
        let realTurn3 = AgentConversationTurn(
            id: "turn-3",
            turnID: "turn-3",
            prompt: ConversationMessage(isUser: true, text: "[expanded] 继续下一步", timestamp: now.addingTimeInterval(4)),
            responses: [],
            tools: [],
            diffs: [],
            startedAt: now.addingTimeInterval(4)
        )
        let afterSecondFlush = AgentOptimisticTurnReconciler.reconcile(
            pending: afterFirstFlush,
            with: [existingTurn, realTurn2, realTurn3],
            isSessionBusy: false,
            now: now.addingTimeInterval(5)
        )
        #expect(afterSecondFlush.isEmpty)

        // Stale unrecorded entry stays while busy, and expires once idle past threshold.
        let staleStillBusy = AgentOptimisticTurnReconciler.reconcile(
            pending: [opt1],
            with: [existingTurn],
            isSessionBusy: true,
            now: now.addingTimeInterval(60)
        )
        #expect(staleStillBusy.count == 1)

        let staleExpiredWhenIdle = AgentOptimisticTurnReconciler.reconcile(
            pending: [opt1],
            with: [existingTurn],
            isSessionBusy: false,
            now: now.addingTimeInterval(AgentOptimisticTurnReconciler.staleIdleExpirySeconds + 1)
        )
        #expect(staleExpiredWhenIdle.isEmpty)
    }

    @Test func initialVisualAgentPromptSeedsOptimisticTurnAndReconcilesFirstRealTurn() {
        let now = Date(timeIntervalSince1970: 2_000)

        // Blank and bare non-conversational commands do not seed an optimistic initial bubble.
        #expect(AgentSessionDetailView.makeInitialOptimisticTurn(from: nil, now: now) == nil)
        #expect(AgentSessionDetailView.makeInitialOptimisticTurn(from: "   \n ", now: now) == nil)
        #expect(AgentSessionDetailView.makeInitialOptimisticTurn(from: "/status", now: now) == nil)

        // Normal launch prompt with embedded attachment line seeds a frame-0 optimistic turn
        // with extracted image metadata and baselineTurnCount == 0.
        let seeded = AgentSessionDetailView.makeInitialOptimisticTurn(
            from: "你好啊\n\n附加图片：/tmp/adeck-initial-launch.png",
            now: now
        )
        #expect(seeded?.id == AgentOptimisticTurnReconciler.initialPromptID)
        #expect(seeded?.baselineTurnCount == 0)
        #expect(seeded?.comparableText == "你好啊")
        #expect(seeded?.hasImageAttachments == true)
        #expect(seeded?.turn.prompt?.imageAttachments.first?.fileURL == URL(fileURLWithPath: "/tmp/adeck-initial-launch.png").standardizedFileURL)

        // Stays visible while real transcript is still empty (even after bootstrap completes).
        let beforeTranscript = AgentOptimisticTurnReconciler.reconcile(
            pending: seeded.map { [$0] } ?? [],
            with: [],
            isSessionBusy: false,
            now: now.addingTimeInterval(5)
        )
        #expect(beforeTranscript.map(\.id) == [AgentOptimisticTurnReconciler.initialPromptID])

        // Seamlessly absorbed once the real first turn arrives.
        let realFirstTurn = AgentConversationTurn(
            id: "turn-1",
            turnID: "turn-1",
            prompt: ConversationMessage(isUser: true, text: "你好啊", timestamp: now.addingTimeInterval(4)),
            responses: [],
            tools: [],
            diffs: [],
            startedAt: now.addingTimeInterval(4)
        )
        let afterTranscript = AgentOptimisticTurnReconciler.reconcile(
            pending: beforeTranscript,
            with: [realFirstTurn],
            isSessionBusy: true,
            now: now.addingTimeInterval(6)
        )
        #expect(afterTranscript.isEmpty)
    }

    @Test func sessionChecklistVisibilitySummaryExportAndToolCategoryFormatting() {
        let activeChecklist = AgentSessionChecklist(
            steps: [
                AgentChecklistStep(id: "1", title: "Inspect parsers", activeForm: nil, status: .completed, priority: nil),
                AgentChecklistStep(id: "2", title: "Wire UI dock", activeForm: "Wiring checklist dock", status: .inProgress, priority: "high"),
                AgentChecklistStep(id: "3", title: "Run tests", activeForm: nil, status: .pending, priority: nil),
            ],
            explanation: "Rolling out cross-agent checklist",
            sourceTool: "update_steps",
            turnID: "turn-1",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        #expect(activeChecklist.totalCount == 3)
        #expect(activeChecklist.completedCount == 1)
        #expect(activeChecklist.hasIncompleteSteps)
        #expect(!activeChecklist.allFinished)
        #expect(activeChecklist.isVisibleForThread(latestTurnID: "turn-2"))
        #expect(activeChecklist.headerStatusSummary == "Wiring checklist dock")

        let exported = activeChecklist.markdownExport()
        #expect(exported.contains("- [x] Inspect parsers"))
        #expect(exported.contains("- [~] Wire UI dock"))
        #expect(exported.contains("- [ ] Run tests"))

        let finishedChecklist = AgentSessionChecklist(
            steps: [
                AgentChecklistStep(id: "1", title: "Done step", activeForm: nil, status: .completed, priority: nil),
                AgentChecklistStep(id: "2", title: "Skipped step", activeForm: nil, status: .skipped, priority: nil),
            ],
            explanation: nil,
            sourceTool: "TodoWrite",
            turnID: "turn-1",
            updatedAt: nil
        )
        #expect(finishedChecklist.allFinished)
        #expect(finishedChecklist.isVisibleForThread(latestTurnID: "turn-1"))
        #expect(!finishedChecklist.isVisibleForThread(latestTurnID: "turn-2"))

        let checklistTool = AgentToolUse(
            id: "tool-steps-1",
            name: "update_steps",
            input: "{\"steps\":[]}",
            output: "OK",
            status: .completed,
            turnID: "turn-1",
            timestamp: nil,
            checklistMeta: AgentChecklistToolMeta(
                kind: "replace",
                completed: 1,
                total: 3,
                activeTitle: "Wire UI dock",
                taskID: nil,
                status: nil
            )
        )
        let summary = CodexToolSummaryExtractor.summary(for: checklistTool)
        #expect(summary.category == .plan)
        #expect(summary.title.contains("1/3"))
        #expect(summary.subtitle == "Wire UI dock")

        let taskUpdateMeta = AgentChecklistToolMeta(
            kind: "update",
            completed: 0,
            total: 0,
            activeTitle: "Run checks",
            taskID: "4",
            status: .inProgress
        )
        let taskUpdateSummary = taskUpdateMeta.localizedSummary()
        #expect(taskUpdateSummary.title.contains("#4"))
        #expect(taskUpdateSummary.subtitle?.contains("Run checks") == true)
    }

    @Test func conversationColumnLayoutMatchesWincColumnGeometry() {
        // Ultra-wide viewport: centered 820pt reading column.
        let wide = AgentConversationLayout.columnMetrics(for: 1400)
        #expect(wide.columnWidth == 820)
        #expect(wide.leadingInset == 290)

        // Exact cap threshold: 820 + 28 * 2 = 876.
        let threshold = AgentConversationLayout.columnMetrics(for: 876)
        #expect(threshold.columnWidth == 820)
        #expect(threshold.leadingInset == 28)

        // Standard drawer width (>= 420): 28pt side padding.
        let drawer = AgentConversationLayout.columnMetrics(for: 540)
        #expect(drawer.columnWidth == 484)
        #expect(drawer.leadingInset == 28)

        // Compact drawer width (< 420): 14pt side padding.
        let compact = AgentConversationLayout.columnMetrics(for: 380)
        #expect(compact.columnWidth == 352)
        #expect(compact.leadingInset == 14)

        // Minimum drawer width (320): 14pt side padding.
        let minimum = AgentConversationLayout.columnMetrics(for: 320)
        #expect(minimum.columnWidth == 292)
        #expect(minimum.leadingInset == 14)

        // Degenerate zero width stays safe without negative widths.
        let zero = AgentConversationLayout.columnMetrics(for: 0)
        #expect(zero.columnWidth == 0)
        #expect(zero.leadingInset == 0)
    }

    @Test func inlineConversationChecklistLayoutFollowsTranscriptWithoutDocking() {
        // Without a checklist card, height equals max(wincContentHeight, viewportHeight).
        let absent = WincConversationInlineChecklistLayout.metrics(
            wincContentHeight: 900,
            documentPadBottom: 36,
            viewportHeight: 600,
            cardHeight: 0
        )
        #expect(absent.cardOriginY == 0)
        #expect(absent.totalContentHeight == 900)

        // With an inline checklist card, it sits 12pt below the last Winc block
        // (reclaiming documentPadBottom) and extends scrollable height cleanly.
        let inline = WincConversationInlineChecklistLayout.metrics(
            wincContentHeight: 900,
            documentPadBottom: 36,
            viewportHeight: 600,
            cardHeight: 140
        )
        #expect(inline.cardOriginY == 876) // 900 - 36 + 12
        #expect(inline.totalContentHeight == 1040) // 876 + 140 + 24

        // When total content is shorter than the viewport, document height fills viewport.
        let shortThread = WincConversationInlineChecklistLayout.metrics(
            wincContentHeight: 200,
            documentPadBottom: 36,
            viewportHeight: 600,
            cardHeight: 80
        )
        #expect(shortThread.cardOriginY == 176) // 200 - 36 + 12
        #expect(shortThread.totalContentHeight == 600)
    }

    @Test @MainActor func perTurnInlineChecklistsStayAnchoredAcrossSubsequentTurns() {
        let turn1 = AgentConversationTurn(
            id: "agy-step-10",
            turnID: "agy-step-10",
            prompt: ConversationMessage(isUser: true, text: "Deploy iOS", turnID: "agy-step-10", timestamp: Date(timeIntervalSince1970: 100)),
            responses: [],
            tools: [],
            diffs: [],
            startedAt: Date(timeIntervalSince1970: 100)
        )
        let turn2 = AgentConversationTurn(
            id: "agy-step-20",
            turnID: "agy-step-20",
            prompt: ConversationMessage(isUser: true, text: "Follow-up question", turnID: "agy-step-20", timestamp: Date(timeIntervalSince1970: 200)),
            responses: [],
            tools: [],
            diffs: [],
            startedAt: Date(timeIntervalSince1970: 200)
        )
        let turn3 = AgentConversationTurn(
            id: "agy-step-30",
            turnID: "agy-step-30",
            prompt: ConversationMessage(isUser: true, text: "Second task", turnID: "agy-step-30", timestamp: Date(timeIntervalSince1970: 300)),
            responses: [],
            tools: [],
            diffs: [],
            startedAt: Date(timeIntervalSince1970: 300)
        )

        let cl1 = AgentSessionChecklist(
            steps: [
                AgentChecklistStep(id: "1", title: "Build iOS", status: .completed),
                AgentChecklistStep(id: "2", title: "Install iOS", status: .completed),
            ],
            explanation: nil,
            sourceTool: "update_steps",
            turnID: "agy-step-10",
            updatedAt: Date(timeIntervalSince1970: 110)
        )
        let cl3 = AgentSessionChecklist(
            steps: [
                AgentChecklistStep(id: "1", title: "Fix Alt+M", status: .inProgress),
            ],
            explanation: nil,
            sourceTool: "update_steps",
            turnID: "agy-step-30",
            updatedAt: Date(timeIntervalSince1970: 305)
        )

        let resolved = AgentSessionConversationBuilder.resolveTurnChecklists(
            turns: [turn1, turn2, turn3],
            checklists: [cl1, cl3],
            fallbackChecklist: cl3
        )
        #expect(resolved["agy-step-10"] == cl1)
        #expect(resolved["agy-step-20"] == nil)
        #expect(resolved["agy-step-30"] == cl3)

        var expansion = AgentPreviewExpansionState()
        #expect(expansion.isChecklistExpanded(turnID: "agy-step-10", checklist: cl1))
        expansion.toggleChecklistExpanded(turnID: "agy-step-10", checklist: cl1)
        #expect(!expansion.isChecklistExpanded(turnID: "agy-step-10", checklist: cl1))
    }

    @Test func symlinkedWorkspaceResolvesEquivalentPathsAndMatchesHistorySessions() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
            .appendingPathComponent("AdeckSymlinkHistoryTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let realRepo = tempRoot.appendingPathComponent("real/AppRepo", isDirectory: true)
        let linkParent = tempRoot.appendingPathComponent("workspace/repos", isDirectory: true)
        let symlinkRepo = linkParent.appendingPathComponent("Android", isDirectory: true)
        try fm.createDirectory(at: realRepo, withIntermediateDirectories: true)
        try fm.createDirectory(at: linkParent, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: symlinkRepo, withDestinationURL: realRepo)

        let resolvedRealPath = realRepo.resolvingSymlinksInPath().path
        let symlinkPath = symlinkRepo.path

        let equivalent = CwdMatch.equivalentPaths(for: symlinkPath)
        #expect(equivalent.count >= 2)
        #expect(equivalent.contains(symlinkPath))
        #expect(equivalent.contains(resolvedRealPath))
        #expect(CwdMatch.matches(recorded: resolvedRealPath, target: symlinkPath))
        #expect(CwdMatch.matches(recorded: symlinkPath, target: resolvedRealPath))

        // Claude session stored under the resolved realpath directory must be
        // discovered when querying history from the symlinked directory.
        let projectsBase = tempRoot.appendingPathComponent("claude-projects", isDirectory: true)
        let encodedReal = AgentPathEncoding.claudeProjectDir(resolvedRealPath)
        let realProjectDir = projectsBase.appendingPathComponent(encodedReal, isDirectory: true)
        try fm.createDirectory(at: realProjectDir, withIntermediateDirectories: true)
        let transcriptURL = realProjectDir.appendingPathComponent("sess-symlink-1.jsonl")
        try "{\"type\":\"user\",\"cwd\":\"\(resolvedRealPath)\",\"message\":{\"role\":\"user\",\"content\":\"investigate crash\"}}\n"
            .write(to: transcriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-60)],
            ofItemAtPath: transcriptURL.path
        )

        let claudeProvider = ClaudeSessionProvider(
            source: AgentSessionRecord.source(forSessionSource: "claude"),
            projectsBase: projectsBase,
            currentHome: tempRoot
        )
        let foundViaSymlink = claudeProvider.sessions(cwd: symlinkPath, limit: 10)
        #expect(foundViaSymlink.map(\.id) == ["sess-symlink-1"])
        #expect(foundViaSymlink.first?.isRunning == false)

        // History filter matches records stored under realpath when filtered by symlink.
        let historyItem = AgentSessionHistoryRecord(
            record: foundViaSymlink[0],
            directoryPath: resolvedRealPath
        )
        let filtered = AgentSessionHistoryFilter.records(
            from: [historyItem],
            agentID: nil,
            directoryPath: symlinkPath,
            matchingIDs: nil,
            limit: 20
        )
        #expect(filtered.map(\.record.id) == ["sess-symlink-1"])
    }

    @Test func sessionChecklistShimmerMotionGatingAndGeometry() {
        let activeChecklist = AgentSessionChecklist(
            steps: [
                AgentChecklistStep(id: "1", title: "Done", status: .completed),
                AgentChecklistStep(id: "2", title: "Working", status: .inProgress),
            ],
            explanation: nil,
            sourceTool: "update_steps",
            turnID: "turn-1",
            updatedAt: nil
        )
        let pendingOnlyChecklist = AgentSessionChecklist(
            steps: [
                AgentChecklistStep(id: "1", title: "Queued", status: .pending),
            ],
            explanation: nil,
            sourceTool: "update_steps",
            turnID: "turn-1",
            updatedAt: nil
        )
        let failedChecklist = AgentSessionChecklist(
            steps: [
                AgentChecklistStep(id: "1", title: "Errored", status: .failed),
                AgentChecklistStep(id: "2", title: "Remaining", status: .pending),
            ],
            explanation: nil,
            sourceTool: "update_steps",
            turnID: "turn-1",
            updatedAt: nil
        )
        let finishedChecklist = AgentSessionChecklist(
            steps: [
                AgentChecklistStep(id: "1", title: "Done", status: .completed),
            ],
            explanation: nil,
            sourceTool: "update_steps",
            turnID: "turn-1",
            updatedAt: nil
        )

        #expect(AgentChecklistShimmerMotion.shouldAnimate(
            checklist: activeChecklist,
            isSessionRunning: true,
            isVisible: true,
            reduceMotion: false
        ))
        #expect(AgentChecklistShimmerMotion.shouldAnimate(
            checklist: pendingOnlyChecklist,
            isSessionRunning: true,
            isVisible: true,
            reduceMotion: false
        ))
        #expect(!AgentChecklistShimmerMotion.shouldAnimate(
            checklist: activeChecklist,
            isSessionRunning: false,
            isVisible: true,
            reduceMotion: false
        ))
        #expect(!AgentChecklistShimmerMotion.shouldAnimate(
            checklist: activeChecklist,
            isSessionRunning: true,
            isVisible: false,
            reduceMotion: false
        ))
        #expect(!AgentChecklistShimmerMotion.shouldAnimate(
            checklist: activeChecklist,
            isSessionRunning: true,
            isVisible: true,
            reduceMotion: true
        ))
        #expect(!AgentChecklistShimmerMotion.shouldAnimate(
            checklist: finishedChecklist,
            isSessionRunning: true,
            isVisible: true,
            reduceMotion: false
        ))
        #expect(!AgentChecklistShimmerMotion.shouldAnimate(
            checklist: failedChecklist,
            isSessionRunning: true,
            isVisible: true,
            reduceMotion: false
        ))

        // Sweep progress covers [0, 1] across the active window and pauses in the rest beat.
        #expect(AgentChecklistShimmerMotion.sweepProgress(at: 0.0) == 0.0)
        #expect(abs((AgentChecklistShimmerMotion.sweepProgress(at: 0.8) ?? -1) - 0.5) < 0.001)
        #expect(abs((AgentChecklistShimmerMotion.sweepProgress(at: 1.6) ?? -1) - 1.0) < 0.001)
        #expect(AgentChecklistShimmerMotion.sweepProgress(at: 1.8) == nil)
        #expect(AgentChecklistShimmerMotion.sweepProgress(at: 2.0) == 0.0)
        #expect(AgentChecklistShimmerMotion.sweepProgress(at: -0.2) == nil)

        // Band width clamps cleanly across short, medium, and long titles.
        #expect(AgentChecklistShimmerMotion.bandWidth(for: 40) == 44)
        #expect(abs(AgentChecklistShimmerMotion.bandWidth(for: 200) - 68) < 0.001)
        #expect(AgentChecklistShimmerMotion.bandWidth(for: 400) == 96)

        // Sweep offset travels from fully off-left (-bandWidth) to fully off-right (textWidth).
        #expect(AgentChecklistShimmerMotion.bandOffsetX(progress: 0.0, textWidth: 240, bandWidth: 80) == -80)
        #expect(AgentChecklistShimmerMotion.bandOffsetX(progress: 0.5, textWidth: 240, bandWidth: 80) == 80)
        #expect(AgentChecklistShimmerMotion.bandOffsetX(progress: 1.0, textWidth: 240, bandWidth: 80) == 240)

        // Active dot ripple expands monotonically and fades out smoothly.
        let startRipple = AgentChecklistShimmerMotion.pulseRippleMetrics(at: 0.0, isDark: true)
        let midRipple = AgentChecklistShimmerMotion.pulseRippleMetrics(at: 0.8, isDark: true)
        let endRipple = AgentChecklistShimmerMotion.pulseRippleMetrics(at: 1.59, isDark: true)
        #expect(startRipple.diameter < midRipple.diameter)
        #expect(midRipple.diameter < endRipple.diameter)
        #expect(startRipple.opacity > midRipple.opacity)
        #expect(midRipple.opacity > endRipple.opacity)
    }

    @Test func thinkingShimmerMotionMatchesStatusHUDCadenceAndSoftBandGeometry() {
        // Timing & luminance constants mirror NotchPanelView.TypingIndicator (bright: false).
        #expect(AgentThinkingShimmerMotion.cycleDuration == 2.5)
        #expect(AgentThinkingShimmerMotion.baseBandWidth == 60)
        #expect(AgentThinkingShimmerMotion.baseOpacityDark == 0.35)
        #expect(AgentThinkingShimmerMotion.midOpacity == 0.30)
        #expect(AgentThinkingShimmerMotion.peakOpacity == 0.50)

        // Short labels ("Thinking" ≈ 53pt, "思考中" ≈ 33pt) keep the full 60pt soft band;
        // longer labels scale smoothly and clamp at 96pt.
        #expect(AgentThinkingShimmerMotion.bandWidth(for: 33) == 60)
        #expect(AgentThinkingShimmerMotion.bandWidth(for: 53) == 60)
        #expect(abs(AgentThinkingShimmerMotion.bandWidth(for: 100) - 85) < 0.001)
        #expect(AgentThinkingShimmerMotion.bandWidth(for: 160) == 96)

        // Smooth ease-in-out curve over 2.5s starts slow, peaks at midpoint, and wraps cleanly.
        let p0 = AgentThinkingShimmerMotion.easedProgress(at: 0.0)
        let pQuarter = AgentThinkingShimmerMotion.easedProgress(at: 0.625)
        let pHalf = AgentThinkingShimmerMotion.easedProgress(at: 1.25)
        let pThreeQuarters = AgentThinkingShimmerMotion.easedProgress(at: 1.875)
        let pWrap = AgentThinkingShimmerMotion.easedProgress(at: 2.5)
        #expect(abs(p0 - 0.0) < 0.0001)
        #expect(pQuarter > 0.0 && pQuarter < 0.25)
        #expect(abs(pHalf - 0.5) < 0.0001)
        #expect(pThreeQuarters > 0.75 && pThreeQuarters < 1.0)
        #expect(abs(pWrap - 0.0) < 0.0001)

        // Sweep begins fully off the left edge and finishes past the right edge with a rest beat.
        let band = AgentThinkingShimmerMotion.bandWidth(for: 53)
        let startX = AgentThinkingShimmerMotion.bandOffsetX(easedProgress: 0.0, textWidth: 53, bandWidth: band)
        let endX = AgentThinkingShimmerMotion.bandOffsetX(easedProgress: 1.0, textWidth: 53, bandWidth: band)
        #expect(startX + band < 0)
        #expect(endX > 53)
        #expect(startX == -64)
        #expect(endX == 77)
    }

    @Test @MainActor func responseStreamRevealControllerStreamsNewLiveRepliesAndKeepsHistoryInstant() {
        let controller = AgentResponseStreamRevealController()
        let oldTurn = AgentConversationTurn(
            id: "turn-1",
            turnID: "turn-1",
            prompt: ConversationMessage(isUser: true, text: "First question", timestamp: nil),
            responses: [
                ConversationMessage(isUser: false, text: "Historical answer that must render instantly.", timestamp: nil)
            ],
            tools: [],
            diffs: [],
            startedAt: nil
        )

        // 1. Initial seed renders historical replies immediately (zero reveal animation).
        controller.reset(seeding: [oldTurn], sessionIdentity: "live:surf-1")
        #expect(!controller.isRevealing)
        let seededDisplay = controller.displayMarkdown(
            for: "turn-1:msg:0",
            fullDisplayText: "Historical answer that must render instantly."
        )
        #expect(!seededDisplay.isRevealing)
        #expect(seededDisplay.markdown == "Historical answer that must render instantly.")

        // 2. Newly arrived live reply on the same session starts smooth progressive reveal.
        let longCodeReply = """
        Here is the fix for Antigravity streaming:

        ```swift
        func renderSmoothly(_ text: String) -> String {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        ```

        Everything stays responsive with zero idle CPU usage.
        """
        let newTurn = AgentConversationTurn(
            id: "turn-2",
            turnID: "turn-2",
            prompt: ConversationMessage(isUser: true, text: "Fix it", timestamp: nil),
            responses: [
                ConversationMessage(isUser: false, text: longCodeReply, timestamp: nil)
            ],
            tools: [],
            diffs: [],
            startedAt: nil
        )
        controller.ingestLiveUpdate(
            turns: [oldTurn, newTurn],
            sessionIdentity: "live:surf-1",
            isLiveSession: true,
            isSearchActive: false,
            onTick: {}
        )
        #expect(controller.isRevealing)
        let firstFrame = controller.displayMarkdown(for: "turn-2:msg:0", fullDisplayText: longCodeReply)
        #expect(firstFrame.isRevealing)
        #expect(!firstFrame.markdown.isEmpty)
        #expect(firstFrame.markdown.count < longCodeReply.count)

        // 3. Unclosed code fences are balanced cleanly during intermediate reveal frames.
        let midFencePrefix = AgentResponseStreamRevealController.safeMarkdownPrefix(longCodeReply, maxChars: 95)
        #expect(midFencePrefix.contains("```swift"))
        #expect(midFencePrefix.hasSuffix("```"))

        // 4. WincConversationDocument preserves full copyMarkdown even while progressively revealing.
        let doc = AgentSessionConversationBuilder.buildDocument(
            turns: [oldTurn, newTurn],
            hiddenTurnCount: 0,
            isLoadingEarlierTurns: false,
            isSessionRunning: false,
            isSessionWaitingAttention: false,
            workingDirectory: nil,
            palette: CodexThreadPalette.forScheme(.dark),
            expansionState: AgentPreviewExpansionState(),
            copiedPromptTurnID: nil,
            materializedImageURLs: [:],
            streamReveal: controller
        )
        if let assistantItem = doc.items.last(where: { $0.id == "turn-2:msg:0" }),
           case .assistantMarkdown(let shown, let copyText, _, _, _) = assistantItem.payload {
            #expect(shown.count < copyText.count)
            #expect(copyText == longCodeReply)
        } else {
            Issue.record("Expected assistantMarkdown item for turn-2:msg:0")
        }

        // 5. Advancing ticks deterministically completes the reveal.
        var ticks = 0
        while controller.isRevealing && ticks < 200 {
            controller.advanceOneTick()
            ticks += 1
        }
        #expect(!controller.isRevealing)
        #expect(ticks > 0 && ticks < 80)
        let finished = controller.displayMarkdown(for: "turn-2:msg:0", fullDisplayText: longCodeReply)
        #expect(!finished.isRevealing)
        #expect(finished.markdown == longCodeReply)

        // 6. Switching to a different session identity resets immediately without animating.
        let otherTurn = AgentConversationTurn(
            id: "other-1",
            turnID: "other-1",
            prompt: ConversationMessage(isUser: true, text: "Other", timestamp: nil),
            responses: [
                ConversationMessage(isUser: false, text: "Other session reply with plenty of characters to check instant render.", timestamp: nil)
            ],
            tools: [],
            diffs: [],
            startedAt: nil
        )
        controller.ingestLiveUpdate(
            turns: [otherTurn],
            sessionIdentity: "other-session|main",
            isLiveSession: true,
            isSearchActive: false,
            onTick: {}
        )
        #expect(!controller.isRevealing)
    }

    @Test
    func toolSummaryExtractorParsesAntigravityPascalCaseParameters() {
        let cmdTool = AgentToolUse(
            id: "agy-1",
            name: "run_command",
            input: #"{"CommandLine":"git status -s","WaitMsBeforeAsync":5000}"#,
            output: nil,
            status: .completed,
            turnID: "t1",
            timestamp: nil
        )
        let cmdSummary = CodexToolSummaryExtractor.summary(for: cmdTool)
        #expect(cmdSummary.category == .command)
        #expect(cmdSummary.title == "$ git status -s")

        let readTool = AgentToolUse(
            id: "agy-2",
            name: "read_file",
            input: #"{"Path":"/Users/alice/repo/docs/agent-capabilities.md","StartLine":1}"#,
            output: nil,
            status: .completed,
            turnID: "t1",
            timestamp: nil
        )
        let readSummary = CodexToolSummaryExtractor.summary(for: readTool)
        #expect(readSummary.category == .read)
        #expect(readSummary.subtitle == "docs/agent-capabilities.md")
        #expect(CodexToolSummaryExtractor.fileURL(for: readTool, workingDirectory: "/Users/alice/repo")?.path == "/Users/alice/repo/docs/agent-capabilities.md")

        let writeTool = AgentToolUse(
            id: "agy-3",
            name: "write_to_file",
            input: #"{"TargetFile":"/Users/alice/repo/src/main.rs","CodeContent":"fn main() {}"}"#,
            output: nil,
            status: .completed,
            turnID: "t1",
            timestamp: nil
        )
        let writeSummary = CodexToolSummaryExtractor.summary(for: writeTool)
        #expect(writeSummary.category == .edit)
        #expect(writeSummary.subtitle == "src/main.rs")

        let grepTool = AgentToolUse(
            id: "agy-4",
            name: "grep_search",
            input: #"{"Query":"AdeckDaemon","SearchPath":"App/macos"}"#,
            output: nil,
            status: .completed,
            turnID: "t1",
            timestamp: nil
        )
        let grepSummary = CodexToolSummaryExtractor.summary(for: grepTool)
        #expect(grepSummary.category == .search)
        #expect(grepSummary.subtitle == "AdeckDaemon")

        let stepsMeta = AgentChecklistToolMeta(
            kind: "replace",
            completed: 2,
            total: 4,
            activeTitle: "Verify Swift tests",
            taskID: nil,
            status: .inProgress
        )
        let stepsTool = AgentToolUse(
            id: "agy-5",
            name: "update_steps",
            input: #"{"steps":[]}"#,
            output: nil,
            status: .completed,
            turnID: "t1",
            timestamp: nil,
            checklistMeta: stepsMeta
        )
        let stepsSummary = CodexToolSummaryExtractor.summary(for: stepsTool)
        #expect(stepsSummary.category == .plan)
        #expect(stepsSummary.subtitle == "Verify Swift tests")
    }

    @Test
    func daemonCanonicalAgyMessagesMapTurnIDsAndUploadedMediaAttachments() {
        let rawMessages: [AdeckDaemonAgentClient.CanonicalTranscriptMessage] = [
            .init(id: "agy-u-1", role: "user", text: "Check screenshot", turnId: "agy-step-0", timestampSecs: 1_700_000_000),
            .init(id: "agy-a-2", role: "assistant", text: "| A | B |\n| - | - |\n| 1 | 2 |", turnId: "agy-step-0", timestampSecs: 1_700_000_002),
            .init(id: "agy-u-3", role: "user", text: "", turnId: "agy-step-2", timestampSecs: 1_700_000_010),
            .init(id: "agy-u-4", role: "user", text: "Legacy match", turnId: nil, timestampSecs: 1_700_000_020),
        ]
        let mediaTurns: [AdeckDaemonAgentClient.RawAgyTranscriptMediaTurn] = [
            .init(
                turnId: "agy-step-0",
                text: "Check screenshot",
                media: [
                    .init(path: "/tmp/shot.png", mimeType: "image/png"),
                    .init(path: "/tmp/voice.wav", mimeType: "audio/wav"),
                    .init(path: "/tmp/clip.mp4", mimeType: "video/mp4"),
                ]
            ),
            .init(
                turnId: "agy-step-2",
                text: "",
                media: [.init(path: "/tmp/only-image.jpg", mimeType: "image/jpeg")]
            ),
            .init(
                turnId: nil,
                text: "Legacy match",
                media: [.init(path: "/tmp/legacy.png", mimeType: "image/png")]
            ),
        ]

        let mapped = AgentSessionDetailLoader.conversationMessages(
            from: rawMessages,
            mediaTurns: mediaTurns
        )
        #expect(mapped.count == 4)
        #expect(mapped[0].isUser == true)
        #expect(mapped[0].turnID == "agy-step-0")
        #expect(mapped[0].imageAttachments.count == 2)
        #expect(mapped[0].imageAttachments[0].isVideo == false)
        #expect(mapped[0].imageAttachments[1].isVideo == true)
        #expect(mapped[1].isUser == false)
        #expect(mapped[1].turnID == "agy-step-0")
        #expect(mapped[1].text.contains("| 1 | 2 |"))
        #expect(mapped[2].isUser == true)
        #expect(mapped[2].text.isEmpty)
        #expect(mapped[2].imageAttachments.count == 1)
        #expect(mapped[2].imageAttachments[0].fileURL?.path == "/tmp/only-image.jpg")
        #expect(mapped[3].imageAttachments.count == 1)
        #expect(mapped[3].imageAttachments[0].fileURL?.path == "/tmp/legacy.png")
    }
}
