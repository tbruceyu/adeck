import SQLite3
import XCTest
@testable import AdeckHUD
@testable import AdeckCore

final class SessionTitleStoreTests: XCTestCase {
    private func hookEvent(
        name: String,
        sessionId: String = "sess-1",
        toolName: String? = nil,
        toolUseId: String? = nil,
        toolInput: [String: Any]? = nil,
        agentId: String? = nil
    ) -> HookEvent {
        var payload: [String: Any] = [
            "hook_event_name": name,
            "session_id": sessionId,
            "_source": "claude",
        ]
        if let toolName { payload["tool_name"] = toolName }
        if let toolUseId { payload["tool_use_id"] = toolUseId }
        if let toolInput { payload["tool_input"] = toolInput }
        if let agentId { payload["agent_id"] = agentId }
        return HookEvent(from: try! JSONSerialization.data(withJSONObject: payload))!
    }

    func testAgentStatusPromptHandlingDefaultsOff() throws {
        let suiteName = "HookServerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(HookServer.shouldHandlePromptsInAgentStatus(defaults: defaults))
        defaults.set(true, forKey: SettingsKey.handleApprovalsInAgentStatus)
        XCTAssertTrue(HookServer.shouldHandlePromptsInAgentStatus(defaults: defaults))
    }

    @MainActor
    func testTerminalPromptMirrorsApprovalWithoutInteractiveQueue() {
        let state = AppState()
        let approval = hookEvent(
            name: "PermissionRequest",
            toolName: "Bash",
            toolUseId: "tool-1",
            toolInput: ["command": "git pull --ff-only origin main"]
        )

        state.observeTerminalPrompt(approval, kind: .permission)

        XCTAssertTrue(state.permissionQueue.isEmpty)
        XCTAssertEqual(state.sessions["sess-1"]?.status, .waitingApproval)
        XCTAssertEqual(state.terminalPrompt(for: "sess-1")?.event.toolName, "Bash")
        XCTAssertEqual(
            state.terminalPrompt(for: "sess-1")?.displayDescription,
            "git pull --ff-only origin main"
        )
    }

    @MainActor
    func testTerminalPromptClearsWhenMatchingToolCompletes() {
        let state = AppState()
        let approval = hookEvent(
            name: "PermissionRequest",
            toolName: "Bash",
            toolUseId: "tool-1",
            toolInput: ["command": "git status"]
        )
        state.observeTerminalPrompt(approval, kind: .permission)

        state.handleEvent(hookEvent(name: "PostToolUse", toolName: "Bash", toolUseId: "tool-1"))

        XCTAssertNil(state.terminalPrompt(for: "sess-1"))
        XCTAssertEqual(state.sessions["sess-1"]?.status, .processing)
    }

    @MainActor
    func testTerminalPromptIgnoresUnrelatedToolCompletion() {
        let state = AppState()
        state.observeTerminalPrompt(hookEvent(
            name: "PermissionRequest",
            toolName: "Bash",
            toolUseId: "tool-1",
            toolInput: ["command": "git status"]
        ), kind: .permission)

        state.handleEvent(hookEvent(name: "PostToolUse", toolName: "Read", toolUseId: "tool-2"))

        XCTAssertEqual(state.terminalPrompt(for: "sess-1")?.toolUseId, "tool-1")
        XCTAssertEqual(state.sessions["sess-1"]?.status, .waitingApproval)
    }

    @MainActor
    func testTerminalPromptWithoutToolIDClearsWhenFollowUpToolEventCarriesToolID() {
        let state = AppState()
        state.observeTerminalPrompt(hookEvent(
            name: "PermissionRequest",
            toolName: "Bash",
            toolInput: ["description": "Extract chapter pages", "command": "python3 extract.py"]
        ), kind: .permission)

        state.handleEvent(hookEvent(
            name: "PostToolUse",
            toolName: "Bash",
            toolUseId: "call_YkDFjmJP2q2EOH2AhI9Dt3Wp"
        ))

        XCTAssertNil(state.terminalPrompt(for: "sess-1"))
        XCTAssertEqual(state.sessions["sess-1"]?.status, .processing)
        XCTAssertNil(state.sessions["sess-1"]?.currentTool)
        XCTAssertNil(state.sessions["sess-1"]?.toolDescription)
    }

    @MainActor
    func testTerminalPromptWithoutToolIDClearsWhenNextToolStartsWithToolID() {
        let state = AppState()
        state.observeTerminalPrompt(hookEvent(
            name: "PermissionRequest",
            toolName: "Bash",
            toolInput: ["description": "Extract chapter pages", "command": "python3 extract.py"]
        ), kind: .permission)

        state.handleEvent(hookEvent(
            name: "PreToolUse",
            toolName: "Read",
            toolUseId: "call_next",
            toolInput: ["file_path": "/tmp/chapter.json"]
        ))

        XCTAssertNil(state.terminalPrompt(for: "sess-1"))
        XCTAssertEqual(state.sessions["sess-1"]?.status, .running)
        XCTAssertEqual(state.sessions["sess-1"]?.currentTool, "Read")
        XCTAssertEqual(state.sessions["sess-1"]?.toolDescription, "chapter.json")
    }

    @MainActor
    func testTerminalPromptIgnoresSubagentActivity() {
        let state = AppState()
        state.observeTerminalPrompt(hookEvent(
            name: "PermissionRequest",
            toolName: "Bash",
            toolInput: ["command": "git status"]
        ), kind: .permission)

        state.handleEvent(hookEvent(
            name: "PostToolUse",
            toolName: "Read",
            toolUseId: "sub-tool-1",
            agentId: "subagent-1"
        ))

        XCTAssertNotNil(state.terminalPrompt(for: "sess-1"))
        XCTAssertEqual(state.sessions["sess-1"]?.status, .waitingApproval)
    }

    @MainActor
    func testTerminalQuestionExtractsContentForReadOnlyCard() {
        let state = AppState()
        let question = hookEvent(
            name: "PermissionRequest",
            toolName: "AskUserQuestion",
            toolInput: ["questions": [["question": "Which deployment target?"]]]
        )

        state.observeTerminalPrompt(question, kind: .question)

        XCTAssertTrue(state.questionQueue.isEmpty)
        XCTAssertEqual(state.sessions["sess-1"]?.status, .waitingQuestion)
        XCTAssertEqual(
            state.terminalPrompt(for: "sess-1")?.displayDescription,
            "Which deployment target?"
        )
    }

    @MainActor
    func testTerminalQuestionClearsWhenDifferentToolStarts() {
        let state = AppState()
        state.observeTerminalPrompt(hookEvent(
            name: "PermissionRequest",
            toolName: "AskUserQuestion",
            toolUseId: "question-1",
            toolInput: ["questions": [["question": "Which cleanup option?"]]]
        ), kind: .question)

        state.handleEvent(hookEvent(
            name: "PreToolUse",
            toolName: "Bash",
            toolUseId: "bash-1",
            toolInput: ["command": "git status"]
        ))

        XCTAssertNil(state.terminalPrompt(for: "sess-1"))
        XCTAssertEqual(state.sessions["sess-1"]?.status, .running)
        XCTAssertEqual(state.sessions["sess-1"]?.currentTool, "Bash")
        XCTAssertNotEqual(state.sessions["sess-1"]?.toolDescription, "Which cleanup option?")
    }

    @MainActor
    func testTerminalQuestionClearsWhenCompletionOmitsToolID() {
        let state = AppState()
        state.observeTerminalPrompt(hookEvent(
            name: "PermissionRequest",
            toolName: "AskUserQuestion",
            toolUseId: "question-1",
            toolInput: ["questions": [["question": "Which cleanup option?"]]]
        ), kind: .question)

        state.handleEvent(hookEvent(name: "PostToolUse", toolName: "AskUserQuestion"))

        XCTAssertNil(state.terminalPrompt(for: "sess-1"))
        XCTAssertEqual(state.sessions["sess-1"]?.status, .processing)
        XCTAssertNil(state.sessions["sess-1"]?.currentTool)
        XCTAssertNil(state.sessions["sess-1"]?.toolDescription)
    }

    func testTraeCliTitleUsesExactSessionPrimaryKey() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("state.sqlite").path

        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &database), SQLITE_OK)
        let db = try XCTUnwrap(database)
        defer { sqlite3_close_v2(db) }
        XCTAssertEqual(sqlite3_exec(
            db,
            "CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT, first_user_message TEXT)",
            nil, nil, nil
        ), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(
            db,
            "INSERT INTO threads VALUES ('session-1', 'Precise title', 'First task'), " +
                "('session-2', 'Other title', 'Other task')",
            nil, nil, nil
        ), SQLITE_OK)

        XCTAssertEqual(
            SessionTitleStore.traeCliTitle(
                sessionId: "session-1",
                databasePath: path
            ),
            ResolvedSessionTitle(title: "Precise title", source: .traeCliThreadName)
        )
        XCTAssertNil(SessionTitleStore.traeCliTitle(
            sessionId: "missing",
            databasePath: path
        ))
    }

    func testTraeCliTitleFallsBackToFirstPrompt() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("state.sqlite").path

        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &database), SQLITE_OK)
        let db = try XCTUnwrap(database)
        defer { sqlite3_close_v2(db) }
        XCTAssertEqual(sqlite3_exec(
            db,
            "CREATE TABLE threads (id TEXT PRIMARY KEY, title TEXT, first_user_message TEXT)",
            nil, nil, nil
        ), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(
            db,
            "INSERT INTO threads VALUES ('session-1', '', 'First task')",
            nil, nil, nil
        ), SQLITE_OK)

        XCTAssertEqual(
            SessionTitleStore.traeCliTitle(
                sessionId: "session-1",
                databasePath: path
            ),
            ResolvedSessionTitle(title: "First task", source: .traeCliFirstPrompt)
        )
    }

    func testAntigravityTitleReadsFromSummariesDatabase() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("conversation_summaries.db").path

        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &database), SQLITE_OK)
        let db = try XCTUnwrap(database)
        defer { sqlite3_close_v2(db) }
        XCTAssertEqual(sqlite3_exec(
            db,
            "CREATE TABLE conversation_summaries (conversation_id TEXT PRIMARY KEY, title TEXT NOT NULL DEFAULT '')",
            nil, nil, nil
        ), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(
            db,
            "INSERT INTO conversation_summaries VALUES ('conv-1', '性能优化'), ('conv-2', '   ')",
            nil, nil, nil
        ), SQLITE_OK)

        XCTAssertTrue(SessionTitleStore.supports(provider: "google-antigravity"))
        XCTAssertTrue(SessionTitleStore.supports(provider: "agy"))
        XCTAssertEqual(
            SessionTitleStore.antigravityTitle(sessionId: "conv-1", databasePath: path),
            ResolvedSessionTitle(title: "性能优化", source: .antigravityTitle)
        )
        XCTAssertNil(SessionTitleStore.antigravityTitle(sessionId: "conv-2", databasePath: path))
        XCTAssertNil(SessionTitleStore.antigravityTitle(sessionId: "missing", databasePath: path))
    }

    @MainActor
    func testAntigravityTitleUpdateMarksRenameAsSupersedingPrompt() throws {
        let state = AppState()
        state.antigravityLineageReader = { _, _ in .root }
        var currentTitle = "防止休眠功能交互优化"
        state.antigravityTitlesReader = { ids, _ in
            ids.contains("conv-agy-rename") ? ["conv-agy-rename": currentTitle] : [:]
        }

        let promptEvent = try XCTUnwrap(HookEvent(from: JSONSerialization.data(withJSONObject: [
            "hook_event_name": "UserPromptSubmit",
            "session_id": "conv-agy-rename",
            "_source": "google-antigravity",
            "_adeck_surface_id": "surface-agy-1",
            "_ppid": 4242,
            "prompt": "我现在多启动了几个终端",
        ])))
        state.handleEvent(promptEvent)

        // Initial title read populates sessionTitle without hiding the active prompt.
        let initial = try XCTUnwrap(state.sessions["conv-agy-rename"])
        XCTAssertEqual(initial.sessionTitle, "防止休眠功能交互优化")
        XCTAssertEqual(initial.sessionTitleSource, .antigravityTitle)
        XCTAssertFalse(initial.customTitleSupersedesPrompt)

        // Subsequent `/rename` updates title and supersedes the previous prompt.
        currentTitle = "性能优化"
        let updated = state.applyAntigravityTitles(
            ["conv-agy-rename": currentTitle],
            for: [(sessionId: "conv-agy-rename", conversationId: "conv-agy-rename")]
        )
        XCTAssertTrue(updated)

        let renamed = try XCTUnwrap(state.sessions["conv-agy-rename"])
        XCTAssertEqual(renamed.sessionTitle, "性能优化")
        XCTAssertEqual(renamed.sessionTitleSource, .antigravityTitle)
        XCTAssertTrue(renamed.customTitleSupersedesPrompt)

        let context = TerminalAgentSessionResolver.currentTitleContext(
            forSurfaceId: "surface-agy-1",
            sessions: [renamed],
            foregroundPID: 4242,
            foregroundExecutablePath: "/usr/local/bin/agy"
        )
        XCTAssertEqual(context?.renamedTitle, "性能优化")
        XCTAssertEqual(context?.sessionTitle, "性能优化")
        XCTAssertEqual(context?.renameSupersedesPrompt, true)

        state.stopAntigravityTitleWatchers()
    }

    @MainActor
    func testAntigravitySummaryReconcilesDeferredBackgroundTasksWhenIdleOrKilled() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-agy-bg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let path = directory.appendingPathComponent("conversation_summaries.db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        XCTAssertEqual(sqlite3_exec(
            db,
            """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                status TEXT NOT NULL DEFAULT '',
                not_fully_idle INTEGER NOT NULL DEFAULT 0,
                killed INTEGER NOT NULL DEFAULT 0
            )
            """,
            nil, nil, nil
        ), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(
            db,
            """
            INSERT INTO conversation_summaries VALUES
                ('conv-running', 'Build App', 'CASCADE_RUN_STATUS_RUNNING', 1, 0),
                ('conv-done', 'Build App', 'CASCADE_RUN_STATUS_IDLE', 0, 0),
                ('conv-killed', 'Build App', 'CASCADE_RUN_STATUS_IDLE', 0, 1)
            """,
            nil, nil, nil
        ), SQLITE_OK)

        let rows = SessionTitleStore.antigravitySummaries(
            sessionIds: ["conv-running", "conv-done", "conv-killed"],
            databasePath: path
        )
        XCTAssertEqual(rows["conv-running"]?.isFullyIdle, false)
        XCTAssertEqual(rows["conv-running"]?.notFullyIdle, true)
        XCTAssertEqual(rows["conv-done"]?.isFullyIdle, true)
        XCTAssertEqual(rows["conv-done"]?.killed, false)
        XCTAssertEqual(rows["conv-killed"]?.isFullyIdle, true)
        XCTAssertEqual(rows["conv-killed"]?.killed, true)

        let state = AppState()
        var runningSession = SessionSnapshot()
        runningSession.source = "google-antigravity"
        runningSession.status = .running
        runningSession.completionDeferredForBackgroundTasks = true
        state.sessions["conv-running"] = runningSession
        state.sessions["conv-done"] = runningSession
        state.sessions["conv-killed"] = runningSession

        let settledAt = Date(timeIntervalSince1970: 1_700_000_500)
        _ = state.applyAntigravitySummaries(
            rows,
            for: [
                (sessionId: "conv-running", conversationId: "conv-running"),
                (sessionId: "conv-done", conversationId: "conv-done"),
                (sessionId: "conv-killed", conversationId: "conv-killed"),
            ],
            now: settledAt
        )

        // Still running while `not_fully_idle == 1`.
        XCTAssertEqual(state.sessions["conv-running"]?.status, .running)
        XCTAssertEqual(state.sessions["conv-running"]?.completionDeferredForBackgroundTasks, true)

        // Settled cleanly when `CASCADE_RUN_STATUS_IDLE` and `not_fully_idle == 0`.
        XCTAssertEqual(state.sessions["conv-done"]?.status, .idle)
        XCTAssertEqual(state.sessions["conv-done"]?.completionDeferredForBackgroundTasks, false)
        XCTAssertEqual(state.sessions["conv-done"]?.interrupted, false)
        XCTAssertEqual(state.sessions["conv-done"]?.turnEndedAt, settledAt)

        // Killed background task settles idle as interrupted without turnEndedAt.
        XCTAssertEqual(state.sessions["conv-killed"]?.status, .idle)
        XCTAssertEqual(state.sessions["conv-killed"]?.completionDeferredForBackgroundTasks, false)
        XCTAssertEqual(state.sessions["conv-killed"]?.interrupted, true)
        XCTAssertNil(state.sessions["conv-killed"]?.turnEndedAt)
    }

    @MainActor
    func testAntigravityPreviewFallbackAndUpgradeToGeneratedTitle() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-agy-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let path = directory.appendingPathComponent("conversation_summaries.db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        XCTAssertEqual(sqlite3_exec(
            db,
            """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                preview TEXT NOT NULL DEFAULT ''
            );
            INSERT INTO conversation_summaries VALUES ('conv-preview', '', 'hi');
            """,
            nil, nil, nil
        ), SQLITE_OK)

        // When Antigravity has not generated a title yet, resolve the preview fallback.
        XCTAssertEqual(
            SessionTitleStore.antigravityTitle(sessionId: "conv-preview", databasePath: path),
            ResolvedSessionTitle(title: "hi", source: .antigravityPreview)
        )

        let state = AppState()
        state.antigravityLineageReader = { _, _ in .root }
        let rows = SessionTitleStore.antigravitySummaries(sessionIds: ["conv-preview"], databasePath: path)
        var session = SessionSnapshot()
        session.source = "google-antigravity"
        session.adeckSurfaceId = "surface-agy-preview"
        session.cliPid = 5151
        session.lastUserPrompt = "嗯，左侧栏和右侧会话那都没有标题展示"
        state.sessions["conv-preview"] = session

        XCTAssertTrue(state.applyAntigravitySummaries(
            rows,
            for: [(sessionId: "conv-preview", conversationId: "conv-preview")]
        ))

        let withPreview = try XCTUnwrap(state.sessions["conv-preview"])
        XCTAssertEqual(withPreview.sessionTitle, "hi")
        XCTAssertEqual(withPreview.sessionTitleSource, .antigravityPreview)
        XCTAssertFalse(withPreview.customTitleSupersedesPrompt)

        let previewContext = TerminalAgentSessionResolver.currentTitleContext(
            forSurfaceId: "surface-agy-preview",
            sessions: [withPreview],
            foregroundPID: 5151,
            foregroundExecutablePath: "/usr/local/bin/agy"
        )
        XCTAssertEqual(previewContext?.sessionTitle, "hi")
        XCTAssertNil(previewContext?.renamedTitle)
        XCTAssertEqual(previewContext?.renameSupersedesPrompt, false)

        // Upgrading from preview fallback to an AI-generated title must not mark it as a manual rename.
        XCTAssertTrue(state.applyAntigravitySummaries(
            ["conv-preview": AntigravitySummaryRow(title: "排查标题显示", preview: "hi", status: nil, notFullyIdle: nil, killed: false)],
            for: [(sessionId: "conv-preview", conversationId: "conv-preview")]
        ))
        let withGeneratedTitle = try XCTUnwrap(state.sessions["conv-preview"])
        XCTAssertEqual(withGeneratedTitle.sessionTitle, "排查标题显示")
        XCTAssertEqual(withGeneratedTitle.sessionTitleSource, .antigravityTitle)
        XCTAssertFalse(withGeneratedTitle.customTitleSupersedesPrompt)

        // A subsequent title change from an existing summary title IS treated as an explicit `/rename`.
        XCTAssertTrue(state.applyAntigravitySummaries(
            ["conv-preview": AntigravitySummaryRow(title: "统一 Agent Store", preview: "hi", status: nil, notFullyIdle: nil, killed: false)],
            for: [(sessionId: "conv-preview", conversationId: "conv-preview")]
        ))
        let withManualRename = try XCTUnwrap(state.sessions["conv-preview"])
        XCTAssertEqual(withManualRename.sessionTitle, "统一 Agent Store")
        XCTAssertEqual(withManualRename.sessionTitleSource, .antigravityTitle)
        XCTAssertTrue(withManualRename.customTitleSupersedesPrompt)
    }

    func testUnifiedStoreHotCacheServesRepeatedQueriesWithoutExtraHTTPAndInvalidatesOnWrite() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-hot-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let path = directory.appendingPathComponent("conversation_summaries.db").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        XCTAssertEqual(sqlite3_exec(
            db,
            """
            CREATE TABLE conversation_summaries (
                conversation_id TEXT PRIMARY KEY,
                title TEXT NOT NULL DEFAULT '',
                preview TEXT NOT NULL DEFAULT '',
                parent_conversation_id TEXT NOT NULL DEFAULT '',
                nesting_depth INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO conversation_summaries VALUES ('c-hot', '', 'hi', '', 0);
            """,
            nil, nil, nil
        ), SQLITE_OK)

        AdeckDaemonStoreClient._testResetHotCachesAndMetrics()

        // First query populates the unified hot snapshot via 1 HTTP call.
        XCTAssertEqual(
            SessionTitleStore.antigravityTitle(sessionId: "c-hot", databasePath: path),
            ResolvedSessionTitle(title: "hi", source: .antigravityPreview)
        )
        XCTAssertEqual(AdeckDaemonStoreClient._testNetworkRequestCount(), 1)

        // Subsequent queries across title, summaries, all-rows, and lineage MUST
        // all hit the in-memory hot cache with ZERO additional HTTP requests.
        _ = SessionTitleStore.antigravitySummaries(sessionIds: ["c-hot"], databasePath: path)
        _ = AdeckDaemonStoreClient.antigravityAllSummaries(databasePath: path)
        XCTAssertEqual(
            AntigravityLineageReader.lineage(conversationId: "c-hot", databasePath: path),
            .root
        )
        XCTAssertEqual(AdeckDaemonStoreClient._testNetworkRequestCount(), 1)

        // Writing a new title updates the DB file stamp, immediately invalidating the hot cache.
        XCTAssertEqual(sqlite3_exec(
            db,
            "UPDATE conversation_summaries SET title = 'Hot Reloaded Title' WHERE conversation_id = 'c-hot';",
            nil, nil, nil
        ), SQLITE_OK)
        // Touch mtime slightly forward in case filesystem timestamp granularity is coarse.
        let bumped = Date().addingTimeInterval(2)
        try FileManager.default.setAttributes([.modificationDate: bumped], ofItemAtPath: path)

        XCTAssertEqual(
            SessionTitleStore.antigravityTitle(sessionId: "c-hot", databasePath: path),
            ResolvedSessionTitle(title: "Hot Reloaded Title", source: .antigravityTitle)
        )
        XCTAssertEqual(AdeckDaemonStoreClient._testNetworkRequestCount(), 2)
    }

    func testThreadTitlesMergesSessionIndexAndStateDBWithHotCache() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let indexPath = directory.appendingPathComponent("session_index.jsonl").path
        let dbPath = directory.appendingPathComponent("state_5.sqlite").path

        try """
        {"id":"s-override","thread_name":"Summary From Index","updated_at":"2026-12-22T00:00:00Z"}
        """.write(toFile: indexPath, atomically: true, encoding: .utf8)

        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &database), SQLITE_OK)
        let db = try XCTUnwrap(database)
        defer { sqlite3_close_v2(db) }
        XCTAssertEqual(sqlite3_exec(
            db,
            """
            CREATE TABLE threads (
                id TEXT PRIMARY KEY,
                name TEXT,
                title TEXT,
                first_user_message TEXT
            );
            INSERT INTO threads VALUES
                ('s-override', NULL, 'Raw Prompt', 'Raw Prompt'),
                ('s-prompt', NULL, 'First Prompt Only', 'First Prompt Only'),
                ('s-db-name', 'DB Named Summary', 'Raw Prompt 2', 'Raw Prompt 2');
            """,
            nil, nil, nil
        ), SQLITE_OK)

        AdeckDaemonStoreClient._testResetHotCachesAndMetrics()

        let first = SessionTitleStore.threadTitles(
            provider: "traecli",
            indexPath: indexPath,
            stateDBPath: dbPath
        )
        XCTAssertTrue(first.ok)
        XCTAssertEqual(
            first.titles["s-override"],
            ResolvedSessionTitle(title: "Summary From Index", source: .traeCliThreadName)
        )
        XCTAssertEqual(
            first.titles["s-prompt"],
            ResolvedSessionTitle(title: "First Prompt Only", source: .traeCliFirstPrompt)
        )
        XCTAssertEqual(
            first.titles["s-db-name"],
            ResolvedSessionTitle(title: "DB Named Summary", source: .traeCliThreadName)
        )
        XCTAssertEqual(AdeckDaemonStoreClient._testNetworkRequestCount(), 1)

        // Second identical read must hit the in-memory hot cache with zero extra HTTP calls.
        let second = SessionTitleStore.threadTitles(
            provider: "traecli",
            indexPath: indexPath,
            stateDBPath: dbPath
        )
        XCTAssertTrue(second.ok)
        XCTAssertEqual(second.titles, first.titles)
        XCTAssertEqual(AdeckDaemonStoreClient._testNetworkRequestCount(), 1)
    }
}
