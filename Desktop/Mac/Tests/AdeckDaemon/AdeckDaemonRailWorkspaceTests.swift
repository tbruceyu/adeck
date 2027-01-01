import AdeckHUD
import AppKit
import Foundation
import Testing
@testable import Adeck

@Suite("AdeckDaemon Rail Workspace")
@MainActor
struct AdeckDaemonRailWorkspaceTests {
    private func makeDefaults() -> UserDefaults {
        let suiteName = "dev.adeck.tests.adeck-daemon-rail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    private func makeSummary(
        id: String,
        title: String? = nil,
        workspacePath: String? = "/Users/demo/Projects/agentic-tty",
        channelKind: String? = "mac_client",
        executorID: String? = "codex",
        activeRunState: AdeckDaemonRunState? = nil,
        updatedAt: String? = "2026-12-19T10:00:00Z",
        agentID: String? = nil,
        channelID: String? = nil,
        sessionKey: String? = nil
    ) -> AdeckDaemonConversationSummary {
        AdeckDaemonConversationSummary(
            id: id,
            deviceID: "local",
            title: title,
            preview: workspacePath,
            messageCount: 2,
            hasActiveRun: activeRunState?.isActive == true,
            activeRunState: activeRunState,
            adeckDaemonProjectID: nil,
            pinned: false,
            createdAt: updatedAt,
            updatedAt: updatedAt,
            channelKind: channelKind,
            workspacePath: workspacePath,
            executorID: executorID,
            targetID: "local",
            coordinatorCLISessionID: "cli-\(id)",
            agentID: agentID,
            channelID: channelID,
            sessionKey: sessionKey
        )
    }

    private func makeDispatch(
        id: String,
        sessionID: String,
        state: String = "running",
        tmuxSession: String? = "sa-disp-1",
        targetID: String = "local"
    ) throws -> AdeckDaemonClient.DaemonDispatch {
        let json: [String: Any] = [
            "id": id,
            "session_id": sessionID,
            "target_id": targetID,
            "executor": "codex",
            "workspace_path": "/Users/demo/Projects/agentic-tty",
            "state": state,
            "tmux_session": tmuxSession as Any,
        ]
        let filtered = json.compactMapValues { value -> Any? in
            if case Optional<Any>.none = value { return nil }
            return value
        }
        let data = try JSONSerialization.data(withJSONObject: filtered)
        return try JSONDecoder().decode(AdeckDaemonClient.DaemonDispatch.self, from: data)
    }

    private func makeAttention(id: String, sessionID: String) throws -> AdeckDaemonClient.DaemonAttention {
        let json: [String: Any] = [
            "id": id,
            "session_id": sessionID,
            "kind": "permission_request",
            "title": "Approve shell command",
            "state": "open",
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(AdeckDaemonClient.DaemonAttention.self, from: data)
    }

    @Test("Active sessions include running, dispatched, attention, pinned, and user-activated items while excluding dismissed idle sessions")
    func activeSessionsFilteringAndSorting() throws {
        let store = AdeckDaemonRailWorkspaceStore(defaults: makeDefaults())
        let sIdle = makeSummary(id: "idle-1", title: "Old idle", updatedAt: "2026-12-18T10:00:00Z")
        let sRunning = makeSummary(id: "run-1", title: "Running", activeRunState: .running, updatedAt: "2026-12-19T08:00:00Z")
        let sAttention = makeSummary(id: "attn-1", title: "Waiting", updatedAt: "2026-12-19T09:00:00Z")
        let sPinned = makeSummary(id: "pin-1", title: "Pinned", updatedAt: "2026-12-17T08:00:00Z")
        let sActivated = makeSummary(id: "act-1", title: "Opened", updatedAt: "2026-12-19T11:00:00Z")
        let sDismissed = makeSummary(id: "dis-1", title: "Dismissed", updatedAt: "2026-12-19T12:00:00Z")

        store.togglePin("pin-1")
        store.activateSession("act-1")
        store.activateSession("dis-1")
        store.deactivateSession("dis-1")

        let active = store.activeSessions(
            sessions: [sIdle, sRunning, sAttention, sPinned, sActivated, sDismissed],
            dispatches: [],
            openAttentions: [try makeAttention(id: "a1", sessionID: "attn-1")],
            runningConversationIDs: ["run-1"],
            presentedIDs: []
        )

        #expect(active.map(\.id) == ["pin-1", "run-1", "attn-1", "act-1"])
        #expect(!active.contains(where: { $0.id == "idle-1" }))
        #expect(!active.contains(where: { $0.id == "dis-1" }))
    }

    @Test("Default terminal target is hidden until right-click Show Terminal and prioritizes shared child tabs then tmux dispatch then workspace")
    func optInTerminalTargetResolution() throws {
        let store = AdeckDaemonRailWorkspaceStore(defaults: makeDefaults())
        let session = makeSummary(id: "conv-1", workspacePath: "/tmp/demo-repo")

        #expect(store.terminalTarget(for: "conv-1") == nil)
        #expect(!store.isTerminalShown(for: "conv-1"))

        let dispatch = try makeDispatch(id: "disp-1", sessionID: "conv-1", state: "running", tmuxSession: "sa-tmux-1")

        // 1. Live AdeckDaemonChildTab takes highest priority (direct share)
        let targetWithChild = store.resolveDefaultTerminalTarget(
            for: session,
            conversationID: "conv-1",
            dispatches: [dispatch],
            childTabConversationIDs: ["conv-1"]
        )
        #expect(targetWithChild == .childTabs(conversationID: "conv-1"))

        // 2. Otherwise attach to shared tmux worker dispatch
        let targetWithDispatch = store.resolveDefaultTerminalTarget(
            for: session,
            conversationID: "conv-1",
            dispatches: [dispatch],
            childTabConversationIDs: []
        )
        if case .dispatch(let dispatchID, _) = targetWithDispatch {
            #expect(dispatchID == "disp-1")
        } else {
            Issue.record("Expected .dispatch target")
        }

        // 3. Pure Coordinator session falls back to workspace shell
        let targetWorkspace = store.resolveDefaultTerminalTarget(
            for: session,
            conversationID: "conv-1",
            dispatches: [],
            childTabConversationIDs: []
        )
        #expect(targetWorkspace == .workspace(path: "/tmp/demo-repo", executorID: "codex", cliSessionID: "cli-conv-1"))
    }

    @Test("Per-window inline presentation and Level-2 history navigation isolate cleanly and support layered Escape")
    func presentationAndLayeredEscape() {
        let store = AdeckDaemonRailWorkspaceStore(defaults: makeDefaults())
        let winA = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        let winB = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)

        store.openSession("conv-a", in: winA)
        #expect(store.presentedConversationID(for: winA) == "conv-a")
        #expect(store.isPresentingGraphicalOnly(for: winA))
        #expect(store.presentedConversationID(for: winB) == nil)

        store.openHistoryPage(for: winA)
        #expect(store.isShowingHistoryPage(for: winA))

        store.showTerminal(for: "conv-a", target: .workspace(path: "/tmp", executorID: nil, cliSessionID: nil), in: winA)
        #expect(!store.isPresentingGraphicalOnly(for: winA))
        #expect(store.isTerminalShown(for: "conv-a"))

        // First Esc closes Level-2 history page
        #expect(store.handleEscape(for: winA))
        #expect(!store.isShowingHistoryPage(for: winA))
        #expect(store.isTerminalShown(for: "conv-a"))

        // Second Esc hides opt-in terminal while preserving graphical session
        #expect(store.handleEscape(for: winA))
        #expect(!store.isTerminalShown(for: "conv-a"))
        #expect(store.isPresentingGraphicalOnly(for: winA))

        // Exiting returns cleanly to terminal
        store.exitAdeckDaemonView(for: winA)
        #expect(store.presentedConversationID(for: winA) == nil)
    }

    @Test("Level-2 history filtering matches search query and scope pills honestly")
    func historyFiltering() {
        let store = AdeckDaemonRailWorkspaceStore(defaults: makeDefaults())
        let macSession = makeSummary(id: "s1", title: "Fix build", workspacePath: "/work/agentic-tty", channelKind: "mac_client")
        let feishuSession = makeSummary(id: "s2", title: "Feishu deploy", workspacePath: "/work/server", channelKind: "feishu_cli")
        store.activateSession("s1")

        let all = store.filteredHistorySessions(
            sessions: [macSession, feishuSession],
            query: "",
            scope: .all,
            dispatches: [],
            openAttentions: [],
            runningConversationIDs: []
        )
        #expect(all.count == 2)

        let activeOnly = store.filteredHistorySessions(
            sessions: [macSession, feishuSession],
            query: "",
            scope: .active,
            dispatches: [],
            openAttentions: [],
            runningConversationIDs: []
        )
        #expect(activeOnly.map(\.id) == ["s1"])

        let channelsOnly = store.filteredHistorySessions(
            sessions: [macSession, feishuSession],
            query: "",
            scope: .channels,
            dispatches: [],
            openAttentions: [],
            runningConversationIDs: []
        )
        #expect(channelsOnly.map(\.id) == ["s2"])

        let searched = store.filteredHistorySessions(
            sessions: [macSession, feishuSession],
            query: "server",
            scope: .all,
            dispatches: [],
            openAttentions: [],
            runningConversationIDs: []
        )
        #expect(searched.map(\.id) == ["s2"])
    }

    @Test("Shared right-click context menu populates Open Session and lifecycle actions without misleading terminal toggle when no workers exist")
    func contextMenuNonEmptyAndAccurate() {
        let store = AdeckDaemonRailWorkspaceStore(defaults: makeDefaults())
        let session = makeSummary(id: "conv-menu", title: "Debug Agent")

        let menu = AdeckDaemonSessionContextMenu.makeSessionMenu(
            session: session,
            anchorWindow: nil,
            ghostty: nil,
            railStore: store,
            isInActiveList: true
        )

        let titles = menu.items.map(\.title).filter { !$0.isEmpty }
        #expect(titles.contains(String(localized: "Open Session")))
        #expect(!titles.contains(String(localized: "View Worker Terminal")))
        #expect(titles.contains(String(localized: "Hide from Active List")))
        #expect(titles.contains(String(localized: "Copy Session ID")))
        #expect(titles.contains(String(localized: "Delete Session…")))

        store.showTerminal(for: "conv-menu", target: .dispatch(dispatchID: "d1", title: "codex"), in: nil)
        let menuWithOpenTerminal = AdeckDaemonSessionContextMenu.makeSessionMenu(
            session: session,
            anchorWindow: nil,
            ghostty: nil,
            railStore: store,
            isInActiveList: true
        )
        let openTitles = menuWithOpenTerminal.items.map(\.title).filter { !$0.isEmpty }
        #expect(openTitles.contains(String(localized: "Hide Worker Terminal")))
    }

    private func makeAdeckDaemonMessage(
        id: String,
        ordinal: Int,
        role: AdeckDaemonMessageRole,
        content: String,
        activities: [AdeckDaemonToolActivity] = [],
        createdAt: String = "2026-12-20T10:00:00Z",
        updatedAt: String = "2026-12-20T10:00:05Z"
    ) -> AdeckDaemonMessage {
        AdeckDaemonMessage(
            id: id,
            runID: nil,
            ordinal: ordinal,
            role: role,
            content: content,
            status: .final,
            revision: 1,
            clientOperationID: nil,
            createdAt: createdAt,
            updatedAt: updatedAt,
            activities: activities
        )
    }

    @Test("AdeckDaemonConversationTurnBuilder pairs user and assistant messages with deterministic UUIDs")
    func turnBuilderPairsMessagesDeterministically() {
        let messages = [
            makeAdeckDaemonMessage(id: "m1", ordinal: 1, role: .user, content: "Inspect build"),
            makeAdeckDaemonMessage(id: "m2", ordinal: 2, role: .assistant, content: "   "),
            makeAdeckDaemonMessage(id: "m3", ordinal: 3, role: .assistant, content: "Build looks healthy."),
            makeAdeckDaemonMessage(id: "m4", ordinal: 4, role: .user, content: "Run tests"),
        ]

        let first = AdeckDaemonConversationTurnBuilder.buildTurns(
            messages: messages,
            streamingText: "Running unit tests…",
            isRunning: true
        )
        let second = AdeckDaemonConversationTurnBuilder.buildTurns(
            messages: messages,
            streamingText: "Running unit tests…",
            isRunning: true
        )

        #expect(first.count == 2)
        #expect(first[0].prompt?.text == "Inspect build")
        #expect(first[0].responses.map(\.text) == ["Build looks healthy."])
        #expect(first[1].prompt?.text == "Run tests")
        #expect(first[1].responses.map(\.text) == ["Running unit tests…"])
        #expect(first[0].prompt?.id == second[0].prompt?.id)
        #expect(first[0].responses.first?.id == second[0].responses.first?.id)
        #expect(first[1].responses.first?.id == second[1].responses.first?.id)
    }

    @Test("AdeckDaemonConversationTurnBuilder deduplicates committed streaming text and creates pending turn when running")
    func turnBuilderDeduplicatesStreamingAndHandlesPendingRun() {
        let committed = [
            makeAdeckDaemonMessage(id: "m1", ordinal: 1, role: .user, content: "Hello"),
            makeAdeckDaemonMessage(id: "m2", ordinal: 2, role: .assistant, content: "Hi there!"),
        ]

        let deduped = AdeckDaemonConversationTurnBuilder.buildTurns(
            messages: committed,
            streamingText: "  Hi there! \n",
            isRunning: false
        )
        #expect(deduped.count == 1)
        #expect(deduped[0].responses.count == 1)

        let pending = AdeckDaemonConversationTurnBuilder.buildTurns(
            messages: [],
            streamingText: nil,
            isRunning: true
        )
        #expect(pending.count == 1)
        #expect(pending[0].prompt == nil)
        #expect(pending[0].responses.isEmpty)
    }

    @Test("AdeckDaemonConversationTurnBuilder preserves persisted and live streaming tool activities")
    func turnBuilderMapsPersistedAndStreamingActivities() {
        let persisted = [
            makeAdeckDaemonMessage(id: "u1", ordinal: 1, role: .user, content: "Check dialog implementation"),
            makeAdeckDaemonMessage(
                id: "a1",
                ordinal: 2,
                role: .assistant,
                content: "It uses SwiftUI Sheet.",
                activities: [
                    AdeckDaemonToolActivity(
                        id: "think-1",
                        name: AgentToolUse.thinkingToolName,
                        input: "Searching for DialogView",
                        output: nil,
                        status: "completed"
                    ),
                    AdeckDaemonToolActivity(
                        id: "tool-1",
                        name: "Read",
                        input: #"{"file_path":"DialogView.swift"}"#,
                        output: "struct DialogView {}",
                        status: "completed"
                    ),
                ]
            ),
            makeAdeckDaemonMessage(id: "u2", ordinal: 3, role: .user, content: "Inspect tests"),
        ]

        let liveActivities = [
            AdeckDaemonToolActivity(
                id: "tool-live-1",
                name: "Grep",
                input: #"{"pattern":"DialogView"}"#,
                output: nil,
                status: "running"
            ),
        ]

        let turns = AdeckDaemonConversationTurnBuilder.buildTurns(
            messages: persisted,
            streamingText: nil,
            streamingActivities: liveActivities,
            isRunning: true
        )

        #expect(turns.count == 2)
        #expect(turns[0].tools.count == 2)
        #expect(turns[0].tools[0].isThinking)
        #expect(turns[0].tools[1].name == "Read")
        #expect(turns[0].tools[1].status == .completed)
        #expect(turns[1].tools.count == 1)
        #expect(turns[1].tools[0].name == "Grep")
        #expect(turns[1].tools[0].status == .running)
    }

    @Test("AgentContextSnapshot uses single-turn context occupancy, explicit window limits, and pressure thresholds")
    func contextSnapshotMetricsAndPressureLevels() {
        #expect(AgentModelPricing.contextWindowLimit(for: "claude-opus-4-6[1m]") == 1_000_000)
        #expect(AgentModelPricing.contextWindowLimit(for: "claude-opus-4-8[context=300k,effort=high]") == 300_000)
        #expect(AgentModelPricing.contextWindowLimit(for: "Gemini Neon 300K High") == 300_000)
        #expect(AgentModelPricing.contextWindowLimit(for: "GPT-5.6 Sol 1M High") == 1_000_000)
        #expect(AgentModelPricing.contextWindowLimit(for: "claude-opus-4-6") == 200_000)
        #expect(AgentModelPricing.contextWindowLimit(for: "gpt-5.4") == 272_000)
        #expect(AgentModelPricing.contextWindowLimit(for: "gemini-4-neon-high") == 1_000_000)

        let displayQualifiedSnap = AgentContextSnapshot.build(
            usage: nil,
            activeModelID: "gemini-4-neon",
            activeModelDisplayName: "Gemini Neon 300K High"
        )
        #expect(displayQualifiedSnap.windowLimit == 300_000)

        let cursorStoreOnlyUsage = AgentTokenUsage(
            inputTokens: 0,
            outputTokens: 0,
            lastTurnInputTokens: 227_819,
            lastTurnMeasuresCache: false,
            allowsCumulativeContextFallback: false,
            contextWindowLimit: 300_000,
            model: "gemini-4-neon",
            reportsCache: false,
            callCount: 0
        )
        let cursorStoreSnap = AgentContextSnapshot.build(
            usage: cursorStoreOnlyUsage,
            activeModelID: "gemini-4-neon",
            activeModelDisplayName: "Gemini Neon 300K High"
        )
        #expect(cursorStoreSnap.hasContextOccupancy)
        #expect(cursorStoreSnap.hasData)
        #expect(cursorStoreSnap.percentUsed == 76)
        #expect(cursorStoreSnap.percentLeft == 24)
        #expect(cursorStoreSnap.pressureLevel == .warning)

        let cursorLedgerOnlyUsage = AgentTokenUsage(
            inputTokens: 2_311_243,
            outputTokens: 16_769,
            cachedInputTokens: 2_272_476,
            lastTurnInputTokens: 0,
            lastTurnMeasuresCache: false,
            allowsCumulativeContextFallback: false,
            model: "gemini-4-neon-high",
            reportsCache: true,
            callCount: 3
        )
        let cursorLedgerOnlySnap = AgentContextSnapshot.build(
            usage: cursorLedgerOnlyUsage,
            activeModelID: "gemini-4-neon-high",
            activeModelDisplayName: "Gemini Neon 300K High"
        )
        #expect(!cursorLedgerOnlySnap.hasContextOccupancy)
        #expect(cursorLedgerOnlySnap.hasData)
        #expect(cursorLedgerOnlySnap.fraction == nil)
        #expect(cursorLedgerOnlySnap.pressureLevel == .empty)
        #expect(cursorLedgerOnlySnap.windowLimit == 300_000)

        let multiTurnUsage = AgentTokenUsage(
            inputTokens: 450_000,
            outputTokens: 12_000,
            cachedInputTokens: 320_000,
            cacheWriteTokens: 0,
            lastTurnInputTokens: 160_000,
            lastTurnCachedInputTokens: 120_000,
            contextWindowLimit: 200_000,
            model: "claude-opus-4-6",
            reportsCache: true,
            callCount: 4
        )
        let warningSnap = AgentContextSnapshot.build(usage: multiTurnUsage)
        #expect(warningSnap.contextTokens == 160_000)
        #expect(warningSnap.windowLimit == 200_000)
        #expect(warningSnap.percentUsed == 80)
        #expect(warningSnap.percentLeft == 20)
        #expect(warningSnap.pressureLevel == .warning)
        #expect(warningSnap.clipboardSummary.contains("80% used"))

        let criticalUsage = AgentTokenUsage(
            inputTokens: 250_000,
            outputTokens: 4_000,
            lastTurnInputTokens: 250_000,
            contextWindowLimit: 272_000,
            model: "gpt-5.4",
            callCount: 2
        )
        let criticalSnap = AgentContextSnapshot.build(usage: criticalUsage)
        #expect(criticalSnap.pressureLevel == .critical)

        let emptySnap = AgentContextSnapshot.build(usage: nil, activeModelID: "claude-opus-4-6")
        #expect(!emptySnap.hasData)
        #expect(emptySnap.pressureLevel == .empty)
        #expect(emptySnap.fraction == nil)
    }

    @Test("AdeckDaemonStore aggregates persisted and live AdeckDaemon token usage without double-counting")
    func adeckDaemonUsageAggregation() {
        let turn1 = AdeckDaemonTokenUsage(
            inputTokens: 40_000,
            outputTokens: 1_000,
            cachedInputTokens: 25_000,
            lastTurnInputTokens: 40_000,
            lastTurnCachedInputTokens: 25_000,
            contextWindow: 200_000,
            model: "claude-opus-4-6",
            reportsCache: true
        )
        let turn2 = AdeckDaemonTokenUsage(
            inputTokens: 65_000,
            outputTokens: 1_500,
            cachedInputTokens: 50_000,
            lastTurnInputTokens: 65_000,
            lastTurnCachedInputTokens: 50_000,
            contextWindow: 200_000,
            model: "claude-opus-4-6",
            reportsCache: true
        )
        let msgs = [
            makeAdeckDaemonMessage(id: "u1", ordinal: 1, role: .user, content: "Q1"),
            AdeckDaemonMessage(
                id: "a1", runID: nil, ordinal: 2, role: .assistant, content: "A1",
                status: .final, revision: 1, clientOperationID: nil,
                createdAt: "2026-12-20T10:00:00Z", updatedAt: "2026-12-20T10:00:05Z",
                activities: [], usage: turn1
            ),
        ]

        let combined = AdeckDaemonStore.aggregateTokenUsage(messages: msgs, liveUsage: turn2)
        #expect(combined?.inputTokens == 105_000)
        #expect(combined?.outputTokens == 2_500)
        #expect(combined?.lastTurnInputTokens == 65_000)
        #expect(combined?.contextWindowLimit == 200_000)
        #expect(combined?.callCount == 2)

        // Identical liveUsage already persisted in last message must not double-count.
        let deduped = AdeckDaemonStore.aggregateTokenUsage(messages: msgs, liveUsage: turn1)
        #expect(deduped?.inputTokens == 40_000)
        #expect(deduped?.callCount == 1)

        // Multi-step turn without per-step `lastTurnInputTokens` must never
        // treat cumulative 1.5M billing total as 100% context occupancy.
        let cumulativeOnlyTurn = AdeckDaemonTokenUsage(
            inputTokens: 1_500_000,
            outputTokens: 12_000,
            cachedInputTokens: 1_450_000,
            lastTurnInputTokens: 0,
            lastTurnCachedInputTokens: 0,
            contextWindow: 1_000_000,
            model: "claude-gpt-6-1-sol",
            reportsCache: true
        )
        let cumulativeMsg = [
            AdeckDaemonMessage(
                id: "a-cum", runID: nil, ordinal: 2, role: .assistant, content: "Done",
                status: .final, revision: 1, clientOperationID: nil,
                createdAt: "2026-12-23T10:00:00Z", updatedAt: "2026-12-23T10:05:00Z",
                activities: [], usage: cumulativeOnlyTurn
            ),
        ]
        let noFakeOccupancy = AdeckDaemonStore.aggregateTokenUsage(messages: cumulativeMsg, liveUsage: nil)
        #expect(noFakeOccupancy?.inputTokens == 1_500_000)
        #expect(noFakeOccupancy?.hasContextOccupancy == false)
        #expect(noFakeOccupancy?.contextUsagePercent() == nil)
        #expect(noFakeOccupancy?.lastTurnCacheHitPercent == 97)

        // Legacy persisted turn where daemon saved multi-step 1.5M into `lastTurnInputTokens`
        // (> 1M window) is sanitized when no CLI transcript exists, and healed when
        // canonical single-step occupancy is available from the underlying CLI transcript.
        let legacyOvercountedTurn = AdeckDaemonTokenUsage(
            inputTokens: 1_500_000,
            outputTokens: 12_000,
            cachedInputTokens: 1_480_000,
            lastTurnInputTokens: 1_500_000,
            lastTurnCachedInputTokens: 1_480_000,
            contextWindow: 1_000_000,
            model: "claude-gpt-6-1-sol",
            reportsCache: true
        )
        let legacyMsg = [
            AdeckDaemonMessage(
                id: "a-legacy", runID: nil, ordinal: 2, role: .assistant, content: "Done",
                status: .final, revision: 1, clientOperationID: nil,
                createdAt: "2026-12-23T10:00:00Z", updatedAt: "2026-12-23T10:05:00Z",
                activities: [], usage: legacyOvercountedTurn
            ),
        ]
        let sanitized = AdeckDaemonStore.aggregateTokenUsage(messages: legacyMsg, liveUsage: nil)
        #expect(sanitized?.hasContextOccupancy == false)
        #expect(sanitized?.contextUsagePercent() == nil)

        let underlyingCLI = AgentTokenUsage(
            inputTokens: 1_500_000,
            outputTokens: 12_000,
            cachedInputTokens: 1_480_000,
            lastTurnInputTokens: 185_000,
            lastTurnCachedInputTokens: 170_000,
            contextWindowLimit: 1_000_000,
            model: "claude-gpt-6-1-sol",
            reportsCache: true,
            callCount: 9
        )
        let healed = AdeckDaemonStore.aggregateTokenUsage(
            messages: legacyMsg,
            liveUsage: nil,
            underlyingCLIUsage: underlyingCLI
        )
        #expect(healed?.hasContextOccupancy == true)
        #expect(healed?.lastTurnInputTokens == 185_000)
        #expect(healed?.contextWindowLimit == 1_000_000)
        #expect(healed?.contextUsagePercent() == 19)

        // Isolated AdeckDaemon `runtime-homes/<hash>/coord-<executor>/state/...`
        // transcript discovery (Claude JSONL & Cursor store.db).
        let tempSA = FileManager.default.temporaryDirectory
            .appendingPathComponent("sa-runtime-home-\(UUID().uuidString)", isDirectory: true)
        let claudeProjDir = tempSA
            .appendingPathComponent("runtime-homes/abc123/coord-claude/state/projects/-tmp-ws", isDirectory: true)
        let cursorChatDir = tempSA
            .appendingPathComponent("runtime-homes/abc123/coord-cursor/state/chats/wsHash/cursor-sess-1", isDirectory: true)
        try? FileManager.default.createDirectory(at: claudeProjDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: cursorChatDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempSA) }

        let claudeTranscript = claudeProjDir.appendingPathComponent("claude-sess-1.jsonl")
        let cursorStore = cursorChatDir.appendingPathComponent("store.db")
        try? "{}\n".write(to: claudeTranscript, atomically: true, encoding: .utf8)
        try? Data().write(to: cursorStore)

        let foundClaude = AdeckDaemonStore.locateUnderlyingCLITranscriptURL(
            executorID: "claude",
            cliSessionID: "claude-sess-1",
            workspacePath: "/tmp/ws",
            adeckDaemonDataDirectory: tempSA.path,
            homeDirectory: tempSA.path
        )
        #expect(foundClaude?.standardizedFileURL == claudeTranscript.standardizedFileURL)

        let foundCursor = AdeckDaemonStore.locateUnderlyingCLITranscriptURL(
            executorID: "cursor",
            cliSessionID: "cursor-sess-1",
            workspacePath: "/tmp/ws",
            adeckDaemonDataDirectory: tempSA.path,
            homeDirectory: tempSA.path
        )
        #expect(foundCursor?.standardizedFileURL == cursorStore.standardizedFileURL)

        // Compact command capability only exposed for fully supported CLIs.
        #expect(AgentComposerCapabilities.forAgent("claude").compactCommand == "/compact")
        #expect(AgentComposerCapabilities.forAgent("codex").compactCommand == "/compact")
        #expect(AgentComposerCapabilities.forAgent("agy").compactCommand == "/compact")
        #expect(AgentComposerCapabilities.forAgent("cursor").compactCommand == nil)
        #expect(AgentComposerCapabilities.forAgent("opencode").compactCommand == nil)
    }

    @Test("Orca multi-bot rail groups active sessions by Bot, filters history by Bot, and populates Bot context menus")
    func multiBotGroupingHistoryAndContextMenu() {
        let store = AdeckDaemonRailWorkspaceStore(defaults: makeDefaults())
        let coderA = makeSummary(id: "c1", title: "Refactor router", activeRunState: .running, agentID: "coder")
        let coderB = makeSummary(id: "c2", title: "Feishu PR review", channelKind: "feishu_cli", agentID: "coder", channelID: "ch-feishu-coder")
        let devopsA = makeSummary(id: "d1", title: "WeChat prod alert", channelKind: "wechat_claw", agentID: "devops", channelID: "ch-wechat-devops")
        let legacyAssistant = makeSummary(id: "a1", title: "Daily brief", agentID: nil)

        #expect(legacyAssistant.effectiveBotID == "assistant")
        #expect(coderA.effectiveBotID == "coder")

        store.activateSession("c2")
        let coderActive = store.activeSessions(
            forBotID: "coder",
            sessions: [coderA, coderB, devopsA, legacyAssistant],
            dispatches: [],
            openAttentions: [],
            runningConversationIDs: ["c1"],
            presentedIDs: []
        )
        #expect(coderActive.map(\.id) == ["c1", "c2"])

        let devopsHistory = store.filteredHistorySessions(
            sessions: [coderA, coderB, devopsA, legacyAssistant],
            query: "",
            scope: .channels,
            dispatches: [],
            openAttentions: [],
            runningConversationIDs: [],
            botID: "devops"
        )
        #expect(devopsHistory.map(\.id) == ["d1"])

        let coderBot = VaultAgentProfile(id: "coder", name: "coder", title: "Software Engineer")
        let botMenu = AdeckDaemonSessionContextMenu.makeBotMenu(
            bot: coderBot,
            anchorWindow: nil,
            ghostty: nil,
            railStore: store
        )
        let botMenuTitles = botMenu.items.map(\.title).filter { !$0.isEmpty }
        #expect(botMenuTitles.contains(String(localized: "Open Bot Workspace")))
        #expect(botMenuTitles.contains(String(localized: "New Parallel Session")))
        #expect(botMenuTitles.contains(String(localized: "Bind Feishu / WeChat Channel…")))
        #expect(botMenuTitles.contains(String(localized: "Bot Settings & Soul…")))
        #expect(botMenuTitles.contains(String(localized: "Delete Bot…")))

        // Built-in assistant cannot be deleted via context menu.
        let assistantBot = VaultAgentProfile(id: "assistant", name: "assistant", title: "General Assistant")
        let assistantMenu = AdeckDaemonSessionContextMenu.makeBotMenu(
            bot: assistantBot,
            anchorWindow: nil,
            ghostty: nil,
            railStore: store
        )
        #expect(!assistantMenu.items.map(\.title).contains(String(localized: "Delete Bot…")))
    }

    @Test("AdeckDaemonStreamingBuffer isolates concurrent streaming sessions for the same or different Bots")
    func concurrentStreamingBufferIsolation() {
        let buffer = AdeckDaemonStreamingBuffer()
        buffer.begin(conversationID: "sess-a", runID: "run-a")
        buffer.begin(conversationID: "sess-b", runID: "run-b")

        buffer.setStatus("Reading files…", conversationID: "sess-a", runID: "run-a")
        buffer.setStatus("Running tests…", conversationID: "sess-b", runID: "run-b")
        buffer.appendDelta("Alpha response", conversationID: "sess-a", runID: "run-a")
        buffer.appendDelta("Beta response", conversationID: "sess-b", runID: "run-b")
        buffer.finalizeOutput("Alpha response complete", conversationID: "sess-a", runID: "run-a")

        #expect(buffer.displayedText(for: "sess-a") == "Alpha response complete")
        #expect(!buffer.isStreaming(conversationID: "sess-a"))
        #expect(buffer.isStreaming(conversationID: "sess-b"))
        #expect(buffer.activeStreamingConversationIDs == ["sess-b"])

        // Clearing Session A must leave Session B untouched.
        buffer.clear(conversationID: "sess-a", runID: "run-a")
        #expect(!buffer.matches(conversationID: "sess-a"))
        #expect(buffer.matches(conversationID: "sess-b"))
        #expect(buffer.isStreaming(conversationID: "sess-b"))
        #expect(buffer.activeRunID(for: "sess-b") == "run-b")

        buffer.clear(conversationID: "sess-b", runID: "run-b")
        #expect(!buffer.hasAnyStreaming)
    }

    @Test("Visible bot sessions keep newest completed external-channel sessions at the top instead of folding them into earlier sessions")
    func visibleSessionsKeepNewestCompletedSessionsOnTop() {
        let store = AdeckDaemonRailWorkspaceStore(defaults: makeDefaults())

        // Simulate 12 older sessions that were previously opened in Adeck UI.
        var allSessions: [AdeckDaemonConversationSummary] = []
        for idx in 1...12 {
            let day = String(format: "%02d", 10 + idx)
            let id = "older-\(idx)"
            allSessions.append(makeSummary(
                id: id,
                title: "Older \(idx)",
                channelKind: "feishu_cli",
                updatedAt: "2026-12-\(day)T10:00:00Z",
                agentID: "assistant"
            ))
            store.activateSession(id)
        }

        // A brand-new Feishu session ("你好") arrives with microsecond ISO-8601
        // timestamp and completes without being clicked in Adeck UI.
        let newestFeishu = makeSummary(
            id: "feishu-newest",
            title: "你好",
            channelKind: "feishu_cli",
            activeRunState: nil,
            updatedAt: "2026-12-24T03:35:13.872339+00:00",
            agentID: "assistant"
        )
        // Another session from the same second with 'Z' suffix (must sort after .872339).
        let sameSecondNoFraction = makeSummary(
            id: "feishu-same-sec",
            title: "Earlier same second",
            channelKind: "feishu_cli",
            activeRunState: nil,
            updatedAt: "2026-12-24T03:35:13Z",
            agentID: "assistant"
        )
        allSessions.append(contentsOf: [sameSecondNoFraction, newestFeishu])

        let visible = store.visibleSessions(
            forBotID: "assistant",
            sessions: allSessions,
            dispatches: [],
            openAttentions: [],
            runningConversationIDs: [],
            presentedIDs: []
        )

        #expect(visible.count == 12)
        #expect(visible[0].id == "feishu-newest")
        #expect(visible[1].id == "feishu-same-sec")
        #expect(!visible.contains(where: { $0.id == "older-1" }))
        #expect(!visible.contains(where: { $0.id == "older-2" }))

        // Pinned or currently presented older session still stays visible without displacing the newest item.
        store.togglePin("older-1")
        let visibleWithPin = store.visibleSessions(
            forBotID: "assistant",
            sessions: allSessions,
            dispatches: [],
            openAttentions: [],
            runningConversationIDs: [],
            presentedIDs: ["older-2"]
        )
        #expect(visibleWithPin[0].id == "older-1")
        #expect(visibleWithPin[1].id == "feishu-newest")
        #expect(visibleWithPin.contains(where: { $0.id == "older-2" }))
    }

    @Test("Empty Bot sessions use placeholder metadata instead of legacy SuperAgent title")
    func emptyBotSessionUsesPlaceholderTitleAndIsolatedWorkspaceLabel() {
        let untitled = AdeckDaemonConversationSummary(
            id: "sess-empty",
            deviceID: "local",
            title: nil,
            preview: "/Users/tester/.adeck/daemon/bot/Assistant/Session1-261226-14_08_49",
            messageCount: 0,
            hasActiveRun: false,
            activeRunState: nil,
            adeckDaemonProjectID: nil,
            pinned: false,
            createdAt: nil,
            updatedAt: nil,
            channelKind: "mac_client",
            workspacePath: "/Users/tester/.adeck/daemon/bot/Assistant/Session1-261226-14_08_49",
            executorID: nil,
            targetID: nil,
            coordinatorCLISessionID: nil,
            agentID: "assistant",
            channelID: nil
        )
        #expect(!untitled.hasExplicitTitle)
        #expect(untitled.resolvedTitle == String(localized: "New Session"))
        #expect(untitled.resolvedTitle != "SuperAgent")
        #expect(untitled.workspaceDisplayName == "Session1-261226-14_08_49")

        let named = AdeckDaemonConversationSummary(
            id: "sess-named",
            deviceID: "local",
            title: "hi",
            preview: nil,
            messageCount: 1,
            hasActiveRun: false,
            activeRunState: nil,
            adeckDaemonProjectID: nil,
            pinned: false,
            createdAt: nil,
            updatedAt: nil,
            channelKind: "mac_client",
            workspacePath: "/Users/tester/.adeck/daemon/bot/Assistant/Session2-261226-14_09_12",
            executorID: nil,
            targetID: nil,
            coordinatorCLISessionID: nil,
            agentID: "assistant",
            channelID: nil
        )
        #expect(named.hasExplicitTitle)
        #expect(named.resolvedTitle == "hi")
        #expect(named.workspaceDisplayName == "Session2-261226-14_09_12")
    }

    @Test("AdeckDaemonSettings defaults to High effort and Full access, remembers last selected effort, migrates legacy Antigravity models, and resolves Bot overrides")
    func botComposerSettingsEffortAndPermissionParity() throws {
        // Fresh defaults start with High reasoning effort and Full access permission mode.
        let freshDefaults = makeDefaults()
        let freshSettings = AdeckDaemonSettings(defaults: freshDefaults)
        #expect(freshSettings.driverReasoningEffort == .high)
        #expect(freshSettings.driverPermissionMode == .fullAccess)
        let freshBot = VaultAgentProfile(id: "assistant", name: "assistant", title: "Assistant")
        let freshEffective = freshSettings.effectiveExecutionSettings(for: freshBot)
        #expect(freshEffective.reasoningEffort == .high)
        #expect(freshEffective.permissionMode == .fullAccess)

        // Legacy Antigravity suffixed model migrates into clean base model + effort.
        let defaults = makeDefaults()
        let legacyProfile = AdeckDaemonAssignmentProfile(
            provider: "agy",
            model: "gemini-4-neon-xhigh",
            reasoningEffort: nil
        )
        defaults.set(try JSONEncoder().encode(legacyProfile), forKey: AdeckDaemonSettings.defaultWorkerProfileKey)

        let settings = AdeckDaemonSettings(defaults: defaults)
        #expect(settings.driverEngineID == "agy")
        #expect(settings.driverModelID == "gemini-4-neon")
        #expect(settings.driverReasoningEffort == .xhigh)
        #expect(settings.lastSelectedReasoningEffort == .xhigh)
        #expect(settings.driverPermissionMode == .fullAccess)

        // Persisting a chosen permission mode survives reloads.
        settings.driverPermissionMode = .acceptEdits
        let reloaded = AdeckDaemonSettings(defaults: defaults)
        #expect(reloaded.driverPermissionMode == .acceptEdits)
        settings.driverPermissionMode = .fullAccess

        // Antigravity catalog exposes clean base models with per-model effort support.
        let agyCatalog = AgentLiveModelCatalogSnapshot(
            options: [
                AgentLiveModelOption(id: "gemini-4-neon", displayName: "Gemini 4 Neon", supportedEfforts: [.low, .medium, .high, .xhigh]),
                AgentLiveModelOption(id: "claude-opus-5-5", displayName: "Claude Opus 5.5", supportedEfforts: [.low, .medium, .high]),
                AgentLiveModelOption(id: "gemini-pro-orchestrator-neon", displayName: "Orchestrator (Neon)", supportedEfforts: []),
            ],
            configuredModelID: "gemini-4-neon",
            configuredDisplayName: "Gemini 4 Neon",
            configuredEffort: .high,
            modelEfforts: [:]
        )
        settings.setDetectedCatalog(agyCatalog, for: "agy")

        // Switching from Gemini 4 Neon (xhigh) to Claude Opus 5.5 falls back to High
        // while preserving xhigh as the last selected option; switching back restores xhigh.
        settings.driverModelID = "claude-opus-5-5"
        #expect(settings.driverReasoningEffort == .high)
        #expect(settings.lastSelectedReasoningEffort == .xhigh)
        #expect(
            AdeckDaemonSettings.supportedReasoningEfforts(
                for: ALAgentCatalog.agy,
                modelID: "claude-opus-5-5",
                catalog: agyCatalog
            ) == [.low, .medium, .high]
        )
        #expect(
            AdeckDaemonSettings.supportedReasoningEfforts(
                for: ALAgentCatalog.agy,
                modelID: "gemini-pro-orchestrator-neon",
                catalog: agyCatalog
            ).isEmpty
        )
        settings.driverModelID = "gemini-pro-orchestrator-neon"
        #expect(settings.driverReasoningEffort == nil)
        #expect(settings.lastSelectedReasoningEffort == .xhigh)
        settings.driverModelID = "gemini-4-neon"
        #expect(settings.driverReasoningEffort == .xhigh)

        // Explicit user selection persists across reloads and applies to unset Bots.
        settings.recordLastSelectedReasoningEffort(.medium)
        let reloadedAfterEffort = AdeckDaemonSettings(defaults: defaults)
        reloadedAfterEffort.setDetectedCatalog(agyCatalog, for: "agy")
        #expect(reloadedAfterEffort.lastSelectedReasoningEffort == .medium)
        #expect(
            reloadedAfterEffort.preferredReasoningEffort(
                for: ALAgentCatalog.agy,
                modelID: "claude-opus-5-5",
                catalog: agyCatalog
            ) == .medium
        )

        // Effective settings honor Bot overrides when present and fall back to global defaults.
        settings.driverModelID = "claude-opus-5-5"
        let globalBot = VaultAgentProfile(id: "assistant", name: "assistant", title: "Assistant")
        let effectiveGlobal = settings.effectiveExecutionSettings(for: globalBot)
        #expect(effectiveGlobal.agent.id == "agy")
        #expect(effectiveGlobal.modelID == "claude-opus-5-5")
        #expect(effectiveGlobal.reasoningEffort == .medium)
        #expect(effectiveGlobal.permissionMode == .fullAccess)

        let customBot = VaultAgentProfile(
            id: "reviewer",
            name: "reviewer",
            title: "Reviewer",
            defaultExecutor: "claude",
            defaultModel: "opus",
            defaultReasoningEffort: "max",
            defaultPermissionMode: "plan"
        )
        let effectiveCustom = settings.effectiveExecutionSettings(for: customBot)
        #expect(effectiveCustom.agent.id == "claude")
        #expect(effectiveCustom.modelID == "opus")
        #expect(effectiveCustom.reasoningEffort == .max)
        #expect(effectiveCustom.permissionMode == .plan)

        // Switching to OpenCode clamps unsupported acceptEdits back to defaultMode.
        settings.driverPermissionMode = .acceptEdits
        settings.driverEngineID = ALAgentCatalog.openCode.id
        #expect(settings.driverPermissionMode == .defaultMode)
    }

    @Test("AdeckDaemonSettings registers adeck_daemon.permission-mode and adeck_daemon.reasoning-effort in AdeckSettingsRegistry")
    func adeckDaemonPermissionModeRegistryRoundTrip() async throws {
        let defaults = makeDefaults()
        let settings = AdeckDaemonSettings(defaults: defaults)
        let registry = AdeckSettingsRegistry()
        settings.registerInSettingsRegistry(registry)

        let initial = try registry.get(key: "adeck_daemon.permission-mode")
        #expect(initial["value"] as? String == "fullAccess")

        _ = try await registry.set(key: "adeck_daemon.permission-mode", rawValue: "plan")
        #expect(settings.driverPermissionMode == .plan)
        let updated = try registry.get(key: "adeck_daemon.permission-mode")
        #expect(updated["value"] as? String == "plan")

        let initialEffort = try registry.get(key: "adeck_daemon.reasoning-effort")
        #expect(initialEffort["value"] as? String == "high")

        _ = try await registry.set(key: "adeck_daemon.reasoning-effort", rawValue: "medium")
        #expect(settings.driverReasoningEffort == .medium)
        #expect(settings.lastSelectedReasoningEffort == .medium)
        let updatedEffort = try registry.get(key: "adeck_daemon.reasoning-effort")
        #expect(updatedEffort["value"] as? String == "medium")
    }

    @Test("filteringSnapshotCacheForMemoryRelief evicts idle background snapshots while keeping protected and active runs")
    func snapshotCacheMemoryReliefKeepsProtectedAndActiveRuns() {
        func makeSnapshot(id: String, activeRunState: AdeckDaemonRunState?) -> AdeckDaemonConversationSnapshot {
            let run: AdeckDaemonRun? = activeRunState.map { state in
                AdeckDaemonRun(
                    id: "run-\(id)",
                    userMessageID: "u-\(id)",
                    assistantMessageID: "a-\(id)",
                    state: state,
                    submissionOperationID: "op-\(id)",
                    dispatchGeneration: 1,
                    errorCode: nil,
                    createdAt: "2026-12-30T00:00:00Z",
                    updatedAt: "2026-12-30T00:00:00Z",
                    startedAt: nil,
                    finishedAt: nil
                )
            }
            return AdeckDaemonConversationSnapshot(
                id: id,
                deviceID: "local",
                title: id,
                version: 1,
                latestEventSequence: 0,
                messages: [],
                activeRun: run,
                actions: [],
                plan: nil,
                adeckDaemonProjectID: nil,
                host: AdeckDaemonHostStatus(online: true, supported: true),
                pinned: false,
                pinnedAt: nil,
                createdAt: nil,
                updatedAt: nil,
                agentID: "assistant"
            )
        }

        let cache: [String: AdeckDaemonConversationSnapshot] = [
            "selected": makeSnapshot(id: "selected", activeRunState: nil),
            "running": makeSnapshot(id: "running", activeRunState: .running),
            "idle-old-1": makeSnapshot(id: "idle-old-1", activeRunState: nil),
            "idle-done": makeSnapshot(id: "idle-done", activeRunState: .succeeded),
        ]

        let trimmed = AdeckDaemonStore.filteringSnapshotCacheForMemoryRelief(
            cache,
            protectedIDs: ["selected"]
        )
        #expect(Set(trimmed.keys) == Set(["selected", "running"]))
    }

    @Test("RailActivitySpinnerView keeps constant angular velocity without accelerating over time")
    func railActivitySpinnerConstantAngularVelocity() {
        let cycle = RailActivitySpinnerView.spinCycleSeconds
        #expect(cycle > 0)

        let a0 = RailActivitySpinnerView.angleDegrees(at: 0)
        let aQuarter = RailActivitySpinnerView.angleDegrees(at: cycle * 0.25)
        let aHalf = RailActivitySpinnerView.angleDegrees(at: cycle * 0.5)
        let aWrap = RailActivitySpinnerView.angleDegrees(at: cycle * 100.25)
        let aNeg = RailActivitySpinnerView.angleDegrees(at: -cycle * 0.25)

        #expect(abs(a0 - 0.0) < 0.001)
        #expect(abs(aQuarter - 90.0) < 0.001)
        #expect(abs(aHalf - 180.0) < 0.001)
        // Phase after 100 revolutions must match the first revolution (never accelerates).
        #expect(abs(aWrap - aQuarter) < 0.001)
        #expect(abs(aNeg - 270.0) < 0.001)
    }

    @Test("Bot session rail helpers strip Cron prefix, detect source kind, and filter auto-generated bot scratch workspaces")
    func sessionRailDisplayHelpersAndWorkspaceNoiseFiltering() {
        let cronSession = makeSummary(
            id: "cron-1",
            title: "Cron: 每日检查",
            workspacePath: "/Users/demo/Projects/adeck1",
            channelKind: "cli",
            agentID: "assistant",
            sessionKey: "cron:job-daily:run:abc123"
        )
        #expect(cronSession.isCronSession)
        #expect(cronSession.cronJobID == "job-daily")
        #expect(cronSession.cronDeduplicationKey == "job:job-daily")
        #expect(cronSession.railSourceKind == .cron)
        #expect(cronSession.railDisplayTitle == "每日检查")
        #expect(cronSession.channelBadgeLabel == String(localized: "Cron"))
        #expect(!cronSession.isAutoGeneratedBotWorkspace)
        #expect(cronSession.meaningfulWorkspaceDisplayName == "adeck1")

        let defaultBotScratch = makeSummary(
            id: "local-1",
            title: "帮我看看",
            workspacePath: "/Users/demo/.adeck/workspaces/bot",
            channelKind: "mac_client",
            agentID: "assistant"
        )
        #expect(!defaultBotScratch.isCronSession)
        #expect(defaultBotScratch.railSourceKind == .local)
        #expect(defaultBotScratch.railDisplayTitle == "帮我看看")
        #expect(defaultBotScratch.isAutoGeneratedBotWorkspace)
        #expect(defaultBotScratch.meaningfulWorkspaceDisplayName == nil)

        let wechatAutoDir = makeSummary(
            id: "wx-1",
            title: "微信对话",
            workspacePath: "/Users/demo/.adeck/daemon/bot/Assistant/Session1-261226-20_01_37",
            channelKind: "wechat_claw",
            agentID: "assistant"
        )
        #expect(wechatAutoDir.railSourceKind == .wechat)
        #expect(wechatAutoDir.isAutoGeneratedBotWorkspace)
        #expect(wechatAutoDir.meaningfulWorkspaceDisplayName == nil)
    }

    @Test("visibleSessions collapses repeated idle Cron runs to the newest execution while preserving presented or pinned runs")
    func visibleSessionsCollapseRepeatedCronRuns() {
        let store = AdeckDaemonRailWorkspaceStore(defaults: makeDefaults())
        let cronToday = makeSummary(
            id: "cron-today",
            title: "Cron: 每日检查",
            channelKind: "cli",
            updatedAt: "2027-01-01T09:00:00Z",
            agentID: "assistant",
            sessionKey: "cron:job-daily:run:run-2"
        )
        let chat = makeSummary(
            id: "chat-1",
            title: "帮我看看 adeck",
            channelKind: "mac_client",
            updatedAt: "2027-01-01T08:42:00Z",
            agentID: "assistant"
        )
        let wechat = makeSummary(
            id: "wx-1",
            title: "微信对话",
            channelKind: "wechat_claw",
            updatedAt: "2026-12-31T20:01:37Z",
            agentID: "assistant"
        )
        let cronYesterday = makeSummary(
            id: "cron-yesterday",
            title: "Cron: 每日检查",
            channelKind: "cli",
            updatedAt: "2026-12-31T09:00:00Z",
            agentID: "assistant",
            sessionKey: "cron:job-daily:run:run-1"
        )
        let all = [cronToday, chat, wechat, cronYesterday]

        let visible = store.visibleSessions(
            forBotID: "assistant",
            sessions: all,
            dispatches: [],
            openAttentions: [],
            runningConversationIDs: [],
            presentedIDs: []
        )
        #expect(visible.map(\.id) == ["cron-today", "chat-1", "wx-1"])

        // Opening an older Cron run from History keeps it visible alongside the newest run.
        let visibleWithPresentedOldCron = store.visibleSessions(
            forBotID: "assistant",
            sessions: all,
            dispatches: [],
            openAttentions: [],
            runningConversationIDs: [],
            presentedIDs: ["cron-yesterday"]
        )
        #expect(visibleWithPresentedOldCron.contains(where: { $0.id == "cron-yesterday" }))
        #expect(visibleWithPresentedOldCron.contains(where: { $0.id == "cron-today" }))
    }

    @Test("AdeckDaemonRailTimestampFormatter formats today, yesterday, year-boundary, old dates, and elapsed durations")
    func railTimestampFormatterFormatsCompactAndElapsedStrings() throws {
        var calendar = Calendar(identifier: .gregorian)
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        calendar.timeZone = utc

        let now = try #require(AdeckDaemonRailTimestampFormatter.parseDate("2027-01-01T12:15:00Z"))

        #expect(
            AdeckDaemonRailTimestampFormatter.compactTimestamp(
                for: "2027-01-01T09:05:00Z",
                now: now,
                calendar: calendar
            ) == "09:05"
        )
        #expect(
            AdeckDaemonRailTimestampFormatter.compactTimestamp(
                for: "2026-12-31T20:01:37Z",
                now: now,
                calendar: calendar
            ) == String(localized: "Yest.")
        )
        // Cross-year recent date within 180 days stays MM/dd rather than jumping to yy/MM.
        #expect(
            AdeckDaemonRailTimestampFormatter.compactTimestamp(
                for: "2026-12-26T16:36:34.123456Z",
                now: now,
                calendar: calendar
            ) == "12/26"
        )
        #expect(
            AdeckDaemonRailTimestampFormatter.compactTimestamp(
                for: "2025-06-10T10:00:00Z",
                now: now,
                calendar: calendar
            ) == "25/06"
        )
        #expect(
            AdeckDaemonRailTimestampFormatter.fullTooltipTimestamp(
                for: "2027-01-01T09:05:12Z",
                timeZone: utc
            ) == "2027-01-01 09:05:12"
        )

        let started42sAgo = now.addingTimeInterval(-42)
        let started65mAgo = now.addingTimeInterval(-3900)
        let startedStale = now.addingTimeInterval(-90_000)
        #expect(AdeckDaemonRailTimestampFormatter.elapsedDuration(since: started42sAgo, now: now) == "00:42")
        #expect(AdeckDaemonRailTimestampFormatter.elapsedDuration(since: started65mAgo, now: now) == "1h 05m")
        #expect(AdeckDaemonRailTimestampFormatter.elapsedDuration(since: startedStale, now: now) == nil)
    }
}
