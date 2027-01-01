import Testing
@testable import Adeck

@Suite
struct AgentCapabilityConfigTests {
    @Test
    func resumeCommandUsesConfiguredSessionTemplate() {
        #expect(
            AgentResumeCommand.command(agentID: "claude", sessionID: "session-123")
                == "claude --resume session-123"
        )
        #expect(
            AgentResumeCommand.command(agentID: "cursor", sessionID: "20e0d73b-a7bd-4d96-83e2-daa0985a547b")
                == "agent --resume=20e0d73b-a7bd-4d96-83e2-daa0985a547b"
        )
        #expect(
            AgentResumeCommand.command(agentID: "traecli", sessionID: "session-123")
                == "traex resume session-123"
        )
        #expect(
            AgentResumeCommand.command(agentID: "opencode", sessionID: "session-123")
                == "opencode --session session-123"
        )
        #expect(
            AgentResumeCommand.command(agentID: "gemini", sessionID: "session-123")
                == "gemini --resume session-123"
        )
        #expect(
            AgentResumeCommand.command(agentID: "cursor-cli", sessionID: "session-123")
                == "agent --resume=session-123"
        )
        #expect(AgentResumeCommand.command(agentID: "xcode", sessionID: "session-123") == nil)
    }

    @Test
    func buildCommandPreservesFlagsAndPlacesSubcommandArgumentsCorrectly() {
        #expect(
            AgentResumeCommand.buildCommand(
                agentID: "claude",
                sessionID: "abc-123",
                extraArguments: ["--dangerously-skip-permissions", "--model", "opus"]
            ) == "claude --resume abc-123 --dangerously-skip-permissions --model opus"
        )
        #expect(
            AgentResumeCommand.buildCommand(
                agentID: "codex",
                sessionID: "thread-9",
                extraArguments: ["--dangerously-bypass-approvals-and-sandbox", "--model", "gpt-5"]
            ) == "codex --dangerously-bypass-approvals-and-sandbox --model gpt-5 resume thread-9"
        )
        #expect(
            AgentResumeCommand.buildCommand(
                agentID: "cursor-cli",
                sessionID: "conv-1",
                extraArguments: ["--yolo"],
                executableOverride: "cursor-agent"
            ) == "cursor-agent --resume=conv-1 --yolo"
        )
        #expect(
            AgentResumeCommand.buildCommand(
                agentID: "claude",
                sessionID: "bad\nid"
            ) == nil
        )
    }

    @Test
    func forkCommandUsesConfiguredSessionTemplate() {
        #expect(
            AgentResumeCommand.forkCommand(agentID: "claude", sessionID: "session-123")
                == "claude --resume session-123 --fork-session"
        )
        #expect(
            AgentResumeCommand.forkCommand(agentID: "codex", sessionID: "session-123")
                == "codex fork session-123"
        )
        #expect(
            AgentResumeCommand.forkCommand(agentID: "traecli", sessionID: "session-123")
                == "traex fork session-123"
        )
        #expect(AgentResumeCommand.forkCommand(agentID: "cursor", sessionID: "session-123") == nil)
        #expect(AgentResumeCommand.forkCommand(agentID: "opencode", sessionID: "session-123") == nil)
        #expect(AgentResumeCommand.forkCommand(agentID: "agy", sessionID: "session-123") == nil)
        #expect(AgentResumeCommand.forkCommand(agentID: "gemini", sessionID: "session-123") == nil)
    }

    @Test
    func buildForkCommandPreservesFlagsAndPlacesSubcommandArgumentsCorrectly() {
        #expect(
            AgentResumeCommand.buildForkCommand(
                agentID: "claude",
                sessionID: "abc-123",
                extraArguments: ["--dangerously-skip-permissions", "--model", "opus"]
            ) == "claude --resume abc-123 --fork-session --dangerously-skip-permissions --model opus"
        )
        #expect(
            AgentResumeCommand.buildForkCommand(
                agentID: "codex",
                sessionID: "thread-9",
                extraArguments: ["--dangerously-bypass-approvals-and-sandbox", "--model", "gpt-5"]
            ) == "codex --dangerously-bypass-approvals-and-sandbox --model gpt-5 fork thread-9"
        )
        #expect(
            AgentResumeCommand.buildForkCommand(
                agentID: "traecli",
                sessionID: "trae-7",
                extraArguments: ["--yolo", "--model", "doubao"],
                executableOverride: "traecli"
            ) == "traecli --yolo --model doubao fork trae-7"
        )
        #expect(
            AgentResumeCommand.buildForkCommand(
                agentID: "cursor",
                sessionID: "conv-1",
                extraArguments: ["--yolo"]
            ) == nil
        )
        #expect(
            AgentResumeCommand.buildForkCommand(
                agentID: "claude",
                sessionID: "bad\nid"
            ) == nil
        )
    }

    @Test
    func buildCommandAndForkCommandApplyPersistedLaunchProfile() {
        let profile = AgentSessionLaunchProfile(
            permissionMode: "bypassPermissions",
            launchArguments: ["--dangerously-skip-permissions", "--model", "opus"],
            executableOverride: "claude"
        )
        #expect(
            AgentResumeCommand.buildCommand(
                agentID: "claude",
                sessionID: "sess-1",
                profile: profile
            ) == "claude --resume sess-1 --dangerously-skip-permissions --model opus"
        )
        #expect(
            AgentResumeCommand.buildForkCommand(
                agentID: "claude",
                sessionID: "sess-1",
                profile: profile
            ) == "claude --resume sess-1 --fork-session --dangerously-skip-permissions --model opus"
        )
    }

    @Test
    func commandDetectionRecognizesAgentExecutablesAndWrappers() {
        #expect(AgentResumeCommand.agentID(forShellCommand: "claude") == "claude")
        #expect(AgentResumeCommand.agentID(forShellCommand: "/opt/homebrew/bin/codex --model gpt-5") == "codex")
        #expect(
            AgentResumeCommand.agentID(
                forShellCommand: "FOO=1 env BAR=2 sudo -u root npx --yes @anthropic-ai/claude-code"
            ) == "claude"
        )
        #expect(AgentResumeCommand.agentID(forShellCommand: "cursor-agent --print") == "cursor")
        #expect(AgentResumeCommand.agentID(forShellCommand: "agent --model sonnet-4-thinking") == "cursor")
        #expect(AgentResumeCommand.agentID(forShellCommand: "traex") == "traecli")
    }

    @Test
    func commandDetectionIgnoresAgentNamesUsedAsArguments() {
        #expect(AgentResumeCommand.agentID(forShellCommand: "echo claude") == nil)
        #expect(AgentResumeCommand.agentID(forShellCommand: "rg codex README.md") == nil)
        #expect(AgentResumeCommand.agentID(forShellCommand: "ssh-agent") == nil)
    }

    @Test
    func sessionDetectionRecognizesResumeAndContinueForms() {
        #expect(AgentResumeCommand.commandSpecifiesSession("claude --resume abc123"))
        #expect(AgentResumeCommand.commandSpecifiesSession("codex resume abc123"))
        #expect(AgentResumeCommand.commandSpecifiesSession("claude --continue"))
        #expect(AgentResumeCommand.commandSpecifiesSession("agent --resume=20e0d73b-a7bd-4d96-83e2-daa0985a547b"))
        #expect(AgentResumeCommand.commandSpecifiesSession("cursor-agent resume xyz"))
        #expect(AgentResumeCommand.commandSpecifiesSession("claude -r"))
        #expect(AgentResumeCommand.commandSpecifiesSession("codex fork abc123"))
        #expect(AgentResumeCommand.commandSpecifiesSession("claude --resume abc --fork-session"))
    }

    @Test
    func sessionDetectionAllowsFreshRuns() {
        #expect(!AgentResumeCommand.commandSpecifiesSession("claude"))
        #expect(!AgentResumeCommand.commandSpecifiesSession("agent"))
        #expect(!AgentResumeCommand.commandSpecifiesSession("codex --model gpt-5"))
        // -c is Codex config override, not "continue" — must not suppress.
        #expect(!AgentResumeCommand.commandSpecifiesSession("codex -c key=value"))
    }

    @Test
    func agyResumeCommandAndCanonicalAlias() {
        #expect(AgentResumeCommand.canonicalAgentID("google-antigravity") == "agy")
        #expect(AgentResumeCommand.canonicalAgentID("antigravity-cli") == "agy")
        #expect(AgentResumeCommand.command(agentID: "agy", sessionID: "conv-123") == "agy --resume conv-123")
        #expect(AgentResumeCommand.command(agentID: "google-antigravity", sessionID: "conv-123") == "agy --resume conv-123")
        #expect(AgentResumeCommand.agentID(forShellCommand: "agy --model gemini-4-neon-high") == "agy")
        #expect(AgentResumeCommand.commandSpecifiesSession("agy --conversation conv-123"))
    }

    @Test
    func resumeAndForkCommandsRejectSyntheticSessionIDs() {
        let syntheticIDs = [
            "osc7501:0AA440BB-6C48-4C8E-83C4-0033446D10BE",
            "live-surface:0AA440BB-6C48-4C8E-83C4-0033446D10BE",
            "live:0AA440BB-6C48-4C8E-83C4-0033446D10BE",
            "codexapp:thread-123",
            "   ",
        ]
        for synthetic in syntheticIDs {
            #expect(AgentResumeCommand.command(agentID: "agy", sessionID: synthetic) == nil)
            #expect(AgentResumeCommand.buildCommand(agentID: "agy", sessionID: synthetic) == nil)
            #expect(AgentResumeCommand.command(agentID: "claude", sessionID: synthetic) == nil)
            #expect(AgentResumeCommand.forkCommand(agentID: "claude", sessionID: synthetic) == nil)
            #expect(AgentResumeCommand.buildForkCommand(agentID: "claude", sessionID: synthetic) == nil)
        }
    }

    @Test
    func cliContractsDescribePromptModeAndRequiredFlagsForCoreAgents() {
        let agy = AgentCapabilityStore.agent(id: "agy")?.cliContract
        #expect(agy?.promptMode == "flag_equals")
        #expect(agy?.promptFlag == "-p")
        #expect(agy?.resumeFlag == "--resume")
        #expect(agy?.coordinatorOutputFormat == "antigravity_json")

        let cursor = AgentCapabilityStore.agent(id: "cursor")?.cliContract
        #expect(cursor?.promptMode == "positional")
        #expect(cursor?.promptSeparator == true)
        #expect(cursor?.requiredHeadlessFlags?.contains("--trust") == true)

        for id in ["codex", "traecli"] {
            let contract = AgentCapabilityStore.agent(id: id)?.cliContract
            #expect(contract?.resumeStyle == "subcommand_after_first")
            #expect(contract?.requiredHeadlessFlags?.contains("--skip-git-repo-check") == true)
        }

        let gemini = AgentCapabilityStore.agent(id: "gemini")?.cliContract
        #expect(gemini?.promptMode == "flag")
        #expect(gemini?.promptFlag == "-p")

        let opencode = AgentCapabilityStore.agent(id: "opencode")?.cliContract
        #expect(opencode?.resumeFlag == "--session")
        #expect(opencode?.coordinatorOutputFormat == "opencode_jsonl")
    }

    @Test
    func adeckDaemonTCPManifestCapabilitiesStreamDecoderAndMinimalPayloadWork() async throws {
        let manifest = try await AdeckDaemonAgentClient.shared.fetchDesktopManifest()
        #expect(!manifest.desktopManifestJSON.isEmpty)
        #expect(manifest.aliases["google-antigravity"] == "agy")
        #expect(manifest.aliases["cursor-agent"] == "cursor")

        let cursor = try #require(AgentCapabilityStore.agent(id: "cursor"))
        #expect(cursor.cliContract?.coordinatorOutputFormat == "cursor_stream_json")
        #expect(cursor.driverCapabilities?.toolActivities == true)
        #expect(cursor.driverCapabilities?.thinking == true)
        #expect(cursor.driverCapabilities?.usage == true)

        let agy = try #require(AgentCapabilityStore.agent(id: "agy"))
        #expect(agy.driverCapabilities?.usage == true)
        #expect(agy.driverCapabilities?.thinking == true)

        let gemini = try #require(AgentCapabilityStore.agent(id: "gemini"))
        #expect(gemini.cliContract?.coordinatorOutputFormat == "gemini_stream_json")
        #expect(gemini.driverCapabilities?.thinking == true)

        let decoder = AdeckDaemonStreamDecoderClient(agentID: "cursor")
        decoder.pushLine(#"{"type":"system","subtype":"init","session_id":"swift-cur-1","model":"Gemini Neon 300K High"}"#)
        decoder.pushLine(#"{"type":"thinking","subtype":"delta","text":"Checking AdeckDaemon TCP bridge"}"#)
        decoder.pushLine(#"{"type":"thinking","subtype":"completed"}"#)
        decoder.pushLine(#"{"type":"tool_call","subtype":"started","call_id":"call_1","tool_call":{"shellToolCall":{"args":{"command":"echo ok"}}}}"#)
        decoder.pushLine(#"{"type":"tool_call","subtype":"completed","call_id":"call_1","tool_call":{"shellToolCall":{"args":{"command":"echo ok"},"result":{"success":{"exitCode":0,"interleavedOutput":"ok\n"}}}}}"#)
        decoder.pushLine(#"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Bridge works."}]}}"#)
        decoder.pushLine(#"{"type":"result","session_id":"swift-cur-1","result":"Bridge works.","usage":{"inputTokens":1200,"outputTokens":40,"cacheReadTokens":3000,"cacheWriteTokens":0,"reasoningTokens":12}}"#)

        let finished = try #require(decoder.finish())
        #expect(finished.reply == "Bridge works.")
        #expect(finished.cliSessionId == "swift-cur-1")
        #expect(finished.activities.contains { $0.name == "__thinking__" && $0.input.contains("Checking AdeckDaemon TCP bridge") })
        #expect(finished.activities.contains { $0.name == "Bash" && $0.output == "ok" && $0.status == "completed" })
        #expect(finished.usage?.inputTokens == 4200)
        #expect(finished.usage?.cachedInputTokens == 3000)
        #expect(finished.usage?.outputTokens == 40)
        #expect(finished.unknownEventTypes.isEmpty)

        // Verify minimal-payload async session query + batch query over loopback TCP/IP.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("sa-tcp-contract-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let sample = """
        {"type":"user","uuid":"u1","timestamp":"2026-04-01T10:00:00Z","message":{"role":"user","content":"Check TCP minimal payload"}}
        {"type":"assistant","timestamp":"2026-04-01T10:00:01Z","message":{"id":"m1","model":"claude-sonnet-5","usage":{"input_tokens":50,"output_tokens":15},"content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"/tmp/x.swift"}}]}}
        """
        try sample.write(to: tmp, atomically: true, encoding: .utf8)

        let minimal = try await AdeckDaemonAgentClient.shared.querySession(
            agentID: "claude",
            path: tmp.path,
            fields: [.title, .usage]
        )
        #expect(minimal.title == "Check TCP minimal payload")
        #expect(minimal.usage?.inputTokens == 50)
        #expect(minimal.tools == nil)
        #expect(minimal.diffs == nil)

        let batch = try await AdeckDaemonAgentClient.shared.batchQuerySessions(
            items: [.init(key: "k1", agentID: "claude", path: tmp.path)],
            fields: [.title]
        )
        #expect(batch.count == 1)
        #expect(batch.first?.title == "Check TCP minimal payload")
    }

    @Test
    func adeckDaemonIncrementalDeltaLazyOutputBatchCwdAndSSEStreamWork() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sa-p012-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let transcript = dir.appendingPathComponent("session.jsonl")
        let initial = """
        {"type":"user","uuid":"u1","timestamp":"2026-04-01T10:00:00Z","message":{"role":"user","content":"Inspect files"}}
        {"type":"assistant","uuid":"a1","timestamp":"2026-04-01T10:00:01Z","message":{"id":"m1","model":"claude-sonnet-5","usage":{"input_tokens":80,"output_tokens":20},"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]}}
        {"type":"user","uuid":"u2","timestamp":"2026-04-01T10:00:02Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"README.md\\nPackage.swift"}]}}

        """
        try initial.write(to: transcript, atomically: true, encoding: .utf8)

        // 1. P0: Minimal collapsed fetch omits output while preserving hasOutput=true,
        // and fetchToolOutput lazily retrieves the single tool's output in O(1).
        let collapsed = try await AdeckDaemonAgentClient.shared.querySession(
            agentID: "claude",
            path: transcript.path,
            fields: [.tools, .usage],
            includeToolOutput: false
        )
        let firstTool = try #require(collapsed.tools?.first)
        #expect(firstTool.id == "t1")
        #expect(firstTool.output == nil)
        #expect(firstTool.hasOutput == true)
        #expect(collapsed.revision > 0)

        let lazyOut = try await AdeckDaemonAgentClient.shared.fetchToolOutput(
            agentID: "claude",
            path: transcript.path,
            toolID: "t1"
        )
        #expect(lazyOut.output == "README.md\nPackage.swift")
        #expect(lazyOut.status == "completed")

        // 2. P1: Append a new tool line and verify incremental afterRevision delta.
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        let appendedLine = #"{"type":"assistant","uuid":"a2","timestamp":"2026-04-01T10:00:03Z","message":{"role":"assistant","content":[{"type":"tool_use","id":"t2","name":"Read","input":{"file_path":"README.md"}}]}}"# + "\n"
        try handle.write(contentsOf: Data(appendedLine.utf8))
        try handle.close()

        let delta = try await AdeckDaemonAgentClient.shared.querySession(
            agentID: "claude",
            path: transcript.path,
            fields: [.tools],
            afterRevision: collapsed.revision,
            includeToolOutput: false
        )
        #expect(delta.isDelta == true)
        #expect(delta.toolsTotal == 2)
        #expect(delta.tools?.count == 1)
        #expect(delta.tools?.first?.id == "t2")

        // 3. Batch CWD scan resolves multiple rollouts in one call.
        let r1 = dir.appendingPathComponent("rollout-1.jsonl")
        let r2 = dir.appendingPathComponent("rollout-2.jsonl")
        try #"{"type":"session_meta","payload":{"cwd":"/tmp/batch-one"}}"#
            .appending("\n")
            .write(to: r1, atomically: true, encoding: .utf8)
        try #"{"type":"session_meta","payload":{"cwd":"/tmp/batch-two"}}"#
            .appending("\n")
            .write(to: r2, atomically: true, encoding: .utf8)
        let cwds = try await AdeckDaemonAgentClient.shared.scanCwdBatch(paths: [r1.path, r2.path])
        #expect(cwds[r1.path] == "/tmp/batch-one")
        #expect(cwds[r2.path] == "/tmp/batch-two")

        // 4. P2: Live SSE stream pushes initial snapshot, then incremental delta on disk append.
        let stream = AdeckDaemonAgentClient.shared.streamSessionUpdates(
            agentID: "claude",
            path: transcript.path,
            includeToolOutput: false
        )
        var receivedSnapshot = false
        var receivedDelta = false
        var iterator = stream.makeAsyncIterator()
        if let firstEvent = try await iterator.next() {
            receivedSnapshot = !firstEvent.isDelta && firstEvent.toolsTotal == 2
            let appendHandle = try FileHandle(forWritingTo: transcript)
            try appendHandle.seekToEnd()
            let resultLine = ##"{"type":"user","uuid":"u3","timestamp":"2026-04-01T10:00:04Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t2","content":"# Adeck"}]}}"## + "\n"
            try appendHandle.write(contentsOf: Data(resultLine.utf8))
            try appendHandle.close()
        }
        if let secondEvent = try await iterator.next() {
            receivedDelta = secondEvent.isDelta
                && secondEvent.tools.contains(where: { $0.id == "t2" && $0.status == "completed" && $0.hasOutput })
        }
        #expect(receivedSnapshot)
        #expect(receivedDelta)
    }
}
