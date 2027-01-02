import AppKit
import Foundation
import SwiftUI
import Testing
@testable import Adeck
import AdeckCore

@Suite
struct AgentDrawerComposerTests {
    @Test
    func parsesClaudeSwitchModelConfirmationPrompt() {
        let viewport = """
        > /model claude-opus-5-5
        └ Set model to Opus 5.5 and saved as your default for new sessions

        ──────────────────────────────────────────────────────────────────
        Switch model?
        Your next response will be slower and use more tokens

        This conversation is cached for the current model. Switching to Sonnet 5.5 means the full history must be re-sent.

        ❯ 1. Yes, switch to Sonnet 5.5
          2. No, go back

        Enter to confirm · Esc to cancel
        [Opus 5.5] agentic-tty (main) · 22% context
        """

        let prompt = AgentTerminalPromptParser.parse(viewportText: viewport)
        #expect(prompt != nil)
        #expect(prompt?.title == "Switch model?")
        #expect(prompt?.details.count == 2)
        #expect(prompt?.canCancelWithEscape == true)
        #expect(prompt?.footerHint == "Enter to confirm · Esc to cancel")

        guard case let .numberedChoice(options, selectedIndex)? = prompt?.kind else {
            Issue.record("Expected numberedChoice prompt")
            return
        }
        #expect(selectedIndex == 0)
        #expect(options.count == 2)
        #expect(options[0].number == 1)
        #expect(options[0].label == "Yes, switch to Sonnet 5.5")
        #expect(options[0].isSelected == true)
        #expect(options[0].opensFreeTextInput == false)
        #expect(options[1].number == 2)
        #expect(options[1].label == "No, go back")
        #expect(options[1].isSelected == false)
    }

    @Test
    func ignoresClaudeSearchableModelPicker() {
        let viewport = """
        ────────────────────────────────────────────────────────
        Select model
        Your pick is the default for new sessions. For other models, use --model.

        Search models...

          1. Default (recommended)
        ❯ 2. Opus ✓
          3. Fable
          4. Sonnet
          5. Haiku
          6. Ferry GPT-6.2-Astra
        ↓ 107 more
        Enter to confirm · Esc to cancel
        """

        #expect(AgentTerminalPromptParser.parse(viewportText: viewport) == nil)
    }

    @Test
    func ignoresOrdinaryNumberedOutputWithoutFooter() {
        let viewport = """
        Here are the steps:
        1. Build the project
        2. Run the unit tests
        3. Commit and push
        """
        #expect(AgentTerminalPromptParser.parse(viewportText: viewport) == nil)
    }

    @Test
    func flagsFreeTextOptionInToolApprovalPrompt() {
        let viewport = """
        ──────────────────────────
        Do you want to proceed?
        ❯ 1. Yes
          2. Yes, and don't ask again
          3. Type here to tell Claude what to change

        Enter to confirm · Esc to cancel
        """
        let prompt = AgentTerminalPromptParser.parse(viewportText: viewport)
        guard case let .numberedChoice(options, selectedIndex)? = prompt?.kind else {
            Issue.record("Expected numberedChoice prompt")
            return
        }
        #expect(selectedIndex == 0)
        #expect(options.count == 3)
        #expect(options[2].opensFreeTextInput == true)
    }

    @Test
    func parsesAntigravityAskQuestionMultiLineWrappedPrompt() {
        let wideGap = String(repeating: " ", count: 95)
        let viewport = """
        ? 「定时任务管理页承接位置」与「Agent 一级入口」具体指哪一处？
        ? 左侧栏 Bots 区域去掉「会话历史」后的交互方式确认：

        Question
        ────────────────────────────────────────────────────────────────────────

        Question 1/2: 「定时任务管理页承接位置」与「Agent 一级入口」具体指哪一处？

        > 1. (Recommended) 两者都做：原有 Bot 独立窗口（侧栏定时任务页）与「设置 → Bots」共享同一套按 Bot 分组的定时任务管理页；同时顶部菜单栏「Agent →
          定时任务」和「设置 → Agent」都放一级入口直达该管理页
          2. 主窗口内嵌的 Bot 中心页（Inline Bot 页）里承接定时任务管理页，同时「顶部菜单栏 Agent」作为一级入口跳转过来
          3. 仅在「设置 → Bots」承接定时任务管理页，并在「设置 → Agent」放一级配置入口跳转过去
          4. Write-in...

          ↑/↓ Navigate · → Next · enter Select · esc Skip · ctrl+r Review
        esc to cancel\(wideGap)auto · Gemini Neon · xhigh · ⚑ 1 needs you · alt+[ agents
        """

        let prompt = AgentTerminalPromptParser.parse(viewportText: viewport)
        #expect(prompt != nil)
        #expect(prompt?.title == "Question 1/2: 「定时任务管理页承接位置」与「Agent 一级入口」具体指哪一处？")
        #expect(prompt?.details.isEmpty == true)
        #expect(prompt?.footerHint == "↑/↓ Navigate · → Next · enter Select · esc Skip · ctrl+r Review")
        #expect(prompt?.canCancelWithEscape == true)
        #expect(prompt?.navigationHints.canGoPrevious == false)
        #expect(prompt?.navigationHints.canGoNext == true)
        #expect(prompt?.navigationHints.canReview == true)
        #expect(prompt?.navigationHints.escapeSkipsQuestion == true)

        guard case let .numberedChoice(options, selectedIndex)? = prompt?.kind else {
            Issue.record("Expected numberedChoice prompt")
            return
        }
        #expect(selectedIndex == 0)
        #expect(options.count == 4)
        #expect(options[0].number == 1)
        #expect(options[0].isSelected == true)
        #expect(options[0].label == "(Recommended) 两者都做：原有 Bot 独立窗口（侧栏定时任务页）与「设置 → Bots」共享同一套按 Bot 分组的定时任务管理页；同时顶部菜单栏「Agent → 定时任务」和「设置 → Agent」都放一级入口直达该管理页")
        #expect(options[0].detail == nil)
        #expect(options[1].number == 2)
        #expect(options[2].number == 3)
        #expect(options[3].number == 4)
        #expect(options[3].label == "Write-in...")
        #expect(options[3].opensFreeTextInput == true)
    }

    @Test
    func parsesClaudeAskUserQuestionWithIndentedOptionDescriptions() {
        let viewport = """
        ────────────────────────────────────────────────────────
        Which deployment target should we update?

        ❯ 1. Production server
             Deploy directly to api.adeck.dev
          2. Staging environment
             Validate on staging before production
          3. Type something.

        Enter to select · ↑/↓ to navigate · Esc to cancel
        """

        let prompt = AgentTerminalPromptParser.parse(viewportText: viewport)
        #expect(prompt != nil)
        #expect(prompt?.title == "Which deployment target should we update?")

        guard case let .numberedChoice(options, selectedIndex)? = prompt?.kind else {
            Issue.record("Expected numberedChoice prompt")
            return
        }
        #expect(selectedIndex == 0)
        #expect(options.count == 3)
        #expect(options[0].label == "Production server")
        #expect(options[0].detail == "Deploy directly to api.adeck.dev")
        #expect(options[1].label == "Staging environment")
        #expect(options[1].detail == "Validate on staging before production")
        #expect(options[2].opensFreeTextInput == true)
    }

    @Test
    func parsesAntigravityMultiSelectAndPreviousNavigationPrompt() {
        let viewport = """
        ────────────────────────────────────────────────────────
        Question 2/2: Select all targets to
        include in the release?

        > 1. [x] macOS Desktop
          2. [ ] iOS Mobile
          3. [ ] Cloud Server

          ↑/↓ Navigate · ← Prev · space Toggle · enter Confirm · esc Skip · ctrl+r Review
        """

        let prompt = AgentTerminalPromptParser.parse(viewportText: viewport)
        #expect(prompt != nil)
        #expect(prompt?.title == "Question 2/2: Select all targets to include in the release?")
        #expect(prompt?.navigationHints.canGoPrevious == true)
        #expect(prompt?.navigationHints.canGoNext == false)
        #expect(prompt?.navigationHints.isMultiSelect == true)
        #expect(prompt?.navigationHints.canReview == true)

        guard case let .numberedChoice(options, selectedIndex)? = prompt?.kind else {
            Issue.record("Expected numberedChoice prompt")
            return
        }
        #expect(selectedIndex == 0)
        #expect(options.count == 3)
        #expect(options[0].label == "macOS Desktop")
        #expect(options[0].isChecked == true)
        #expect(options[1].label == "iOS Mobile")
        #expect(options[1].isChecked == false)
        #expect(prompt?.questionProgress == AgentTerminalPrompt.QuestionProgress(current: 2, total: 2))
    }

    @Test
    func derivesPrevNextAndMultiSelectWhenFooterTruncatedAndEnrichesFromQuestionPayload() {
        let viewport = """
        ────────────────────────────────────────────────────────
        Question 2/4: Which modules should we refine?

        > 1. □ Left Rail Bots
          2. ■ Visual Agent Prompts
          3. □ Settings
          4. 其他…

          ↑/↓ Navigate · enter Select · ctrl+r Review
        """

        let parsed = AgentTerminalPromptParser.parse(viewportText: viewport)
        #expect(parsed != nil)
        #expect(parsed?.questionProgress == AgentTerminalPrompt.QuestionProgress(current: 2, total: 4))
        #expect(parsed?.navigationHints.canGoPrevious == true)
        #expect(parsed?.navigationHints.canGoNext == true)
        #expect(parsed?.navigationHints.isMultiSelect == true)
        #expect(parsed?.navigationHints.canReview == true)

        guard case let .numberedChoice(options, _)? = parsed?.kind else {
            Issue.record("Expected numberedChoice prompt")
            return
        }
        #expect(options[0].isChecked == false)
        #expect(options[1].isChecked == true)
        #expect(options[3].opensFreeTextInput == true)

        // Even without checkbox glyphs or space-toggle footer text, transcript
        // question metadata enriches multi-select and Prev/Next accurately.
        let bareViewport = """
        ────────────────────────────────────────────────────────
        Question 3/4: Pick focus areas

        > 1. UI Polish
          2. Shortcuts
          3. Write-in...

          ↑/↓ Navigate · enter Select
        """
        let bareParsed = AgentTerminalPromptParser.parse(viewportText: bareViewport)
        #expect(bareParsed?.navigationHints.isMultiSelect == false)
        #expect(bareParsed?.navigationHints.canGoPrevious == true)
        #expect(bareParsed?.navigationHints.canGoNext == true)

        let fallbackQuestions = [
            AgentParsedQuestionItem(header: nil, question: "Q1", options: [], isMultiSelect: false),
            AgentParsedQuestionItem(header: nil, question: "Q2", options: [], isMultiSelect: false),
            AgentParsedQuestionItem(header: nil, question: "Pick focus areas", options: [], isMultiSelect: true),
            AgentParsedQuestionItem(header: nil, question: "Q4", options: [], isMultiSelect: false),
        ]
        let enriched = AgentTerminalPromptParser.enrichPrompt(bareParsed!, with: fallbackQuestions)
        #expect(enriched.navigationHints.isMultiSelect == true)
        #expect(enriched.navigationHints.canGoPrevious == true)
        #expect(enriched.navigationHints.canGoNext == true)
    }

    @Test
    func parsesReviewScreenAndPreservesSafeCtrlRExitOverCancelBar() {
        let wideGap = String(repeating: " ", count: 80)
        let agyReviewViewport = """
        ────────────────────────────────────────────────────────
        [Review]
        1. Scope: Visual Agent Prompts
        2. Mode: Multi-select confirm

          enter Submit All · ctrl+r Back
        esc to cancel\(wideGap)auto · Gemini Neon · xhigh
        """

        let parsed = AgentTerminalPromptParser.parse(viewportText: agyReviewViewport, expectingReview: true)
        #expect(parsed != nil)
        guard case let .review(summaryLines, canSubmitAll, exitUsesCtrlR)? = parsed?.kind else {
            Issue.record("Expected review prompt")
            return
        }
        #expect(canSubmitAll == true)
        #expect(exitUsesCtrlR == true)
        #expect(summaryLines.contains(where: { $0.contains("Scope: Visual Agent Prompts") }))

        let escBackReviewViewport = """
        ────────────────────────────────────────────────────────
        Review Answers
        1. Scope: Visual Agent Prompts
        enter Submit · esc Back
        """
        let escBackParsed = AgentTerminalPromptParser.parse(viewportText: escBackReviewViewport, expectingReview: true)
        guard case let .review(_, submitAll2, exitUsesCtrlR2)? = escBackParsed?.kind else {
            Issue.record("Expected review prompt with esc back")
            return
        }
        #expect(submitAll2 == true)
        #expect(exitUsesCtrlR2 == false)
    }

    @Test
    func detectsClaudeMultiQuestionFinalSubmitScreenAndIgnoresNormalPrompts() {
        let claudeSubmitViewport = """
        ────────────────────────────────────────────────────────────────────
        Ask   落地平台 ✓   执行方式 ✓   上下文 ✓   持久化 ✓   Submit

        落地平台: 先做 macOS（推荐）
        执行方式: 两者结合
        上下文: 自动带最近上下文（推荐）
        持久化: 临时但可重试（推荐）

        ❯ 1. Submit answers
          2. Cancel

        ↑/↓ to navigate · ←/→ to switch · enter to select · esc to cancel
        """

        #expect(
            AgentTerminalPromptParser.finalSubmitAction(in: claudeSubmitViewport)
                == .selectNumberedOption(targetIndex: 0, currentIndex: 0)
        )

        // If cursor is currently on Cancel, finalSubmitAction reports currentIndex = 1
        // so the runner moves up to Submit answers before pressing Enter.
        let claudeCursorOnCancel = claudeSubmitViewport
            .replacingOccurrences(of: "❯ 1. Submit answers", with: "  1. Submit answers")
            .replacingOccurrences(of: "  2. Cancel", with: "❯ 2. Cancel")
        #expect(
            AgentTerminalPromptParser.finalSubmitAction(in: claudeCursorOnCancel)
                == .selectNumberedOption(targetIndex: 0, currentIndex: 1)
        )

        // Antigravity Review screen still returns .pressEnter.
        let agyReviewViewport = """
        ────────────────────────────────────────────────────────
        [Review]
        1. Scope: Visual Agent Prompts

          enter Submit All · ctrl+r Back
        """
        #expect(AgentTerminalPromptParser.finalSubmitAction(in: agyReviewViewport) == .pressEnter)

        // Ordinary question prompts (with Type something / Other) must NEVER trigger auto-submit.
        let normalQuestionViewport = """
        ────────────────────────────────────────────────────────
        Ask   落地平台   执行方式   上下文   持久化   Submit

        这个 BTW 侧聊功能先做哪个平台？

        ❯ 1. 先做 macOS（推荐）
          2. macOS + iOS 一起做
          3. Type something.

        ↑/↓ to navigate · ←/→ to switch · enter to select · esc to cancel
        """
        #expect(AgentTerminalPromptParser.finalSubmitAction(in: normalQuestionViewport) == nil)

        // Ordinary tool approval / switch-model dialogs must NEVER trigger auto-submit.
        let approvalViewport = """
        ──────────────────────────
        Do you want to proceed?
        ❯ 1. Yes
          2. Yes, and don't ask again
          3. Type here to tell Claude what to change

        Enter to confirm · Esc to cancel
        """
        #expect(AgentTerminalPromptParser.finalSubmitAction(in: approvalViewport) == nil)
    }

    @Test
    func loadsClaudeSettingsAndGatewayModelsCatalog() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-drawer-claude-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let claudeDir = tempHome.appendingPathComponent(".claude", isDirectory: true)
        let cacheDir = claudeDir.appendingPathComponent("cache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let settings = """
        {
          "model": "claude-opus-5-5",
          "modelSettings": {
            "claude-fable-5-2": { "effortLevel": "high" },
            "claude-opus-5-5": { "effortLevel": "xhigh" }
          }
        }
        """
        try settings.write(
            to: claudeDir.appendingPathComponent("settings.json"),
            atomically: true,
            encoding: .utf8
        )

        let gatewayModels = """
        {
          "baseUrl": "http://127.0.0.1:8790",
          "fetchedAt": 1796311083558,
          "models": [
            { "id": "claude-gpt-6-2-astra", "display_name": "Ferry GPT-6.2-Astra" },
            { "id": "claude-gpt-6-2-sol", "display_name": "Ferry GPT-6.2-Sol" }
          ]
        }
        """
        try gatewayModels.write(
            to: cacheDir.appendingPathComponent("gateway-models.json"),
            atomically: true,
            encoding: .utf8
        )

        let catalog = AgentLiveModelCatalogLoader.loadClaudeCatalog(
            workingDirectory: nil,
            homeDirectory: tempHome
        )
        #expect(catalog.configuredModelID == "claude-opus-5-5")
        #expect(catalog.configuredEffort == .xhigh)
        #expect(catalog.primaryOptions.contains(where: { $0.id == "claude-opus-5-5" && $0.displayName == "Opus 5.5" }))
        #expect(catalog.primaryOptions.contains(where: { $0.id == "claude-fable-5-2" && $0.displayName == "Fable 5.2" }))
        #expect(catalog.gatewayOptions.count == 2)
        #expect(catalog.gatewayOptions.first?.displayName == "Ferry GPT-6.2-Astra")

        let jsonl = """
        {"type":"user","message":{"role":"user","content":"<command-name>/model</command-name>\\n<command-args>claude-opus-5-5</command-args>"}}
        {"type":"user","message":{"role":"user","content":"<local-command-stdout>Set model to `Opus 5.5` and saved as your default for new sessions</local-command-stdout>"}}
        {"type":"system","subtype":"local_command","content":"<command-name>/model</command-name>\\n<command-args>sonnet</command-args>"}
        {"type":"system","subtype":"local_command","content":"<local-command-stdout>Kept model as `Opus 5.5`</local-command-stdout>"}
        """
        let parsed = AgentLiveModelResolver.parseLatestClaudeTranscriptModel(fromJSONL: jsonl)
        #expect(parsed?.displayLabel == "Opus 5.5")
        #expect(parsed?.modelID == nil)

        let resolved = AgentLiveModelResolver.resolve(
            agentID: "claude",
            catalog: catalog,
            liveModel: nil,
            tokenUsageModel: nil,
            sessionFilePath: nil
        )
        #expect(resolved.modelID == "claude-opus-5-5")
        #expect(resolved.displayName == "Opus 5.5")
        #expect(resolved.effort == .xhigh)
    }

    @Test
    func loadsCodexModelsCacheAndConfig() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-drawer-codex-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let codexDir = tempHome.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)

        let config = """
        model = "ferry-gpt-6-1-sol"
        model_reasoning_effort = "high"
        """
        try config.write(
            to: codexDir.appendingPathComponent("config.toml"),
            atomically: true,
            encoding: .utf8
        )

        let cache = """
        {
          "models": [
            { "slug": "ferry-gpt-6-2-astra", "display_name": "Ferry GPT-6.2-Astra", "visibility": "list" },
            { "slug": "ferry-gpt-6-1-sol", "display_name": "Ferry GPT-6.1-Sol", "visibility": "list" },
            { "slug": "hidden-model", "display_name": "Hidden", "visibility": "hide" }
          ]
        }
        """
        try cache.write(
            to: codexDir.appendingPathComponent("models_cache.json"),
            atomically: true,
            encoding: .utf8
        )

        let catalog = AgentLiveModelCatalogLoader.loadCodexCatalog(homeDirectory: tempHome)
        #expect(catalog.configuredModelID == "ferry-gpt-6-1-sol")
        #expect(catalog.configuredEffort == .high)
        #expect(catalog.options.count == 2)
        #expect(!catalog.options.contains(where: { $0.id == "hidden-model" }))
    }

    @Test
    func hidesClaudeLocalSlashCommandRowsFromVisibleConversation() {
        let localCommandRows: [[String: Any]] = [
            [
                "type": "user",
                "message": [
                    "role": "user",
                    "content": "<command-name>/effort</command-name>\n<command-message>effort</command-message>\n<command-args>high</command-args>",
                ],
            ],
            [
                "type": "user",
                "message": [
                    "role": "user",
                    "content": "<local-command-stdout>Set effort level to high (saved as your default for new sessions)</local-command-stdout>",
                ],
            ],
            [
                "type": "user",
                "message": [
                    "role": "user",
                    "content": "<local-command-stdout>Turned on plan mode</local-command-stdout>",
                ],
            ],
            [
                "type": "user",
                "message": [
                    "role": "user",
                    "content": "<local-command-caveat>The command below was run directly in Claude Code</local-command-caveat>",
                ],
            ],
        ]

        for row in localCommandRows {
            #expect(JSONLTailer.visibleMessage(from: row) == nil)
        }

        let normalUserRow: [String: Any] = [
            "type": "user",
            "message": ["role": "user", "content": "Please refactor the drawer composer"],
        ]
        #expect(JSONLTailer.visibleMessage(from: normalUserRow)?.text == "Please refactor the drawer composer")

        let skillInvocationRow: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": "<command-message>build-macos-app</command-message>\n<command-name>/build-macos-app</command-name>",
            ],
        ]
        #expect(JSONLTailer.visibleMessage(from: skillInvocationRow)?.text == "/build-macos-app")

        let skillWithArgsRow: [String: Any] = [
            "type": "user",
            "message": [
                "role": "user",
                "content": "<command-message>deploy</command-message>\n<command-name>/deploy</command-name>\n<command-args>macos</command-args>",
            ],
        ]
        #expect(JSONLTailer.visibleMessage(from: skillWithArgsRow)?.text == "/deploy macos")
    }

    @Test
    func parsesFoldedYAMLAndQuotedSkillDescriptions() {
        let folded = """
        ---
        name: build-macos-app
        description: >-
          Compiles the Adeck macOS app (.app) on this machine.
          Handles the pinned Zig toolchain.
        ---
        # Title
        """
        #expect(
            ALSkillCatalog.firstDescriptionLine(fromContent: folded)
            == "Compiles the Adeck macOS app (.app) on this machine. Handles the pinned Zig toolchain."
        )

        let quoted = """
        ---
        name: ace-studio
        description: "How to drive the audio plugins ACE Studio hosts"
        ---
        """
        #expect(
            ALSkillCatalog.firstDescriptionLine(fromContent: quoted)
            == "How to drive the audio plugins ACE Studio hosts"
        )
    }

    @Test
    func detectsPermissionModeFromViewportAndTranscriptSignals() {
        #expect(
            AgentLivePermissionMode.detectFromViewport("❯ \n⏵⏵ bypass permissions on (shift+tab to cycle)")
            == .fullAccess
        )
        #expect(
            AgentLivePermissionMode.detectFromViewport("❯ \n⏸ plan mode on (shift+tab to cycle)")
            == .plan
        )
        #expect(
            AgentLivePermissionMode.detectFromViewport("❯ \n⏵⏵ accept edits on (shift+tab to cycle)")
            == .acceptEdits
        )
        #expect(
            AgentLivePermissionMode.detectFromViewport("❯ \n? for shortcuts")
            == .defaultMode
        )
        #expect(
            AgentLivePermissionMode.detectFromViewport("❯ \n? for shortcuts", explicitOnly: true)
            == nil
        )
        #expect(
            AgentLivePermissionMode.detectFromViewport("? for shortcuts        auto · Gemini 4 Neon · high", explicitOnly: true)
            == .defaultMode
        )
        #expect(
            AgentLivePermissionMode.detectFromViewport("? for shortcuts        plan · Gemini 4 Neon · high", explicitOnly: true)
            == .plan
        )
        #expect(
            AgentLivePermissionMode.detectFromViewport("? for shortcuts        accept-edits · Gemini 4 Neon · high", explicitOnly: true)
            == .acceptEdits
        )

        let jsonl = """
        {"type":"user","message":{"role":"user","content":"<command-name>/model</command-name>\\n<command-args>default</command-args>"}}
        {"type":"user","message":{"role":"user","content":"<local-command-stdout>Set model to `Opus 5.5 (default)` and saved as your default for new sessions</local-command-stdout>"}}
        {"type":"user","message":{"role":"user","content":"<local-command-stdout>Set effort level to max (this session only): Maximum capability</local-command-stdout>"}}
        {"type":"user","message":{"role":"user","content":"<local-command-stdout>Turned on plan mode</local-command-stdout>"}}
        """
        let signals = AgentLiveModelResolver.parseLatestClaudeTranscriptSignals(fromJSONL: jsonl)
        #expect(signals?.displayLabel == "Opus 5.5")
        #expect(signals?.effort == .max)
        #expect(signals?.permissionMode == .plan)
    }

    @Test
    func resolvesPerAgentComposerCapabilitiesAccurately() {
        let claude = AgentComposerCapabilities.forAgent("claude")
        #expect(claude.modelSwitching == .searchableCatalog)
        #expect(claude.effortSwitching == .directEffortCommand)
        #expect(claude.modeSwitching == .shiftTabCycle(
            modes: [.defaultMode, .acceptEdits, .plan, .fullAccess],
            planSlashFallback: true
        ))
        #expect(claude.skillPrefix == "/")

        let codex = AgentComposerCapabilities.forAgent("codex")
        #expect(codex.modelSwitching == .searchableCatalog)
        #expect(codex.effortSwitching == .modelReasoningFlag)
        #expect(codex.modeSwitching == .codexPlanAndPermissions)
        #expect(codex.skillPrefix == "$")

        for alias in ["traecli", "traex"] {
            let trae = AgentComposerCapabilities.forAgent(alias)
            #expect(trae.modelSwitching == .searchableCatalog)
            #expect(trae.effortSwitching == .modelReasoningFlag)
            #expect(trae.modeSwitching == .traecliDirectPermissions(
                modes: [.defaultMode, .acceptEdits, .plan, .fullAccess, .readOnly]
            ))
            #expect(trae.skillPrefix == "/")
        }

        for alias in ["cursor", "cursor-cli"] {
            let cursor = AgentComposerCapabilities.forAgent(alias)
            #expect(cursor.modelSwitching == .terminalPickerOnly(command: "/model"))
            #expect(cursor.effortSwitching == .unsupported)
            #expect(cursor.modeSwitching == .unsupported)
            #expect(cursor.skillPrefix == "/")
        }

        for alias in ["agy", "google-antigravity", "antigravity-cli"] {
            let agy = AgentComposerCapabilities.forAgent(alias)
            #expect(agy.modelSwitching == .terminalPickerOnly(command: "/model"))
            #expect(agy.effortSwitching == .unsupported)
            #expect(agy.modeSwitching == .shiftTabCycle(
                modes: [.defaultMode, .acceptEdits, .plan],
                planSlashFallback: true
            ))
            #expect(agy.skillPrefix == "/")
        }

        let unknown = AgentComposerCapabilities.forAgent("some-other-agent")
        #expect(unknown.modelSwitching == .unsupported)
        #expect(unknown.effortSwitching == .unsupported)
        #expect(unknown.modeSwitching == .unsupported)
        #expect(unknown.skillPrefix == nil)
    }

    @Test
    func loadsTraeCliCatalogAndPerModelReasoningLevels() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-drawer-trae-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let traeDir = tempHome.appendingPathComponent(".trae", isDirectory: true)
        let cliDir = traeDir.appendingPathComponent("cli", isDirectory: true)
        try FileManager.default.createDirectory(at: cliDir, withIntermediateDirectories: true)

        let toml = """
        model = "GPT-6.2-Astra"
        model_reasoning_effort = "xhigh"
        """
        try toml.write(
            to: traeDir.appendingPathComponent("traecli.toml"),
            atomically: true,
            encoding: .utf8
        )

        let cache = """
        {
          "models": [
            {
              "slug": "GPT-6.2-Astra",
              "display_name": "GPT-6.2-Astra",
              "visibility": "list",
              "supported_reasoning_levels": [
                { "effort": "low" },
                { "effort": "medium" },
                { "effort": "high" },
                { "effort": "xhigh" }
              ]
            },
            {
              "slug": "Seed-Evolving",
              "display_name": "Seed-Evolving",
              "visibility": "list",
              "supported_reasoning_levels": []
            }
          ]
        }
        """
        try cache.write(
            to: cliDir.appendingPathComponent("models_cache.json"),
            atomically: true,
            encoding: .utf8
        )

        let catalog = AgentLiveModelCatalogLoader.loadTraeCliCatalog(homeDirectory: tempHome)
        #expect(catalog.configuredModelID == "GPT-6.2-Astra")
        #expect(catalog.configuredEffort == .xhigh)
        #expect(catalog.options.count == 2)
        #expect(catalog.matchingOption(for: "GPT-6.2-Astra")?.supportedEfforts == [.low, .medium, .high, .xhigh])
        #expect(catalog.matchingOption(for: "Seed-Evolving")?.supportedEfforts == [])
    }

    @Test
    func loadsCursorCliConfigAndResolvesDisplayModelName() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-drawer-cursor-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let cursorDir = tempHome.appendingPathComponent(".cursor", isDirectory: true)
        try FileManager.default.createDirectory(at: cursorDir, withIntermediateDirectories: true)

        let config = """
        {
          "version": 1,
          "model": {
            "modelId": "gemini-4-neon-high",
            "displayModelId": "gemini-4-neon",
            "displayName": "Gemini 4 Neon 300K High",
            "displayNameShort": "Gemini 4 Neon"
          }
        }
        """
        try config.write(
            to: cursorDir.appendingPathComponent("cli-config.json"),
            atomically: true,
            encoding: .utf8
        )

        let catalog = AgentLiveModelCatalogLoader.loadCursorCatalog(homeDirectory: tempHome)
        #expect(catalog.configuredModelID == "gemini-4-neon")
        #expect(catalog.configuredDisplayName == "Gemini 4 Neon")
        #expect(catalog.options.map(\.id) == ["gemini-4-neon"])
        #expect(catalog.options.first?.displayName == "Gemini 4 Neon")

        let resolved = AgentLiveModelResolver.resolve(
            agentID: "cursor",
            catalog: catalog,
            liveModel: "gemini-4-neon-high",
            tokenUsageModel: nil,
            sessionFilePath: nil
        )
        #expect(resolved.modelID == "gemini-4-neon-high")
        #expect(resolved.displayName == "Gemini 4 Neon")
        #expect(resolved.effort == nil)
        #expect(resolved.permissionMode == nil)
    }

    @Test
    func parsesCodexAndTraeCliRolloutTurnContextAndViewportModes() {
        let rolloutJSONL = """
        {"type":"turn_context","payload":{"model":"ferry-gpt-6-1-sol","effort":"medium","approval_policy":"on-request","sandbox_policy":{"type":"workspace-write"}}}
        {"type":"turn_context","payload":{"model":"ferry-gpt-6-2-astra","effort":"xhigh","approval_policy":"never","sandbox_policy":{"type":"danger-full-access"},"collaboration_mode":{"mode":"default","settings":{"model":"ferry-gpt-6-2-astra","reasoning_effort":"xhigh"}}}}
        """
        let signals = AgentLiveModelResolver.parseLatestCodexLikeTranscriptSignals(fromJSONL: rolloutJSONL)
        #expect(signals?.modelID == "ferry-gpt-6-2-astra")
        #expect(signals?.effort == .xhigh)
        #expect(signals?.permissionMode == .fullAccess)

        let planJSONL = """
        {"type":"turn_context","payload":{"model":"GPT-6.2-Astra","effort":"high","approval_policy":"on-request","collaboration_mode":{"mode":"plan"}}}
        """
        let planSignals = AgentLiveModelResolver.parseLatestCodexLikeTranscriptSignals(fromJSONL: planJSONL)
        #expect(planSignals?.modelID == "GPT-6.2-Astra")
        #expect(planSignals?.effort == .high)
        #expect(planSignals?.permissionMode == .plan)

        #expect(AgentLivePermissionMode.detectFromViewport("› \n  permissions: YOLO mode") == .fullAccess)
        #expect(AgentLivePermissionMode.detectFromViewport("› \n  Workspace Edit (shift+tab to switch)") == .defaultMode)
        #expect(AgentLivePermissionMode.detectFromViewport("› \n  Auto Mode (shift+tab to switch)") == .acceptEdits)
        #expect(AgentLivePermissionMode.detectFromViewport("› \n  Full Access (shift+tab to switch)") == .fullAccess)
        #expect(AgentLivePermissionMode.detectFromViewport("› \n  Plan on (shift+tab to switch)") == .plan)
        #expect(AgentLivePermissionMode.detectFromViewport("› \n  Read Only (shift+tab to switch)") == .readOnly)
    }

    @Test
    func buildsAgentSpecificEffortSwitchCommands() {
        #expect(
            AgentLiveComposerCatalog.effortSwitchCommand(
                for: "claude",
                effort: .high,
                activeModelID: "claude-opus-5-5"
            ) == "/effort high"
        )
        #expect(
            AgentLiveComposerCatalog.effortSwitchCommand(
                for: "codex",
                effort: .xhigh,
                activeModelID: "ferry-gpt-6-2-astra"
            ) == "/model ferry-gpt-6-2-astra --reasoning=xhigh"
        )
        #expect(
            AgentLiveComposerCatalog.effortSwitchCommand(
                for: "traecli",
                effort: .medium,
                activeModelID: "GPT-6.2-Astra"
            ) == "/model GPT-6.2-Astra --reasoning=medium"
        )
        #expect(
            AgentLiveComposerCatalog.effortSwitchCommand(
                for: "codex",
                effort: .high,
                activeModelID: nil
            ) == nil
        )
        #expect(
            AgentLiveComposerCatalog.effortSwitchCommand(
                for: "cursor",
                effort: .high,
                activeModelID: "gemini-4-neon-high"
            ) == nil
        )
    }

    @Test
    func loadsGeminiAndOpenCodeCatalogsFromLocalConfig() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-drawer-gemini-opencode-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let geminiDir = tempHome.appendingPathComponent(".gemini", isDirectory: true)
        try FileManager.default.createDirectory(at: geminiDir, withIntermediateDirectories: true)
        try """
        {
          "model": { "name": "gemini-3-pro-preview" }
        }
        """.write(
            to: geminiDir.appendingPathComponent("settings.json"),
            atomically: true,
            encoding: .utf8
        )

        let geminiCatalog = AgentLiveModelCatalogLoader.load(
            agentID: "gemini",
            workingDirectory: nil,
            homeDirectory: tempHome
        )
        #expect(geminiCatalog.configuredModelID == "gemini-3-pro-preview")
        #expect(geminiCatalog.options.first?.id == "gemini-3-pro-preview")
        #expect(geminiCatalog.options.contains(where: { $0.id == "gemini-2.5-pro" }))

        let openCodeDir = tempHome
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: openCodeDir, withIntermediateDirectories: true)
        try """
        {
          "model": "anthropic/claude-sonnet-4-5",
          "small_model": "openai/gpt-5-mini",
          "provider": {
            "openai": {
              "models": {
                "gpt-5.4": { "name": "GPT-5.4" }
              }
            }
          }
        }
        """.write(
            to: openCodeDir.appendingPathComponent("opencode.json"),
            atomically: true,
            encoding: .utf8
        )

        let openCodeCatalog = AgentLiveModelCatalogLoader.load(
            agentID: "openCode",
            workingDirectory: nil,
            homeDirectory: tempHome
        )
        #expect(openCodeCatalog.configuredModelID == "anthropic/claude-sonnet-4-5")
        #expect(openCodeCatalog.primaryOptions.contains(where: { $0.id == "anthropic/claude-sonnet-4-5" }))
        #expect(openCodeCatalog.primaryOptions.contains(where: { $0.id == "openai/gpt-5-mini" }))
        #expect(openCodeCatalog.gatewayOptions.contains(where: {
            $0.id == "openai/gpt-5.4" && $0.displayName == "GPT-5.4"
        }))
    }

    @Test("attachment store resolves macOS file-reference URLs and NSFilenamesPboardType from pasteboard")
    func attachmentStoreResolvesFileReferenceAndLegacyFilenamesPasteboard() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-composer-paste-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sampleFile = tempDir.appendingPathComponent("notes sample.txt")
        try "hello".write(to: sampleFile, atomically: true, encoding: .utf8)

        let refURL = try #require((sampleFile as NSURL).fileReferenceURL())
        let resolved = try #require(AgentComposerAttachmentStore.resolveExistingFileURL(refURL))
        #expect(resolved.standardizedFileURL.path == sampleFile.standardizedFileURL.path)

        let refPasteboard = NSPasteboard.withUniqueName()
        refPasteboard.clearContents()
        refPasteboard.setString(refURL.absoluteString, forType: .fileURL)
        let fromRefPB = AgentComposerAttachmentStore.fileURLs(from: refPasteboard)
        #expect(fromRefPB.count == 1)
        #expect(fromRefPB[0].path == sampleFile.standardizedFileURL.path)

        let legacyPasteboard = NSPasteboard.withUniqueName()
        legacyPasteboard.clearContents()
        legacyPasteboard.setPropertyList(
            [sampleFile.path],
            forType: NSPasteboard.PasteboardType("NSFilenamesPboardType")
        )
        let fromLegacyPB = AgentComposerAttachmentStore.fileURLs(from: legacyPasteboard)
        #expect(fromLegacyPB.count == 1)
        #expect(fromLegacyPB[0].path == sampleFile.standardizedFileURL.path)

        let attachment = AgentComposerAttachmentStore.attachment(for: fromLegacyPB[0], workingDirectory: tempDir.path)
        let prompt = AgentComposerAttachmentFormatter.composePrompt(
            text: "",
            attachments: [attachment],
            workingDirectory: tempDir.path
        )
        #expect(prompt == "@\"notes sample.txt\"")
    }

    @MainActor
    @Test("shared AgentComposerController manages attachments, triggers, history, and session persistence")
    func sharedComposerControllerManagesAttachmentsTriggersHistoryAndPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-shared-composer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileA = tempDir.appendingPathComponent("alpha.swift")
        try "let a = 1".write(to: fileA, atomically: true, encoding: .utf8)

        let sessionA = "shared-ctrl-a-\(UUID().uuidString)"
        let sessionB = "shared-ctrl-b-\(UUID().uuidString)"
        let controller = AgentComposerController()
        var draft = ""
        let draftBinding = Binding(get: { draft }, set: { draft = $0 })

        // Bind session A (like AdeckDaemonComposerView / AgentDrawerComposerView), attach file, and verify payload.
        controller.bind(
            agentID: "adeck-daemon",
            sessionID: sessionA,
            workingDirectory: tempDir.path,
            persistsDraft: false
        )
        controller.attachFileURLs([fileA])
        #expect(controller.attachments.count == 1)
        #expect(controller.hasSubmittableContent(draftText: draft))
        let composed = controller.composePayload(draftText: "check this")
        #expect(composed.trimmedText == "check this")
        #expect(composed.payload.contains("@alpha.swift"))
        #expect(composed.payload.contains("check this"))

        // Switching to session B isolates attachments; switching back restores session A's attachments.
        controller.bind(
            agentID: "adeck-daemon",
            sessionID: sessionB,
            workingDirectory: tempDir.path,
            persistsDraft: false
        )
        controller.restorePersistedState(draftText: draftBinding, focusAfterRestore: true)
        #expect(controller.attachments.isEmpty)
        #expect(controller.focusInputTrigger == 1)

        controller.bind(
            agentID: "adeck-daemon",
            sessionID: sessionA,
            workingDirectory: tempDir.path,
            persistsDraft: false
        )
        controller.restorePersistedState(draftText: draftBinding, focusAfterRestore: false)
        #expect(controller.attachments.count == 1)

        // Record sent clears draft & attachments and populates history recall.
        draft = "first prompt"
        controller.recordSentAndClear(trimmedText: "first prompt", draftText: draftBinding)
        #expect(draft.isEmpty)
        #expect(controller.attachments.isEmpty)
        #expect(controller.handleHistoryUp(draftText: draftBinding))
        #expect(draft == "first prompt")
        #expect(controller.handleHistoryDown(draftText: draftBinding))
        #expect(draft.isEmpty)

        // Slash triggers respect allowSlashCommands while @ file completions work across both modes.
        controller.workspaceFiles = ["Sources/Alpha.swift", "README.md"]
        draft = "/help"
        controller.updateInlineTrigger(
            text: draft,
            caret: (draft as NSString).length,
            allowSlashCommands: false,
            skillPrefix: nil,
            onNeedSkills: nil
        )
        #expect(controller.activeTrigger == nil)

        controller.updateInlineTrigger(
            text: draft,
            caret: (draft as NSString).length,
            allowSlashCommands: true,
            skillPrefix: nil,
            onNeedSkills: nil
        )
        #expect(controller.activeTrigger != nil)

        draft = "inspect @Alp"
        controller.updateInlineTrigger(
            text: draft,
            caret: (draft as NSString).length,
            allowSlashCommands: false,
            skillPrefix: nil,
            onNeedSkills: nil
        )
        let items = controller.completionItems(
            allowSlashCommands: false,
            skillPrefix: nil,
            availableSkills: []
        )
        #expect(items.count == 1)
        controller.acceptSelectedCompletion(items: items, draftText: draftBinding)
        #expect(draft == "inspect @Sources/Alpha.swift ")
        #expect(controller.activeTrigger == nil)

        controller.cancelTasks()
    }

    @MainActor
    @Test("AgentComposerTextInput preserves CJK IME marked text across SwiftUI updates and commits cleanly")
    func composerTextInputPreservesCJKIMEMarkedTextAcrossUpdates() throws {
        var draft = ""
        var height: CGFloat = 34
        var isFocused = false
        var isComposing = false
        var caret = 0
        var requestedCaret: Int?

        let makeInput = {
            AgentComposerTextInput(
                text: Binding(get: { draft }, set: { draft = $0 }),
                measuredHeight: Binding(get: { height }, set: { height = $0 }),
                isFocused: Binding(get: { isFocused }, set: { isFocused = $0 }),
                isComposingIME: Binding(get: { isComposing }, set: { isComposing = $0 }),
                caretUTF16: Binding(get: { caret }, set: { caret = $0 }),
                requestedCaretUTF16: Binding(get: { requestedCaret }, set: { requestedCaret = $0 }),
                focusRequestTrigger: 0,
                isDark: true,
                isCompletionActive: false,
                onSubmit: { _ in },
                onCompletionMove: { _ in },
                onCompletionAccept: {},
                onCompletionDismiss: {},
                onHistoryUp: { false },
                onHistoryDown: { false },
                onPasteImageData: { _ in },
                onPasteFileURLs: { _ in }
            )
        }

        let input = makeInput()
        let coordinator = input.makeCoordinator()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 34))
        let textView = AgentComposerTextInput.makeConfiguredTextView(
            frame: NSRect(x: 0, y: 0, width: 320, height: 34),
            isDark: true,
            coordinator: coordinator
        )
        scrollView.documentView = textView
        window.contentView = scrollView
        window.makeFirstResponder(textView)

        coordinator.textView = textView
        coordinator.lastSyncedText = draft
        coordinator.lastIsDark = true

        // Begin Chinese Pinyin IME composition ("ni'hao").
        textView.setMarkedText(
            "ni'hao",
            selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        #expect(textView.hasMarkedText())
        #expect(textView.string == "ni'hao")
        #expect(draft.isEmpty)

        // Simulate repeated SwiftUI re-renders during active IME composition (e.g. live agent streaming).
        makeInput().applyState(to: textView, coordinator: coordinator)
        #expect(textView.hasMarkedText())
        #expect(textView.string == "ni'hao")
        #expect(draft.isEmpty)

        // Commit Chinese text ("你好") from IME.
        textView.insertText("你好", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!textView.hasMarkedText())
        #expect(textView.string == "你好")
        #expect(draft == "你好")
        #expect(coordinator.lastSyncedText == "你好")

        // External draft clear (e.g. after sending) clears the AppKit text view.
        draft = ""
        makeInput().applyState(to: textView, coordinator: coordinator)
        #expect(textView.string == "")
        #expect(coordinator.lastSyncedText == "")
    }

    @Test
    func draftRestorationRecoversOriginalTextAndAttachmentsAfterSendFailure() {
        let imgA = AgentComposerAttachment(
            kind: .image(url: URL(fileURLWithPath: "/tmp/pasted-a.png"), annotationPrompt: nil)
        )
        let fileB = AgentComposerAttachment(
            kind: .file(url: URL(fileURLWithPath: "/tmp/file-b.swift"), displayPath: "file-b.swift")
        )

        // Normal rollback when composer is empty after optimistic clear: exact restoration.
        let exact = AgentComposerDraftRestoration.restore(
            originalDraft: "你好啊",
            originalAttachments: [imgA, fileB],
            currentDraft: "",
            currentAttachments: []
        )
        #expect(exact.draftText == "你好啊")
        #expect(exact.attachments.map(\.fileURL) == [imgA.fileURL, fileB.fileURL])

        // Async rollback after user already began typing a new draft: preserve both and deduplicate attachments.
        let merged = AgentComposerDraftRestoration.restore(
            originalDraft: "第一句",
            originalAttachments: [imgA],
            currentDraft: "补充内容",
            currentAttachments: [imgA, fileB]
        )
        #expect(merged.draftText == "第一句\n补充内容")
        #expect(merged.attachments.map(\.fileURL) == [imgA.fileURL, fileB.fileURL])
    }

    @MainActor
    @Test("Antigravity slash commands expose /grill-me, rank prefix & fuzzy queries, deduplicate skills, and exceed old 12-item cap")
    func antigravitySlashCommandsExposeGrillMeAndRankCompletions() {
        for alias in ["agy", "google-antigravity", "antigravity-cli", "googleantigravity"] {
            let defaults = AgentComposerSlashCommand.defaults(for: alias)
            let names = defaults.map(\.name)
            #expect(names.count > 12)
            #expect(names.prefix(3).contains("grill-me"))
            #expect(names.contains("goal"))
            #expect(names.contains("boost"))
            #expect(names.contains("teamwork"))
            #expect(names.contains("swarm"))
            #expect(names.contains("usage"))
            #expect(!names.contains("status"))

            let grillMe = defaults.first(where: { $0.name == "grill-me" })
            #expect(grillMe?.insertsSpace == true)
        }

        let controller = AgentComposerController()
        controller.bind(
            agentID: "agy",
            sessionID: "session-\(UUID().uuidString)",
            workingDirectory: nil,
            persistsDraft: false
        )

        let skills = [
            ALSkill(name: "grill-me", description: "Duplicate skill name should be deduplicated", path: "/tmp/grill-me/SKILL.md", scope: "workspace"),
            ALSkill(name: "build-macos-app", description: "Compile the macOS app bundle", path: "/tmp/build-macos-app/SKILL.md", scope: "workspace"),
            ALSkill(name: "deploy", description: "Deploy Adeck targets", path: "/tmp/deploy/SKILL.md", scope: "workspace"),
        ]

        // Empty `/` query includes both Antigravity commands and workspace skills past the old 12-item truncation.
        var draft = "/"
        let draftBinding = Binding(get: { draft }, set: { draft = $0 })
        controller.updateInlineTrigger(
            text: draft,
            caret: 1,
            allowSlashCommands: true,
            skillPrefix: "/",
            onNeedSkills: nil
        )
        let allItems = controller.completionItems(
            allowSlashCommands: true,
            skillPrefix: "/",
            availableSkills: skills
        )
        #expect(allItems.count > 12)
        #expect(allItems.filter { $0.title == "/grill-me" }.count == 1)
        #expect(allItems.contains(where: { $0.title == "/build-macos-app" }))
        #expect(allItems.contains(where: { $0.title == "/deploy" }))

        // Prefix query `/gr` ranks `/grill-me` first and inserts `/grill-me ` on acceptance.
        draft = "/gr"
        controller.updateInlineTrigger(
            text: draft,
            caret: 3,
            allowSlashCommands: true,
            skillPrefix: "/",
            onNeedSkills: nil
        )
        let prefixItems = controller.completionItems(
            allowSlashCommands: true,
            skillPrefix: "/",
            availableSkills: skills
        )
        #expect(prefixItems.first?.title == "/grill-me")
        controller.completionSelectedIndex = 0
        controller.acceptSelectedCompletion(items: prefixItems, draftText: draftBinding)
        #expect(draft == "/grill-me ")

        // Fuzzy subsequence query `/gm` also finds `/grill-me`.
        draft = "/gm"
        controller.updateInlineTrigger(
            text: draft,
            caret: 3,
            allowSlashCommands: true,
            skillPrefix: "/",
            onNeedSkills: nil
        )
        let fuzzyItems = controller.completionItems(
            allowSlashCommands: true,
            skillPrefix: "/",
            availableSkills: skills
        )
        #expect(fuzzyItems.first?.title == "/grill-me")
    }

    @Test
    @MainActor
    func atMentionListsBotsBeforeWorkspaceFilesAndInsertsBotHandle() {
        let controller = AgentComposerController()
        controller.workspaceFiles = [
            "Sources/AssistantHelper.swift",
            "README.md",
            "Sources/CoderView.swift",
        ]
        let bots = [
            AgentComposerBotMention(
                id: "assistant",
                handle: "assistant",
                title: "General Assistant",
                subtitle: "General Assistant · All-purpose coordinator"
            ),
            AgentComposerBotMention(
                id: "coder",
                handle: "coder",
                title: "Software Engineer",
                subtitle: "Software Engineer · Writes code"
            ),
            AgentComposerBotMention(
                id: "ops-custom",
                handle: "Release Bot",
                title: "Release Bot",
                subtitle: "Handles releases"
            ),
        ]

        var draft = "@"
        let draftBinding = Binding(get: { draft }, set: { draft = $0 })
        controller.updateInlineTrigger(
            text: draft,
            caret: 1,
            allowSlashCommands: false,
            skillPrefix: "/",
            onNeedSkills: nil
        )
        let allItems = controller.completionItems(
            allowSlashCommands: false,
            skillPrefix: "/",
            availableSkills: [],
            availableBots: bots
        )
        // Bots must always come before workspace files.
        #expect(allItems.count == 6)
        #expect(allItems[0].isBot)
        #expect(allItems[1].isBot)
        #expect(allItems[2].isBot)
        #expect(allItems[3].isFile)
        #expect(allItems[4].isFile)
        #expect(allItems[5].isFile)
        #expect(allItems[0].title == "@assistant")

        // Filtered query `@cod` puts matching Bot first, matching file second.
        draft = "@cod"
        controller.updateInlineTrigger(
            text: draft,
            caret: 4,
            allowSlashCommands: false,
            skillPrefix: "/",
            onNeedSkills: nil
        )
        let filtered = controller.completionItems(
            allowSlashCommands: false,
            skillPrefix: "/",
            availableSkills: [],
            availableBots: bots
        )
        #expect(filtered.count == 2)
        #expect(filtered[0].isBot)
        #expect(filtered[0].title == "@coder")
        #expect(filtered[1].isFile)
        #expect(filtered[1].title == "CoderView.swift")

        // Accepting the selected bot inserts `@coder `.
        controller.completionSelectedIndex = 0
        controller.acceptSelectedCompletion(items: filtered, draftText: draftBinding)
        #expect(draft == "@coder ")

        // Bot handle containing whitespace is quoted cleanly on insertion.
        draft = "@rel"
        controller.updateInlineTrigger(
            text: draft,
            caret: 4,
            allowSlashCommands: false,
            skillPrefix: "/",
            onNeedSkills: nil
        )
        let spaced = controller.completionItems(
            allowSlashCommands: false,
            skillPrefix: "/",
            availableSkills: [],
            availableBots: bots
        )
        #expect(spaced.first?.insertionText == "@\"Release Bot\" ")
    }

    @Test("AgentTerminalPromptParser parses Cursor unnumbered checkboxes, Codex/TraeCLI footers & unanswered submit, Gemini Review, and preflight guards")
    func parsesCursorCodexGeminiPromptsAndPreflightRefusesUnsafePTYAgents() throws {
        // 1. Cursor CLI `ask-question-form.tsx` unnumbered checkboxes (multi-select + inline Other:)
        let cursorViewport = """
        Clarifying Questions
        Question 1 of 2
        1. Which platforms should we update? (multi-select)
          › [ ] macOS
            [x] iOS
            [ ] Other: (type to answer)
        ↑/↓ option · ←/→ question · Space select · Enter next/submit · Esc to skip
        """
        let cursorPrompt = try #require(AgentTerminalPromptParser.parse(viewportText: cursorViewport))
        #expect(cursorPrompt.questionProgress == .init(current: 1, total: 2))
        #expect(cursorPrompt.navigationHints.isMultiSelect == true)
        #expect(cursorPrompt.navigationHints.canGoNext == true)
        #expect(cursorPrompt.navigationHints.escapeSkipsQuestion == true)
        if case let .numberedChoice(options, selectedIndex) = cursorPrompt.kind {
            #expect(options.count == 3)
            #expect(selectedIndex == 0)
            #expect(options[0].label == "macOS")
            #expect(options[0].isChecked == false)
            #expect(options[1].label == "iOS")
            #expect(options[1].isChecked == true)
            #expect(options[2].opensFreeTextInput == true)
            #expect(AgentTerminalPromptParser.freeTextOptionNeedsEnterToOpen(options[2].label) == false)
        } else {
            Issue.record("Expected numberedChoice for Cursor CLI checkbox prompt")
        }

        // Cursor single-select omits `(multi-select)` even though `[ ]` checkboxes are shown.
        let cursorSingleViewport = """
        Clarifying Questions
        Question 1 of 1
        1. Pick deployment target
          › [ ] Staging
            [ ] Production
        ↑/↓ option · ←/→ question · Space select · Enter next/submit · Esc to skip
        """
        let cursorSingle = try #require(AgentTerminalPromptParser.parse(viewportText: cursorSingleViewport))
        #expect(cursorSingle.navigationHints.isMultiSelect == false)

        // 2. Codex / TraeCLI `request_user_input` footer + `None of the above` + unanswered confirm
        let codexViewport = """
        Question 1/2 (1 unanswered)
        Which database engine should we use?
        ❯ 1. SQLite
          2. PostgreSQL
          3. None of the above
        enter to submit answer · esc to dismiss
        """
        let codexPrompt = try #require(AgentTerminalPromptParser.parse(viewportText: codexViewport))
        #expect(codexPrompt.questionProgress == .init(current: 1, total: 2))
        if case let .numberedChoice(options, selectedIndex) = codexPrompt.kind {
            #expect(options.count == 3)
            #expect(selectedIndex == 0)
            #expect(options[2].opensFreeTextInput == true)
            #expect(AgentTerminalPromptParser.freeTextOptionNeedsEnterToOpen(options[2].label) == true)
        } else {
            Issue.record("Expected numberedChoice for Codex request_user_input")
        }
        #expect(AgentTerminalPromptParser.finalSubmitAction(in: codexViewport) == nil)

        let codexUnansweredConfirm = """
        ────────────────────────────────────────
        Submit with 1 unanswered?
        enter to submit all · esc to cancel
        """
        #expect(AgentTerminalPromptParser.finalSubmitAction(in: codexUnansweredConfirm) == .pressEnter)

        // 3. Gemini CLI multi-question Review & Submit confirmation screen
        let geminiReview = """
        ────────────────────────────────────────
        Review your answers
        Tests: Yes
        Branch: main
        Press Enter to submit · Esc to cancel
        """
        #expect(AgentTerminalPromptParser.finalSubmitAction(in: geminiReview) == .pressEnter)

        // 4. Preflight safety guard refuses blind PTY replay for OpenCode & unknown unrecognized CLIs
        #expect(AgentSessionActions.preflightTerminalQuestionSupport(
            agentID: "opencode",
            viewportText: "Confirm · Enter to submit"
        ) == "question_terminal_required")
        #expect(AgentSessionActions.preflightTerminalQuestionSupport(
            agentID: "custom-unknown-cli",
            viewportText: "some unrecognized custom tui"
        ) == "question_terminal_required")
        #expect(AgentSessionActions.preflightTerminalQuestionSupport(
            agentID: "codex",
            viewportText: codexViewport
        ) == nil)
        #expect(AgentSessionActions.preflightTerminalQuestionSupport(
            agentID: "cursor",
            viewportText: cursorViewport
        ) == nil)

        // 5. Status-bar timer/spinner tick on the same question must NOT count as a transition.
        let q1Tick1 = """
        Question 1/2
        Pick DB engine?
        ❯ 1. SQLite
          2. PostgreSQL
        enter to submit answer · 12s
        """
        let q1Tick2 = """
        Question 1/2
        Pick DB engine?
        ❯ 1. SQLite
          2. PostgreSQL
        enter to submit answer · 13s
        """
        let q2Screen = """
        Question 2/2
        Enable WAL mode?
        ❯ 1. Yes
          2. No
        enter to submit answer · 13s
        """
        let pQ1Tick1 = AgentTerminalPromptParser.parse(viewportText: q1Tick1)
        let pQ1Tick2 = AgentTerminalPromptParser.parse(viewportText: q1Tick2)
        let pQ2 = AgentTerminalPromptParser.parse(viewportText: q2Screen)
        #expect(AgentTerminalPromptParser.hasPromptTransitioned(
            from: pQ1Tick1,
            previousScreen: q1Tick1,
            to: pQ1Tick2,
            currentScreen: q1Tick2,
            expectedNextQuestion: 2
        ) == false)
        #expect(AgentTerminalPromptParser.hasPromptTransitioned(
            from: pQ1Tick1,
            previousScreen: q1Tick1,
            to: pQ2,
            currentScreen: q2Screen,
            expectedNextQuestion: 2
        ) == true)

        // 6. AgentQuestionToolParser mirrors AdeckDaemon cross-agent schemas
        let parsedCrossAgent = AgentQuestionToolParser.parse(arguments: [
            "questions": [
                [
                    "prompt": "Select targets",
                    "allowMultiple": true,
                    "options": [["label": "macOS"], ["label": "iOS"]],
                ],
                [
                    "question": "Run tests?",
                    "type": "yesno",
                ],
            ]
        ])
        #expect(parsedCrossAgent.count == 2)
        #expect(parsedCrossAgent[0].isMultiSelect == true)
        #expect(parsedCrossAgent[1].options.map(\.label) == ["Yes", "No"])
    }
}
