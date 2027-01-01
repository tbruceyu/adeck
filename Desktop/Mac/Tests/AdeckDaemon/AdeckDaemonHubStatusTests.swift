import SwiftUI
import Testing
@testable import Adeck

@Suite("AdeckDaemonHubStatus")
struct AdeckDaemonHubStatusTests {
    @Test("aggregate status prioritizes active AdeckDaemon work over channel states")
    func busyTakesPrecedence() {
        let status = AdeckDaemonHubStatus.computeAggregate(
            isBusy: true,
            channelStatuses: [.connected(detail: "alice"), .error("timeout")]
        )
        #expect(status == .busy)
        #expect(status.shouldPulse)
    }

    @Test("aggregate status reports total connected channels when idle")
    func connectedCountAggregatesAcrossChannels() {
        let status = AdeckDaemonHubStatus.computeAggregate(
            isBusy: false,
            channelStatuses: [.connected(detail: "alice"), .connected(detail: "Bot"), .disabled]
        )
        #expect(status == .connected(2))
        #expect(!status.shouldPulse)
    }

    @Test("aggregate status reports connecting when no channel is connected yet")
    func connectingBeforeError() {
        let status = AdeckDaemonHubStatus.computeAggregate(
            isBusy: false,
            channelStatuses: [.connecting(detail: nil), .error("expired"), .unconfigured]
        )
        #expect(status == .connecting)
        #expect(status.shouldPulse)
    }

    @Test("aggregate status surfaces error when no channel is active or connecting")
    func errorWhenNoConnectedOrConnecting() {
        let status = AdeckDaemonHubStatus.computeAggregate(
            isBusy: false,
            channelStatuses: [.disabled, .error("offline"), .unconfigured]
        )
        #expect(status == .error)
        #expect(!status.shouldPulse)
    }

    @Test("aggregate status falls back to idle when all channels are disabled or unconfigured")
    func idleWhenAllInactive() {
        let status = AdeckDaemonHubStatus.computeAggregate(
            isBusy: false,
            channelStatuses: [.disabled, .unconfigured]
        )
        #expect(status == .idle)
        #expect(!status.shouldPulse)
    }

    @Test("registered channel IDs include mobile app, feishu, and weChat in display order")
    func channelOrder() {
        #expect(AdeckDaemonChannelID.allCases == [.mobileApp, .feishu, .weChat])
    }

    @Test("titlebar channels include connected, connecting, and errored channels in order")
    func titlebarChannelsFilterInactiveChannels() {
        let descriptors = [
            AdeckDaemonChannelDescriptor(
                id: .mobileApp,
                title: "Adeck Mobile App",
                subtitle: "",
                icon: "iphone.radiowaves.left.and.right",
                compactIcon: "iphone",
                tintColor: .blue,
                status: .connected(detail: "alice"),
                statusSummary: "Connected"
            ),
            AdeckDaemonChannelDescriptor(
                id: .feishu,
                title: "Feishu / Lark Bot",
                subtitle: "",
                icon: "paperplane.fill",
                compactIcon: "paperplane.fill",
                tintColor: .teal,
                status: .disabled,
                statusSummary: "Disabled"
            ),
            AdeckDaemonChannelDescriptor(
                id: .weChat,
                title: "WeChat",
                subtitle: "",
                icon: "bubble.left.and.bubble.right.fill",
                compactIcon: "bubble.left.and.bubble.right.fill",
                tintColor: .green,
                status: .error("expired"),
                statusSummary: "Attention needed"
            ),
        ]

        let visible = AdeckDaemonHubStatus.titlebarChannels(from: descriptors)
        #expect(visible.map(\.id) == [.mobileApp, .weChat])
        #expect(AdeckDaemonChannelConnectionStatus.connecting(detail: nil).isVisibleInTitlebar)
        #expect(!AdeckDaemonChannelConnectionStatus.unconfigured.isVisibleInTitlebar)
    }

    @Test("tooltip summary includes connected, connecting, and errored channels simultaneously")
    func tooltipSummarySurfacesMixedChannelStates() {
        let descriptors = [
            AdeckDaemonChannelDescriptor(
                id: .mobileApp,
                title: "Adeck Mobile App",
                subtitle: "",
                icon: "iphone.radiowaves.left.and.right",
                compactIcon: "iphone",
                tintColor: .blue,
                status: .connected(detail: "alice"),
                statusSummary: "Connected"
            ),
            AdeckDaemonChannelDescriptor(
                id: .feishu,
                title: "Feishu / Lark Bot",
                subtitle: "",
                icon: "paperplane.fill",
                compactIcon: "paperplane.fill",
                tintColor: .teal,
                status: .connecting(detail: nil),
                statusSummary: "Connecting"
            ),
            AdeckDaemonChannelDescriptor(
                id: .weChat,
                title: "WeChat",
                subtitle: "",
                icon: "bubble.left.and.bubble.right.fill",
                compactIcon: "bubble.left.and.bubble.right.fill",
                tintColor: .green,
                status: .error("offline"),
                statusSummary: "Attention needed"
            ),
        ]

        let summary = AdeckDaemonHubStatus.makeTooltipSummary(
            isBusy: false,
            managedTerminalCount: 0,
            channels: descriptors
        )
        #expect(summary.contains("Adeck Mobile App"))
        #expect(summary.contains("Feishu / Lark Bot"))
        #expect(summary.contains("WeChat"))
    }

    @Test("tooltip summary highlights channels actively processing a request")
    func tooltipSummarySurfacesProcessingChannels() {
        let descriptors = [
            AdeckDaemonChannelDescriptor(
                id: .weChat,
                title: "WeChat",
                subtitle: "",
                icon: "bubble.left.and.bubble.right.fill",
                compactIcon: "bubble.left.and.bubble.right.fill",
                tintColor: .green,
                status: .connected(detail: nil),
                statusSummary: "Connected",
                isProcessing: true
            ),
        ]

        let summary = AdeckDaemonHubStatus.makeTooltipSummary(
            isBusy: true,
            managedTerminalCount: 0,
            channels: descriptors
        )
        #expect(summary.contains("WeChat"))
        #expect(descriptors[0].isProcessing)
    }

    @Test("stale daemon check never kills a daemon managing a different data directory")
    func staleCheckProtectsForeignDataDir() {
        let now = Date()
        let isStale = AdeckDaemonSupervisor.isRunningDaemonStale(
            runningExecutablePath: "/Applications/Adeck.app/Contents/MacOS/adeck-daemon",
            runningStartedAt: now.addingTimeInterval(-3600),
            bundledBinaryPath: "/Applications/Adeck.app/Contents/MacOS/adeck-daemon",
            bundledModifiedAt: now,
            runningDataDir: "/Users/alice/.adeck/daemon",
            expectedDataDir: "/tmp/pipeline-runs/l2/daemon"
        )
        #expect(!isStale)
    }

    @Test("stale daemon check never allows a Debug build to kill installed Release daemon")
    func staleCheckProtectsInstalledReleaseFromDebugBuild() {
        let now = Date()
        let isStale = AdeckDaemonSupervisor.isRunningDaemonStale(
            runningExecutablePath: "/Applications/Adeck.app/Contents/MacOS/adeck-daemon",
            runningStartedAt: now.addingTimeInterval(-3600),
            bundledBinaryPath: "/Users/alice/Library/Developer/Xcode/DerivedData/Ghostty/Build/Products/Debug/Adeck.app/Contents/MacOS/adeck-daemon",
            bundledModifiedAt: now,
            runningDataDir: "/Users/alice/.adeck/daemon",
            expectedDataDir: "/Users/alice/.adeck/daemon"
        )
        #expect(!isStale)
    }

    @Test("stale daemon check restarts upgraded Release daemon sharing the same data directory")
    func staleCheckAllowsSameReleaseUpgrade() {
        let now = Date()
        let isStale = AdeckDaemonSupervisor.isRunningDaemonStale(
            runningExecutablePath: "/Applications/Adeck.app/Contents/MacOS/adeck-daemon",
            runningStartedAt: now.addingTimeInterval(-3600),
            bundledBinaryPath: "/Applications/Adeck.app/Contents/MacOS/adeck-daemon",
            bundledModifiedAt: now,
            runningDataDir: "/Users/alice/.adeck/daemon",
            expectedDataDir: "/Users/alice/.adeck/daemon"
        )
        #expect(isStale)
    }

    @Test("identical binary SHA-256 skips daemon restart even when app repackage bumps mtime")
    func staleCheckSkipsRestartWhenBinaryFingerprintMatches() {
        let now = Date()
        let sameHash = String(repeating: "a", count: 64)
        let isStale = AdeckDaemonSupervisor.isRunningDaemonStale(
            runningExecutablePath: "/Applications/Adeck.app/Contents/MacOS/adeck-daemon",
            runningStartedAt: now.addingTimeInterval(-3600),
            bundledBinaryPath: "/Applications/Adeck.app/Contents/MacOS/adeck-daemon",
            bundledModifiedAt: now,
            runningDataDir: "/Users/alice/.adeck/daemon",
            expectedDataDir: "/Users/alice/.adeck/daemon",
            runningBinarySHA256: sameHash,
            bundledBinarySHA256: sameHash
        )
        #expect(!isStale)

        let differentHash = String(repeating: "b", count: 64)
        let changed = AdeckDaemonSupervisor.isRunningDaemonStale(
            runningExecutablePath: "/Applications/Adeck.app/Contents/MacOS/adeck-daemon",
            runningStartedAt: now.addingTimeInterval(-3600),
            bundledBinaryPath: "/Applications/Adeck.app/Contents/MacOS/adeck-daemon",
            bundledModifiedAt: now.addingTimeInterval(-7200),
            runningDataDir: "/Users/alice/.adeck/daemon",
            expectedDataDir: "/Users/alice/.adeck/daemon",
            runningBinarySHA256: sameHash,
            bundledBinarySHA256: differentHash
        )
        #expect(changed)
    }

    @Test("daemon upgrade decision defers restart while active Bot work is running")
    func daemonUpgradeDecisionDrainsBeforeRestart() {
        #expect(
            AdeckDaemonSupervisor.evaluateDaemonUpgrade(isStale: false, activeBotWorkCount: 3)
                == .keepRunning
        )
        #expect(
            AdeckDaemonSupervisor.evaluateDaemonUpgrade(isStale: true, activeBotWorkCount: 0)
                == .restartImmediately
        )
        #expect(
            AdeckDaemonSupervisor.evaluateDaemonUpgrade(isStale: true, activeBotWorkCount: 2)
                == .deferUntilIdle(activeWorkCount: 2)
        )
    }

    @Test("app-exit daemon termination stops owned/same-channel daemon while respecting channel isolation")
    func appExitDaemonTerminationGuards() {
        // Directly managed child daemon is always stopped on normal app quit.
        #expect(
            AdeckDaemonSupervisor.shouldTerminateDaemonOnAppExit(
                isManaged: true,
                runningExecutablePath: nil,
                appBundlePath: "/Users/alice/Projects/adeck/out/mac/Adeck.app",
                runningDataDir: nil,
                expectedDataDir: "/Users/alice/.adeck/daemon-debug",
                hasExternalLaunchAgentPlist: true
            )
        )

        // Adopted same-channel daemon is stopped on normal quit when no LaunchAgent owns it.
        #expect(
            AdeckDaemonSupervisor.shouldTerminateDaemonOnAppExit(
                isManaged: false,
                runningExecutablePath: "/Users/alice/Projects/adeck/out/mac/Adeck.app/Contents/MacOS/adeck-daemon",
                appBundlePath: "/Users/alice/Projects/adeck/out/mac/Adeck.app",
                runningDataDir: "/Users/alice/.adeck/daemon-debug",
                expectedDataDir: "/Users/alice/.adeck/daemon-debug",
                hasExternalLaunchAgentPlist: false
            )
        )

        // Adopted Release daemon is stopped when quitting installed Release app.
        #expect(
            AdeckDaemonSupervisor.shouldTerminateDaemonOnAppExit(
                isManaged: false,
                runningExecutablePath: "/Applications/Adeck.app/Contents/MacOS/adeck-daemon",
                appBundlePath: "/Applications/Adeck.app",
                runningDataDir: "/Users/alice/.adeck/daemon",
                expectedDataDir: "/Users/alice/.adeck/daemon",
                hasExternalLaunchAgentPlist: false
            )
        )

        // Debug app must NEVER terminate installed Release daemon.
        #expect(
            !AdeckDaemonSupervisor.shouldTerminateDaemonOnAppExit(
                isManaged: false,
                runningExecutablePath: "/Applications/Adeck.app/Contents/MacOS/adeck-daemon",
                appBundlePath: "/Users/alice/Projects/adeck/out/mac/Adeck.app",
                runningDataDir: "/Users/alice/.adeck/daemon",
                expectedDataDir: "/Users/alice/.adeck/daemon",
                hasExternalLaunchAgentPlist: false
            )
        )

        // Foreign data_dir is protected.
        #expect(
            !AdeckDaemonSupervisor.shouldTerminateDaemonOnAppExit(
                isManaged: false,
                runningExecutablePath: "/Users/alice/Projects/adeck/out/mac/Adeck.app/Contents/MacOS/adeck-daemon",
                appBundlePath: "/Users/alice/Projects/adeck/out/mac/Adeck.app",
                runningDataDir: "/tmp/other-daemon",
                expectedDataDir: "/Users/alice/.adeck/daemon-debug",
                hasExternalLaunchAgentPlist: false
            )
        )

        // Reused PID belonging to an unrelated process is never signaled.
        #expect(
            !AdeckDaemonSupervisor.shouldTerminateDaemonOnAppExit(
                isManaged: false,
                runningExecutablePath: "/bin/sleep",
                appBundlePath: "/Applications/Adeck.app",
                runningDataDir: "/Users/alice/.adeck/daemon",
                expectedDataDir: "/Users/alice/.adeck/daemon",
                hasExternalLaunchAgentPlist: false
            )
        )

        // External LaunchAgent service is preserved for adopted daemons.
        #expect(
            !AdeckDaemonSupervisor.shouldTerminateDaemonOnAppExit(
                isManaged: false,
                runningExecutablePath: "/Applications/Adeck.app/Contents/MacOS/adeck-daemon",
                appBundlePath: "/Applications/Adeck.app",
                runningDataDir: "/Users/alice/.adeck/daemon",
                expectedDataDir: "/Users/alice/.adeck/daemon",
                hasExternalLaunchAgentPlist: true
            )
        )
    }

    @Test("AdeckDaemonHealth decodes binary_sha256, active_coordinator_turns, and interrupted counts")
    func healthDecodesFingerprintAndActiveBotWork() throws {
        let json = """
        {
          "ok": true,
          "service": "adeck-daemon",
          "version": "0.1.1",
          "binary_sha256": "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
          "pid": 12345,
          "active_coordinator_turns": 2,
          "interrupted_coordinator_turns": 1,
          "active_dispatches": 3
        }
        """.data(using: .utf8)!

        let health = try JSONDecoder().decode(AdeckDaemonHealth.self, from: json)
        #expect(health.binarySHA256?.count == 64)
        #expect(health.activeCoordinatorTurns == 2)
        #expect(health.interruptedCoordinatorTurns == 1)
        #expect(health.activeDispatches == 3)
        #expect(health.activeBotWorkCount == 5)
    }

    @Test("AdeckDaemon terminal turn classification separates completions from stops and errors")
    func adeckDaemonTerminalTurnClassification() {
        #expect(AdeckDaemonHUDNotificationPolicy.terminalTurnKind(for: "turn.completed") == .completed)
        #expect(AdeckDaemonHUDNotificationPolicy.terminalTurnKind(for: "turn.finished") == .completed)
        #expect(AdeckDaemonHUDNotificationPolicy.terminalTurnKind(for: "turn.stopped") == .interrupted)
        #expect(AdeckDaemonHUDNotificationPolicy.terminalTurnKind(for: "turn.canceled") == .interrupted)
        #expect(AdeckDaemonHUDNotificationPolicy.terminalTurnKind(for: "turn.error") == .interrupted)
        #expect(AdeckDaemonHUDNotificationPolicy.terminalTurnKind(for: "turn.started") == nil)
        #expect(AdeckDaemonHUDNotificationPolicy.terminalTurnKind(for: "turn.delta") == nil)
    }

    @Test("AdeckDaemon historical backlog detector ignores pre-connection events and accepts live events")
    func adeckDaemonHistoricalBacklogDetection() {
        let connectedAt = AdeckDaemonConversationTurnBuilder.parseDate("2026-12-25T02:46:57Z")!
        let oldEventJSON = #"{"seq":106951,"event_type":"turn.stopped","session_id":"c657","created_at":"2026-12-24T23:30:49.125734+00:00"}"#
        let liveEventJSON = #"{"seq":106957,"event_type":"turn.completed","session_id":"live-1","created_at":"2026-12-25T02:48:39.071055+00:00"}"#
        let withinGraceJSON = #"{"seq":106956,"event_type":"turn.started","session_id":"live-1","created_at":"2026-12-25T02:46:55.500000+00:00"}"#

        #expect(AdeckDaemonHUDNotificationPolicy.isHistoricalBacklogEvent(rawJSON: oldEventJSON, streamConnectedAt: connectedAt))
        #expect(!AdeckDaemonHUDNotificationPolicy.isHistoricalBacklogEvent(rawJSON: liveEventJSON, streamConnectedAt: connectedAt))
        #expect(!AdeckDaemonHUDNotificationPolicy.isHistoricalBacklogEvent(rawJSON: withinGraceJSON, streamConnectedAt: connectedAt))
    }

    @Test("AdeckDaemon turn preview never pairs an unanswered newer prompt with an older assistant reply")
    func adeckDaemonTurnPreviewPairing() {
        let makeMsg = { (id: String, ordinal: Int, role: AdeckDaemonMessageRole, content: String) in
            AdeckDaemonMessage(
                id: id,
                runID: nil,
                ordinal: ordinal,
                role: role,
                content: content,
                status: .final,
                revision: 1,
                clientOperationID: nil,
                createdAt: "2026-12-24T14:44:59Z",
                updatedAt: "2026-12-24T14:44:59Z"
            )
        }

        let stoppedAfterFollowUp = [
            makeMsg("m1", 1, .user, "Build automation pipeline"),
            makeMsg("m2", 2, .assistant, "Old Turn 1 analysis"),
            makeMsg("m3", 3, .user, "How is it going?"),
        ]
        let unansweredPreview = AdeckDaemonHUDNotificationPolicy.resolveTurnPreview(
            messages: stoppedAfterFollowUp,
            streamedReply: nil,
            isRunning: false
        )
        #expect(unansweredPreview.lastUserPrompt == "How is it going?")
        #expect(unansweredPreview.lastUserPromptAt == AdeckDaemonConversationTurnBuilder.parseDate("2026-12-24T14:44:59Z"))
        #expect(unansweredPreview.lastAssistantMessage == nil)

        let runningWithStream = AdeckDaemonHUDNotificationPolicy.resolveTurnPreview(
            messages: stoppedAfterFollowUp,
            streamedReply: "Working on stage 2...",
            isRunning: true
        )
        #expect(runningWithStream.lastUserPrompt == "How is it going?")
        #expect(runningWithStream.lastAssistantMessage == "Working on stage 2...")

        let answeredConversation = stoppedAfterFollowUp + [
            makeMsg("m4", 4, .assistant, "Pipeline is ready."),
        ]
        let answeredPreview = AdeckDaemonHUDNotificationPolicy.resolveTurnPreview(
            messages: answeredConversation,
            streamedReply: nil,
            isRunning: false
        )
        #expect(answeredPreview.lastUserPrompt == "How is it going?")
        #expect(answeredPreview.lastAssistantMessage == "Pipeline is ready.")
    }

    @Test("AdeckDaemonConversationTurnBuilder preserves enriched thinking, tools, checklistMeta, diffs, interleaved responses, and hydrated outputs")
    func botConversationTurnBuilderPreservesEnrichedTranscriptData() {
        let user = AdeckDaemonMessage(
            id: "u1",
            runID: nil,
            ordinal: 1,
            role: .user,
            content: "Fix channel capability matrix",
            status: .final,
            revision: 1,
            clientOperationID: nil,
            createdAt: "2026-12-26T10:00:00Z",
            updatedAt: "2026-12-26T10:00:00Z"
        )
        let checklistMeta = AgentChecklistToolMeta(
            kind: "update",
            completed: 1,
            total: 2,
            activeTitle: "Edit channel config",
            taskID: nil,
            status: .inProgress
        )
        let assistant = AdeckDaemonMessage(
            id: "a1",
            runID: "run-1",
            ordinal: 2,
            role: .assistant,
            content: "First note\n\nAll done.",
            status: .final,
            revision: 1,
            clientOperationID: nil,
            createdAt: "2026-12-26T10:00:10Z",
            updatedAt: "2026-12-26T10:00:10Z",
            activities: [
                AdeckDaemonToolActivity(
                    id: "th-1",
                    name: AgentToolUse.thinkingToolName,
                    input: "Inspect channel capability profile first.",
                    output: nil,
                    hasOutput: false,
                    status: "completed",
                    timestampSecs: 1_798_279_201
                ),
                AdeckDaemonToolActivity(
                    id: "call-1",
                    name: "read_file",
                    input: #"{"Path":"/tmp/channels.rs"}"#,
                    output: nil,
                    hasOutput: true,
                    status: "completed",
                    timestampSecs: 1_798_279_202
                ),
                AdeckDaemonToolActivity(
                    id: "call-2",
                    name: "update_steps",
                    input: #"{"steps":[]}"#,
                    output: nil,
                    hasOutput: false,
                    status: "completed",
                    timestampSecs: 1_798_279_205,
                    checklistMeta: checklistMeta
                ),
            ],
            diffs: [
                AdeckDaemonCodeDiff(
                    id: "diff-1",
                    toolName: "edit_file",
                    filePath: "channels.rs",
                    patch: "@@ -1 +1 @@\n-old\n+new\n",
                    additions: 1,
                    deletions: 1,
                    turnID: "tr-1",
                    timestampSecs: 1_798_279_206
                ),
            ],
            responseSegments: [
                AdeckDaemonResponseSegment(text: "First note", timestampSecs: 1_798_279_203),
                AdeckDaemonResponseSegment(text: "All done.", timestampSecs: 1_798_279_209),
            ],
            turnStartedAtSecs: 1_798_279_200,
            turnEndedAtSecs: 1_798_279_210
        )

        let turns = AdeckDaemonConversationTurnBuilder.buildTurns(
            messages: [user, assistant],
            streamingText: nil,
            isRunning: false,
            hydratedToolOutputs: ["call-1": "fn supports_wechat() -> bool { false }"]
        )

        #expect(turns.count == 1)
        let turn = turns[0]
        #expect(turn.tools.count == 3)
        #expect(turn.tools[0].isThinking)
        #expect(turn.tools[1].output == "fn supports_wechat() -> bool { false }")
        #expect(turn.tools[1].hasOutput)
        #expect(turn.tools[2].checklistMeta == checklistMeta)
        #expect(turn.diffs.count == 1)
        #expect(turn.diffs[0].filePath == "channels.rs")
        #expect(turn.responses.count == 2)
        #expect(turn.responses[0].text == "First note")
        #expect(turn.responses[1].text == "All done.")
        #expect(AdeckDaemonConversationTurnBuilder.rawActivityID(forToolID: turn.tools[1].id, turnID: turn.id) == "call-1")
    }

    @Test("AdeckDaemonConversationTurnBuilder scopes live stream items to active turn without duplicating synthetic stdout steps")
    func botConversationTurnBuilderFiltersAndDeduplicatesLiveStreamItems() {
        let completedUser = AdeckDaemonMessage(
            id: "u1",
            runID: nil,
            ordinal: 1,
            role: .user,
            content: "Turn 1",
            status: .final,
            revision: 1,
            clientOperationID: nil,
            createdAt: "2026-12-26T10:00:00Z",
            updatedAt: "2026-12-26T10:00:00Z"
        )
        let completedAssistant = AdeckDaemonMessage(
            id: "a1",
            runID: "r1",
            ordinal: 2,
            role: .assistant,
            content: "Done 1",
            status: .final,
            revision: 1,
            clientOperationID: nil,
            createdAt: "2026-12-26T10:00:20Z",
            updatedAt: "2026-12-26T10:00:20Z",
            activities: [
                AdeckDaemonToolActivity(id: "t1-call", name: "read_file", input: #"{"Path":"a.rs"}"#, status: "completed"),
            ],
            diffs: [
                AdeckDaemonCodeDiff(id: "t1-diff", toolName: "edit_file", filePath: "a.rs", patch: "", additions: 1, deletions: 0, turnID: "tr-1", timestampSecs: nil),
            ]
        )
        let activeUser = AdeckDaemonMessage(
            id: "u2",
            runID: nil,
            ordinal: 3,
            role: .user,
            content: "Turn 2",
            status: .final,
            revision: 1,
            clientOperationID: nil,
            createdAt: "2026-12-26T10:05:00Z",
            updatedAt: "2026-12-26T10:05:00Z"
        )
        let messages = [completedUser, completedAssistant, activeUser]
        let turn1Date = AdeckDaemonConversationTurnBuilder.parseDate("2026-12-26T10:00:05Z")!
        let turn2Date = AdeckDaemonConversationTurnBuilder.parseDate("2026-12-26T10:05:02Z")!

        let streamTools = [
            AgentToolUse(id: "t1-call", name: "read_file", input: #"{"Path":"a.rs"}"#, output: nil, status: .completed, turnID: "tr-1", timestamp: turn1Date),
            AgentToolUse(id: "t2-think", name: AgentToolUse.thinkingToolName, input: "Planning turn 2", output: nil, status: .completed, turnID: "tr-2", timestamp: turn2Date),
            AgentToolUse(id: "t2-call-1", name: "run_command", input: #"{"CommandLine":"git status"}"#, output: nil, status: .completed, turnID: "tr-2", timestamp: turn2Date.addingTimeInterval(1)),
        ]
        let streamDiffs = [
            AgentCodeDiff(id: "t1-diff", toolName: "edit_file", filePath: "a.rs", patch: "", additions: 1, deletions: 0, turnID: "tr-1", timestamp: turn1Date),
            AgentCodeDiff(id: "t2-diff", toolName: "edit_file", filePath: "b.rs", patch: "@@ -1 +1 @@\n-a\n+b\n", additions: 1, deletions: 1, turnID: "tr-2", timestamp: turn2Date.addingTimeInterval(2)),
        ]

        let filtered = AdeckDaemonConversationTurnBuilder.filterLiveStreamItemsForActiveTurn(
            streamTools: streamTools,
            streamDiffs: streamDiffs,
            messages: messages,
            liveTranscriptTurn: nil
        )
        #expect(filtered.tools.map(\.id) == ["t2-think", "t2-call-1"])
        #expect(filtered.diffs.map(\.id) == ["t2-diff"])

        // Stdout emits synthetic `agy-step-*` IDs for the same 1st tool plus a 2nd
        // not-yet-flushed tool: only the extra trailing 2nd tool should append.
        let turns = AdeckDaemonConversationTurnBuilder.buildTurns(
            messages: messages,
            streamingText: nil,
            streamingActivities: [
                AdeckDaemonToolActivity(id: "agy-step-1", name: "run_command", input: "", status: "completed"),
                AdeckDaemonToolActivity(id: "agy-step-2", name: "read_file", input: #"{"Path":"c.rs"}"#, status: "running"),
            ],
            isRunning: true,
            liveStreamTools: filtered.tools,
            liveStreamDiffs: filtered.diffs
        )
        #expect(turns.count == 2)
        #expect(turns[1].tools.map(\.name) == [AgentToolUse.thinkingToolName, "run_command", "read_file"])
        #expect(turns[1].diffs.map(\.filePath) == ["b.rs"])
    }

    @Test("AdeckDaemonBackend.compactedForRemoteRPC strips desktop enrichment and bounds payload size")
    @MainActor
    func compactedForRemoteRPCStripsMetadataAndBoundsTail() throws {
        let heavyActivities = [
            AdeckDaemonToolActivity(
                id: "act-1",
                name: "Bash",
                input: "cat huge.log",
                output: String(repeating: "x", count: 80_000),
                status: "completed"
            )
        ]
        let heavyDiffs = [
            AdeckDaemonCodeDiff(
                id: "diff-1",
                toolName: "edit_file",
                filePath: "huge.swift",
                patch: String(repeating: "+", count: 50_000),
                additions: 100,
                deletions: 0,
                turnID: nil,
                timestampSecs: nil
            )
        ]
        let messages = (1...20).map { idx in
            AdeckDaemonMessage(
                id: "m-\(idx)",
                runID: nil,
                ordinal: idx,
                role: idx % 2 == 1 ? .user : .assistant,
                content: "Message \(idx) " + String(repeating: "a", count: 900),
                status: .final,
                revision: 1,
                clientOperationID: "op-\(idx)",
                createdAt: "2026-12-27T14:00:00Z",
                updatedAt: "2026-12-27T14:00:00Z",
                activities: heavyActivities,
                diffs: heavyDiffs,
                responseSegments: [AdeckDaemonResponseSegment(text: "seg", timestampSecs: nil)],
                usage: AdeckDaemonTokenUsage(inputTokens: 9999, outputTokens: 100)
            )
        }
        let snapshot = AdeckDaemonConversationSnapshot(
            id: "conv-1",
            deviceID: "dev-1",
            title: "Long Bot Session",
            version: 20,
            latestEventSequence: 20,
            messages: messages,
            activeRun: nil,
            actions: [],
            plan: nil,
            adeckDaemonProjectID: nil,
            host: AdeckDaemonHostStatus(online: true, supported: true),
            pinned: false,
            createdAt: "2026-12-27T14:00:00Z",
            updatedAt: "2026-12-27T14:10:00Z",
            liveTranscriptTurn: AdeckDaemonLiveTranscriptTurn(
                turnID: "t-live",
                startedAtSecs: 100,
                activities: heavyActivities,
                diffs: heavyDiffs,
                responseSegments: []
            )
        )

        let compact = AdeckDaemonBackend.compactedForRemoteRPC(snapshot, maxBytes: 10_000)
        #expect(!compact.messages.isEmpty)
        #expect(compact.messages.count < snapshot.messages.count)
        #expect(compact.messages.last?.id == "m-20")
        #expect(compact.messages.last?.clientOperationID == "op-20")
        #expect(compact.messages.allSatisfy { $0.activities.isEmpty && $0.diffs.isEmpty && $0.usage == nil && $0.responseSegments.isEmpty })
        #expect(compact.liveTranscriptTurn == nil)
        let encoded = try JSONEncoder().encode(compact)
        #expect(encoded.count < 16_000)
    }
}
