import Foundation
import Testing
import AdeckHUD
@testable import Adeck

/// The sample lines below are trimmed copies of real output captured from each
/// CLI, so a parser change that stops recognizing a shape fails here rather than
/// silently producing an empty reply in the panel.
@Suite
struct ALAgentTranscriptParserTests {
    private func transcript(
        _ shape: ALAgent.Transcript,
        _ lines: [String]
    ) -> (text: String, sessionID: String?, failure: String?) {
        var parser = ALAgentTranscriptParser(shape: shape)
        var text = ""
        var sessionID: String?
        var failure: String?
        for line in lines {
            for event in parser.consume(line) {
                switch event {
                case .transcript(let value): text = value
                case .sessionID(let value): sessionID = value
                case .failed(let value): failure = value
                case .availableTools, .finished: break
                }
            }
        }
        return (text, sessionID, failure)
    }

    @Test
    func claudeStreamJSONReadsAssistantTextAndSession() {
        let result = transcript(.claudeStreamJSON, [
            #"{"type":"system","subtype":"init","session_id":"abc-123","model":"claude-sonnet-5"}"#,
            #"{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"OK"}]},"session_id":"abc-123"}"#,
            #"{"type":"result","is_error":false,"result":"OK","session_id":"abc-123"}"#,
        ])

        #expect(result.text == "OK")
        #expect(result.sessionID == "abc-123")
        #expect(result.failure == nil)
    }

    @Test
    func claudeStreamJSONReportsInitializedTools() {
        var parser = ALAgentTranscriptParser(shape: .claudeStreamJSON)
        let events = parser.consume(
            #"{"type":"system","subtype":"init","tools":["mcp__adeck_daemon__find_workspaces","mcp__adeck_daemon__launch_agent"],"session_id":"abc-123"}"#
        )

        let tools = events.compactMap { event -> Set<String>? in
            guard case .availableTools(let value) = event else { return nil }
            return value
        }.first
        #expect(tools == [
            "mcp__adeck_daemon__find_workspaces",
            "mcp__adeck_daemon__launch_agent",
        ])
    }

    @Test
    func claudeStreamJSONSurfacesReportedErrors() {
        let result = transcript(.claudeStreamJSON, [
            #"{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"Failed to authenticate"}]}}"#,
            #"{"type":"result","is_error":true,"result":"Failed to authenticate"}"#,
        ])

        #expect(result.failure == "Failed to authenticate")
    }

    @Test
    func claudeStreamJSONReadsErrorArrays() {
        let result = transcript(.claudeStreamJSON, [
            #"{"type":"result","is_error":true,"errors":["Authentication failed","Select a valid model"]}"#,
        ])
        #expect(result.failure == "Authentication failed\nSelect a valid model")
    }

    /// Cursor replays a whole message after reconnecting mid-turn. Blocks are
    /// keyed, so the reply must not appear twice.
    @Test
    func claudeStreamJSONDeduplicatesReplayedMessages() {
        let line = #"{"type":"assistant","message":{"content":[{"type":"text","text":"OK"}]},"session_id":"s1"}"#
        let result = transcript(.claudeStreamJSON, [
            #"{"type":"system","subtype":"init","session_id":"s1"}"#,
            #"{"type":"thinking","subtype":"delta","text":"thinking out loud","session_id":"s1"}"#,
            line,
            #"{"type":"retry","subtype":"starting","session_id":"s1"}"#,
            line,
        ])

        #expect(result.text == "OK")
        #expect(result.sessionID == "s1")
    }

    @Test
    func codexJSONLReadsAgentMessageAndThread() {
        let result = transcript(.codexJSONL, [
            #"{"type":"thread.started","thread_id":"01a08950-7e1f"}"#,
            #"{"type":"turn.started"}"#,
            #"{"type":"item.completed","item":{"id":"item_0","type":"reasoning","text":"ignored"}}"#,
            #"{"type":"item.completed","item":{"id":"item_1","type":"agent_message","text":"OK"}}"#,
            #"{"type":"turn.completed","usage":{"input_tokens":19304}}"#,
        ])

        #expect(result.text == "OK")
        #expect(result.sessionID == "01a08950-7e1f")
        #expect(result.failure == nil)
    }

    /// Codex reports advisory `item` errors (e.g. a truncated skill budget) that
    /// must not fail the turn; only `turn.failed` does.
    @Test
    func codexJSONLIgnoresAdvisoryItemErrors() {
        let result = transcript(.codexJSONL, [
            #"{"type":"item.completed","item":{"id":"item_0","type":"error","message":"Skill descriptions were shortened."}}"#,
            #"{"type":"item.completed","item":{"id":"item_1","type":"agent_message","text":"OK"}}"#,
            #"{"type":"turn.completed"}"#,
        ])

        #expect(result.text == "OK")
        #expect(result.failure == nil)
    }

    @Test
    func openCodeJSONLReadsTextParts() {
        let result = transcript(.openCodeJSONL, [
            #"{"type":"step_start","sessionID":"ses_f76","part":{"type":"step-start"}}"#,
            #"{"type":"text","sessionID":"ses_f76","part":{"id":"prt_1","type":"text","text":"OK"}}"#,
            #"{"type":"step_finish","sessionID":"ses_f76","part":{"type":"step-finish"}}"#,
        ])

        #expect(result.text == "OK")
        #expect(result.sessionID == "ses_f76")
    }

    /// A part that grows in place must replace its earlier text, not append to it.
    @Test
    func openCodeJSONLReplacesGrowingPart() {
        let result = transcript(.openCodeJSONL, [
            #"{"type":"text","part":{"id":"prt_1","type":"text","text":"Hel"}}"#,
            #"{"type":"text","part":{"id":"prt_1","type":"text","text":"Hello"}}"#,
        ])

        #expect(result.text == "Hello")
    }

    @Test
    func plainTextAccumulatesRawChunks() {
        let result = transcript(.plainText, ["Hel", "lo\n", "world"])
        #expect(result.text == "Hello\nworld")
    }

    @Test
    func nonJSONNoiseIsIgnored() {
        let result = transcript(.codexJSONL, [
            "Reading additional input from stdin...",
            "",
            #"{"type":"item.completed","item":{"id":"i","type":"agent_message","text":"OK"}}"#,
        ])

        #expect(result.text == "OK")
    }
}

@Suite
struct ALConversationCompatibilityTests {
    @Test
    func legacyConversationWithoutAgentMetadataStillDecodes() throws {
        let data = Data(#"{"id":"00000000-0000-0000-0000-000000000001","title":"Old","messages":[],"state":"idle","createdAt":"2026-01-01T00:00:00Z","lastActivity":"2026-01-01T00:00:00Z","cwd":"/tmp"}"#.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let conversation = try decoder.decode(ALConversation.self, from: data)

        #expect(conversation.agentID == nil)
        #expect(conversation.modelID == nil)
        #expect(conversation.agentSessionID == nil)
    }
}

@Suite
struct ALAgentArgumentsTests {
    @Test
    func claudeRequiresVerboseWithStreamJSON() {
        let args = ALAgentCatalog.claude.arguments(
            prompt: "hi", model: "sonnet", resumeSessionID: nil)

        #expect(args.contains("--verbose"))
        #expect(args.contains("stream-json"))
        #expect(args.last == "hi")
        #expect(args.contains("sonnet"))
    }

    @Test
    func claudeFullAccessSkipsPermissions() {
        let fullAccess = ALAgentCatalog.claude.arguments(
            prompt: "hi",
            model: nil,
            resumeSessionID: nil,
            claudePermissionMode: .fullAccess
        )
        let standard = ALAgentCatalog.claude.arguments(
            prompt: "hi",
            model: nil,
            resumeSessionID: nil,
            claudePermissionMode: .standard
        )

        #expect(fullAccess.contains("--dangerously-skip-permissions"))
        #expect(fullAccess.last == "hi")
        #expect(!standard.contains("--dangerously-skip-permissions"))
    }

    @Test
    @MainActor
    func claudePermissionModeDefaultsToFullAccessAndPersists() throws {
        let suiteName = "ALAgentSelectionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let selection = ALAgentSelection(defaults: defaults)
        #expect(selection.claudePermissionMode == .fullAccess)

        selection.selectClaudePermissionMode(.standard)
        let restored = ALAgentSelection(defaults: defaults)
        #expect(restored.claudePermissionMode == .standard)
    }

    @Test
    func resumeContinuesTheAgentsOwnSession() {
        let claude = ALAgentCatalog.claude.arguments(
            prompt: "hi", model: nil, resumeSessionID: "s1")
        #expect(claude.contains("--resume"))

        // Codex resumes through a subcommand and rejects `--sandbox` after `resume`,
        // so `--sandbox <mode>` must precede `resume <session-id>`.
        let codex = ALAgentCatalog.codex.arguments(
            prompt: "hi", model: nil, resumeSessionID: "t1")
        #expect(Array(codex.prefix(5)) == ["exec", "--sandbox", "read-only", "resume", "t1"])
        #expect(codex.contains("--skip-git-repo-check"))
    }

    @Test
    func remoteTraeLaunchTrustsOnlyTheExactWorkspaceForThisInvocation() {
        let workspace = #"/Users/example/Projects/Client "A""#
        let trae = ALAgentCatalog.traeCli.interactiveArguments(
            model: nil,
            executionMode: .autonomous,
            trustedWorkspace: workspace
        )
        #expect(trae == [
            "--dangerously-bypass-approvals-and-sandbox",
            "--dangerously-bypass-hook-trust",
            "--cd",
            workspace,
            "-c",
            #"projects."/Users/example/Projects/Client \"A\"".trust_level="trusted""#,
        ])
        #expect(!trae[5].contains(#"\/"#))

        let codex = ALAgentCatalog.codex.interactiveArguments(
            model: nil,
            executionMode: .autonomous,
            trustedWorkspace: workspace
        )
        #expect(!codex.contains("-c"))
    }

    @Test
    func remoteTraeLaunchUsesOneCanonicalWorkspaceForCdAndTrust() {
        let workspace = "/tmp/adeck/../workspace"
        let canonical = ALAgentCatalog.canonicalWorkspacePath(workspace)
        let trae = ALAgentCatalog.traeCli.interactiveArguments(
            model: nil,
            executionMode: .plan,
            trustedWorkspace: workspace
        )

        #expect(trae[5] == canonical)
        #expect(trae[7].contains(canonical))
    }

    @Test
    func claudeTrustConfigPreservesExistingProjectSettings() throws {
        let workspace = "/Users/example/Projects/App"
        let original = Data(#"""
        {
          "projects": {
            "/Users/example/Projects/App": {
              "allowedTools": ["Read"]
            },
            "/Users/example/Projects/Other": {
              "hasTrustDialogAccepted": true
            }
          }
        }
        """#.utf8)
        let updated = try ALAgentCatalog.claudeConfigTrusting(
            workspace: workspace,
            in: original
        )
        let root = try #require(
            JSONSerialization.jsonObject(with: updated) as? [String: Any]
        )
        let projects = try #require(root["projects"] as? [String: Any])
        let project = try #require(projects[workspace] as? [String: Any])

        #expect(project["hasTrustDialogAccepted"] as? Bool == true)
        #expect(project["allowedTools"] as? [String] == ["Read"])
        #expect(projects["/Users/example/Projects/Other"] != nil)
        #expect(try ALAgentCatalog.claudeConfigTrusting(workspace: workspace, in: updated) == updated)
    }

    @Test
    func claudeTrustConfigIsWrittenToUserHome() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-claude-trust-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try ALAgentCatalog.persistClaudeWorkspaceTrust(
            "/tmp/adeck/workspace",
            environment: ["HOME": root.path]
        )

        let config = try Data(contentsOf: root.appendingPathComponent(".claude.json"))
        let object = try #require(
            JSONSerialization.jsonObject(with: config) as? [String: Any]
        )
        let projects = try #require(object["projects"] as? [String: Any])
        let canonical = ALAgentCatalog.canonicalWorkspacePath("/tmp/adeck/workspace")
        let project = try #require(projects[canonical] as? [String: Any])
        #expect(project["hasTrustDialogAccepted"] as? Bool == true)
    }

    @Test
    func traeTrustConfigUpdatesAnExistingProjectWithoutDuplicatingIt() {
        let workspace = #"/Users/example/Projects/Client "A""#
        let original = #"""
        model = "default"

        [projects."/Users/example/Projects/Client \"A\""]
        trust_level = "untrusted"

        [features]
        hooks = true
        """#
        let updated = ALAgentCatalog.configTrusting(workspace: workspace, in: original)

        #expect(updated.contains(#"trust_level = "trusted""#))
        #expect(!updated.contains(#"trust_level = "untrusted""#))
        #expect(updated.components(separatedBy: "[projects.").count == 2)
        #expect(updated.contains("[features]\nhooks = true"))
        #expect(ALAgentCatalog.configTrusting(workspace: workspace, in: updated) == updated)
    }

    @Test
    func traeTrustConfigIsWrittenToTraeHome() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-trae-trust-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try ALAgentCatalog.persistTraeWorkspaceTrust(
            "/tmp/adeck/workspace",
            environment: ["TRAE_HOME": root.path]
        )

        let configURL = root.appendingPathComponent("traecli.toml")
        let config = try String(contentsOf: configURL, encoding: .utf8)
        let canonical = ALAgentCatalog.canonicalWorkspacePath("/tmp/adeck/workspace")
        #expect(config.contains("[projects.\"\(canonical)\"]"))
        #expect(config.contains(#"trust_level = "trusted""#))
    }

    @Test
    func codexTrustConfigIsWrittenToCodexHome() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-codex-trust-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try ALAgentCatalog.persistCodexWorkspaceTrust(
            "/tmp/adeck/workspace",
            environment: ["CODEX_HOME": root.path]
        )

        let configURL = root.appendingPathComponent("config.toml")
        let config = try String(contentsOf: configURL, encoding: .utf8)
        let canonical = ALAgentCatalog.canonicalWorkspacePath("/tmp/adeck/workspace")
        #expect(config.contains("[projects.\"\(canonical)\"]"))
        #expect(config.contains(#"trust_level = "trusted""#))
    }

    /// TraeCli is a Codex fork and must stay on the identical recipe.
    @Test
    func traeCliMatchesTheCodexRecipe() {
        let trae = ALAgentCatalog.traeCli.arguments(
            prompt: "hi", model: "Seed-2.1-Pro", resumeSessionID: "t1")
        let codex = ALAgentCatalog.codex.arguments(
            prompt: "hi", model: "Seed-2.1-Pro", resumeSessionID: "t1")

        #expect(trae == codex)
        #expect(ALAgentCatalog.traeCli.transcript == .codexJSONL)
    }

    /// On a machine with the Trae IDE installed, `trae` is the IDE's launcher
    /// script rather than the agent, so it must never be a lookup candidate.
    @Test
    func traeCliNeverLooksUpTheIDELauncher() {
        #expect(!ALAgentCatalog.traeCli.binaryNames.contains("trae"))
        #expect(ALAgentCatalog.traeCli.binaryNames.first == "traex")
    }

    @Test
    func interactiveContinuationUsesEachCLIsResumeSyntax() {
        #expect(ALAgentCatalog.claude.interactiveArguments(
            model: "opus", resumeSessionID: "s1") ==
            ["--resume", "s1", "--model", "opus"])
        #expect(ALAgentCatalog.cursor.interactiveArguments(
            model: nil, resumeSessionID: "s2") == ["--trust", "--resume", "s2"])
        #expect(ALAgentCatalog.codex.interactiveArguments(
            model: "o3", resumeSessionID: "t1") ==
            ["resume", "t1", "--model", "o3"])
        #expect(ALAgentCatalog.traeCli.interactiveArguments(
            model: nil, resumeSessionID: "t2") == ["resume", "t2"])
        #expect(ALAgentCatalog.openCode.interactiveArguments(
            model: nil, resumeSessionID: "o1") == ["--session", "o1"])
        #expect(ALAgentCatalog.gemini.interactiveArguments(
            model: "gemini-2.5-pro", resumeSessionID: "ignored") ==
            ["-m", "gemini-2.5-pro"])
    }

    @Test
    func phoneLaunchExecutionModesUseProviderSpecificArguments() {
        #expect(ALAgentCatalog.claude.interactiveArguments(
            model: nil, executionMode: .autonomous) ==
            ["--dangerously-skip-permissions"])
        #expect(ALAgentCatalog.claude.interactiveArguments(
            model: nil, executionMode: .plan) ==
            ["--permission-mode", "plan"])
        #expect(ALAgentCatalog.claude.interactiveArguments(
            model: nil, executionMode: .chat) ==
            ["--permission-mode", "manual", "--permission-prompts", "none", "--tools", ""])
        #expect(ALAgentCatalog.codex.interactiveArguments(
            model: nil, executionMode: .autonomous) == [
                "--dangerously-bypass-approvals-and-sandbox",
                "--dangerously-bypass-hook-trust",
            ])
        #expect(ALAgentCatalog.traeCli.interactiveArguments(
            model: nil, executionMode: .plan) ==
            ["--sandbox", "read-only", "--ask-for-approval", "never"])
        #expect(ALAgentCatalog.cursor.interactiveArguments(
            model: nil, executionMode: .chat) ==
            ["--mode", "ask", "--trust"])
        #expect(ALAgentCatalog.cursor.interactiveArguments(
            model: nil, executionMode: .autonomous) ==
            ["--yolo", "--trust"])
    }

    @Test
    func emptyModelLeavesTheCLIOnItsOwnDefault() {
        let args = ALAgentCatalog.codex.arguments(
            prompt: "hi", model: "", resumeSessionID: nil)
        #expect(!args.contains("--model"))
    }

    /// Gemini takes the prompt as the value of `-p`, so it can't simply trail.
    @Test
    func geminiPassesThePromptAsAFlagValue() {
        let args = ALAgentCatalog.gemini.arguments(
            prompt: "hi", model: "gemini-2.5-pro", resumeSessionID: "ignored")

        #expect(args == ["-m", "gemini-2.5-pro", "-p", "hi"])
    }

    @Test
    func cursorTrustsTheWorkspaceSoATurnCannotBlock() {
        let args = ALAgentCatalog.cursor.arguments(
            prompt: "hi", model: nil, resumeSessionID: nil)
        #expect(args.contains("--trust"))
    }

    @Test
    func managedExecutionUsesProviderSandboxedWriteArguments() {
        #expect(ALAgentCatalog.claude.interactiveArguments(
            model: nil, executionMode: .managed) ==
            ["--permission-mode", "dontAsk"])
        #expect(ALAgentCatalog.codex.interactiveArguments(
            model: nil, executionMode: .managed) ==
            ["--sandbox", "workspace-write", "--ask-for-approval", "never"])
        #expect(ALAgentCatalog.cursor.interactiveArguments(
            model: nil, executionMode: .managed) ==
            ["--force", "--sandbox", "enabled", "--trust"])
    }

    @Test
    func managedClaudeLaunchMapsReasoningEffort() throws {
        let args = try ALAgentCatalog.claude.managedInteractiveArguments(
            model: "opus",
            executionMode: .plan,
            reasoningEffort: .xhigh
        )

        #expect(args == ["--permission-mode", "plan", "--model", "opus", "--effort", "xhigh"])
    }

    @Test
    func managedCodexLaunchMapsReasoningEffortToStrictConfig() throws {
        let args = try ALAgentCatalog.codex.managedInteractiveArguments(
            model: "gpt-5-codex",
            executionMode: .plan,
            reasoningEffort: .high
        )

        #expect(args == [
            "--sandbox", "read-only", "--ask-for-approval", "never",
            "--model", "gpt-5-codex",
            "-c", "model_reasoning_effort=\"high\"",
        ])
    }

    @Test
    func managedCursorLaunchUsesParameterizedModelEffort() throws {
        let args = try ALAgentCatalog.cursor.managedInteractiveArguments(
            model: "claude-opus-5[context=1m,effort=medium,fast=false]",
            executionMode: .plan,
            reasoningEffort: .high
        )

        #expect(args == [
            "--mode", "plan", "--trust", "--model",
            "claude-opus-5[context=1m,fast=false,effort=high]",
        ])
    }

    @Test
    func managedCursorReasoningRequiresExplicitModel() {
        #expect(throws: ALAgentManagedLaunchError.reasoningEffortRequiresModel) {
            _ = try ALAgentCatalog.cursor.managedInteractiveArguments(
                model: nil,
                reasoningEffort: .high
            )
        }
    }

    @Test
    func unsupportedManagedReasoningFailsClosed() {
        #expect(throws: ALAgentManagedLaunchError.unsupportedReasoningEffort) {
            _ = try ALAgentCatalog.openCode.managedInteractiveArguments(
                model: nil,
                reasoningEffort: .high
            )
        }
    }

    @Test
    func agyStreamJSONStreamsDeltasSessionIDAndErrors() {
        var parser = ALAgentTranscriptParser(shape: .agyStreamJSON)
        let initEvents = parser.consume(#"{"event":"init","conversation_id":"conv-123","init":{"model":"gemini-4-neon-high","tools":["read_file","run_command"]}}"#)
        #expect(initEvents.contains {
            if case .sessionID("conv-123") = $0 { return true }
            return false
        })
        #expect(initEvents.contains {
            if case .availableTools(let tools) = $0 { return tools.contains("read_file") }
            return false
        })

        let delta1 = parser.consume(#"{"event":"step_update","step_update":{"conversation_id":"conv-123","step_index":1,"state":"ACTIVE","step_type":"agent_response","text_delta":"Hello "}}"#)
        #expect(delta1.contains {
            if case .transcript("Hello ") = $0 { return true }
            return false
        })

        let delta2 = parser.consume(#"{"event":"step_update","step_update":{"conversation_id":"conv-123","step_index":1,"state":"DONE","step_type":"agent_response","text_delta":"world"}}"#)
        #expect(delta2.contains {
            if case .transcript("Hello world") = $0 { return true }
            return false
        })

        let okResult = parser.consume(#"{"event":"result","result":{"conversation_id":"conv-123","status":"SUCCESS","response":"Hello world"}}"#)
        #expect(okResult.isEmpty)

        var errParser = ALAgentTranscriptParser(shape: .agyStreamJSON)
        let errEvents = errParser.consume(#"{"event":"result","result":{"conversation_id":"conv-123","status":"ERROR","error":"quota exceeded"}}"#)
        #expect(errEvents.contains {
            if case .failed("quota exceeded") = $0 { return true }
            return false
        })
    }

    @Test
    func agyArgumentsPlacePromptValueAfterFlags() throws {
        let headless = ALAgentCatalog.agy.arguments(
            prompt: "Summarize this repo",
            model: "gemini-4-neon-high",
            resumeSessionID: "conv-99",
            claudePermissionMode: .fullAccess
        )
        #expect(headless == [
            "--output-format", "stream-json",
            "--dangerously-skip-permissions",
            "--resume", "conv-99",
            "--model", "gemini-4-neon-high",
            "-p", "Summarize this repo",
        ])

        let managed = try ALAgentCatalog.agy.managedInteractiveArguments(
            model: "gemini-4-neon-high",
            resumeSessionID: "conv-99",
            executionMode: .managed,
            reasoningEffort: .high
        )
        #expect(managed == [
            "--mode", "accept-edits",
            "--resume", "conv-99",
            "--model", "gemini-4-neon-high",
            "--effort", "high",
        ])
    }

    @Test
    func dashPrefixedPromptsAreProtectedFromOptionParsing() {
        let claudeProc = ALAgentProcess(
            agent: ALAgentCatalog.claude,
            binary: "/usr/bin/true",
            prompt: "--not-a-flag",
            model: "sonnet",
            resumeSessionID: nil,
            cwd: "/tmp"
        )
        let claudeArgs = claudeProc.commandArguments()
        #expect(Array(claudeArgs.suffix(2)) == ["--", "--not-a-flag"])

        let cursorProc = ALAgentProcess(
            agent: ALAgentCatalog.cursor,
            binary: "/usr/bin/true",
            prompt: "- list files",
            model: nil,
            resumeSessionID: nil,
            cwd: "/tmp"
        )
        let cursorArgs = cursorProc.commandArguments()
        #expect(Array(cursorArgs.suffix(2)) == ["--", "- list files"])

        let agyProc = ALAgentProcess(
            agent: ALAgentCatalog.agy,
            binary: "/usr/bin/true",
            prompt: "--model",
            model: "gemini-4-neon-high",
            resumeSessionID: nil,
            cwd: "/tmp"
        )
        let agyArgs = agyProc.commandArguments()
        #expect(agyArgs.last == "-p=--model")
        #expect(!agyArgs.contains("-p"))
    }
}
