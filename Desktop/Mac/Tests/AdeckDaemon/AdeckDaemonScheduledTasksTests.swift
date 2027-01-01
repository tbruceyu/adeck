import Foundation
import SwiftUI
import Testing
@testable import Adeck

@Suite("AdeckDaemon Bot-Bound Scheduled Tasks")
struct AdeckDaemonScheduledTasksTests {
    @Test("DaemonCronJob decodes Bot binding, delivery, and timing fields")
    func decodesFullBotBoundCronJob() throws {
        let json = Data("""
        {
          "id": "job-1",
          "name": "Morning Brief",
          "enabled": true,
          "schedule_kind": "cron",
          "interval_secs": 3600,
          "cron_expr": "0 9 * * 1-5",
          "run_at": null,
          "timezone": "Asia/Shanghai",
          "delete_after_run": false,
          "retry_max_attempts": 3,
          "mode": "coordinator",
          "agent_id": "devops",
          "target_id": "local",
          "executor": "codex",
          "workspace_path": "/Users/demo/repo",
          "prompt": "Check system status",
          "delivery_channel_id": "ch-feishu-1",
          "delivery_target_id": "oc_group_123",
          "delivery_target_type": "group",
          "last_run_at": "2026-12-26T01:00:00Z",
          "next_run_at": "2026-12-27T01:00:00Z",
          "last_status": "succeeded",
          "last_error": null,
          "created_at": "2026-12-25T01:00:00Z",
          "updated_at": "2026-12-26T01:00:00Z"
        }
        """.utf8)

        let job = try JSONDecoder().decode(AdeckDaemonClient.DaemonCronJob.self, from: json)
        #expect(job.id == "job-1")
        #expect(job.effectiveBotID == "devops")
        #expect(job.scheduleKind == "cron")
        #expect(job.cronExpr == "0 9 * * 1-5")
        #expect(job.timezone == "Asia/Shanghai")
        #expect(job.retryMaxAttempts == 3)
        #expect(job.mode == "coordinator")
        #expect(job.deliveryChannelID == "ch-feishu-1")
        #expect(job.deliveryTargetID == "oc_group_123")
        #expect(job.lastStatus == "succeeded")
    }

    @Test("Legacy unbound DaemonCronJob defaults effectiveBotID to assistant")
    func legacyUnboundJobDefaultsToAssistant() throws {
        let json = Data("""
        {
          "id": "job-legacy",
          "name": "Legacy Task",
          "enabled": true,
          "schedule_kind": "interval",
          "interval_secs": 900,
          "timezone": "local",
          "mode": "dispatch",
          "agent_id": null,
          "target_id": "local",
          "executor": "claude",
          "workspace_path": "/tmp",
          "prompt": "Ping"
        }
        """.utf8)

        let job = try JSONDecoder().decode(AdeckDaemonClient.DaemonCronJob.self, from: json)
        #expect(job.agentID == nil)
        #expect(job.effectiveBotID == "assistant")
    }

    @Test("Draft request body encodes bot binding and clears optional fields on update")
    func draftRequestBodyCreateAndUpdate() {
        let draft = AdeckDaemonClient.DaemonCronJobDraft(
            name: "  Daily Digest  ",
            agentID: "coder",
            scheduleKind: "cron",
            intervalSecs: 1800,
            cronExpr: "0 9 * * *",
            runAtISO8601: nil,
            timezone: "Asia/Shanghai",
            deleteAfterRun: false,
            retryMaxAttempts: 2,
            mode: "coordinator",
            targetID: nil,
            executor: nil,
            workspacePath: nil,
            prompt: "Summarize PRs",
            deliveryChannelID: nil,
            enabled: true
        )

        let createBody = draft.toRequestBody(isUpdate: false)
        #expect(createBody["name"] as? String == "Daily Digest")
        #expect(createBody["agent_id"] as? String == "coder")
        #expect(createBody["cron_expr"] as? String == "0 9 * * *")
        #expect(createBody["executor"] == nil)
        #expect(createBody["workspace_path"] == nil)
        #expect(createBody["delivery_channel_id"] == nil)

        let updateBody = draft.toRequestBody(isUpdate: true)
        #expect(updateBody["executor"] as? String == "")
        #expect(updateBody["target_id"] as? String == "")
        #expect(updateBody["workspace_path"] as? String == "")
        #expect(updateBody["delivery_channel_id"] is NSNull)
        #expect(updateBody["run_at"] is NSNull)
    }

    @Test("Filter scopes jobs by bound Bot, status, and search query")
    func filterJobsByBotStatusAndQuery() {
        let bots: [String: VaultAgentProfile] = [
            "assistant": VaultAgentProfile(id: "assistant", name: "assistant", title: "Assistant"),
            "coder": VaultAgentProfile(id: "coder", name: "coder", title: "Code Reviewer"),
            "devops": VaultAgentProfile(id: "devops", name: "devops", title: "DevOps"),
        ]
        let jobs = [
            AdeckDaemonClient.DaemonCronJob(
                id: "1",
                name: "Morning Brief",
                enabled: true,
                scheduleKind: "cron",
                cronExpr: "0 9 * * 1-5",
                agentID: nil,
                prompt: "Summarize daily priorities"
            ),
            AdeckDaemonClient.DaemonCronJob(
                id: "2",
                name: "PR Audit",
                enabled: false,
                scheduleKind: "interval",
                intervalSecs: 1800,
                agentID: "coder",
                prompt: "Check open pull requests"
            ),
            AdeckDaemonClient.DaemonCronJob(
                id: "3",
                name: "Cluster Check",
                enabled: true,
                scheduleKind: "cron",
                cronExpr: "*/15 * * * *",
                agentID: "devops",
                prompt: "Inspect pods"
            ),
        ]

        // Legacy nil agent_id matches "assistant" scope
        let assistantJobs = AdeckDaemonScheduleFormatter.filterJobs(jobs, scopedBotID: "assistant", botsByID: bots)
        #expect(assistantJobs.map(\.id) == ["1"])

        // Status filtering
        let pausedJobs = AdeckDaemonScheduleFormatter.filterJobs(jobs, statusFilter: .paused, botsByID: bots)
        #expect(pausedJobs.map(\.id) == ["2"])

        let activeJobs = AdeckDaemonScheduleFormatter.filterJobs(jobs, statusFilter: .enabled, botsByID: bots)
        #expect(activeJobs.map(\.id) == ["1", "3"])

        // Search matches Bot title and cron expression
        let byBotTitle = AdeckDaemonScheduleFormatter.filterJobs(jobs, searchText: "reviewer", botsByID: bots)
        #expect(byBotTitle.map(\.id) == ["2"])

        let byCronExpr = AdeckDaemonScheduleFormatter.filterJobs(jobs, searchText: "*/15", botsByID: bots)
        #expect(byCronExpr.map(\.id) == ["3"])

        // Search matches inherited Bot executor when job.executor is empty ("Inherit Bot Default").
        var botsWithExecutor = bots
        botsWithExecutor["assistant"] = VaultAgentProfile(
            id: "assistant",
            name: "assistant",
            title: "Assistant",
            defaultExecutor: "agy"
        )
        let byInheritedExec = AdeckDaemonScheduleFormatter.filterJobs(
            jobs,
            searchText: "agy",
            botsByID: botsWithExecutor
        )
        #expect(byInheritedExec.map(\.id) == ["1"])
    }

    @Test("Settings and Bot settings tabs include Scheduled Tasks")
    func tabsIncludeScheduledTasks() {
        #expect(AdeckDaemonBotSettingsTab.allCases.contains(.schedules))
        #expect(AdeckDaemonSettingsTab.allCases.contains(.schedules))
    }

    @Test("Canceled and running scheduled task statuses map cleanly")
    func statusColorsForRunningAndCanceled() {
        #expect(AdeckDaemonScheduleFormatter.statusColor(for: "canceled") == .secondary)
        #expect(AdeckDaemonScheduleFormatter.statusColor(for: "stopped") == .secondary)
        #expect(AdeckDaemonScheduleFormatter.statusColor(for: "ok") == .green)
        #expect(AdeckDaemonScheduleFormatter.statusColor(for: "failed") == .orange)
    }

    @Test("Cron and external turn SSE events trigger immediate sidebar session sync")
    func sessionSyncPolicyForCronAndExternalTurns() {
        let known: Set<String> = ["sess-old-1", "sess-old-2"]

        // Cron fire/finish and external turn.started always refresh the session roster.
        #expect(AdeckDaemonSessionSyncPolicy.shouldRefreshSessionsList(
            eventType: "cron.fired",
            sessionID: "sess-cron-new",
            knownSessionIDs: known
        ))
        #expect(AdeckDaemonSessionSyncPolicy.shouldRefreshSessionsList(
            eventType: "cron.finished",
            sessionID: "sess-old-1",
            knownSessionIDs: known
        ))
        #expect(AdeckDaemonSessionSyncPolicy.shouldRefreshSessionsList(
            eventType: "turn.started",
            sessionID: "sess-cron-new",
            knownSessionIDs: known
        ))

        // Mid-turn streaming/dispatch events self-heal unknown sessions without
        // causing redundant fetches for already-known sessions.
        #expect(AdeckDaemonSessionSyncPolicy.shouldRefreshSessionsList(
            eventType: "turn.activity",
            sessionID: "sess-cron-new",
            knownSessionIDs: known
        ))
        #expect(!AdeckDaemonSessionSyncPolicy.shouldRefreshSessionsList(
            eventType: "turn.activity",
            sessionID: "sess-old-1",
            knownSessionIDs: known
        ))
        #expect(AdeckDaemonSessionSyncPolicy.shouldRefreshSessionsList(
            eventType: "dispatch.launched",
            sessionID: "sess-cron-new",
            knownSessionIDs: known
        ))
        #expect(!AdeckDaemonSessionSyncPolicy.shouldRefreshSessionsList(
            eventType: "dispatch.launched",
            sessionID: "sess-old-1",
            knownSessionIDs: known
        ))

        // Unrelated metadata/hook events do not trigger session list fetches.
        #expect(!AdeckDaemonSessionSyncPolicy.shouldRefreshSessionsList(
            eventType: "cron.updated",
            sessionID: nil,
            knownSessionIDs: known
        ))
        #expect(!AdeckDaemonSessionSyncPolicy.shouldRefreshSessionsList(
            eventType: "hook.event",
            sessionID: "sess-cron-new",
            knownSessionIDs: known
        ))
    }

    @MainActor
    @Test("DaemonSession live running flags project into summary and snapshot")
    func daemonSessionActiveRunProjectsIntoSummaryAndSnapshot() throws {
        let runningJSON = """
        {
          "id": "fe554f0f-ffe1-4274-a830-2143d7377b8b",
          "session_key": "cron:job-1:run:e080fadf2e",
          "channel_id": null,
          "channel_kind": "cli",
          "agent_id": "assistant",
          "title": "Cron: 每日检查",
          "default_target_id": "local",
          "default_workspace": "/tmp/adeck1",
          "default_executor": "claude",
          "coordinator_cli_session_id": null,
          "state": "active",
          "created_at": "2026-12-26T16:36:34Z",
          "updated_at": "2026-12-26T16:36:34Z",
          "has_active_run": true,
          "active_run_state": "running"
        }
        """
        let runningSession = try JSONDecoder().decode(
            AdeckDaemonClient.DaemonSession.self,
            from: Data(runningJSON.utf8)
        )
        let summary = AdeckDaemonBackend.summary(
            from: runningSession,
            deviceID: "local",
            activeRun: nil,
            pinned: false
        )
        #expect(summary.hasActiveRun)
        #expect(summary.activeRunState == .running)
        #expect(summary.isLiveRunning)
        #expect(summary.effectiveBotID == "assistant")

        let snapshot = AdeckDaemonBackend.snapshot(
            from: AdeckDaemonClient.DaemonSessionDetail(session: runningSession, messages: []),
            deviceID: "local",
            activeRun: nil,
            optimisticMessages: [],
            livePartialTranscript: nil,
            pinned: false
        )
        #expect(snapshot.activeRun?.state == .running)
        #expect(snapshot.activeRun?.state.isActive == true)

        // Older daemon payloads omitting has_active_run / active_run_state still decode as idle.
        let legacyJSON = """
        {
          "id": "21cbff24-07b5-48bb-91dc-0929c95de7cf",
          "session_key": "cron:job-1:run:a05d39b8e5",
          "channel_id": null,
          "channel_kind": "cli",
          "agent_id": "assistant",
          "title": "Cron: 每日检查",
          "default_target_id": "local",
          "default_workspace": "/tmp/adeck1",
          "default_executor": "claude",
          "coordinator_cli_session_id": null,
          "state": "active",
          "created_at": "2026-12-26T14:35:41Z",
          "updated_at": "2026-12-26T14:35:41Z"
        }
        """
        let legacySession = try JSONDecoder().decode(
            AdeckDaemonClient.DaemonSession.self,
            from: Data(legacyJSON.utf8)
        )
        let legacySummary = AdeckDaemonBackend.summary(
            from: legacySession,
            deviceID: "local",
            activeRun: nil,
            pinned: false
        )
        #expect(!legacySummary.hasActiveRun)
        #expect(legacySummary.activeRunState == nil)
        #expect(!legacySummary.isLiveRunning)
    }

    @MainActor
    @Test("Optimistic user messages reconcile without duplicates even when daemon omits client_operation_id")
    func optimisticMessagesReconcileWithoutDuplicatesAcrossLegacyAndRepeatedPrompts() throws {
        let host = AdeckDaemonHostStatus(online: true, supported: true)
        func makeSnap(_ messages: [AdeckDaemonMessage]) -> AdeckDaemonConversationSnapshot {
            AdeckDaemonConversationSnapshot(
                id: "conv-cron-1",
                deviceID: "local",
                title: "Cron: 每日检查",
                version: max(1, messages.count),
                latestEventSequence: messages.count,
                messages: messages,
                activeRun: nil,
                actions: [],
                plan: nil,
                adeckDaemonProjectID: nil,
                host: host,
                pinned: false,
                createdAt: "2026-12-26T17:00:00Z",
                updatedAt: "2026-12-26T17:02:15Z"
            )
        }

        // Exact reproduction of the multi-turn duplicate bug:
        // Persisted daemon messages have clientOperationID == nil.
        let opt1 = AdeckDaemonStore.PendingOptimisticMessage(
            message: AdeckDaemonMessage(
                id: "optimistic-op-1",
                runID: nil,
                ordinal: 1,
                role: .user,
                content: "如何了",
                status: .pending,
                revision: 1,
                clientOperationID: "op-1",
                createdAt: "2026-12-26T17:00:27Z",
                updatedAt: "2026-12-26T17:00:27Z"
            ),
            baselineUserMessageCount: 0
        )
        let persisted1 = AdeckDaemonMessage(
            id: "db-user-1",
            runID: nil,
            ordinal: 1,
            role: .user,
            content: "如何了",
            status: .final,
            revision: 1,
            clientOperationID: nil,
            createdAt: "2026-12-26T17:00:27Z",
            updatedAt: "2026-12-26T17:00:27Z"
        )
        let reply1 = AdeckDaemonMessage(
            id: "db-asst-1",
            runID: nil,
            ordinal: 2,
            role: .assistant,
            content: "今天的每日检查已完成。",
            status: .final,
            revision: 1,
            clientOperationID: nil,
            createdAt: "2026-12-26T17:01:38Z",
            updatedAt: "2026-12-26T17:01:38Z"
        )

        // Turn 1 persisted with nil clientOperationID -> optimistic op-1 is absorbed cleanly.
        let afterTurn1 = AdeckDaemonStore.reconcileOptimisticEntries(
            pending: [opt1],
            into: makeSnap([persisted1, reply1])
        )
        #expect(afterTurn1.remaining.isEmpty)
        #expect(afterTurn1.snapshot.messages.map(\.id) == ["db-user-1", "db-asst-1"])

        // Turn 2 sends a repeated identical message ("如何了") after Turn 1 persisted (baseline = 1).
        let optRepeat = AdeckDaemonStore.PendingOptimisticMessage(
            message: AdeckDaemonMessage(
                id: "optimistic-op-repeat",
                runID: nil,
                ordinal: 3,
                role: .user,
                content: "如何了",
                status: .pending,
                revision: 1,
                clientOperationID: "op-repeat",
                createdAt: "2026-12-26T17:02:15Z",
                updatedAt: "2026-12-26T17:02:15Z"
            ),
            baselineUserMessageCount: 1
        )
        // Before SQLite writes Turn 2, baseline prevents falsely matching Turn 1's "如何了".
        let beforeRepeatPersists = AdeckDaemonStore.reconcileOptimisticEntries(
            pending: [optRepeat],
            into: makeSnap([persisted1, reply1])
        )
        #expect(beforeRepeatPersists.remaining.count == 1)
        #expect(beforeRepeatPersists.snapshot.messages.map(\.id) == ["db-user-1", "db-asst-1", "optimistic-op-repeat"])

        // Once SQLite persists Turn 2 (still nil clientOperationID), index 1 >= baseline 1 absorbs it.
        let persistedRepeat = AdeckDaemonMessage(
            id: "db-user-2",
            runID: nil,
            ordinal: 3,
            role: .user,
            content: "如何了",
            status: .final,
            revision: 1,
            clientOperationID: nil,
            createdAt: "2026-12-26T17:02:15Z",
            updatedAt: "2026-12-26T17:02:15Z"
        )
        let afterRepeatPersists = AdeckDaemonStore.reconcileOptimisticEntries(
            pending: [optRepeat],
            into: makeSnap([persisted1, reply1, persistedRepeat])
        )
        #expect(afterRepeatPersists.remaining.isEmpty)
        #expect(afterRepeatPersists.snapshot.messages.map(\.id) == ["db-user-1", "db-asst-1", "db-user-2"])

        // DaemonMessageMetadata decodes client_operation_id and propagates into AdeckDaemonBackend.snapshot.
        let detailJSON = """
        {
          "session": {
            "id": "conv-cron-1",
            "session_key": "cron:job:run:1",
            "channel_id": null,
            "channel_kind": "cli",
            "agent_id": "assistant",
            "title": "Cron: 每日检查",
            "default_target_id": "local",
            "default_workspace": "/tmp/adeck1",
            "default_executor": "claude",
            "coordinator_cli_session_id": null,
            "state": "active",
            "created_at": "2026-12-26T17:00:00Z",
            "updated_at": "2026-12-26T17:02:15Z"
          },
          "messages": [
            {
              "id": "db-user-3",
              "session_id": "conv-cron-1",
              "turn_id": null,
              "role": "user",
              "content": "我微信没有收到推送呢",
              "metadata": { "source": "api", "client_operation_id": "op-exact-3" },
              "created_at": "2026-12-26T17:02:15Z"
            }
          ]
        }
        """
        let detail = try JSONDecoder().decode(
            AdeckDaemonClient.DaemonSessionDetail.self,
            from: Data(detailJSON.utf8)
        )
        let snap = AdeckDaemonBackend.snapshot(
            from: detail,
            deviceID: "local",
            activeRun: nil,
            optimisticMessages: [],
            livePartialTranscript: nil,
            pinned: false
        )
        #expect(snap.messages.first?.clientOperationID == "op-exact-3")
    }

    @Test("Channel capability profiles disallow WeChat for cron delivery while allowing Feishu and Webhook")
    func channelCapabilitiesFilterAndSanitizeCronDelivery() throws {
        let channelsJSON = """
        [
          {
            "id": "ch-wechat",
            "name": "Assistant · WeChat",
            "kind": "wechat_claw",
            "enabled": true,
            "agent_id": "assistant",
            "status": "connected",
            "capabilities": {
              "inbound_chat": true,
              "streaming_cards": false,
              "interactive_approvals": true,
              "cron_delivery": false,
              "proactive_push": false,
              "proactive_push_policy": "session_window_only",
              "supports_target_override": false,
              "requires_fresh_context_token": true,
              "cron_delivery_unsupported_reason": "WeChat iLink context tokens expire when idle."
            }
          },
          {
            "id": "ch-feishu",
            "name": "Assistant · Feishu",
            "kind": "feishu_cli",
            "enabled": true,
            "agent_id": "assistant",
            "status": "connected",
            "capabilities": {
              "inbound_chat": true,
              "streaming_cards": true,
              "interactive_approvals": true,
              "cron_delivery": true,
              "proactive_push": true,
              "proactive_push_policy": "always",
              "supports_target_override": true,
              "requires_fresh_context_token": false
            }
          },
          {
            "id": "ch-webhook",
            "name": "Ops Alert Webhook",
            "kind": "webhook",
            "enabled": true,
            "agent_id": null,
            "status": "configured"
          }
        ]
        """

        let channels = try JSONDecoder().decode([AdeckDaemonChannel].self, from: Data(channelsJSON.utf8))
        let wechat = try #require(channels.first(where: { $0.id == "ch-wechat" }))
        let feishu = try #require(channels.first(where: { $0.id == "ch-feishu" }))
        let webhook = try #require(channels.first(where: { $0.id == "ch-webhook" }))

        #expect(!wechat.supportsCronDelivery)
        #expect(!wechat.supportsProactivePush)
        #expect(!wechat.supportsTargetOverride)
        #expect(wechat.resolvedCapabilities.proactivePushPolicy == .sessionWindowOnly)
        #expect(wechat.resolvedCapabilities.requiresFreshContextToken)

        #expect(feishu.supportsCronDelivery)
        #expect(feishu.supportsProactivePush)
        #expect(feishu.supportsTargetOverride)
        #expect(feishu.resolvedCapabilities.proactivePushPolicy == .always)

        // Webhook omits capabilities in payload and falls back to the canonical kind profile.
        #expect(webhook.capabilities == nil)
        #expect(webhook.supportsCronDelivery)
        #expect(webhook.supportsProactivePush)
        #expect(webhook.supportsTargetOverride)

        let eligible = AdeckDaemonChannel.cronDeliveryEligible(from: channels)
        #expect(eligible.map(\.id) == ["ch-feishu", "ch-webhook"])

        #expect(AdeckDaemonChannel.sanitizedCronDeliveryChannelID("ch-wechat", in: channels) == nil)
        #expect(AdeckDaemonChannel.sanitizedCronDeliveryChannelID("ch-feishu", in: channels) == "ch-feishu")
        #expect(AdeckDaemonChannel.sanitizedCronDeliveryChannelID("ch-webhook", in: channels) == "ch-webhook")
        #expect(AdeckDaemonChannel.sanitizedCronDeliveryChannelID("   ", in: channels) == nil)
    }
}
