import Darwin
import Foundation
import Testing
@testable import Adeck

@Suite("AgentControlServer")
struct AgentControlServerTests {
    @Test("Unix socket handles newline-delimited JSON requests and permissions")
    func unixSocketRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ac-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let sockPath = dir.appendingPathComponent("agent.sock").path
        let server = AgentControlServer(socketPath: sockPath) { name, params in
            if name == "agent_list" {
                return .success([
                    "echo_status": params["status"] as? String ?? "",
                    "agents": [["session_id": "s1", "status": "idle"]],
                ])
            }
            return .failure(.init("unknown capability: \(name)"))
        }
        server.start()
        defer { server.stop() }

        var st = stat()
        #expect(stat(sockPath, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        let okReply = try sendUnixLine(
            to: sockPath,
            line: #"{"name":"agent_list","params":{"status":"idle"}}"#
        )
        let okObj = try #require(JSONSerialization.jsonObject(with: okReply) as? [String: Any])
        #expect(okObj["ok"] as? Bool == true)
        let result = try #require(okObj["result"] as? [String: Any])
        #expect(result["echo_status"] as? String == "idle")

        let errReply = try sendUnixLine(
            to: sockPath,
            line: #"{"name":"does_not_exist","params":{}}"#
        )
        let errObj = try #require(JSONSerialization.jsonObject(with: errReply) as? [String: Any])
        #expect(errObj["ok"] as? Bool == false)
        #expect((errObj["error"] as? String)?.contains("unknown capability") == true)
    }

    @Test("dispatch exposes unified config_list and config_get including AdeckDaemon settings")
    @MainActor
    func dispatchesUnifiedConfigCapabilities() async throws {
        AdeckDaemonSettings.shared.registerInSettingsRegistry()

        let listResult = await AgentControlServer.dispatch(name: "config_list", params: ["category": "adeck_daemon"])
        let listPayload = try listResult.get()
        let settings = try #require(listPayload["settings"] as? [[String: Any]])
        let keys = Set(settings.compactMap { $0["key"] as? String })
        #expect(keys.contains("adeck_daemon.driver-engine"))
        #expect(keys.contains("adeck_daemon.permission-policy"))
        #expect(keys.contains("adeck_daemon.debug-panel-enabled"))

        let langResult = await AgentControlServer.dispatch(name: "config_get", params: ["key": "general.language"])
        let langPayload = try langResult.get()
        #expect(langPayload["key"] as? String == "general.language")
        #expect(langPayload["effect"] as? String == "restart")
        #expect(langPayload["restart_required"] as? Bool == true)

        let missingKeyResult = await AgentControlServer.dispatch(name: "config_get", params: [:])
        if case .success = missingKeyResult {
            Issue.record("Expected missing key error")
        }
    }

    @Test("dispatch exposes hooks_status diagnostics including new and promoted CLIs")
    @MainActor
    func dispatchesHooksStatusDiagnostics() async throws {
        let result = await AgentControlServer.dispatch(name: "hooks_status", params: [:])
        let payload = try result.get()
        #expect(payload["socket_path"] is String)
        #expect(payload["bridge_path"] is String)
        #expect((payload["summary"] as? String)?.contains("Adeck Hooks:") == true)
        let clis = try #require(payload["clis"] as? [[String: Any]])
        let sources = Set(clis.compactMap { $0["source"] as? String })
        for expected in ["claude", "codex", "gemini", "cursor", "opencode", "windsurf", "amp", "auggie", "goose", "crush", "aider", "copilot", "droid", "kiro", "qwen", "kimi", "pi", "hermes"] {
            #expect(sources.contains(expected), "Missing source \(expected) in hooks_status")
        }

        let filtered = try await AgentControlServer.dispatch(name: "hooks_status", params: ["source": "windsurf"]).get()
        let filteredCLIs = try #require(filtered["clis"] as? [[String: Any]])
        #expect(filteredCLIs.count == 1)
        #expect(filteredCLIs.first?["source"] as? String == "windsurf")
    }

    @Test("resolveBotProfile matches @handle, id, title, prefix, and rejects disabled/unknown bots")
    func resolvesBotProfilesForDaemonTargeting() throws {
        #expect(VaultAgentProfile.builtInDefaults.map(\.id) == ["assistant", "coder"])
        let builtInAssistant = try #require(VaultAgentProfile.builtInDefaults.first(where: { $0.id == "assistant" }))
        #expect(builtInAssistant.delegationRules.count == 1)
        #expect(builtInAssistant.delegationRules.first?.targetBotID == "coder")
        #expect(builtInAssistant.delegationRules.first?.enabled == true)

        let customOps = VaultAgentProfile(id: "ops", name: "ops", title: "Operations & SSH")
        var disabled = VaultAgentProfile(id: "archived", name: "archived", title: "Archived Bot")
        disabled.enabled = false
        let bots = VaultAgentProfile.builtInDefaults + [customOps, disabled]

        let byAtHandle = try AgentControlServer.resolveBotProfile("@coder", in: bots).get()
        #expect(byAtHandle.id == "coder")

        let byTitle = try AgentControlServer.resolveBotProfile("Operations & SSH", in: bots).get()
        #expect(byTitle.id == "ops")

        let byPrefix = try AgentControlServer.resolveBotProfile("assist", in: bots).get()
        #expect(byPrefix.id == "assistant")

        if case .success = AgentControlServer.resolveBotProfile("archived", in: bots) {
            Issue.record("Disabled bots must not be resolved")
        }

        let resolvedDisabled = try AgentControlServer.resolveBotProfile(
            "archived",
            in: bots,
            includeDisabled: true
        ).get()
        #expect(resolvedDisabled.id == "archived")

        switch AgentControlServer.resolveBotProfile("nonexistent", in: bots) {
        case .success:
            Issue.record("Unknown bot should fail")
        case .failure(let error):
            #expect(error.message.contains("@assistant"))
            #expect(error.message.contains("@coder"))
        }
    }

    @Test("bot CRUD helpers validate handles, load prompt files, guard duplicates, and merge partial updates")
    func botCrudHelpersValidateAndMergeCleanly() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ac-bot-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let promptFile = dir.appendingPathComponent("tester.md")
        try "Run tests strictly according to repository rules.".write(
            to: promptFile,
            atomically: true,
            encoding: .utf8
        )

        #expect(try AgentControlServer.normalizeBotHandle("@QA_Tester-1").get() == "qa_tester-1")
        if case .success = AgentControlServer.normalizeBotHandle("bad name!") {
            Issue.record("Handles with spaces or punctuation must fail")
        }

        let created = try AgentControlServer.buildCreatedBotProfile(
            params: [
                "name": "@tester",
                "description": "Runs project tests",
                "system_prompt_file": "tester.md",
                "soul": "Thorough and evidence-driven",
                "default_executor": "claude",
                "default_model": "opus",
                "default_reasoning_effort": "high",
                "default_permission_mode": "fullAccess",
                "default_workspace": "repo",
                "caller_cwd": dir.path,
            ],
            existing: VaultAgentProfile.builtInDefaults
        ).get()

        #expect(created.id == "tester")
        #expect(created.name == "tester")
        #expect(created.title == "Tester")
        #expect(created.systemPrompt == "Run tests strictly according to repository rules.")
        #expect(created.defaultExecutor == "claude")
        #expect(created.defaultModel == "opus")
        #expect(created.defaultReasoningEffort == "high")
        #expect(created.defaultPermissionMode == "fullAccess")
        #expect(created.defaultWorkspace == dir.appendingPathComponent("repo").standardizedFileURL.path)
        #expect(created.enabled == true)

        // Duplicate creation must be rejected cleanly.
        switch AgentControlServer.buildCreatedBotProfile(
            params: ["name": "tester"],
            existing: VaultAgentProfile.builtInDefaults + [created]
        ) {
        case .success:
            Issue.record("Duplicate bot name should fail")
        case .failure(let error):
            #expect(error.message.contains("already exists"))
            #expect(error.message.contains("adeck +ctl bot update"))
        }

        // Specifying both inline prompt and prompt file must fail.
        if case .success = AgentControlServer.buildCreatedBotProfile(
            params: [
                "name": "conflict-bot",
                "system_prompt": "inline",
                "system_prompt_file": promptFile.path,
            ],
            existing: []
        ) {
            Issue.record("Passing both system_prompt and system_prompt_file must fail")
        }

        // Partial update preserves unspecified fields and clears empty optional overrides.
        let updated = try AgentControlServer.buildUpdatedBotProfile(
            existing: created,
            params: [
                "title": "QA Tester",
                "default_model": "",
                "default_workspace": "",
                "enabled": false,
            ]
        ).get()

        #expect(updated.title == "QA Tester")
        #expect(updated.description == "Runs project tests")
        #expect(updated.systemPrompt == "Run tests strictly according to repository rules.")
        #expect(updated.defaultExecutor == "claude")
        #expect(updated.defaultModel == nil)
        #expect(updated.defaultWorkspace == nil)
        #expect(updated.enabled == false)

        // Built-in @assistant cannot be disabled.
        let assistant = try #require(VaultAgentProfile.builtInDefaults.first(where: { $0.id == "assistant" }))
        if case .success = AgentControlServer.buildUpdatedBotProfile(
            existing: assistant,
            params: ["enabled": false]
        ) {
            Issue.record("Disabling built-in @assistant must fail")
        }

        // Empty update payload must fail.
        if case .success = AgentControlServer.buildUpdatedBotProfile(existing: created, params: [:]) {
            Issue.record("Empty update payload should fail")
        }

        let summaryPayload = AgentControlServer.serializeBotProfile(created, includePrompt: false)
        #expect(summaryPayload["mention"] as? String == "@tester")
        #expect(summaryPayload["system_prompt"] == nil)

        let detailPayload = AgentControlServer.serializeBotProfile(created, includePrompt: true)
        #expect(detailPayload["system_prompt"] as? String == "Run tests strictly according to repository rules.")
        #expect(detailPayload["soul"] as? String == "Thorough and evidence-driven")
    }

    @Test
    func enrichDaemonMessageAttachesCallerSessionIDAndStaysIdempotent() {
        let caller = AgentControlServer.CallerSessionContext(
            sessionID: "claude-sess-8842",
            surfaceID: "42",
            source: "claude",
            displayName: "Claude Code",
            title: "Refactor auth refresh",
            workspace: "/Users/dev/adeck"
        )

        let enriched = AgentControlServer.enrichDaemonMessage(
            "Please review the latest diff.",
            with: caller
        )
        #expect(enriched.contains("[Caller Session Context]"))
        #expect(enriched.contains("Agent: Claude Code (claude)"))
        #expect(enriched.contains("Session ID: claude-sess-8842"))
        #expect(enriched.contains("Surface ID: 42"))
        #expect(enriched.contains("Title: Refactor auth refresh"))
        #expect(enriched.contains("Workspace: /Users/dev/adeck"))
        #expect(enriched.contains("adeck +ctl agent read claude-sess-8842"))
        #expect(enriched.hasSuffix("Please review the latest diff."))

        // Idempotent when called again or when the prompt already includes the session ID.
        #expect(AgentControlServer.enrichDaemonMessage(enriched, with: caller) == enriched)
        let alreadyReferenced = "Inspect session claude-sess-8842 please"
        #expect(AgentControlServer.enrichDaemonMessage(alreadyReferenced, with: caller) == alreadyReferenced)

        // Synthetic session IDs fall back to Caller Terminal Context using Surface ID.
        let syntheticCaller = AgentControlServer.CallerSessionContext(
            sessionID: "live-surface:abc",
            surfaceID: "99",
            source: "codex",
            displayName: "Codex",
            title: "adeck",
            workspace: "/Users/dev/adeck"
        )
        let terminalEnriched = AgentControlServer.enrichDaemonMessage("Check logs", with: syntheticCaller)
        #expect(terminalEnriched.contains("[Caller Terminal Context]"))
        #expect(terminalEnriched.contains("Surface ID: 99"))
        #expect(!terminalEnriched.contains("live-surface:abc"))
        #expect(terminalEnriched.contains("adeck +ctl read --surface 99"))
    }

    @Test
    func extractCompactRecentTurnsReturnsBoundedChronologicalTurns() throws {
        let payload: [String: Any] = [
            "turns": [
                ["prompt": "Turn 1 prompt", "responses": ["Turn 1 reply"]],
                ["prompt": "Turn 2 prompt", "responses": ["Part A", "Part B"]],
                ["prompt": "Turn 3 prompt", "responses": ["Turn 3 reply"]],
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        let recent = AgentControlServer.extractCompactRecentTurns(from: data, limit: 2, maxCharsPerSide: 50)
        #expect(recent.count == 2)
        #expect(recent[0]["user"] == "Turn 2 prompt")
        #expect(recent[0]["assistant"] == "Part A\n\nPart B")
        #expect(recent[1]["user"] == "Turn 3 prompt")
        #expect(recent[1]["assistant"] == "Turn 3 reply")
    }

    private func sendUnixLine(to path: String, line: String) throws -> Data {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(fd >= 0)
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (index, byte) in utf8.enumerated() { raw[index] = byte }
            raw[utf8.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(connected == 0)

        let payload = Data((line + "\n").utf8)
        payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = write(fd, base, payload.count)
        }

        var response = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            response.append(buf, count: n)
            if response.contains(0x0A) { break }
        }
        return response
    }
}
