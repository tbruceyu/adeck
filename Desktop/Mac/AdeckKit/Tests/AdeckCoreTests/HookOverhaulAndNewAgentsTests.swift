import XCTest
@testable import AdeckCore
@testable import AdeckHUD

final class HookOverhaulAndNewAgentsTests: XCTestCase {
    private func makeEvent(
        name: String,
        source: String = "claude",
        sessionId: String = "sess-1",
        extra: [String: Any] = [:]
    ) throws -> HookEvent {
        var payload: [String: Any] = [
            "hook_event_name": name,
            "session_id": sessionId,
            "_source": source,
            "cwd": "/tmp/demo",
        ]
        for (k, v) in extra {
            payload[k] = v
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try XCTUnwrap(HookEvent(from: data))
    }

    // MARK: - P0: Gemini CLI BeforeTool / ToolPermission / PreCompress

    @MainActor
    func testGeminiBeforeToolNormalizesToNonBlockingPreToolUse() throws {
        XCTAssertEqual(EventNormalizer.normalize("BeforeTool"), "PreToolUse")
        XCTAssertEqual(EventNormalizer.normalize("PreCompress"), "PreCompact")
        XCTAssertNil(AntigravityHookContract.hookStdout(source: "gemini", eventName: "BeforeTool"))

        let event = try makeEvent(
            name: "BeforeTool",
            source: "gemini",
            extra: ["tool_name": "run_shell_command", "tool_input": ["command": "ls"]]
        )
        XCTAssertEqual(HookServer.routeKind(for: event), .event)

        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(sessions: &sessions, event: event, maxHistory: 20)
        XCTAssertEqual(sessions["sess-1"]?.status, .running)
        XCTAssertEqual(sessions["sess-1"]?.currentTool, "run_shell_command")
    }

    func testGeminiNotificationToolPermissionTransitionsToWaitingApproval() throws {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(name: "BeforeAgent", source: "gemini", extra: ["prompt": "build"]),
            maxHistory: 20
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(
                name: "Notification",
                source: "gemini",
                extra: [
                    "notification_type": "ToolPermission",
                    "message": "Allow run_shell_command?",
                ]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .waitingApproval)
        XCTAssertEqual(sessions["sess-1"]?.toolDescription, "Allow run_shell_command?")
    }

    // MARK: - P0: Claude Code Notification Types, Elicitation & Version Detection

    func testClaudeNotificationPermissionPromptAndElicitationDialog() throws {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(name: "UserPromptSubmit", extra: ["prompt": "deploy"]),
            maxHistory: 20
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(
                name: "Notification",
                extra: [
                    "notification_type": "permission_prompt",
                    "message": "Claude needs permission to run Bash",
                ]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .waitingApproval)

        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(
                name: "Notification",
                extra: [
                    "notification_type": "elicitation_dialog",
                    "message": "Select target environment",
                ]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .waitingQuestion)

        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(name: "ElicitationResult"),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .processing)
    }

    func testDetectClaudeVersionFindsBinaryInCustomSearchDirectories() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-claude-ver-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let fakeClaude = tmpDir.appendingPathComponent("claude")
        let script = "#!/bin/sh\necho '2.1.95 (Claude Code)'\n"
        try Data(script.utf8).write(to: fakeClaude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeClaude.path)

        let detected = ConfigInstaller.detectClaudeVersion(searchDirectories: [tmpDir.path])
        XCTAssertEqual(detected, "2.1.95")
    }

    // MARK: - P0: Cursor Error / Aborted Stop & afterAgentThought Separation

    func testCursorErrorAndAbortedStopsAndThoughtIsolation() throws {
        XCTAssertEqual(EventNormalizer.normalize("afterAgentThought"), "AgentThought")

        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(name: "beforeSubmitPrompt", source: "cursor-cli", extra: ["prompt": "fix bug"]),
            maxHistory: 20
        )
        let thoughtEffects = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(
                name: "afterAgentThought",
                source: "cursor-cli",
                extra: ["text": "Internal chain of thought"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .processing)
        XCTAssertNil(sessions["sess-1"]?.toolDescription)
        XCTAssertFalse(thoughtEffects.contains { if case .playSound = $0 { return true }; return false })

        // status == "error" → .errored + error sound
        let errEffects = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(
                name: "stop",
                source: "cursor-cli",
                extra: ["status": "error", "error": "provider timeout"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .errored)
        XCTAssertEqual(sessions["sess-1"]?.lastErrorMessage, "provider timeout")
        XCTAssertTrue(errEffects.contains(.playSound("StopFailure")))
        XCTAssertFalse(errEffects.contains(.playSound("Stop")))

        // New turn clears lastErrorMessage, then status == "aborted" → .idle (interrupted, silent)
        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(name: "beforeSubmitPrompt", source: "cursor-cli", extra: ["prompt": "retry"]),
            maxHistory: 20
        )
        XCTAssertNil(sessions["sess-1"]?.lastErrorMessage)
        let abortEffects = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(name: "stop", source: "cursor-cli", extra: ["status": "aborted"]),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .idle)
        XCTAssertTrue(sessions["sess-1"]?.interrupted == true)
        XCTAssertFalse(abortEffects.contains { if case .playSound = $0 { return true }; return false })
    }

    // MARK: - P0/P1: OpenCode v7 & SessionBusy / StopFailure

    func testOpenCodeSessionBusyAndStopFailureAndPluginV7() throws {
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(
                name: "SessionBusy",
                source: "opencode",
                extra: ["retry_message": "Retrying (attempt 2)…"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .processing)
        XCTAssertEqual(sessions["sess-1"]?.toolDescription, "Retrying (attempt 2)…")

        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(
                name: "StopFailure",
                source: "opencode",
                extra: ["error": "HTTP 429 rate limited", "is_error": true]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["sess-1"]?.status, .errored)
        XCTAssertEqual(sessions["sess-1"]?.lastErrorMessage, "HTTP 429 rate limited")

        let summary = deriveSessionSummary(from: sessions)
        XCTAssertEqual(summary.status, .errored)
        XCTAssertEqual(summary.activeSessionCount, 0)
    }

    // MARK: - P1: Ctrl+C / Esc Convergence Policy

    func testInterruptKeyConvergencePolicy() {
        // Settles quickly when terminal prompt is idle after quiet window
        XCTAssertTrue(AgentLifecyclePolicy.shouldConvergeAfterInterruptKey(
            kind: .ctrlC,
            status: .processing,
            activeSubagentCount: 0,
            isRemote: false,
            lastActivityBeforeInterrupt: true,
            secondsSinceInterrupt: 1.8,
            terminalAtIdlePrompt: true
        ))
        // Does NOT settle prematurely when prompt is not yet idle
        XCTAssertFalse(AgentLifecyclePolicy.shouldConvergeAfterInterruptKey(
            kind: .ctrlC,
            status: .running,
            activeSubagentCount: 0,
            isRemote: false,
            lastActivityBeforeInterrupt: true,
            secondsSinceInterrupt: 1.8,
            terminalAtIdlePrompt: false
        ))
        // Settles after extended silence even without OSC 133 prompt return
        XCTAssertTrue(AgentLifecyclePolicy.shouldConvergeAfterInterruptKey(
            kind: .ctrlC,
            status: .running,
            activeSubagentCount: 0,
            isRemote: false,
            lastActivityBeforeInterrupt: true,
            secondsSinceInterrupt: 4.5,
            terminalAtIdlePrompt: false
        ))
        // Never settles if a new hook arrived after interrupt, or subagents are active, or remote
        XCTAssertFalse(AgentLifecyclePolicy.shouldConvergeAfterInterruptKey(
            kind: .ctrlC,
            status: .running,
            activeSubagentCount: 0,
            isRemote: false,
            lastActivityBeforeInterrupt: false,
            secondsSinceInterrupt: 10,
            terminalAtIdlePrompt: true
        ))
        XCTAssertFalse(AgentLifecyclePolicy.shouldConvergeAfterInterruptKey(
            kind: .escape,
            status: .running,
            activeSubagentCount: 1,
            isRemote: false,
            lastActivityBeforeInterrupt: true,
            secondsSinceInterrupt: 10,
            terminalAtIdlePrompt: true
        ))
        XCTAssertFalse(AgentLifecyclePolicy.shouldConvergeAfterInterruptKey(
            kind: .ctrlC,
            status: .running,
            activeSubagentCount: 0,
            isRemote: true,
            lastActivityBeforeInterrupt: true,
            secondsSinceInterrupt: 10,
            terminalAtIdlePrompt: true
        ))
    }

    // MARK: - P2: Policy Conflict Detection

    func testClaudeAndCodexPolicyConflictWarnings() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-policy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let claudeSettings = tmpDir.appendingPathComponent("settings.json")
        try Data(#"{"disableAllHooks": true, "allowManagedHooksOnly": true}"#.utf8).write(to: claudeSettings)
        let claudeWarnings = ConfigInstaller.inspectClaudePolicyWarnings(settingsPath: claudeSettings.path)
        XCTAssertTrue(claudeWarnings.contains { $0.code == "claude_hooks_disabled" && $0.severity == .error })
        XCTAssertTrue(claudeWarnings.contains { $0.code == "claude_managed_hooks_only" && $0.severity == .warning })

        let malformed = tmpDir.appendingPathComponent("broken.json")
        try Data("{ invalid json".utf8).write(to: malformed)
        let brokenWarnings = ConfigInstaller.inspectClaudePolicyWarnings(settingsPath: malformed.path)
        XCTAssertEqual(brokenWarnings.map(\.code), ["config_unparseable_json"])

        let codexConfig = tmpDir.appendingPathComponent("config.toml")
        try Data("[features]\nhooks = false\n".utf8).write(to: codexConfig)
        let codexWarnings = ConfigInstaller.inspectCodexPolicyWarnings(codexHomeDir: tmpDir.path)
        XCTAssertEqual(codexWarnings.map(\.code), ["codex_hooks_disabled"])
    }

    // MARK: - New Agents (Windsurf, Amp, Auggie, Goose, Crush, Aider) & Promoted Agents

    func testWindsurfNormalizationAndIdeHostExclusion() throws {
        XCTAssertTrue(SessionSnapshot.supportedSources.contains("windsurf"))
        XCTAssertTrue(SessionSnapshot.ideHostSources.contains("windsurf"))
        XCTAssertFalse(AgentLifecyclePolicy.expectsLocalProcess(source: "windsurf"))

        let rawPayload = try JSONSerialization.data(withJSONObject: [
            "agent_action_name": "pre_run_command",
            "trajectory_id": "traj-42",
            "model_name": "swe-1",
            "tool_info": [
                "command_line": "npm test",
                "cwd": "/tmp/ws-app",
            ],
        ])
        let meta = HookTransportMetadata(
            source: "windsurf",
            event: "pre_run_command",
            immediateParentPID: 100,
            workingDirectory: "/tmp/ws-app",
            tty: nil,
            environment: [:]
        )
        let normalizedData = try XCTUnwrap(HookRequestNormalizer.normalize(
            payload: rawPayload,
            metadata: meta,
            ancestry: []
        ))
        let event = try XCTUnwrap(HookEvent(from: normalizedData))
        XCTAssertEqual(event.sessionId, "traj-42")
        XCTAssertEqual(EventNormalizer.normalize(event.eventName), "PreToolUse")
        XCTAssertEqual(event.toolName, "Bash")
        XCTAssertEqual(event.toolDescription, "npm test")

        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(sessions: &sessions, event: event, maxHistory: 20)
        XCTAssertEqual(sessions["traj-42"]?.status, .running)
        XCTAssertEqual(sessions["traj-42"]?.model, "swe-1")
        XCTAssertEqual(sessions["traj-42"]?.sourceLabel, "Windsurf")
    }

    func testNewAgentExternalHookInstallersAndAmpPlugin() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-installers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fm = FileManager.default

        // Windsurf
        let wsDir = tmpDir.appendingPathComponent(".codeium/windsurf")
        try fm.createDirectory(at: wsDir, withIntermediateDirectories: true)
        let wsCLI = CLIConfig(
            name: "Windsurf", source: "windsurf",
            configPath: wsDir.appendingPathComponent("hooks.json").path,
            configKey: "hooks", format: .windsurf,
            events: ConfigInstaller.defaultEvents(for: .windsurf)
        )
        XCTAssertTrue(ConfigInstaller.installExternalHooks(cli: wsCLI, fm: fm))
        let wsData = try Data(contentsOf: URL(fileURLWithPath: wsCLI.fullPath))
        let wsJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: wsData) as? [String: Any])
        let wsHooks = try XCTUnwrap(wsJSON["hooks"] as? [String: Any])
        let wsPromptEntries = try XCTUnwrap(wsHooks["pre_user_prompt"] as? [[String: Any]])
        XCTAssertEqual(wsPromptEntries.first?["show_output"] as? Bool, false)
        ConfigInstaller.uninstallHooks(cli: wsCLI, fm: fm)

        // Auggie
        let augDir = tmpDir.appendingPathComponent(".augment")
        try fm.createDirectory(at: augDir, withIntermediateDirectories: true)
        let augCLI = CLIConfig(
            name: "Auggie", source: "auggie",
            configPath: augDir.appendingPathComponent("settings.json").path,
            configKey: "hooks", format: .auggie,
            events: ConfigInstaller.defaultEvents(for: .auggie)
        )
        XCTAssertTrue(ConfigInstaller.installExternalHooks(cli: augCLI, fm: fm))
        let augData = try Data(contentsOf: URL(fileURLWithPath: augCLI.fullPath))
        let augJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: augData) as? [String: Any])
        let augHooks = try XCTUnwrap(augJSON["hooks"] as? [String: Any])
        let augPreTool = try XCTUnwrap(augHooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(augPreTool.first?["matcher"] as? String, ".*")

        // Goose plugin
        let gooseHooksDir = tmpDir.appendingPathComponent(".agents/plugins/adeck/hooks")
        try fm.createDirectory(at: gooseHooksDir, withIntermediateDirectories: true)
        let gooseCLI = CLIConfig(
            name: "Goose", source: "goose",
            configPath: gooseHooksDir.appendingPathComponent("hooks.json").path,
            configKey: "hooks", format: .goosePlugin,
            events: ConfigInstaller.defaultEvents(for: .goosePlugin)
        )
        XCTAssertTrue(ConfigInstaller.installExternalHooks(cli: gooseCLI, fm: fm))
        let gooseData = try Data(contentsOf: URL(fileURLWithPath: gooseCLI.fullPath))
        let gooseJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: gooseData) as? [String: Any])
        XCTAssertNotNil((gooseJSON["hooks"] as? [String: Any])?["Stop"])

        // Crush
        let crushDir = tmpDir.appendingPathComponent(".config/crush")
        try fm.createDirectory(at: crushDir, withIntermediateDirectories: true)
        let crushCLI = CLIConfig(
            name: "Crush", source: "crush",
            configPath: crushDir.appendingPathComponent("crush.json").path,
            configKey: "hooks", format: .crush,
            events: ConfigInstaller.defaultEvents(for: .crush)
        )
        XCTAssertTrue(ConfigInstaller.installExternalHooks(cli: crushCLI, fm: fm))
        let crushData = try Data(contentsOf: URL(fileURLWithPath: crushCLI.fullPath))
        let crushJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: crushData) as? [String: Any])
        let crushHooks = try XCTUnwrap(crushJSON["hooks"] as? [String: Any])
        let crushPre = try XCTUnwrap(crushHooks["PreToolUse"] as? [[String: Any]])
        XCTAssertEqual(crushPre.first?["on_error"] as? String, "allow")

        // Amp TypeScript plugin
        let ampConfig = tmpDir.appendingPathComponent(".config/amp")
        let ampPlugins = ampConfig.appendingPathComponent("plugins")
        let ampFile = ampPlugins.appendingPathComponent("adeck.ts")
        try fm.createDirectory(at: ampConfig, withIntermediateDirectories: true)
        XCTAssertTrue(ConfigInstaller.installAmpPlugin(
            ampConfigDir: ampConfig.path,
            ampPluginDir: ampPlugins.path,
            ampPluginPath: ampFile.path,
            fm: fm
        ))
        XCTAssertTrue(ConfigInstaller.isAmpPluginInstalled(ampPluginPath: ampFile.path, fm: fm))
        ConfigInstaller.uninstallAmpPlugin(ampPluginPath: ampFile.path, fm: fm)
        XCTAssertFalse(ConfigInstaller.isAmpPluginInstalled(ampPluginPath: ampFile.path, fm: fm))
    }

    func testGooseWorkingDirAndAuggieStopCauseAndCopilotError() throws {
        // Goose working_dir -> cwd
        let gooseRaw = try JSONSerialization.data(withJSONObject: [
            "event": "PreToolUse",
            "session_id": "goose-1",
            "working_dir": "/tmp/goose-proj",
            "tool_name": "developer__shell",
        ])
        let gooseNorm = try XCTUnwrap(HookRequestNormalizer.normalize(
            payload: gooseRaw,
            metadata: HookTransportMetadata(
                source: "goose", event: "PreToolUse",
                immediateParentPID: 200, workingDirectory: "/fallback",
                tty: nil, environment: [:]
            ),
            ancestry: []
        ))
        let gooseEvent = try XCTUnwrap(HookEvent(from: gooseNorm))
        XCTAssertEqual(gooseEvent.rawJSON["cwd"] as? String, "/tmp/goose-proj")

        // Auggie Stop with agent_stop_cause = "error" -> .errored
        var sessions: [String: SessionSnapshot] = [:]
        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(name: "UserPromptSubmit", source: "auggie", sessionId: "aug-1"),
            maxHistory: 20
        )
        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(
                name: "Stop",
                source: "auggie",
                sessionId: "aug-1",
                extra: ["agent_stop_cause": "error", "error": "upstream failure"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["aug-1"]?.status, .errored)
        XCTAssertEqual(sessions["aug-1"]?.lastErrorMessage, "upstream failure")

        // Copilot errorOccurred -> .errored
        _ = reduceEvent(
            sessions: &sessions,
            event: try makeEvent(
                name: "errorOccurred",
                source: "copilot",
                sessionId: "cop-1",
                extra: ["message": "API quota exceeded"]
            ),
            maxHistory: 20
        )
        XCTAssertEqual(sessions["cop-1"]?.status, .errored)
        XCTAssertEqual(sessions["cop-1"]?.lastErrorMessage, "API quota exceeded")
    }

    func testNewAndPromotedAgentsProcessDetectionAndSources() {
        let allExpectedSources = [
            "windsurf", "amp", "auggie", "goose", "crush", "aider",
            "copilot", "droid", "kiro", "qwen", "kimi", "pi", "hermes",
        ]
        for source in allExpectedSources {
            XCTAssertTrue(SessionSnapshot.supportedSources.contains(source), "Missing supportedSource: \(source)")
        }
        XCTAssertEqual(SessionSnapshot.normalizedSupportedSource("omp"), "pi")

        XCTAssertTrue(CLIProcessResolver.sourceMatchesExecutablePath("/opt/homebrew/bin/amp", source: "amp"))
        XCTAssertTrue(CLIProcessResolver.sourceMatchesExecutablePath("/opt/homebrew/bin/auggie", source: "auggie"))
        XCTAssertTrue(CLIProcessResolver.sourceMatchesExecutablePath("/opt/homebrew/bin/goose", source: "goose"))
        XCTAssertTrue(CLIProcessResolver.sourceMatchesExecutablePath("/opt/homebrew/bin/crush", source: "crush"))
        XCTAssertTrue(CLIProcessResolver.sourceMatchesExecutablePath("/usr/local/bin/aider", source: "aider"))
        XCTAssertTrue(CLIProcessResolver.sourceMatchesExecutablePath("/opt/homebrew/bin/copilot", source: "copilot"))
        XCTAssertTrue(CLIProcessResolver.sourceMatchesExecutablePath("/opt/homebrew/bin/droid", source: "droid"))
        XCTAssertTrue(CLIProcessResolver.sourceMatchesExecutablePath("/opt/homebrew/bin/kiro-cli", source: "kiro"))
        XCTAssertTrue(CLIProcessResolver.sourceMatchesExecutablePath("/opt/homebrew/bin/omp", source: "pi"))
        XCTAssertFalse(CLIProcessResolver.sourceMatchesExecutablePath("/usr/bin/api-server", source: "pi"))
    }

    // MARK: - Cross-Language Event Normalizer Parity (Swift vs Rust vs Python)

    func testEventNormalizerMatchesRustHookBridgeAndRemotePythonScript() throws {
        // Locate repository root relative to this test file:
        // Desktop/Mac/AdeckKit/Tests/AdeckCoreTests/HookOverhaulAndNewAgentsTests.swift
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AdeckCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // AdeckKit
            .deletingLastPathComponent() // Mac
            .deletingLastPathComponent() // Desktop
            .deletingLastPathComponent() // repo root

        let rustBridgeURL = repoRoot.appendingPathComponent("AdeckDaemon/crates/adeck-daemon/src/hook_bridge.rs")
        let pyHookURL = repoRoot.appendingPathComponent("Desktop/Mac/AdeckKit/Sources/AdeckHUD/Resources/adeck-remote-hook.py")

        let rustSource = try String(contentsOf: rustBridgeURL, encoding: .utf8)
        let pySource = try String(contentsOf: pyHookURL, encoding: .utf8)

        let canonicalPairs: [(raw: String, expected: String)] = [
            ("beforeSubmitPrompt", "UserPromptSubmit"),
            ("afterAgentThought", "AgentThought"),
            ("BeforeTool", "PreToolUse"),
            ("AfterTool", "PostToolUse"),
            ("BeforeAgent", "UserPromptSubmit"),
            ("AfterAgent", "Stop"),
            ("PreCompress", "PreCompact"),
            ("errorOccurred", "Stop"),
            ("StopFailure", "Stop"),
            ("permission_denied", "PermissionDenied"),
            ("elicitation", "Elicitation"),
            ("elicitation_result", "ElicitationResult"),
            ("task_completed", "TaskCompleted"),
            ("teammate_idle", "TeammateIdle"),
            ("post_invocation", "PostInvocation"),
            ("pre_user_prompt", "UserPromptSubmit"),
            ("pre_read_code", "PreToolUse"),
            ("post_read_code", "PostToolUse"),
            ("pre_write_code", "PreToolUse"),
            ("post_write_code", "PostToolUse"),
            ("pre_run_command", "PreToolUse"),
            ("post_run_command", "PostToolUse"),
            ("pre_mcp_tool_use", "PreToolUse"),
            ("post_mcp_tool_use", "PostToolUse"),
            ("post_cascade_response", "Stop"),
            ("session.start", "SessionStart"),
            ("agent.start", "UserPromptSubmit"),
            ("tool.call", "PreToolUse"),
            ("tool.result", "PostToolUse"),
            ("agent.end", "Stop"),
            ("session.idle", "Stop"),
            ("session.error", "Stop"),
            ("session.busy", "SessionBusy"),
            ("session.retry", "SessionBusy"),
        ]

        for (raw, expected) in canonicalPairs {
            XCTAssertEqual(EventNormalizer.normalize(raw), expected, "Swift mismatch for \(raw)")
            XCTAssertTrue(
                rustSource.contains("\"\(raw)\""),
                "Rust hook_bridge.rs missing mapping for \(raw)"
            )
            XCTAssertTrue(
                pySource.contains("\"\(raw)\": \"\(expected)\""),
                "Python adeck-remote-hook.py missing exact mapping \(raw) -> \(expected)"
            )
        }
    }
}
