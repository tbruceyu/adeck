import AdeckCore
import Foundation
import SQLite3
import Testing
@testable import Adeck

@Suite
struct AgentTokenUsageTests {
    @Test
    func abbreviatesTokenCounts() {
        #expect(AgentTokenUsage.abbreviate(42) == "42")
        #expect(AgentTokenUsage.abbreviate(1200) == "1.2k")
        #expect(AgentTokenUsage.abbreviate(12_400) == "12k")
        #expect(AgentTokenUsage.abbreviate(1_200_000) == "1.2M")
    }

    @Test
    func compactLineIncludesModelAndCacheHit() {
        var usage = AgentTokenUsage()
        usage.inputTokens = 20_000
        usage.outputTokens = 800
        usage.cachedInputTokens = 15_000
        usage.reportsCache = true
        usage.model = "claude-sonnet-4-20250514"
        usage.callCount = 2

        #expect(usage.cacheHitPercent == 75)
        #expect(usage.compactLine.contains("20k"))
        #expect(usage.compactLine.contains("800"))
        #expect(usage.shortModel == "claude-sonnet-4-20250…")
        #expect(usage.compactLine.contains("75%"))
    }

    @Test
    func parsesClaudeAssistantAndPrefersResultTotals() throws {
        let url = try writeTranscript("""
        {"type":"assistant","message":{"model":"claude-sonnet-4","usage":{"input_tokens":100,"output_tokens":20,"cache_read_input_tokens":50,"cache_creation_input_tokens":10}}}
        {"type":"assistant","message":{"model":"claude-sonnet-4","usage":{"input_tokens":200,"output_tokens":30,"cache_read_input_tokens":80}}}
        {"type":"result","model":"claude-sonnet-4","usage":{"input_tokens":400,"output_tokens":90,"cache_read_input_tokens":200,"cache_creation_input_tokens":10}}
        """)
        defer { try? FileManager.default.removeItem(at: url) }

        let usage = try #require(AgentTokenUsageParser.parseClaudeLike(path: url.path))
        #expect(usage.inputTokens == 610)
        #expect(usage.outputTokens == 90)
        #expect(usage.cachedInputTokens == 200)
        #expect(usage.reportsCache)
        #expect(usage.model == "claude-sonnet-4")
    }

    @Test
    func parsesClaudeAssistantUsageWhenResultIsMissing() throws {
        let url = try writeTranscript("""
        {"type":"assistant","message":{"model":"claude-haiku","usage":{"input_tokens":100,"output_tokens":20,"cache_read_input_tokens":40}}}
        {"type":"assistant","message":{"model":"claude-haiku","usage":{"input_tokens":80,"output_tokens":15,"cache_read_input_tokens":0}}}
        """)
        defer { try? FileManager.default.removeItem(at: url) }

        let usage = try #require(AgentTokenUsageParser.parseClaudeLike(path: url.path))
        #expect(usage.inputTokens == 220)
        #expect(usage.outputTokens == 35)
        #expect(usage.cachedInputTokens == 40)
        #expect(usage.model == "claude-haiku")
    }

    @Test
    func parsesCodexCumulativeTokenCount() throws {
        let url = try writeTranscript("""
        {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"output_tokens":50,"cached_input_tokens":200}}}}
        {"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5000,"output_tokens":180,"reasoning_output_tokens":20,"cached_input_tokens":3500},"model":"o4-mini"}}}
        """)
        defer { try? FileManager.default.removeItem(at: url) }

        let usage = try #require(AgentTokenUsageParser.parseCodex(path: url.path))
        #expect(usage.inputTokens == 5000)
        #expect(usage.outputTokens == 200)
        #expect(usage.cachedInputTokens == 3500)
        #expect(usage.cacheHitPercent == 70)
        #expect(usage.model == "o4-mini")
    }

    @Test
    func parsesGeminiUsageMetadata() throws {
        let url = try writeJSON("""
        {"model":"gemini-2.5-pro","messages":[{"type":"assistant","usageMetadata":{"promptTokenCount":1200,"candidatesTokenCount":80,"cachedContentTokenCount":900}}]}
        """)
        defer { try? FileManager.default.removeItem(at: url) }

        let usage = try #require(AgentTokenUsageParser.parseGemini(path: url.path))
        #expect(usage.inputTokens == 1200)
        #expect(usage.outputTokens == 80)
        #expect(usage.cachedInputTokens == 900)
        #expect(usage.model == "gemini-2.5-pro")
    }

    @Test
    func cacheReusesParsedUsageUntilFileMtimeChanges() throws {
        let url = try writeTranscript("""
        {"type":"assistant","message":{"model":"claude-sonnet-4","usage":{"input_tokens":10,"output_tokens":2}}}
        """)
        defer { try? FileManager.default.removeItem(at: url) }
        let modified = try #require(
            FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        )

        let first = AgentTokenUsageCache.shared.usage(
            path: url.path,
            modified: modified,
            sourceID: "claude"
        )
        let second = AgentTokenUsageCache.shared.usage(
            path: url.path,
            modified: modified,
            sourceID: "claude"
        )
        #expect(first?.inputTokens == 10)
        #expect(first == second)
    }

    @Test
    func estimatesModelCostsAndFormatsUSD() {
        // claude-sonnet-4-6: $3 / 1M input, $15 / 1M output, $0.30 / 1M cache read, $3.75 / 1M cache write
        let cost = AgentModelPricing.estimateCost(
            model: "claude-sonnet-4-6",
            inputTokens: 1_000_000,
            outputTokens: 100_000,
            cacheReadTokens: 800_000,
            cacheWriteTokens: 100_000
        )
        // uncached = 100k ($0.30) + cacheRead = 800k ($0.24) + cacheWrite = 100k ($0.375) + output = 100k ($1.50) = $2.415
        #expect(cost != nil)
        if let cost {
            #expect(abs(cost - 2.415) < 0.0001)
            #expect(AgentModelPricing.formatUSD(cost) == "$2.42")
        }

        // Cursor / proxy model aliases should resolve to GPT-5 / Gemini tiers.
        #expect(AgentModelPricing.pricing(for: "ferry-gpt-5-6-sol-max") != nil)
        #expect(AgentModelPricing.pricing(for: "gemini-4-neon") != nil)
        #expect(AgentModelPricing.pricing(for: "totally-unknown-model-xyz") == nil)
        #expect(AgentModelPricing.formatUSD(0.0042) == "$0.0042")
    }

    @Test
    func parsesTimestampedTurnsForClaudeAndCodex() throws {
        // Claude streaming chunks with identical message.id should deduplicate.
        let claudeURL = try writeTranscript("""
        {"type":"assistant","timestamp":"2026-11-29T10:00:00Z","message":{"id":"msg_1","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"output_tokens":10,"cache_read_input_tokens":500}}}
        {"type":"assistant","timestamp":"2026-11-29T10:00:01Z","message":{"id":"msg_1","model":"claude-sonnet-4-6","usage":{"input_tokens":100,"output_tokens":45,"cache_read_input_tokens":500}}}
        {"type":"assistant","timestamp":"2026-11-29T10:05:00Z","message":{"id":"msg_2","model":"claude-sonnet-4-6","usage":{"input_tokens":200,"output_tokens":60,"cache_read_input_tokens":800}}}
        """)
        defer { try? FileManager.default.removeItem(at: claudeURL) }

        let claudeTurns = AgentTokenUsageParser.parseTimestampedTurns(
            path: claudeURL.path,
            sourceID: "claude",
            fallbackDate: Date()
        )
        #expect(claudeTurns.count == 2)
        #expect(claudeTurns[0].inputTokens == 600)
        #expect(claudeTurns[0].outputTokens == 45)
        #expect(claudeTurns[1].inputTokens == 1000)
        #expect(claudeTurns[1].outputTokens == 60)

        // Codex emits cumulative totals; deltas should be extracted per step.
        let codexURL = try writeTranscript("""
        {"type":"turn_context","timestamp":"2026-11-29T11:00:00Z","payload":{"model":"gpt-5.4"}}
        {"type":"event_msg","timestamp":"2026-11-29T11:00:05Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":1000,"output_tokens":50,"cached_input_tokens":400}}}}
        {"type":"event_msg","timestamp":"2026-11-29T11:01:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":2500,"output_tokens":130,"cached_input_tokens":1400}}}}
        """)
        defer { try? FileManager.default.removeItem(at: codexURL) }

        let codexTurns = AgentTokenUsageParser.parseTimestampedTurns(
            path: codexURL.path,
            sourceID: "codex",
            fallbackDate: Date()
        )
        #expect(codexTurns.count == 2)
        #expect(codexTurns[0].model == "gpt-5.4")
        #expect(codexTurns[0].inputTokens == 1000)
        #expect(codexTurns[0].outputTokens == 50)
        #expect(codexTurns[1].inputTokens == 1500)
        #expect(codexTurns[1].outputTokens == 80)
        #expect(codexTurns[1].cacheReadTokens == 1000)
    }

    @Test
    func aggregatesByTimeRangeAndAgent() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-30T15:00:00Z"))
        let todayTurn = try #require(ISO8601DateFormatter().date(from: "2026-11-30T10:00:00Z"))
        let threeDaysAgo = try #require(ISO8601DateFormatter().date(from: "2026-11-27T10:00:00Z"))
        let fortyDaysAgo = try #require(ISO8601DateFormatter().date(from: "2026-10-20T10:00:00Z"))

        let claude = AgentSource(id: "claude", displayName: "Claude", colorHex: "#D97757")
        let cursor = AgentSource(id: "cursor", displayName: "Cursor", colorHex: "#38BDF8")

        let inputs: [TokenUsageSessionInput] = [
            TokenUsageSessionInput(
                sessionID: "s1",
                source: claude,
                title: "Refactor parser",
                directoryPath: "/tmp/proj",
                lastModified: todayTurn,
                record: nil,
                turns: [
                    TokenUsageTurn(
                        timestamp: todayTurn,
                        model: "claude-sonnet-4-6",
                        inputTokens: 10_000,
                        outputTokens: 2_000,
                        cacheReadTokens: 6_000,
                        cacheWriteTokens: 0,
                        callCount: 1,
                        reportsCache: true
                    ),
                    TokenUsageTurn(
                        timestamp: fortyDaysAgo,
                        model: "claude-sonnet-4-6",
                        inputTokens: 50_000,
                        outputTokens: 5_000,
                        cacheReadTokens: 0,
                        cacheWriteTokens: 0,
                        callCount: 1,
                        reportsCache: false
                    )
                ]
            ),
            TokenUsageSessionInput(
                sessionID: "s2",
                source: cursor,
                title: "Live cursor session",
                directoryPath: "/tmp/proj",
                lastModified: threeDaysAgo,
                record: nil,
                turns: [
                    TokenUsageTurn(
                        timestamp: threeDaysAgo,
                        model: "gpt-5.4",
                        inputTokens: 20_000,
                        outputTokens: 1_000,
                        cacheReadTokens: 10_000,
                        cacheWriteTokens: 0,
                        callCount: 1,
                        reportsCache: true
                    )
                ]
            ),
            TokenUsageSessionInput(
                sessionID: "s3",
                source: cursor,
                title: "Legacy cursor session without tokens",
                directoryPath: "/tmp/proj",
                lastModified: todayTurn,
                record: nil,
                turns: []
            )
        ]

        let weekReport = TokenUsageAggregator.aggregate(
            inputs: inputs,
            timeRange: .last7Days,
            selectedAgentID: nil,
            now: now,
            calendar: calendar
        )
        #expect(weekReport.overview.totalTokens == 33_000)
        #expect(weekReport.overview.sessionCount == 2)
        #expect(weekReport.byAgent.count == 2)
        #expect(weekReport.byAgent.first?.source.id == "cursor")
        #expect(weekReport.hasCursorSessionsWithoutData == true)

        let todayReport = TokenUsageAggregator.aggregate(
            inputs: inputs,
            timeRange: .today,
            selectedAgentID: nil,
            now: now,
            calendar: calendar
        )
        #expect(todayReport.overview.totalTokens == 12_000)
        #expect(todayReport.overview.sessionCount == 1)

        let allTimeClaude = TokenUsageAggregator.aggregate(
            inputs: inputs,
            timeRange: .allTime,
            selectedAgentID: "claude",
            now: now,
            calendar: calendar
        )
        #expect(allTimeClaude.overview.totalTokens == 67_000)
        #expect(allTimeClaude.byAgent.count == 1)
    }

    @Test
    func computesTopSessionConversationTurnCountsAcrossTimeRanges() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try #require(ISO8601DateFormatter().date(from: "2026-11-30T15:00:00Z"))
        let todayStart = try #require(ISO8601DateFormatter().date(from: "2026-11-30T10:00:00Z"))
        let todayEnd = try #require(ISO8601DateFormatter().date(from: "2026-11-30T10:05:00Z"))
        let straddleStart = try #require(ISO8601DateFormatter().date(from: "2026-11-29T23:58:00Z"))
        let straddleEnd = try #require(ISO8601DateFormatter().date(from: "2026-11-30T00:02:00Z"))
        let tenDaysAgo = try #require(ISO8601DateFormatter().date(from: "2026-11-20T09:00:00Z"))

        let claude = AgentSource(id: "claude", displayName: "Claude", colorHex: "#D97757")
        let input = TokenUsageSessionInput(
            sessionID: "multi-turn",
            source: claude,
            title: "Long refactor",
            directoryPath: "/tmp/proj",
            lastModified: todayEnd,
            record: nil,
            turns: [
                TokenUsageTurn(
                    timestamp: todayEnd,
                    model: "claude-sonnet-4-6",
                    inputTokens: 10_000,
                    outputTokens: 1_500,
                    cacheReadTokens: 5_000,
                    cacheWriteTokens: 0,
                    callCount: 4,
                    reportsCache: true
                ),
                TokenUsageTurn(
                    timestamp: tenDaysAgo,
                    model: "claude-sonnet-4-6",
                    inputTokens: 30_000,
                    outputTokens: 3_000,
                    cacheReadTokens: 15_000,
                    cacheWriteTokens: 0,
                    callCount: 8,
                    reportsCache: true
                ),
            ],
            conversationTurnSpans: [
                SessionTurnSpan(startedAt: tenDaysAgo, endedAt: tenDaysAgo),
                SessionTurnSpan(startedAt: straddleStart, endedAt: straddleEnd),
                SessionTurnSpan(startedAt: todayStart, endedAt: todayEnd),
            ]
        )

        let todayReport = TokenUsageAggregator.aggregate(
            inputs: [input],
            timeRange: .today,
            selectedAgentID: nil,
            now: now,
            calendar: calendar
        )
        let todaySummary = try #require(todayReport.topSessions.first)
        #expect(todaySummary.conversationTurnCount == 2)
        #expect(todaySummary.totalConversationTurnCount == 3)
        #expect(todaySummary.callCount == 4)

        let allTimeReport = TokenUsageAggregator.aggregate(
            inputs: [input],
            timeRange: .allTime,
            selectedAgentID: nil,
            now: now,
            calendar: calendar
        )
        let allTimeSummary = try #require(allTimeReport.topSessions.first)
        #expect(allTimeSummary.conversationTurnCount == 3)
        #expect(allTimeSummary.totalConversationTurnCount == 3)
        #expect(allTimeSummary.callCount == 12)
    }

    @Test
    func enrichesTopSessionTurnCountsFromTranscriptAndPersistsCache() throws {
        let transcriptURL = try writeTranscript("""
        {"type":"user","uuid":"u1","timestamp":"2026-11-30T10:00:00Z","message":{"role":"user","content":"First prompt"}}
        {"type":"assistant","timestamp":"2026-11-30T10:00:10Z","message":{"id":"m1","role":"assistant","content":[{"type":"text","text":"First reply"}],"model":"claude-sonnet-4-6","usage":{"input_tokens":1000,"output_tokens":100}}}
        {"type":"user","uuid":"u2","timestamp":"2026-11-30T10:05:00Z","message":{"role":"user","content":"Second prompt"}}
        {"type":"assistant","timestamp":"2026-11-30T10:05:20Z","message":{"id":"m2","role":"assistant","content":[{"type":"text","text":"Second reply"}],"model":"claude-sonnet-4-6","usage":{"input_tokens":2000,"output_tokens":200}}}
        """)
        defer { try? FileManager.default.removeItem(at: transcriptURL) }

        let tempDBURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-turn-cache-\(UUID().uuidString).sqlite")
        defer {
            try? FileManager.default.removeItem(at: tempDBURL)
            try? FileManager.default.removeItem(atPath: tempDBURL.path + "-wal")
            try? FileManager.default.removeItem(atPath: tempDBURL.path + "-shm")
        }

        let modified = try #require(
            FileManager.default.attributesOfItem(atPath: transcriptURL.path)[.modificationDate] as? Date
        )
        let claude = AgentSource(id: "claude", displayName: "Claude", colorHex: "#D97757")
        let record = AgentSessionRecord(
            id: "sess-1",
            source: claude,
            title: "First prompt",
            transcriptPath: transcriptURL.path,
            lastModified: modified,
            isRunning: false
        )
        let turns = AgentTokenUsageParser.parseTimestampedTurns(
            path: transcriptURL.path,
            sourceID: "claude",
            fallbackDate: modified
        )
        let input = TokenUsageSessionInput(
            sessionID: record.id,
            source: claude,
            title: record.title,
            directoryPath: "/tmp/proj",
            lastModified: modified,
            record: record,
            turns: turns
        )

        let indexDB = AdeckIndexDatabase(url: tempDBURL)
        let turnCache = TokenUsageSessionTurnCache(indexDatabase: indexDB)
        let baseReport = TokenUsageAggregator.aggregate(
            inputs: [input],
            timeRange: .allTime,
            selectedAgentID: nil,
            turnCache: turnCache
        )
        #expect(baseReport.topSessions.first?.conversationTurnCount == nil)

        let enriched = TokenUsageAggregator.enrichTopSessionTurnCounts(
            for: baseReport,
            turnCache: turnCache
        )
        #expect(enriched.topSessions.first?.conversationTurnCount == 2)
        #expect(enriched.topSessions.first?.totalConversationTurnCount == 2)

        // A freshly constructed cache reading the same SQLite database should
        // serve cached spans immediately during aggregate().
        let reopenedDB = AdeckIndexDatabase(url: tempDBURL)
        let reopenedCache = TokenUsageSessionTurnCache(indexDatabase: reopenedDB)
        let cachedReport = TokenUsageAggregator.aggregate(
            inputs: [input],
            timeRange: .allTime,
            selectedAgentID: nil,
            turnCache: reopenedCache
        )
        #expect(cachedReport.topSessions.first?.conversationTurnCount == 2)
        #expect(cachedReport.topSessions.first?.totalConversationTurnCount == 2)
    }

    @Test
    func loadsAdeckDaemonTokenUsageFromSQLiteAndDeduplicatesUnderlyingCLISessions() throws {
        let dbURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-daemon-usage-\(UUID().uuidString).db")
        let ledgerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-ledger-\(UUID().uuidString).jsonl")
        let indexDBURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-index-\(UUID().uuidString).sqlite")
        defer {
            for url in [dbURL, ledgerURL, indexDBURL] {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(atPath: url.path + "-wal")
                try? FileManager.default.removeItem(atPath: url.path + "-shm")
            }
        }

        // Missing database must return empty gracefully without creating a file.
        #expect(AdeckDaemonTokenUsageReader.loadSessions(databaseURL: dbURL).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dbURL.path))

        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }

        let schemaAndRows = """
        CREATE TABLE agents (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL UNIQUE,
            title TEXT NOT NULL
        );
        CREATE TABLE sessions (
            id TEXT PRIMARY KEY,
            agent_id TEXT,
            title TEXT NOT NULL DEFAULT '',
            default_workspace TEXT,
            default_executor TEXT,
            coordinator_cli_session_id TEXT,
            updated_at TEXT NOT NULL
        );
        CREATE TABLE messages (
            id TEXT PRIMARY KEY,
            session_id TEXT NOT NULL,
            role TEXT NOT NULL,
            content TEXT NOT NULL,
            metadata_json TEXT NOT NULL DEFAULT '{}',
            created_at TEXT NOT NULL
        );
        INSERT INTO agents(id, name, title) VALUES ('assistant', 'assistant', 'Assistant');
        INSERT INTO sessions(id, agent_id, title, default_workspace, default_executor, coordinator_cli_session_id, updated_at)
        VALUES
            ('sa-sess-1', 'assistant', 'Group triage', '/tmp/bot-ws', 'cursor', 'cli-cursor-overlap', '2026-12-22T06:43:43.123928+00:00'),
            ('sa-sess-2', 'assistant', '', '/tmp/bot-ws', 'claude', 'cli-claude-isolated', '2026-12-22T03:13:30.696100+00:00'),
            ('sa-sess-empty', 'assistant', 'No usage yet', '/tmp/bot-ws', 'claude', 'cli-empty', '2026-12-22T03:00:00+00:00');
        INSERT INTO messages(id, session_id, role, content, metadata_json, created_at)
        VALUES
            ('m0', 'sa-sess-1', 'user', 'hello', '{}', '2026-12-22T06:35:00+00:00'),
            ('m1', 'sa-sess-1', 'assistant', 'reply 1', '{"coordinator_cli":"cursor","exit_code":0,"usage":{"input_tokens":11000,"output_tokens":200,"cached_input_tokens":0,"cache_write_tokens":0,"reports_cache":false}}', '2026-12-22T06:35:24.480433+00:00'),
            ('m2', 'sa-sess-1', 'assistant', 'reply 2', '{"coordinator_cli":"cursor","exit_code":0,"usage":{"input_tokens":105000,"output_tokens":9500,"cached_input_tokens":0,"cache_write_tokens":0,"reports_cache":false}}', '2026-12-22T06:43:43.123928+00:00'),
            ('m3', 'sa-sess-2', 'assistant', 'hi', '{"coordinator_cli":"claude","exit_code":0,"usage":{"input_tokens":25000,"output_tokens":150,"cached_input_tokens":10000,"cache_write_tokens":500,"model":"claude-sonnet-4-6","reports_cache":true}}', '2026-12-22T03:13:30.696100+00:00'),
            ('m4', 'sa-sess-empty', 'assistant', 'no usage', '{"coordinator_cli":"claude","exit_code":0}', '2026-12-22T03:00:05+00:00');
        """
        #expect(sqlite3_exec(db, schemaAndRows, nil, nil, nil) == SQLITE_OK)

        let loaded = AdeckDaemonTokenUsageReader.loadSessions(databaseURL: dbURL)
        #expect(loaded.count == 2)

        let byID = Dictionary(uniqueKeysWithValues: loaded.map { ($0.sessionID, $0) })
        let sess1 = try #require(byID["sa-sess-1"])
        #expect(sess1.source == .adeckDaemon)
        #expect(sess1.title == "Group triage")
        #expect(sess1.turns.count == 2)
        #expect(sess1.conversationTurnSpans?.count == 2)
        #expect(sess1.adeckDaemon?.botName == "Assistant")
        #expect(sess1.adeckDaemon?.executorID == "cursor")
        #expect(sess1.adeckDaemon?.underlyingCLISessionID == "cli-cursor-overlap")

        let sess2 = try #require(byID["sa-sess-2"])
        #expect(sess2.title == "#Assistant · sa-sess-")
        #expect(sess2.turns.count == 1)
        #expect(sess2.turns.first?.model == "claude-sonnet-4-6")
        #expect(sess2.turns.first?.cacheReadTokens == 10_000)
        #expect(sess2.turns.first?.cacheWriteTokens == 500)
        #expect(sess2.turns.first?.reportsCache == true)

        // Simulate an overlapping empty Cursor transcript AND a duplicate ledger
        // entry for `cli-cursor-overlap`, plus an unrelated terminal session.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-22T12:00:00Z"))
        let cursor = AgentSource(id: "cursor", displayName: "Cursor", colorHex: "#64748B")
        let overlapRecord = AgentSessionRecord(
            id: "cli-cursor-overlap",
            source: cursor,
            title: "Duplicate cursor transcript",
            transcriptPath: "",
            lastModified: now,
            isRunning: false
        )
        let ledger = AgentTokenLedger(fileURL: ledgerURL)
        ledger.record(RecordedTokenTurn(
            id: "dup-turn",
            sourceID: "cursor",
            sessionID: "cli-cursor-overlap",
            model: "gpt-5.4",
            timestamp: now,
            cwd: "/tmp/bot-ws",
            inputTokens: 99_999,
            outputTokens: 9_999,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            reportsCache: false
        ))
        ledger.record(RecordedTokenTurn(
            id: "standalone-turn",
            sourceID: "cursor",
            sessionID: "cli-cursor-standalone",
            model: "gpt-5.4",
            timestamp: now,
            cwd: "/tmp/terminal-proj",
            inputTokens: 4_000,
            outputTokens: 500,
            cacheReadTokens: 0,
            cacheWriteTokens: 0,
            reportsCache: false
        ))

        let turnCache = TokenUsageTurnCache(indexDatabase: AdeckIndexDatabase(url: indexDBURL), legacyJSONURL: nil)
        let collected = TokenUsageAggregator.collectInputs(
            historyRecords: [AgentSessionHistoryRecord(record: overlapRecord, directoryPath: "/tmp/bot-ws")],
            ledger: ledger,
            cache: turnCache,
            adeckDaemonInputs: loaded
        )

        let report = TokenUsageAggregator.aggregate(
            inputs: collected,
            timeRange: .today,
            selectedAgentID: nil,
            now: now,
            calendar: calendar
        )
        // Expected total: sa-sess-1 (116k + 9.7k) + sa-sess-2 (25k + 150) + standalone cursor (4k + 500) = 155_350.
        #expect(report.overview.totalTokens == 155_350)
        #expect(report.overview.sessionCount == 3)
        #expect(report.hasCursorSessionsWithoutData == false)
        #expect(report.byAgent.map(\.id).contains("adeck-daemon"))

        let adeckDaemonOnly = TokenUsageAggregator.aggregate(
            inputs: collected,
            timeRange: .today,
            selectedAgentID: AgentSource.adeckDaemon.id,
            now: now,
            calendar: calendar
        )
        #expect(adeckDaemonOnly.overview.sessionCount == 2)
        #expect(adeckDaemonOnly.overview.totalTokens == 150_850)
        let topSA = try #require(adeckDaemonOnly.topSessions.first)
        #expect(topSA.sessionID == "sa-sess-1")
        #expect(topSA.isAdeckDaemon == true)
        #expect(topSA.adeckDaemon?.botName == "Assistant")
        #expect(topSA.conversationTurnCount == 2)
        #expect(topSA.totalConversationTurnCount == 2)
    }

    @Test("Cursor store.db root protobuf field 5 reports exact context occupancy and window limit")
    func cursorStoreDBContextUsageAndLedgerMerge() throws {
        // Encode protobuf field 5 -> { field 1: 227819, field 2: 300000 }
        // alongside a dummy field 1 (32-byte blob hash) and field 22 ("cli").
        func encodeVarint(_ value: UInt64) -> [UInt8] {
            var v = value
            var out: [UInt8] = []
            repeat {
                var byte = UInt8(v & 0x7F)
                v >>= 7
                if v != 0 { byte |= 0x80 }
                out.append(byte)
            } while v != 0
            return out
        }

        var summaryMsg: [UInt8] = []
        summaryMsg.append(0x08) // field 1, varint
        summaryMsg.append(contentsOf: encodeVarint(227_819))
        summaryMsg.append(0x10) // field 2, varint
        summaryMsg.append(contentsOf: encodeVarint(300_000))

        var rootBlob: [UInt8] = []
        rootBlob.append(0x0A) // field 1, bytes32
        rootBlob.append(32)
        rootBlob.append(contentsOf: [UInt8](repeating: 0xAB, count: 32))
        rootBlob.append(0x2A) // field 5, length-delimited
        rootBlob.append(contentsOf: encodeVarint(UInt64(summaryMsg.count)))
        rootBlob.append(contentsOf: summaryMsg)

        let parsedProto = try #require(CursorChatStoreReader.parseRootBlobContextUsage(Data(rootBlob)))
        #expect(parsedProto.usedTokens == 227_819)
        #expect(parsedProto.windowLimit == 300_000)

        // Write a minimal Cursor store.db in Cursor's canonical layout
        // (`<root>/.cursor/chats/<hash>/<sessionID>/store.db`) and verify both
        // direct store.db loading and JSONL-to-store.db resolution.
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cursor-test-\(UUID().uuidString)", isDirectory: true)
        let cursorRoot = tempRoot.appendingPathComponent(".cursor", isDirectory: true)
        let storeDir = cursorRoot
            .appendingPathComponent("chats/workspacehash/sess-cursor-1", isDirectory: true)
        let transcriptDir = cursorRoot
            .appendingPathComponent("projects/ws/agent-transcripts/sess-cursor-1", isDirectory: true)
        let dbURL = storeDir.appendingPathComponent("store.db")
        let transcriptURL = transcriptDir.appendingPathComponent("sess-cursor-1.jsonl")
        let ledgerURL = tempRoot.appendingPathComponent("cursor-ledger.jsonl")
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: transcriptDir, withIntermediateDirectories: true)
        try "{\"role\":\"user\",\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}}\n"
            .write(to: transcriptURL, atomically: true, encoding: .utf8)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
        }

        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { if let db { sqlite3_close(db) } }
        let createSQL = """
        CREATE TABLE blobs (id TEXT PRIMARY KEY, data BLOB);
        CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
        """
        #expect(sqlite3_exec(db, createSQL, nil, nil, nil) == SQLITE_OK)

        let rootID = "root-blob-sha256"
        let metaJSON = "{\"agentId\":\"sess-cursor-1\",\"latestRootBlobId\":\"\(rootID)\",\"lastUsedModel\":\"gemini-4-neon\"}"
        let metaHex = Data(metaJSON.utf8).map { String(format: "%02x", $0) }.joined()
        var metaStmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "INSERT INTO meta(key, value) VALUES ('0', ?);", -1, &metaStmt, nil) == SQLITE_OK)
        sqlite3_bind_text(metaStmt, 1, (metaHex as NSString).utf8String, -1, nil)
        #expect(sqlite3_step(metaStmt) == SQLITE_DONE)
        sqlite3_finalize(metaStmt)

        var blobStmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "INSERT INTO blobs(id, data) VALUES (?, ?);", -1, &blobStmt, nil) == SQLITE_OK)
        sqlite3_bind_text(blobStmt, 1, (rootID as NSString).utf8String, -1, nil)
        rootBlob.withUnsafeBytes { rawBuf in
            sqlite3_bind_blob(blobStmt, 2, rawBuf.baseAddress, Int32(rootBlob.count), nil)
        }
        #expect(sqlite3_step(blobStmt) == SQLITE_DONE)
        sqlite3_finalize(blobStmt)

        let loadedStore = try #require(CursorChatStoreReader.loadContextUsage(fromStoreDB: dbURL.path))
        #expect(loadedStore.usedTokens == 227_819)
        #expect(loadedStore.windowLimit == 300_000)
        #expect(loadedStore.lastUsedModel == "gemini-4-neon")

        // Record multi-step Cursor hook turns whose per-generation input tokens
        // exceed the 300K context window (1.76M across 9 internal tool steps).
        let ledger = AgentTokenLedger(fileURL: ledgerURL)
        ledger.record(RecordedTokenTurn(
            id: "cursor:sess-cursor-1:gen-1",
            sourceID: "cursor",
            sessionID: "sess-cursor-1",
            model: "gemini-4-neon-high",
            inputTokens: 182_138,
            outputTokens: 811,
            cacheReadTokens: 179_633,
            reportsCache: true
        ))
        ledger.record(RecordedTokenTurn(
            id: "cursor:sess-cursor-1:gen-2",
            sourceID: "cursor",
            sessionID: "sess-cursor-1",
            model: "gemini-4-neon-high",
            inputTokens: 366_326,
            outputTokens: 164,
            cacheReadTokens: 361_135,
            reportsCache: true
        ))
        ledger.record(RecordedTokenTurn(
            id: "cursor:sess-cursor-1:gen-3",
            sourceID: "cursor",
            sessionID: "sess-cursor-1",
            model: "gemini-4-neon-high",
            inputTokens: 1_762_779,
            outputTokens: 15_794,
            cacheReadTokens: 1_731_708,
            reportsCache: true
        ))

        // 1. Merged ledger + store.db (resolved via JSONL transcriptPath):
        // session totals come from ledger, context occupancy from store.db.
        let merged = try #require(AgentTokenUsageParser.parseCursor(
            transcriptPath: transcriptURL.path,
            sessionID: "sess-cursor-1",
            ledger: ledger
        ))
        #expect(merged.inputTokens == 2_311_243)
        #expect(merged.outputTokens == 16_769)
        #expect(merged.callCount == 3)
        #expect(merged.lastTurnInputTokens == 227_819)
        #expect(merged.contextWindowLimit == 300_000)
        #expect(merged.effectiveContextTokens == 227_819)
        #expect(merged.contextUsagePercent() == 76)
        #expect(merged.lastTurnCacheHitPercent == 98)
        #expect(merged.effectiveCacheHitTokens == 2_272_476)

        // 2. Ledger-only Cursor session (missing store.db): never misreport 1.76M as context occupancy.
        let ledgerOnly = try #require(AgentTokenUsageParser.parseCursor(
            transcriptPath: "/tmp/nonexistent-cursor-\(UUID().uuidString).jsonl",
            sessionID: "sess-cursor-1",
            ledger: ledger
        ))
        #expect(ledgerOnly.hasData)
        #expect(!ledgerOnly.hasContextOccupancy)
        #expect(ledgerOnly.effectiveContextTokens == 0)
        #expect(ledgerOnly.contextUsagePercent() == nil)

        // 3. Store.db-only Cursor session (before first stop hook fires): exposes context occupancy without bogus 0/0 totals.
        let storeOnly = try #require(AgentTokenUsageParser.parseCursor(
            transcriptPath: dbURL.path,
            sessionID: "sess-cursor-no-ledger",
            ledger: ledger
        ))
        #expect(!storeOnly.hasData)
        #expect(storeOnly.hasContextOccupancy)
        #expect(storeOnly.effectiveContextTokens == 227_819)
        #expect(storeOnly.contextWindowLimit == 300_000)
        #expect(storeOnly.model == "gemini-4-neon")
    }

    @Test("TokenUsageTurnCache drops raw JSON after decoding and reloads cleanly after pressure eviction")
    func turnCacheDropsDuplicateRawDataAndEvictsCleanly() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-turn-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("index.sqlite")
        let db = AdeckIndexDatabase(url: dbURL)
        let transcript = try writeTranscript("""
        {"type":"PLANNER_RESPONSE","created_at":"2026-12-23T10:00:00Z","model":"gemini-3","input_tokens":1200,"output_tokens":300,"cache_read_tokens":800}
        """)
        defer { try? FileManager.default.removeItem(at: transcript) }

        let modified = Date(timeIntervalSince1970: 1_798_000_000)
        let record = AgentSessionRecord(
            id: "agy-cache-1",
            source: AgentSource(id: "agy", displayName: "Antigravity", colorHex: nil),
            title: "Cache Test",
            transcriptPath: transcript.path,
            lastModified: modified,
            isRunning: false
        )

        let cache = TokenUsageTurnCache(indexDatabase: db, legacyJSONURL: nil)
        let first = cache.turns(for: record)
        #expect(first.count == 1)
        #expect(first[0].inputTokens == 2000)
        #expect(first[0].outputTokens == 300)

        // Evict under pressure: dirty rows flush to SQLite and RAM clears.
        cache.evictCleanDecodedEntries()
        #expect(cache.inMemoryEntryStatsForTesting.count == 0)

        // Reload from SQLite: decoding must drop the duplicate raw JSON buffer.
        let reloaded = cache.turns(for: record)
        #expect(reloaded == first)
        #expect(cache.inMemoryEntryStatsForTesting.count == 1)
        #expect(cache.inMemoryEntryStatsForTesting.encodedCount == 0)
    }

    private func writeTranscript(_ contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-token-\(UUID().uuidString).jsonl")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func writeJSON(_ contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-token-\(UUID().uuidString).json")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
