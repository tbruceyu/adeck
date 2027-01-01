import Foundation
import Testing
@testable import Adeck

@Suite("Bot Composer Alignment")
struct BotComposerAlignmentTests {
    @Test func botOverviewDecodesExecutionDefaultsAndRuntimeDefaults() throws {
        let json = """
        {
          "agents": [
            {
              "id": "assistant",
              "name": "assistant",
              "title": "Assistant",
              "description": "Coordinator",
              "default_executor": "agy",
              "default_model": "gemini-4-neon",
              "default_reasoning_effort": "high",
              "default_permission_mode": "acceptEdits",
              "default_workspace": "/Users/dev/Projects/adeck",
              "enabled": true
            }
          ],
          "runtime_defaults": {
            "default_coordinator_cli": "codex",
            "default_model": "gpt-5.4",
            "default_reasoning_effort": "medium",
            "default_permission_mode": "plan",
            "default_workspace": "/Users/dev/Projects/fallback"
          }
        }
        """
        let decoded = try JSONDecoder().decode(BotOverviewResponse.self, from: Data(json.utf8))
        let bot = try #require(decoded.agents?.first)
        #expect(bot.defaultExecutor == "agy")
        #expect(bot.defaultModel == "gemini-4-neon")
        #expect(bot.defaultReasoningEffort == "high")
        #expect(bot.defaultPermissionMode == "acceptEdits")
        #expect(bot.defaultWorkspace == "/Users/dev/Projects/adeck")
        #expect(decoded.runtime_defaults?.defaultCoordinatorCLI == "codex")
        #expect(decoded.runtime_defaults?.defaultModel == "gpt-5.4")
        #expect(decoded.runtime_defaults?.defaultReasoningEffort == "medium")
        #expect(decoded.runtime_defaults?.defaultPermissionMode == "plan")
        #expect(decoded.runtime_defaults?.defaultWorkspace == "/Users/dev/Projects/fallback")
    }

    @Test func effectiveBotExecutionResolvesPrecedenceAndGuardsCrossCLIModelLeakage() {
        let bot = RemoteBotProfile(
            id: "coder",
            title: "Coder",
            defaultExecutor: "agy",
            defaultModel: "gemini-4-neon",
            defaultReasoningEffort: "high",
            defaultPermissionMode: "acceptEdits",
            defaultWorkspace: "/Users/dev/Projects/bot-ws"
        )
        let conversation = BotConversation(
            id: "conv-1",
            device_id: "mac-1",
            agentID: "coder",
            title: "Fix",
            defaultWorkspace: "/Users/dev/Projects/session-ws",
            version: 2,
            active_run_id: nil,
            latest_event_sequence: 2
        )
        let runtime = BotRuntimeDefaults(
            defaultCoordinatorCLI: "codex",
            defaultModel: "gpt-5.4",
            defaultReasoningEffort: "medium",
            defaultPermissionMode: "plan",
            defaultWorkspace: "/Users/dev/Projects/global-ws"
        )

        // Without overrides: Bot executor/model/effort/mode win; conversation workspace wins over Bot workspace.
        let inherited = EffectiveBotExecution.resolve(
            overrides: .empty,
            bot: bot,
            conversation: conversation,
            runtimeDefaults: runtime
        )
        #expect(inherited.coordinatorCLI == "agy")
        #expect(inherited.modelID == "gemini-4-neon")
        #expect(inherited.reasoningEffort == "high")
        #expect(inherited.permissionMode == "acceptEdits")
        #expect(inherited.workspacePath == "/Users/dev/Projects/session-ws")

        // Switching engine to claude without explicit model must NOT inherit agy's `gemini-4-neon`.
        let switchedEngine = EffectiveBotExecution.resolve(
            overrides: BotExecutionOverrides(coordinatorCLI: "claude"),
            bot: bot,
            conversation: conversation,
            runtimeDefaults: runtime
        )
        #expect(switchedEngine.coordinatorCLI == "claude")
        #expect(switchedEngine.modelID == nil)

        // Explicit overrides win across all 5 execution fields and serialize cleanly to RPC params.
        let overrides = BotExecutionOverrides(
            coordinatorCLI: " codex ",
            model: " gpt-5.4 ",
            reasoningEffort: "xhigh",
            permissionMode: "fullAccess",
            workspacePath: " /Users/dev/Projects/custom "
        )
        let explicit = EffectiveBotExecution.resolve(
            overrides: overrides,
            bot: bot,
            conversation: conversation,
            runtimeDefaults: runtime
        )
        #expect(explicit.coordinatorCLI == "codex")
        #expect(explicit.modelID == "gpt-5.4")
        #expect(explicit.reasoningEffort == "xhigh")
        #expect(explicit.permissionMode == "fullAccess")
        #expect(explicit.workspacePath == "/Users/dev/Projects/custom")

        let fields = overrides.rpcFields
        #expect(fields["coordinator_cli"] as? String == "codex")
        #expect(fields["model"] as? String == "gpt-5.4")
        #expect(fields["reasoning_effort"] as? String == "xhigh")
        #expect(fields["permission_mode"] as? String == "fullAccess")
        #expect(fields["workspace_path"] as? String == "/Users/dev/Projects/custom")
    }

    @Test func botMutationAcknowledgementAndComposerSupportBehaveCleanly() throws {
        let emptyAck = try JSONDecoder().decode(BotMutationAcknowledgement.self, from: Data("{}".utf8))
        #expect(emptyAck.attachment_paths == nil)

        let withPaths = try JSONDecoder().decode(
            BotMutationAcknowledgement.self,
            from: Data(#"{"attachment_paths":["/Users/dev/.adeck/attachments/remote/2027-01/a.jpg"]}"#.utf8)
        )
        #expect(withPaths.attachment_paths == ["/Users/dev/.adeck/attachments/remote/2027-01/a.jpg"])

        // Fallback engine options remain usable on headless hosts before a catalog arrives.
        let engines = BotComposerSupport.engineOptions(catalog: .empty, activeEngineID: "claude")
        #expect(engines.contains(where: { $0.id == "claude" }))
        #expect(engines.contains(where: { $0.id == "codex" }))
        #expect(BotComposerSupport.workspaceDisplayName(for: "/Users/dev/Projects/adeck") == "adeck")

        // Inline `@` file mention completion works cleanly for Bot composer.
        let fileCompletion = BotComposerSupport.inlineCompletions(
            trigger: .fileMention(range: NSRange(location: 0, length: 4), query: "Bot"),
            engineID: "claude",
            workspaceFiles: ["BotChatSheet.swift", "README.md"],
            slashCommands: [],
            skills: []
        )
        #expect(fileCompletion.items.count == 1)
        #expect(fileCompletion.items[0].title == "BotChatSheet.swift")

        // Inline `@` mention ranks enabled Bots ahead of workspace files in Bot chat too.
        let botAndFile = BotComposerSupport.inlineCompletions(
            trigger: .fileMention(range: NSRange(location: 0, length: 4), query: "cod"),
            engineID: "claude",
            availableBots: CodexMobileBotMention.fromProfiles(RemoteBotProfile.builtInDefaults),
            workspaceFiles: ["CodexComposerView.swift", "README.md"],
            slashCommands: [],
            skills: []
        )
        #expect(botAndFile.header == String(localized: "Bots & Files"))
        #expect(botAndFile.items.first?.kind == .bot(id: "coder", handle: "coder"))
        #expect(botAndFile.items.contains { $0.isFile })
    }
}
