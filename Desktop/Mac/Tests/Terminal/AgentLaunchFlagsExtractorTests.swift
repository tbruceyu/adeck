import Foundation
import Testing
@testable import Adeck

@Suite("AgentLaunchFlagsExtractor")
struct AgentLaunchFlagsExtractorTests {
    @Test("Extracts Claude bypass/model flags and strips one-shot prompts and old resume IDs")
    func extractsClaudeFlagsAndSessionID() throws {
        let process = Ghostty.Surface.ProcessIdentity(
            pid: 4201,
            executablePath: "/opt/homebrew/bin/node",
            arguments: [
                "node",
                "/opt/homebrew/lib/node_modules/@anthropic-ai/claude-code/cli.js",
                "--dangerously-skip-permissions",
                "--model", "claude-opus-4-6",
                "--resume", "11111111-2222-3333-4444-555555555555",
                "-p", "secret prompt that must not repeat",
            ],
            terminalEnvironment: [:]
        )

        let extracted = try #require(AgentLaunchFlagsExtractor.extract(from: [process]))
        #expect(extracted.agentID == "claude")
        #expect(extracted.sessionIDFromArgv == "11111111-2222-3333-4444-555555555555")
        #expect(extracted.safeArguments == ["--dangerously-skip-permissions", "--model", "claude-opus-4-6"])
        #expect(extracted.permissionMode == AgentLivePermissionMode.fullAccess.rawValue)
    }

    @Test("Extracts Codex flags and filters secret-bearing -c config keys")
    func extractsCodexFlagsAndFiltersSecrets() throws {
        let process = Ghostty.Surface.ProcessIdentity(
            pid: 5100,
            executablePath: "/opt/homebrew/bin/codex",
            arguments: [
                "codex",
                "--dangerously-bypass-approvals-and-sandbox",
                "-c", "model_reasoning_effort=high",
                "-c", "api_key=sk-supersecret",
                "-m", "gpt-5",
                "resume", "thread-abc",
            ],
            terminalEnvironment: [:]
        )

        let extracted = try #require(AgentLaunchFlagsExtractor.extract(from: [process]))
        #expect(extracted.agentID == "codex")
        #expect(extracted.sessionIDFromArgv == "thread-abc")
        #expect(extracted.safeArguments == [
            "--dangerously-bypass-approvals-and-sandbox",
            "-c", "model_reasoning_effort=high",
            "-m", "gpt-5",
        ])
    }

    @Test("Preserves cursor-agent executable override and --yolo flag")
    func extractsCursorAgentOverride() throws {
        let process = Ghostty.Surface.ProcessIdentity(
            pid: 6200,
            executablePath: "/Users/test/.local/bin/cursor-agent",
            arguments: ["cursor-agent", "--yolo", "--resume=cur-99"],
            terminalEnvironment: [:]
        )

        let extracted = try #require(AgentLaunchFlagsExtractor.extract(from: [process]))
        #expect(extracted.agentID == "cursor")
        #expect(extracted.executableOverride == "cursor-agent")
        #expect(extracted.sessionIDFromArgv == "cur-99")
        #expect(extracted.safeArguments == ["--yolo"])
    }

    @Test("Merges runtime permission mode only when argv has no explicit permission flag")
    func mergesRuntimePermissionMode() {
        let merged = AgentLaunchFlagsExtractor.mergingPermissionMode(
            "acceptEdits",
            forAgentID: "claude",
            into: ["--model", "sonnet"]
        )
        #expect(merged == ["--model", "sonnet", "--permission-mode", "acceptEdits"])

        let unchanged = AgentLaunchFlagsExtractor.mergingPermissionMode(
            "plan",
            forAgentID: "claude",
            into: ["--dangerously-skip-permissions"]
        )
        #expect(unchanged == ["--dangerously-skip-permissions"])
    }

    @Test("Extracts agy flags, conversation ID, and permission mode")
    func extractsAgyFlags() throws {
        let process = Ghostty.Surface.ProcessIdentity(
            pid: 7100,
            executablePath: "/Users/test/.local/bin/agy",
            arguments: ["agy", "--model", "gemini-4-neon-high", "--effort", "high", "--mode", "plan", "--conversation", "conv-42"],
            terminalEnvironment: [:]
        )

        let extracted = try #require(AgentLaunchFlagsExtractor.extract(from: [process]))
        #expect(extracted.agentID == "agy")
        #expect(extracted.sessionIDFromArgv == "conv-42")
        #expect(extracted.safeArguments == ["--model", "gemini-4-neon-high", "--effort", "high", "--mode", "plan"])
        #expect(extracted.permissionMode == AgentLivePermissionMode.plan.rawValue)
    }

    @Test("Extracts safe flags from shell history commands as fallback")
    func extractsFlagsFromShellHistoryCommand() throws {
        let agy = try #require(AgentLaunchFlagsExtractor.extract(
            fromShellCommand: "agy --dangerously-skip-permissions"
        ))
        #expect(agy.agentID == "agy")
        #expect(agy.safeArguments == ["--dangerously-skip-permissions"])
        #expect(agy.permissionMode == AgentLivePermissionMode.fullAccess.rawValue)

        let claude = try #require(AgentLaunchFlagsExtractor.extract(
            fromShellCommand: "cd /tmp && ANTHROPIC_API_KEY=sk-secret env FOO=1 claude --permission-mode plan --model opus"
        ))
        #expect(claude.agentID == "claude")
        #expect(claude.safeArguments == ["--permission-mode", "plan", "--model", "opus"])
        #expect(claude.permissionMode == AgentLivePermissionMode.plan.rawValue)

        let codex = try #require(AgentLaunchFlagsExtractor.extract(
            fromShellCommand: "codex --dangerously-bypass-approvals-and-sandbox -c api_key=sk-secret -c model_reasoning_effort=high"
        ))
        #expect(codex.agentID == "codex")
        #expect(codex.safeArguments == [
            "--dangerously-bypass-approvals-and-sandbox",
            "-c", "model_reasoning_effort=high",
        ])
    }

    @Test("Does not duplicate Agy --mode flag and maps Codex acceptEdits to --full-auto")
    func preventsDuplicateAgyModeAndMapsCodexAcceptEdits() {
        let agyMerged = AgentLaunchFlagsExtractor.mergingPermissionMode(
            "plan",
            forAgentID: "agy",
            into: ["--mode", "plan"]
        )
        #expect(agyMerged == ["--mode", "plan"])

        let codexMerged = AgentLaunchFlagsExtractor.mergingPermissionMode(
            "acceptEdits",
            forAgentID: "codex",
            into: ["--model", "gpt-5"]
        )
        #expect(codexMerged == ["--model", "gpt-5", "--full-auto"])
    }

    @Test("Live runtime override replaces stale startup permission flags while preserving Agy bypass")
    func liveRuntimeOverrideReplacesStaleFlagsAndPreservesAgyBypass() {
        // Claude started in plan mode, switched mid-session to acceptEdits.
        let claudeUpdated = AgentLaunchFlagsExtractor.mergingPermissionMode(
            "acceptEdits",
            forAgentID: "claude",
            into: ["--permission-mode", "plan", "--model", "opus"],
            overrideExisting: true
        )
        #expect(claudeUpdated == ["--model", "opus", "--permission-mode", "acceptEdits"])

        // Codex already launched with --yolo stays unchanged when runtime mode is also fullAccess.
        let codexSame = AgentLaunchFlagsExtractor.mergingPermissionMode(
            "fullAccess",
            forAgentID: "codex",
            into: ["--yolo", "-m", "gpt-5"],
            overrideExisting: true
        )
        #expect(codexSame == ["--yolo", "-m", "gpt-5"])

        // Agy started with --dangerously-skip-permissions keeps it when footer shows default auto mode.
        let agyKeepBypass = AgentLaunchFlagsExtractor.mergingPermissionMode(
            "defaultMode",
            forAgentID: "agy",
            into: ["--dangerously-skip-permissions"],
            overrideExisting: true
        )
        #expect(agyKeepBypass == ["--dangerously-skip-permissions"])

        // Agy started with --dangerously-skip-permissions and switched to plan preserves both.
        let agyBypassAndPlan = AgentLaunchFlagsExtractor.mergingPermissionMode(
            "plan",
            forAgentID: "agy",
            into: ["--dangerously-skip-permissions"],
            overrideExisting: true
        )
        #expect(agyBypassAndPlan == ["--dangerously-skip-permissions", "--mode", "plan"])

        // Agy started with --mode plan and switched back to default auto mode strips stale --mode plan.
        let agyPlanToAuto = AgentLaunchFlagsExtractor.mergingPermissionMode(
            "defaultMode",
            forAgentID: "agy",
            into: ["--mode", "plan", "--effort", "high"],
            overrideExisting: true
        )
        #expect(agyPlanToAuto == ["--effort", "high"])
    }

    @Test("Resolves live permission mode prioritizing hook and explicit viewport over startup argv")
    func resolveLivePermissionModePrecedence() {
        let hookWins = AgentLaunchFlagsExtractor.resolveLivePermissionMode(
            hookPermissionMode: "acceptEdits",
            hookIsYoloMode: nil,
            liveViewport: "❯ \n⏸ plan mode on (shift+tab to cycle)",
            argvPermissionMode: "plan"
        )
        #expect(hookWins.permissionMode == AgentLivePermissionMode.acceptEdits.rawValue)
        #expect(hookWins.isLiveOverride == true)

        let explicitViewportWins = AgentLaunchFlagsExtractor.resolveLivePermissionMode(
            hookPermissionMode: nil,
            hookIsYoloMode: nil,
            liveViewport: "? for shortcuts   plan · Gemini 4 Neon · high",
            argvPermissionMode: "fullAccess"
        )
        #expect(explicitViewportWins.permissionMode == AgentLivePermissionMode.plan.rawValue)
        #expect(explicitViewportWins.isLiveOverride == true)

        // Weak `? for shortcuts` fallback does not override an explicit startup argv flag.
        let weakViewportDoesNotOverrideArgv = AgentLaunchFlagsExtractor.resolveLivePermissionMode(
            hookPermissionMode: nil,
            hookIsYoloMode: nil,
            liveViewport: "❯ \n? for shortcuts",
            argvPermissionMode: "fullAccess"
        )
        #expect(weakViewportDoesNotOverrideArgv.permissionMode == AgentLivePermissionMode.fullAccess.rawValue)
        #expect(weakViewportDoesNotOverrideArgv.isLiveOverride == false)
    }

    @Test("Deduplicates repeated single-value flags while keeping distinct repeatable flags")
    func deduplicatesPollutedLegacyValueFlags() throws {
        // Simulates legacy polluted session-state.json with hundreds of `--mode accept-edits` pairs.
        var polluted: [String] = []
        for _ in 0..<50 {
            polluted.append(contentsOf: ["--mode", "accept-edits"])
        }
        let cleaned = AgentLaunchFlagsExtractor.deduplicateArguments(polluted)
        #expect(cleaned == ["--mode", "accept-edits"])

        // Merging permission mode over polluted args also normalizes without re-appending.
        let merged = AgentLaunchFlagsExtractor.mergingPermissionMode(
            "acceptEdits",
            forAgentID: "agy",
            into: polluted,
            overrideExisting: false
        )
        #expect(merged == ["--mode", "accept-edits"])

        // Single-value flags keep the latest value; repeatable flags keep distinct pairs.
        let mixed = AgentLaunchFlagsExtractor.deduplicateArguments([
            "--model", "sonnet",
            "--add-dir", "/a",
            "--mode", "plan",
            "--add-dir", "/b",
            "--add-dir", "/a",
            "--model", "opus",
            "--mode", "accept-edits",
            "--dangerously-skip-permissions",
            "--dangerously-skip-permissions",
        ])
        #expect(mixed == [
            "--add-dir", "/a",
            "--add-dir", "/b",
            "--model", "opus",
            "--mode", "accept-edits",
            "--dangerously-skip-permissions",
        ])

        let built = try #require(AgentResumeCommand.buildCommand(
            agentID: "agy",
            sessionID: "bf592639-54a0-4071-9f3f-02b9f5bc6499",
            extraArguments: polluted
        ))
        #expect(built == "agy --resume bf592639-54a0-4071-9f3f-02b9f5bc6499 --mode accept-edits")
    }

    @Test("Sync loopback transport caps main-thread timeout and retries in production")
    func mainThreadSyncTransportPolicyPreventsUIHangs() {
        let mainProd = AdeckDaemonLoopbackTransport.effectiveSyncTransportPolicy(
            requestedTimeout: 12,
            isMainThread: true,
            isRunningTests: false
        )
        #expect(mainProd.timeout == AdeckDaemonLoopbackTransport.mainThreadSyncTimeoutCap)
        #expect(mainProd.maxAttempts == 1)
        #expect(mainProd.semaphoreGrace <= 0.1)

        let bgProd = AdeckDaemonLoopbackTransport.effectiveSyncTransportPolicy(
            requestedTimeout: 12,
            isMainThread: false,
            isRunningTests: false
        )
        #expect(bgProd.timeout == 12)
        #expect(bgProd.maxAttempts == 2)
        #expect(bgProd.semaphoreGrace == 1.0)

        let mainTest = AdeckDaemonLoopbackTransport.effectiveSyncTransportPolicy(
            requestedTimeout: 12,
            isMainThread: true,
            isRunningTests: true
        )
        #expect(mainTest.timeout == 12)
        #expect(mainTest.maxAttempts == 2)
    }

    @Test("Launch-flags and model-metadata caches handle positive, negative, and PID-rotation cases")
    func launchFlagsAndModelMetadataCachesWorkSafely() {
        let flagsCache = AdeckDaemonLaunchFlagsCache.shared
        flagsCache.clearForTesting()
        defer { flagsCache.clearForTesting() }

        // Negative cache hit (e.g. non-agent shell `/bin/zsh`) avoids repeat loopback RPCs.
        flagsCache.storeProcess(nil, executablePath: "/bin/zsh", arguments: ["-l"], daemonPID: 1001)
        let negHit = flagsCache.lookupProcess(executablePath: "/bin/zsh", arguments: ["-l"], daemonPID: 1001)
        #expect(negHit != nil)
        #expect(negHit! == nil)

        // Daemon PID rotation invalidates cached entries automatically.
        let afterRestart = flagsCache.lookupProcess(executablePath: "/bin/zsh", arguments: ["-l"], daemonPID: 2002)
        #expect(afterRestart == nil)

        // Trivial no-ops short-circuit cleanly.
        #expect(AdeckDaemonAgentClient.deduplicateArgumentsSync([]) == [])
        #expect(AdeckDaemonAgentClient.deduplicateArgumentsSync(["--yolo"]) == ["--yolo"])
        #expect(AdeckDaemonAgentClient.extractLaunchFlagsSync(fromShellCommand: "   ") == nil)

        let metaCache = AdeckDaemonModelMetadataCache.shared
        metaCache.clearForTesting()
        defer { metaCache.clearForTesting() }

        metaCache.setClaudeDisplayName("Claude Sonnet 4", for: "claude-sonnet-4-20250514")
        #expect(metaCache.claudeDisplayName(for: "claude-sonnet-4-20250514") == "Claude Sonnet 4")
    }
}
