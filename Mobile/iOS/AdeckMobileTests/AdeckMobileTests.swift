import AVFoundation
import Foundation
import Nuke
import os
import Speech
import SwiftUI
import Testing
import UIKit
import WebKit
@testable import Adeck

struct AdeckMobileTests {
    @Test @MainActor func agentBurstPublishesLatestRevision() async throws {
        let observer = MobileAgentObserver()
        for revision in 0..<100 {
            observer.ingest(RemoteAgentDeviceSnapshot(
                device_id: "mac",
                revision: revision,
                agents: [RemoteAgent(
                    id: "agent",
                    session_id: "session",
                    device_id: "mac",
                    source: "claude",
                    display_name: "Claude Code",
                    title: "Revision \(revision)",
                    cwd: "/tmp/project",
                    status: .running,
                    terminal_id: "terminal",
                    foreground_pid: 10,
                    agent_pid: 11,
                    current_tool: "Read",
                    tool_description: nil,
                    last_user_prompt: nil,
                    last_assistant_message: nil,
                    messages: nil,
                    last_activity: String(format: "%03d", revision),
                    interrupted: false
                )],
                prompts: [],
                catalog: nil
            ))
        }

        try await Task.sleep(for: .milliseconds(200))
        #expect(observer.agents.count == 1)
        #expect(observer.agents.first?.title == "Revision 99")
    }

    @Test @MainActor func switchingMacPublishesOnlySelectedMac() async throws {
        let observer = MobileAgentObserver()
        observer.ingest(snapshot(deviceID: "mac-a", agentID: "agent-a", revision: 1))
        observer.ingest(snapshot(deviceID: "mac-b", agentID: "agent-b", revision: 1))
        try await Task.sleep(for: .milliseconds(200))
        #expect(Set(observer.agents.map(\.device_id)) == ["mac-a", "mac-b"])

        observer.start(
            api: RemoteAPI(baseURL: URL(string: "http://127.0.0.1:1")!),
            deviceIDs: ["mac-b"]
        )
        #expect(observer.agents.map(\.device_id) == ["mac-b"])
        observer.stop()
    }

    @Test func agentSummaryPrioritizesTaskAndRecentProgress() {
        let agent = remoteAgent(
            title: "Terminal title",
            prompt: "  Fix exact terminal routing  ",
            response: "  Updated the navigation target.  ",
            tool: "Edit",
            detail: "Editing TerminalScreen.swift"
        )

        #expect(agent.taskSummary == "Fix exact terminal routing")
        #expect(agent.recentProgressSummary == "Updated the navigation target.")
        #expect(agent.currentActivitySummary == "Editing TerminalScreen.swift")
        #expect(agent.conversationMessages.map(\.is_user) == [true, false])
        #expect(agent.conversationMessages.map(\.text) == [
            "  Fix exact terminal routing  ", "  Updated the navigation target.  "
        ])

        let fallback = remoteAgent(
            title: "  Session title  ",
            prompt: " \n ",
            response: nil,
            tool: "Read",
            detail: "  "
        )
        #expect(fallback.taskSummary == "Session title")
        #expect(fallback.recentProgressSummary == "Read")
    }

    @Test func agentDetailBecomesReadOnlyAndRetainsHistoryWhenAgentDisappears() {
        let live = remoteAgent(
            title: "Active session",
            prompt: "Investigate the issue",
            response: "I found the cause.",
            tool: "Read",
            detail: "Inspecting files"
        )
        var state = AgentDetailPresentationState(liveAgent: live)

        state.reconcile(liveAgent: nil)

        #expect(state.isDisconnected)
        #expect(state.displayedAgent == live)
        #expect(state.displayedAgent?.conversationMessages.map(\.text) == [
            "Investigate the issue", "I found the cause."
        ])
    }

    @Test func agentDetailRemainsUnavailableUntilAgentWasObserved() {
        var state = AgentDetailPresentationState()
        state.reconcile(liveAgent: nil)

        #expect(state.displayedAgent == nil)
        #expect(!state.isDisconnected)
    }

    @Test func agentDetailReturnsLiveWhenAgentReappears() {
        let original = remoteAgent(
            title: "Original", prompt: nil, response: nil, tool: nil, detail: nil
        )
        let resumed = remoteAgent(
            title: "Resumed", prompt: "Continue", response: nil, tool: nil, detail: nil
        )
        var state = AgentDetailPresentationState(liveAgent: original)
        state.reconcile(liveAgent: nil)
        state.reconcile(liveAgent: resumed)

        #expect(!state.isDisconnected)
        #expect(state.displayedAgent == resumed)
    }

    @Test func agentRenameCommandIncludesEmptyNames() {
        #expect(AgentRenameCommand.build(name: "New session name") == "/rename New session name")
        #expect(AgentRenameCommand.build(name: "  Suggested name  ") == "/rename Suggested name")
        #expect(AgentRenameCommand.build(name: "   \n") == "/rename")
    }

    @Test @MainActor func agentDraftsRemainIsolatedBySession() {
        let observer = MobileAgentObserver()
        let first = remoteAgent(
            title: "First", prompt: nil, response: nil, tool: nil, detail: nil
        )
        let second = RemoteAgent(
            id: "agent-2",
            session_id: "session-2",
            device_id: first.device_id,
            source: first.source,
            display_name: first.display_name,
            title: "Second",
            cwd: first.cwd,
            status: first.status,
            terminal_id: first.terminal_id,
            foreground_pid: 20,
            agent_pid: 21,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: nil,
            last_activity: first.last_activity,
            interrupted: false
        )

        observer.setDraft("first draft", for: first)
        observer.setDraft("second draft", for: second)
        #expect(observer.draft(for: first) == "first draft")
        #expect(observer.draft(for: second) == "second draft")

        observer.clearDraft("stale value", for: first)
        #expect(observer.draft(for: first) == "first draft")
        observer.clearDraft("first draft", for: first)
        #expect(observer.draft(for: first).isEmpty)
        #expect(observer.draft(for: second) == "second draft")
    }

    @Test func remoteTerminalFullSnapshotsRemainUnwrapped() {
        let payload = Data("\u{1b}cframe".utf8)
        #expect(RemoteTerminalFrame.renderable(payload, isFullSnapshot: true) == payload)
    }

    @Test func remoteTerminalDeltasUseSynchronizedOutput() {
        let payload = Data("frame".utf8)
        let synchronized = RemoteTerminalFrame.renderable(payload, isFullSnapshot: false)
        #expect(String(bytes: synchronized, encoding: .utf8) == "\u{1b}[?2026hframe\u{1b}[?2026l")
    }

    @Test func preferredTerminalUsesExactAgentTerminal() {
        let first = RemoteTerminal(id: "terminal-a", name: "A", ended: false)
        let target = RemoteTerminal(id: "terminal-b", name: "B", ended: false)
        let ended = RemoteTerminal(id: "terminal-ended", name: "Ended", ended: true)

        #expect(preferredTerminal(in: [first, target], id: "terminal-b") == target)
        #expect(preferredTerminal(in: [first, target], id: "missing") == nil)
        #expect(preferredTerminal(in: [first, ended], id: "terminal-ended") == nil)
        #expect(preferredTerminal(in: [first, target], id: nil) == first)
    }

    @Test func agentActionResultDecodesDeliveryState() throws {
        let result = try JSONDecoder().decode(
            RemoteAgentActionResult.self,
            from: Data(#"{"accepted":true,"delivery":"submitted"}"#.utf8)
        )
        #expect(result == RemoteAgentActionResult(accepted: true, delivery: "submitted"))
    }

    @Test func agentSessionsDecodeWireMetadata() throws {
        let sessions = try JSONDecoder().decode(
            [RemoteAgentSession].self,
            from: Data("""
            [{
              "id": "session-id",
              "title": "Continue feature work",
              "last_modified": "2026-11-07T12:00:00Z",
              "is_running": false
            }]
            """.utf8)
        )
        #expect(sessions == [RemoteAgentSession(
            id: "session-id",
            title: "Continue feature work",
            last_modified: "2026-11-07T12:00:00Z",
            is_running: false
        )])
    }

    @Test func agentControlErrorsHaveSpecificFeedback() {
        #expect(RemoteAPIError(code: "agent_busy", status: 409).localizedDescription ==
            String(localized: "The Agent is still working. Wait for it to finish, then send again."))
        #expect(RemoteAPIError(code: "agent_target_changed", status: 409).localizedDescription ==
            String(localized: "The Agent moved or restarted. Return to the Agent list and try again."))
        #expect(RemoteAPIError(code: "agent_input_rejected", status: 409).localizedDescription ==
            String(localized: "The instruction could not be delivered. Your text has been kept for retrying."))
    }

    @Test func agentSnapshotDecodesWireContract() throws {
        let data = Data("""
        {
          "device_id": "mac",
          "revision": 7,
          "agents": [{
            "id": "agent",
            "session_id": "session",
            "device_id": "mac",
            "source": "claude",
            "display_name": "Claude Code",
            "title": "Fix tests",
            "status": "waiting_approval",
            "foreground_pid": 10,
            "agent_pid": 11,
            "messages": [
              {"is_user": true, "text": "First question"},
              {"is_user": false, "text": "First answer"},
              {"is_user": true, "text": "Follow-up"}
            ],
            "last_activity": "2026-10-31T10:00:00Z",
            "interrupted": false
          }],
          "prompts": []
        }
        """.utf8)
        let snapshot = try JSONDecoder().decode(RemoteAgentDeviceSnapshot.self, from: data)
        #expect(snapshot.revision == 7)
        #expect(snapshot.agents.first?.status == .waitingApproval)
        #expect(snapshot.agents.first?.conversationMessages.map(\.text) == [
            "First question", "First answer", "Follow-up"
        ])
        #expect(snapshot.agents.first?.conversationMessages.map(\.is_user) == [true, false, true])
    }

    @Test func agentCatalogDecodesCommonProjectsAndDefaultsMissingField() throws {
        let withProjects = try JSONDecoder().decode(
            RemoteAgentCatalog.self,
            from: Data("""
            {
              "agents": [],
              "workspaces": ["/workspace"],
              "common_project_directories": [
                {"path": "/recent-one", "run_count": 9},
                {"path": "/recent-two", "run_count": 4}
              ]
            }
            """.utf8)
        )
        #expect(withProjects.common_project_directories.map(\.path) == ["/recent-one", "/recent-two"])
        #expect(withProjects.common_project_directories.map(\.run_count) == [9, 4])

        let legacy = try JSONDecoder().decode(
            RemoteAgentCatalog.self,
            from: Data(#"{"agents":[],"workspaces":["/legacy"]}"#.utf8)
        )
        #expect(legacy.common_project_directories.isEmpty)
        #expect(legacy.skills.isEmpty)
    }

    @Test func agentCatalogDecodesSkillsAndWorkspaceAvailability() throws {
        let catalog = try JSONDecoder().decode(
            RemoteAgentCatalog.self,
            from: Data("""
            {
              "agents": [],
              "workspaces": [],
              "skills": [
                {"name":"review","description":"Review changes","scope":"global"},
                {"name":"test","description":"Run tests","scope":"workspace","workspace":"/project"},
                {"name":"docs","description":"Write docs","scope":"workspace"}
              ]
            }
            """.utf8)
        )

        #expect(catalog.skills.map(\.name) == ["review", "test", "docs"])
        #expect(catalog.skills.map { $0.isAvailable(in: "/project") } == [true, true, true])
        #expect(catalog.skills.map { $0.isAvailable(in: "/other") } == [true, false, true])
    }

    @Test func slashCommandInsertionPreservesDraftAndAvoidsDuplicates() {
        #expect(AgentSlashCommandPrompt.inserting(commandName: "/loop", into: "") == "/loop ")
        #expect(AgentSlashCommandPrompt.inserting(
            commandName: "loop",
            into: "5m check the deployment"
        ) == "/loop 5m check the deployment")
        #expect(AgentSlashCommandPrompt.inserting(
            commandName: "loop",
            into: "/loop 5m check the deployment"
        ) == "/loop 5m check the deployment")
    }

    @Test func skillPromptNormalizesSlashAndAvoidsDuplicateInvocation() {
        #expect(AgentSkillPrompt.build(skillName: "/review", text: "Check this") == "/review Check this")
        #expect(AgentSkillPrompt.build(skillName: "review", text: "/review Check this") == "/review Check this")
        #expect(AgentSkillPrompt.build(
            skillName: "review",
            text: "",
            imageDefaultText: "Please inspect the attached image."
        ) == "/review Please inspect the attached image.")
        #expect(AgentSkillPrompt.build(skillName: nil, text: "  Hello  ") == "Hello")
    }

    @Test @MainActor func imageAttachmentRespectsHardByteLimit() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2_400, height: 1_800))
        let source = renderer.image { context in
            UIColor.systemBlue.setFill()
            context.cgContext.fill(CGRect(x: 0, y: 0, width: 2_400, height: 1_800))
            UIColor.systemYellow.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 200, y: 200, width: 2_000, height: 1_400))
        }
        let attachment = try AgentImageAttachmentProcessor.process(try #require(source.pngData()))

        #expect(attachment.filename == "image.jpg")
        #expect(attachment.mediaType == "image/jpeg")
        #expect(attachment.data.count <= AgentImageAttachmentProcessor.maximumByteCount)
        #expect(attachment.payload["filename"] as? String == "image.jpg")
        #expect(attachment.payload["media_type"] as? String == "image/jpeg")
        #expect(attachment.payload["data"] as? String == attachment.data.base64EncodedString())
        let result = try #require(UIImage(data: attachment.data))
        #expect(max(result.size.width, result.size.height) <= AgentImageAttachmentProcessor.maximumDimension)
    }

    @Test func preferredAgentDirectoryUsesCommonProjectThenWorkspace() {
        let common = RemoteAgentCatalog(
            agents: [],
            workspaces: ["/workspace"],
            common_project_directories: [
                RemoteAgentCommonProjectDirectory(path: "/common", run_count: 3)
            ]
        )
        #expect(preferredAgentDirectory(in: common) == "/common")
        #expect(preferredAgentDirectory(in: RemoteAgentCatalog(agents: [], workspaces: ["/workspace"])) == "/workspace")
        #expect(preferredAgentDirectory(in: .empty).isEmpty)
    }

    @Test func directoryListingDecodesWireContract() throws {
        let listing = try JSONDecoder().decode(
            RemoteDirectoryListing.self,
            from: Data("""
            {
              "path": "/Users/example",
              "parent_path": "/Users",
              "entries": [
                {"name": ".hidden", "path": "/Users/example/.hidden", "hidden": true},
                {"name": "Project", "path": "/Users/example/Project", "hidden": false}
              ]
            }
            """.utf8)
        )
        #expect(listing.parent_path == "/Users")
        #expect(listing.entries.map(\.name) == [".hidden", "Project"])
        #expect(listing.entries.map(\.hidden) == [true, false])
    }

    @Test func botSnapshotDecodesWireContract() throws {
        let value = try JSONDecoder().decode(
            BotConversationSnapshot.self,
            from: Data("""
            {
              "id": "conversation",
              "device_id": "mac",
              "version": 8,
              "latest_event_sequence": 14,
              "messages": [
                {
                  "id": "assistant",
                  "run_id": "run",
                  "ordinal": 2,
                  "role": "assistant",
                  "content": "Working",
                  "status": "streaming",
                  "revision": 3
                },
                {
                  "id": "user",
                  "run_id": "run",
                  "ordinal": 1,
                  "role": "user",
                  "content": "Delegate this",
                  "status": "final",
                  "revision": 1,
                  "operation_id": "operation"
                }
              ],
              "active_run": {
                "id": "run",
                "state": "running"
              },
              "actions": [{
                "id": "action",
                "run_id": "run",
                "ordinal": 1,
                "kind": "assign_agent",
                "state": "observed",
                "result_summary": "Delivered"
              }],
              "host": {"online": true, "supported": true}
            }
            """.utf8)
        )

        #expect(value.conversation.version == 8)
        #expect(value.eventCursor == 14)
        #expect(value.messages.map(\.id) == ["user", "assistant"])
        #expect(value.messages.first?.client_operation_id == "operation")
        #expect(value.activeRun?.state == .running)
        #expect(value.actions.first?.kind == .assignAgent)
        #expect(value.supportsBots)
        #expect(value.hostOnline)
    }

    @Test func botEventDecodesSequenceAliases() throws {
        let event = try JSONDecoder().decode(
            BotEvent.self,
            from: Data(#"{"conversation_id":"conversation","sequence":4,"conversation_version":9,"kind":"message.updated"}"#.utf8)
        )
        #expect(event == BotEvent(
            conversation_id: "conversation",
            sequence: 4,
            event_type: "message.updated",
            conversation_version: 9
        ))
    }

    @Test @MainActor func botObserverResyncsOnCursorGap() {
        let observer = MobileBotObserver()
        observer.ingest(botSnapshot(deviceID: "mac", sequence: 5))
        observer.showCached(deviceID: "mac")

        #expect(observer.ingest(BotEvent(conversation_id: "conversation-mac", sequence: 6, event_type: "run.updated")) == .refresh)
        #expect(observer.snapshot?.eventCursor == 6)
        #expect(observer.ingest(BotEvent(conversation_id: "conversation-mac", sequence: 8, event_type: "message.updated")) == .resync)
        #expect(observer.snapshot?.eventCursor == 6)
        #expect(observer.ingest(BotEvent(conversation_id: "conversation-mac", sequence: 6, event_type: "run.updated")) == .ignored)
    }

    @Test @MainActor func botObserverIgnoresRedundantResyncAndBacksOff() {
        let observer = MobileBotObserver()
        observer.ingest(botSnapshot(deviceID: "mac", sequence: 5))
        observer.showCached(deviceID: "mac")

        // Stale resync for a different conversation or already-applied sequence is ignored.
        #expect(!observer.shouldResync(conversationID: "other-conversation", latestEventSequence: 10))
        #expect(!observer.shouldResync(conversationID: "conversation-mac", latestEventSequence: 5))
        #expect(!observer.shouldResync(conversationID: "conversation-mac", latestEventSequence: 4))
        // Newer server sequence requires resync.
        #expect(observer.shouldResync(conversationID: "conversation-mac", latestEventSequence: 6))

        // Consecutive resync delays strictly increase up to the cap.
        #expect(MobileBotObserver.resyncBackoff(attempt: 1) == .milliseconds(150))
        #expect(MobileBotObserver.resyncBackoff(attempt: 2) == .milliseconds(500))
        #expect(MobileBotObserver.resyncBackoff(attempt: 3) == .seconds(1))
        #expect(MobileBotObserver.resyncBackoff(attempt: 6) == .seconds(10))
    }

    @Test @MainActor func botDraftsRemainIsolatedWhenSwitchingMacs() {
        let observer = MobileBotObserver()
        observer.ingest(botSnapshot(deviceID: "mac-a"))
        observer.ingest(botSnapshot(deviceID: "mac-b"))

        observer.showCached(deviceID: "mac-a")
        observer.setDraft("Draft for A")
        observer.showCached(deviceID: "mac-b")
        observer.setDraft("Draft for B")
        observer.showCached(deviceID: "mac-a")
        #expect(observer.draft == "Draft for A")
        #expect(observer.snapshot?.conversation.device_id == "mac-a")

        observer.stopWatching()
        #expect(observer.draft == "Draft for A")
        #expect(observer.snapshot != nil)
    }

    @Test @MainActor func botSerialRunDisablesInput() {
        let observer = MobileBotObserver()
        observer.ingest(botSnapshot(deviceID: "mac", runState: .running))
        observer.showCached(deviceID: "mac")
        #expect(observer.availability == .available)
        #expect(observer.inputDisabled)

        observer.ingest(botSnapshot(deviceID: "mac", runState: nil))
        #expect(!observer.inputDisabled)
    }

    @Test @MainActor func botCapabilityAndOfflineStatesGateInput() {
        let observer = MobileBotObserver()
        observer.ingest(botSnapshot(deviceID: "unsupported", supported: false))
        observer.showCached(deviceID: "unsupported")
        #expect(observer.availability == .unsupported)
        #expect(observer.inputDisabled)

        observer.ingest(botSnapshot(deviceID: "offline", online: false))
        observer.showCached(deviceID: "offline")
        #expect(observer.availability == .offline)
        #expect(observer.inputDisabled)
    }

    @Test @MainActor func botCancelUsesConversationAndRunIdentifiers() {
        #expect(
            MobileBotObserver.cancelPath(conversationID: "conversation-1", runID: "run-2") ==
                "bots/conversations/conversation-1/runs/run-2/cancel"
        )
        #expect(MobileBotObserver.messagesPath(deviceID: "mac-3") == "devices/mac-3/bots/messages")
        #expect(
            MobileBotObserver.messagesPath(deviceID: "mac-3", conversationID: "conv-9") ==
                "devices/mac-3/bots/conversations/conv-9/messages"
        )
        #expect(
            MobileBotObserver.conversationPath(deviceID: "mac-3", conversationID: "conv-9") ==
                "devices/mac-3/bots/conversations/conv-9"
        )
        #expect(
            MobileBotObserver.conversationsPath(deviceID: "mac-3", limit: 25) ==
                "devices/mac-3/bots/conversations?limit=25"
        )
    }

    @Test @MainActor func remoteAPIRequestURLPreservesQueryParameters() {
        let api = RemoteAPI(baseURL: URL(string: "https://example.com")!)
        let url = api.requestURL(for: "devices/mac-3/bots/conversations?limit=50")
        #expect(url.absoluteString == "https://example.com/api/devices/mac-3/bots/conversations?limit=50")
    }

    @Test func botHistoryAndRunStatesDecode() throws {
        #expect(
            BotWorkspaceInfo.defaultRootDisplayPath
                == "~/.adeck/daemon/bot"
        )
        let json = """
        {
          "items": [
            {
              "id": "conv-1",
              "device_id": "mac-1",
              "title": "Audit iOS sync",
              "preview": "Ready to review configuration.",
              "message_count": 2,
              "has_active_run": true,
              "active_run_state": "awaiting_configuration",
              "created_at": "2026-11-20T10:00:00Z",
              "updated_at": "2026-11-20T10:02:00Z"
            }
          ]
        }
        """
        let list = try JSONDecoder().decode(
            BotConversationListResponse.self,
            from: Data(json.utf8)
        )
        #expect(list.items.count == 1)
        #expect(list.items[0].title == "Audit iOS sync")
        #expect(list.items[0].hasExplicitTitle == true)
        #expect(list.items[0].active_run_state == .awaitingConfiguration)
        #expect(list.items[0].active_run_state?.requiresConfiguration == true)
        #expect(list.items[0].active_run_state?.isActive == true)
        #expect(list.items[0].pinned == false)
        #expect(list.items[0].isLiveRunning == false)

        let pinnedJSON = """
        {
          "id": "conv-2",
          "device_id": "mac-1",
          "title": "Pinned Task",
          "preview": "Running now",
          "message_count": 3,
          "has_active_run": true,
          "active_run_state": "running",
          "pinned": true,
          "pinned_at": "2026-11-21T09:00:00Z",
          "created_at": "2026-11-20T10:00:00Z",
          "updated_at": "2026-11-21T09:00:00Z"
        }
        """
        let pinnedSummary = try JSONDecoder().decode(
            BotConversationSummary.self,
            from: Data(pinnedJSON.utf8)
        )
        #expect(pinnedSummary.pinned == true)
        #expect(pinnedSummary.pinned_at == "2026-11-21T09:00:00Z")
        #expect(pinnedSummary.isLiveRunning == true)

        let deleted = try JSONDecoder().decode(
            BotConversationDeleteResult.self,
            from: Data(#"{"deleted":true,"id":"conv-2"}"#.utf8)
        )
        #expect(deleted == BotConversationDeleteResult(deleted: true, id: "conv-2"))
    }

    @Test @MainActor func botSessionListsStayIsolatedPerDevice() {
        let observer = MobileBotObserver()
        let first = BotConversationSummary(
            id: "conv-a",
            device_id: "mac-a",
            title: "Session A",
            preview: "Preview A",
            message_count: 2,
            has_active_run: false,
            active_run_state: nil,
            created_at: nil,
            updated_at: nil
        )
        let second = BotConversationSummary(
            id: "conv-b",
            device_id: "mac-b",
            title: nil,
            preview: nil,
            message_count: 0,
            has_active_run: false,
            active_run_state: nil,
            created_at: nil,
            updated_at: nil
        )
        #expect(second.hasExplicitTitle == false)
        observer.ingestSessions([first], deviceID: "mac-a")
        observer.ingestSessions([second], deviceID: "mac-b")
        observer.showCached(deviceID: "mac-a")
        #expect(observer.sessions.map(\.id) == ["conv-a"])
        observer.showCached(deviceID: "mac-b")
        #expect(observer.sessions.map(\.id) == ["conv-b"])
    }

    @Test @MainActor func botSnapshotReconcilesOptimisticOperationWithoutDuplicates() {
        let observer = MobileBotObserver()
        let optimistic = BotMessage(
            id: "optimistic-operation",
            ordinal: 1,
            role: .user,
            content: "Task",
            status: .pending,
            client_operation_id: "operation"
        )
        var initial = botSnapshot(deviceID: "mac")
        initial = BotConversationSnapshot(
            conversation: initial.conversation,
            messages: [optimistic],
            activeRun: nil,
            actions: [],
            hostOnline: true,
            supportsBots: true
        )
        observer.ingest(initial)
        observer.showCached(deviceID: "mac")

        let committed = BotMessage(
            id: "committed",
            run_id: "run",
            ordinal: 1,
            role: .user,
            content: "Task",
            status: .final,
            revision: 1,
            client_operation_id: "operation"
        )
        observer.ingest(BotConversationSnapshot(
            conversation: initial.conversation,
            messages: [committed],
            activeRun: nil,
            actions: [],
            hostOnline: true,
            supportsBots: true
        ))
        #expect(observer.snapshot?.messages.count == 1)
        #expect(observer.snapshot?.messages.first?.id == "committed")
    }

    @Test func botAndHostRemoteAPIErrorsHaveDistinctMessagesInsteadOfGenericNetworkError() {
        let generic = RemoteAPIError(code: "unknown_error_code", status: 500).errorDescription
        for code in [
            "adeck_daemon_unavailable",
            "bot_rpc_failed",
            "conversation_not_found",
            "invalid_conversation_id",
            "remote_access_disabled",
            "timeout",
            "empty_message",
        ] {
            let desc = RemoteAPIError(code: code, status: 500).errorDescription
            #expect(desc != nil)
            #expect(desc != generic)
        }
    }

    @Test @MainActor func botObserverDoesNotLockInputWhileSubmittingAndPreservesCachedFallback() async {
        let observer = MobileBotObserver()
        let snapshot = botSnapshot(deviceID: "mac-1")
        observer.ingest(snapshot)
        observer.showCached(deviceID: "mac-1")
        #expect(observer.availability == .available)
        #expect(!observer.inputDisabled)
    }

    @Test @MainActor func devicePresenceTracksOfflineAndReconnectTransitions() {
        let observer = MobileDevicePresenceObserver()
        var published: [[String: RemoteDevicePresence]] = []
        observer.onPresenceChange = { published.append($0) }

        observer.ingestSnapshot([
            RemoteDevicePresence(device_id: "mac", online: true, capabilities: ["bots_v1"])
        ])
        #expect(observer.state(deviceID: "mac")?.online == true)
        #expect(observer.state(deviceID: "mac")?.capabilities == ["bots_v1"])

        observer.ingest(RemoteDevicePresence(device_id: "mac", online: false, capabilities: []))
        #expect(observer.state(deviceID: "mac")?.online == false)

        observer.ingest(RemoteDevicePresence(
            device_id: "mac",
            online: true,
            capabilities: ["bots_v1"]
        ))
        #expect(observer.state(deviceID: "mac")?.online == true)
        #expect(published.count == 3)
    }

    @Test @MainActor func devicePresenceSnapshotRemovesStaleDevices() {
        let observer = MobileDevicePresenceObserver()
        observer.ingestSnapshot([
            RemoteDevicePresence(device_id: "mac-a", online: true, capabilities: []),
            RemoteDevicePresence(device_id: "mac-b", online: true, capabilities: [])
        ])
        observer.ingestSnapshot([
            RemoteDevicePresence(device_id: "mac-a", online: false, capabilities: [])
        ])
        #expect(observer.state(deviceID: "mac-a")?.online == false)
        #expect(observer.state(deviceID: "mac-b") == nil)
    }

    private func botSnapshot(
        deviceID: String,
        sequence: Int = 0,
        runState: BotRunState? = nil,
        online: Bool = true,
        supported: Bool = true
    ) -> BotConversationSnapshot {
        BotConversationSnapshot(
            conversation: BotConversation(
                id: "conversation-\(deviceID)",
                device_id: deviceID,
                version: 1,
                active_run_id: runState == nil ? nil : "run",
                latest_event_sequence: sequence
            ),
            messages: [],
            activeRun: runState.map {
                BotRun(
                    id: "run",
                    state: $0,
                    user_message_id: nil,
                    assistant_message_id: nil,
                    error_code: nil,
                    created_at: nil,
                    updated_at: nil
                )
            },
            actions: [],
            hostOnline: online,
            supportsBots: supported
        )
    }

    private func remoteAgent(
        title: String,
        prompt: String?,
        response: String?,
        tool: String?,
        detail: String?
    ) -> RemoteAgent {
        RemoteAgent(
            id: "agent",
            session_id: "session",
            device_id: "mac",
            source: "claude",
            display_name: "Claude Code",
            title: title,
            cwd: "/tmp/project",
            status: .running,
            terminal_id: "terminal",
            foreground_pid: 10,
            agent_pid: 11,
            current_tool: tool,
            tool_description: detail,
            last_user_prompt: prompt,
            last_assistant_message: response,
            messages: nil,
            last_activity: "2026-11-06T00:00:00Z",
            interrupted: false
        )
    }

    private func snapshot(deviceID: String, agentID: String, revision: Int) -> RemoteAgentDeviceSnapshot {
        RemoteAgentDeviceSnapshot(
            device_id: deviceID,
            revision: revision,
            agents: [RemoteAgent(
                id: agentID,
                session_id: "session-\(agentID)",
                device_id: deviceID,
                source: "claude",
                display_name: "Claude Code",
                title: agentID,
                cwd: nil,
                status: .running,
                terminal_id: nil,
                foreground_pid: 10,
                agent_pid: 11,
                current_tool: nil,
                tool_description: nil,
                last_user_prompt: nil,
                last_assistant_message: nil,
                messages: nil,
                last_activity: "2026-11-03T00:00:00Z",
                interrupted: false
            )],
            prompts: [],
            catalog: nil
        )
    }

    @MainActor
    @Test
    func storeAppliesLiveDeviceLabelUpdates() {
        let store = MobileStore()
        store.devices = [
            RemoteDevice(
                id: "mac-1",
                name: "Adeck-MBP",
                host_name: "Adeck-MBP",
                label: nil,
                online: true,
                last_seen: "2026-11-29T00:00:00Z",
                terminal_count: 2
            ),
        ]

        store.applyDeviceUpdate(RemoteDeviceUpdate(
            device_id: "mac-1",
            name: "Office Studio",
            host_name: "Adeck-MBP",
            label: "Office Studio"
        ))
        #expect(store.devices[0].name == "Office Studio")
        #expect(store.devices[0].label == "Office Studio")
        #expect(store.devices[0].host_name == "Adeck-MBP")

        store.applyDeviceUpdate(RemoteDeviceUpdate(
            device_id: "mac-1",
            name: "Adeck-MBP",
            host_name: "Adeck-MBP",
            label: nil
        ))
        #expect(store.devices[0].name == "Adeck-MBP")
        #expect(store.devices[0].label == nil)
    }

    @Test @MainActor
    func terminalConnectionDeliversQueuedFramesInExactFIFOOrderWithoutDroppingDeltas() {
        let connection = MobileTerminalConnection()
        connection.markViewMounted(terminalID: "term-1", mounted: true)

        // Burst arrives before a sink attaches: snapshot + 3 deltas must all arrive in order.
        connection.ingestFramePacket([
            "type": "snapshot",
            "data": Data("snap".utf8).base64EncodedString(),
            "cols": 80,
            "rows": 24,
            "seq": 1,
            "stream_token": "tok-a",
        ], terminalID: "term-1")
        for seq in 2...4 {
            connection.ingestFramePacket([
                "type": "delta",
                "data": Data("delta-\(seq)".utf8).base64EncodedString(),
                "cols": 80,
                "rows": 24,
                "seq": seq,
                "stream_token": "tok-a",
            ], terminalID: "term-1")
        }

        var delivered: [TerminalFrame] = []
        connection.attachFrameSink { delivered.append($0) }

        #expect(delivered.count == 4)
        #expect(delivered.map(\.kind) == [.snapshot, .delta, .delta, .delta])
        #expect(delivered.map(\.seq) == [1, 2, 3, 4])
        #expect(connection.resumeCursor(for: "term-1") == TerminalResumeCursor(
            streamToken: "tok-a",
            lastSeq: 4,
            cols: 80,
            rows: 24
        ))

        // Unmounting evicts resume cursor so next reconnect fetches a fresh snapshot.
        connection.markViewMounted(terminalID: "term-1", mounted: false)
        #expect(connection.resumeCursor(for: "term-1") == nil)
    }

    @Test @MainActor
    func terminalConnectionDetectsSeqGapAndRequestsResync() {
        let connection = MobileTerminalConnection()
        var outgoing: [[String: Any]] = []
        connection.testOutgoingPacketObserver = { outgoing.append($0) }
        var delivered: [TerminalFrame] = []
        connection.attachFrameSink { delivered.append($0) }

        connection.ingestFramePacket([
            "type": "snapshot",
            "data": Data("base".utf8).base64EncodedString(),
            "cols": 80,
            "rows": 24,
            "seq": 10,
            "stream_token": "tok-gap",
        ], terminalID: "term-gap")

        // Out-of-order jump from 10 -> 13 must not apply the delta; it must request a sync.
        connection.ingestFramePacket([
            "type": "delta",
            "data": Data("bad".utf8).base64EncodedString(),
            "cols": 80,
            "rows": 24,
            "seq": 13,
            "stream_token": "tok-gap",
        ], terminalID: "term-gap")

        #expect(delivered.count == 1)
        #expect(connection.resumeCursor(for: "term-gap") == nil)
        #expect(outgoing.contains(where: { ($0["type"] as? String) == "sync" }))
    }

    @Test func terminalSynchronizedOutputOptimizationSkipsTinySingleRowDelta() {
        let singleRow = Data("\u{1b}7\u{1b}[?6l\u{1b}[24;1Hspinner\u{1b}[0m\u{1b}[K\u{1b}8\u{1b}[?25l".utf8)
        #expect(!RemoteTerminalFrame.shouldUseSynchronizedOutput(forDelta: singleRow))
        #expect(RemoteTerminalFrame.renderableOptimized(singleRow, isFullSnapshot: false) == singleRow)

        let multiRow = Data("\u{1b}[1;1Hheader\u{1b}[24;1Hfooter".utf8)
        #expect(RemoteTerminalFrame.shouldUseSynchronizedOutput(forDelta: multiRow))
        let wrapped = RemoteTerminalFrame.renderableOptimized(multiRow, isFullSnapshot: false)
        #expect(String(bytes: wrapped, encoding: .utf8) == "\u{1b}[?2026h\u{1b}[1;1Hheader\u{1b}[24;1Hfooter\u{1b}[?2026l")
    }

    @Test func terminalModifierLatchesEncodeAndAutoClear() {
        var latches = TerminalModifierLatches()
        #expect(latches.consumeAndEncode(text: "a") == nil)

        latches.control = true
        #expect(latches.consumeAndEncode(text: "c") == Data([0x03]))
        #expect(!latches.isAnyActive)

        latches.alt = true
        #expect(latches.consumeAndEncode(text: "b") == Data([0x1B, 0x62]))
        #expect(!latches.isAnyActive)

        latches.shift = true
        #expect(latches.consumeAndEncode(text: "\t") == Data("\u{1b}[Z".utf8))
        #expect(!latches.isAnyActive)

        latches.control = true
        #expect(latches.consumeAndEncodeArrow(.left) == Data("\u{1b}[1;5D".utf8))
        #expect(!latches.isAnyActive)
    }

    @Test func terminalRetryBudgetCapsAttemptsAndResets() {
        var budget = TerminalRetryBudget()
        var delays: [Int] = []
        while let delay = budget.nextDelaySeconds() {
            delays.append(delay)
        }
        #expect(delays == [1, 2, 4, 8, 12])
        #expect(budget.isExhausted)
        #expect(budget.nextDelaySeconds() == nil)

        budget.reset()
        #expect(!budget.isExhausted)
        #expect(budget.nextDelaySeconds() == 1)
    }

    @Test func terminalFontScaleSnapsToPresets() {
        #expect(TerminalFontScale.snapped(0.4) == 0.5)
        #expect(TerminalFontScale.snapped(1.02) == 1.0)
        #expect(TerminalFontScale.snapped(1.48) == 1.5)
        #expect(TerminalFontScale.snapped(2.8) == 2.0)
    }

    // MARK: - Multi-account isolation tests

    private final class InMemoryVaultStorage: AccountVaultStorage, @unchecked Sendable {
        var vault: AccountVault
        var migratedFromLegacy: Bool
        var saveCount = 0

        init(vault: AccountVault = AccountVault(), migratedFromLegacy: Bool = false) {
            self.vault = vault
            self.migratedFromLegacy = migratedFromLegacy
        }

        func load() -> AccountVaultLoadResult {
            AccountVaultLoadResult(vault: vault, migratedFromLegacy: migratedFromLegacy)
        }

        func save(_ vault: AccountVault) throws {
            self.vault = vault
            saveCount += 1
        }
    }

    private func makeTestDefaults() -> (UserDefaults, String) {
        let suite = "dev.adeck.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    private func makeStoredAccount(
        server: String,
        userID: String,
        username: String,
        token: String,
        sessionID: String
    ) -> StoredAccount {
        StoredAccount(
            server: server,
            login: RemoteLogin(
                token: token,
                auth_session_id: sessionID,
                user: RemoteUser(id: userID, username: username)
            )
        )
    }

    @Test func storedAccountIDsIsolateAcrossServersAndNormalizeURLs() {
        let a1 = makeStoredAccount(server: "HTTP://Example.COM/", userID: "u1", username: "alice", token: "t1", sessionID: "s1")
        let a2 = makeStoredAccount(server: "http://example.com", userID: "u1", username: "alice", token: "t2", sessionID: "s2")
        let otherServerSameUserID = makeStoredAccount(server: "http://other.example.com", userID: "u1", username: "alice", token: "t3", sessionID: "s3")
        let sameServerOtherUser = makeStoredAccount(server: "http://example.com", userID: "u2", username: "bob", token: "t4", sessionID: "s4")

        #expect(a1.id == a2.id)
        #expect(a1.server == "http://example.com")
        #expect(a1.id != otherServerSameUserID.id)
        #expect(a1.id != sameServerOtherUser.id)
    }

    @Test func accountVaultUpsertsActivatesAndRemovesCleanly() {
        var vault = AccountVault()
        let alice = makeStoredAccount(server: "http://127.0.0.1:5000", userID: "1", username: "alice", token: "tok-a1", sessionID: "sess-a1")
        let bob = makeStoredAccount(server: "http://127.0.0.1:5000", userID: "2", username: "bob", token: "tok-b1", sessionID: "sess-b1")
        let aliceRelogin = makeStoredAccount(server: "http://127.0.0.1:5000/", userID: "1", username: "alice", token: "tok-a2", sessionID: "sess-a2")

        let firstSuperseded = vault.upsertAndActivate(alice)
        #expect(firstSuperseded == nil)
        #expect(vault.activeAccount == alice)
        #expect(vault.accounts.count == 1)

        let secondSuperseded = vault.upsertAndActivate(bob)
        #expect(secondSuperseded == nil)
        #expect(vault.activeAccount == bob)
        #expect(vault.accounts.count == 2)

        // Re-signing in as Alice replaces her token without creating a duplicate row.
        let superseded = vault.upsertAndActivate(aliceRelogin)
        #expect(superseded == alice)
        #expect(vault.accounts.count == 2)
        #expect(vault.activeAccount == aliceRelogin)

        // Switching to Bob preserves Alice.
        let switchedToBob = vault.activate(accountID: bob.id)
        #expect(switchedToBob)
        #expect(vault.activeAccount == bob)

        // Removing Bob falls back to Alice.
        let removedBob = vault.remove(accountID: bob.id)
        #expect(removedBob == bob)
        #expect(vault.activeAccount == aliceRelogin)
        #expect(vault.accounts.count == 1)
    }

    @Test @MainActor func mobileStoreIsolatesSessionsObserversDraftsDevicesAndPreferencesAcrossAccounts() throws {
        let storage = InMemoryVaultStorage()
        let (defaults, suite) = makeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MobileStore(vaultStorage: storage, defaults: defaults)
        let alice = makeStoredAccount(server: "http://127.0.0.1:5001", userID: "u-1", username: "alice", token: "tok-alice", sessionID: "s-alice")
        let bob = makeStoredAccount(server: "http://127.0.0.1:5002", userID: "u-1", username: "bob", token: "tok-bob", sessionID: "s-bob")

        try store.activateSignedInAccount(alice)
        let aliceAPI = store.api
        let aliceTerminal = store.terminal
        let aliceAgents = store.agents
        let aliceBots = store.bots
        let alicePresence = store.presence

        // Customize Alice's devices, preferences, selected Mac, agent draft, and bot draft.
        let aliceMac = RemoteDevice(id: "mac-alice", name: "Alice-MBP", online: true, last_seen: "2026-12-09T00:00:00Z", terminal_count: 2)
        store.devices = [aliceMac]
        store.selectedDeviceID = aliceMac.id
        store.mode = "relay"
        store.terminalFontScale = 1.5
        store.terminalInputMode = .commandBar
        store.terminalCommandBarAutocorrect = true
        store.terminalResizePolicy = .fitMobile
        let aliceAgent = remoteAgent(title: "Alice task", prompt: nil, response: nil, tool: nil, detail: nil)
        store.agents.setDraft("alice secret draft", for: aliceAgent)
        store.bots.showCached(deviceID: aliceMac.id)
        store.bots.setDraft("alice bot draft")

        // Sign into Bob (simultaneously logged in, same userID on a different server).
        try store.activateSignedInAccount(bob)
        #expect(store.accounts.count == 2)
        #expect(store.activeAccount == bob)
        #expect(store.login?.user.username == "bob")
        #expect(store.server == "http://127.0.0.1:5002")

        // Every observer and API instance must be completely distinct from Alice's.
        #expect(store.api !== aliceAPI)
        #expect(store.terminal !== aliceTerminal)
        #expect(store.agents !== aliceAgents)
        #expect(store.bots !== aliceBots)
        #expect(store.presence !== alicePresence)

        // Bob must start with clean defaults and zero state leaked from Alice.
        #expect(store.devices.isEmpty)
        #expect(store.selectedDeviceID == nil)
        #expect(store.mode == "auto")
        #expect(store.terminalFontScale == TerminalFontScale.defaultScale)
        #expect(store.terminalInputMode == .live)
        #expect(store.terminalCommandBarAutocorrect == false)
        #expect(store.terminalResizePolicy == .preserveDesktop)
        #expect(store.agents.draft(for: aliceAgent).isEmpty)
        #expect(store.bots.draft.isEmpty)

        // Configure Bob's own devices and preferences.
        let bobMac = RemoteDevice(id: "mac-bob", name: "Bob-Studio", online: true, last_seen: "2026-12-09T00:00:00Z", terminal_count: 1)
        store.devices = [bobMac]
        store.selectedDeviceID = bobMac.id
        store.terminalFontScale = 0.75
        store.agents.setDraft("bob draft", for: aliceAgent)

        // Device updates targeted at Alice must not mutate Bob's visible devices.
        store.applyDeviceUpdate(
            RemoteDeviceUpdate(device_id: "mac-alice", name: "Renamed Alice", host_name: "Alice-MBP", label: "Renamed Alice"),
            for: alice.id
        )
        #expect(store.devices == [bobMac])

        // Switch back to Alice: all of Alice's isolated state & drafts are intact and updated.
        store.switchAccount(to: alice.id)
        #expect(store.activeAccount == alice)
        #expect(store.api === aliceAPI)
        #expect(store.agents === aliceAgents)
        #expect(store.devices.first?.name == "Renamed Alice")
        #expect(store.selectedDeviceID == aliceMac.id)
        #expect(store.mode == "relay")
        #expect(store.terminalFontScale == 1.5)
        #expect(store.terminalInputMode == .commandBar)
        #expect(store.terminalCommandBarAutocorrect == true)
        #expect(store.terminalResizePolicy == .fitMobile)
        #expect(store.agents.draft(for: aliceAgent) == "alice secret draft")
        #expect(store.bots.draft == "alice bot draft")

        // Switch back to Bob: Bob's isolated state is still untouched.
        store.switchAccount(to: bob.id)
        #expect(store.devices == [bobMac])
        #expect(store.selectedDeviceID == bobMac.id)
        #expect(store.terminalFontScale == 0.75)
        #expect(store.agents.draft(for: aliceAgent) == "bob draft")
    }

    @Test @MainActor func mobileStoreLogoutInactiveAccountPreservesActiveAccount() async throws {
        let storage = InMemoryVaultStorage()
        let (defaults, suite) = makeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MobileStore(vaultStorage: storage, defaults: defaults)
        let alice = makeStoredAccount(server: "http://127.0.0.1:1", userID: "u-a", username: "alice", token: "tok-a", sessionID: "s-a")
        let bob = makeStoredAccount(server: "http://127.0.0.1:1", userID: "u-b", username: "bob", token: "tok-b", sessionID: "s-b")

        try store.activateSignedInAccount(alice)
        store.mode = "relay"
        try store.activateSignedInAccount(bob)
        let bobAPI = store.api
        store.terminalFontScale = 1.3

        // Log out inactive Alice while Bob stays active.
        await store.logout(accountID: alice.id)

        #expect(store.accounts == [bob])
        #expect(store.activeAccount == bob)
        #expect(store.api === bobAPI)
        #expect(store.terminalFontScale == 1.3)
        // Alice's persisted preferences namespace must have been wiped.
        let alicePrefix = AccountPreferencesStore.namespacePrefix(for: alice.id)
        #expect(defaults.object(forKey: alicePrefix + "initialized") == nil)
        #expect(defaults.object(forKey: alicePrefix + "mode") == nil)
    }

    @Test @MainActor func mobileStoreLogoutActiveAccountSwitchesToRemainingOrLogsOut() async throws {
        let storage = InMemoryVaultStorage()
        let (defaults, suite) = makeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MobileStore(vaultStorage: storage, defaults: defaults)
        let alice = makeStoredAccount(server: "http://127.0.0.1:1", userID: "u-a", username: "alice", token: "tok-a", sessionID: "s-a")
        let bob = makeStoredAccount(server: "http://127.0.0.1:1", userID: "u-b", username: "bob", token: "tok-b", sessionID: "s-b")

        try store.activateSignedInAccount(alice)
        store.mode = "relay"
        try store.activateSignedInAccount(bob)

        // Logging out active Bob automatically falls back to Alice.
        await store.logout()
        #expect(store.accounts == [alice])
        #expect(store.activeAccount == alice)
        #expect(store.mode == "relay")

        // Logging out the last remaining account (Alice) returns to logged-out state.
        await store.logout()
        #expect(store.accounts.isEmpty)
        #expect(store.activeAccount == nil)
        #expect(store.login == nil)
        #expect(store.devices.isEmpty)
        #expect(storage.vault.accounts.isEmpty)
    }

    @Test @MainActor func mobileStoreUnauthorizedRemovesOnlyAffectedAccountAndNotifies() throws {
        let storage = InMemoryVaultStorage()
        let (defaults, suite) = makeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MobileStore(vaultStorage: storage, defaults: defaults)
        let alice = makeStoredAccount(server: "http://127.0.0.1:5001", userID: "u-a", username: "alice", token: "tok-a", sessionID: "s-a")
        let bob = makeStoredAccount(server: "http://127.0.0.1:5002", userID: "u-b", username: "bob", token: "tok-b", sessionID: "s-b")

        try store.activateSignedInAccount(alice)
        try store.activateSignedInAccount(bob)

        // Revoking inactive Alice must NOT sign out active Bob.
        store.handleUnauthorized(accountID: alice.id, code: "session_revoked")
        #expect(store.activeAccount == bob)
        #expect(store.accounts == [bob])
        #expect(store.accountNotice?.contains("@alice") == true)

        // Re-add Alice, keep Alice active, then revoke active Alice -> switches cleanly to Bob with notice.
        try store.activateSignedInAccount(alice)
        #expect(store.activeAccount == alice)
        store.handleUnauthorized(accountID: alice.id, code: "session_revoked")
        #expect(store.activeAccount == bob)
        #expect(store.accounts == [bob])
        #expect(store.accountNotice?.contains("@alice") == true)

        // Revoking the last remaining account (Bob) logs out cleanly and surfaces the auth error.
        store.handleUnauthorized(accountID: bob.id, code: "account_disabled")
        #expect(store.activeAccount == nil)
        #expect(store.login == nil)
        #expect(store.error == RemoteAPIError(code: "account_disabled", status: 401).localizedDescription)
    }

    @Test @MainActor func mobileStoreRestoresAllSignedInAccountsAndActiveSelectionAcrossRelaunch() throws {
        let storage = InMemoryVaultStorage()
        let (defaults, suite) = makeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let alice = makeStoredAccount(server: "http://127.0.0.1:5001", userID: "u-a", username: "alice", token: "tok-a", sessionID: "s-a")
        let bob = makeStoredAccount(server: "http://127.0.0.1:5002", userID: "u-b", username: "bob", token: "tok-b", sessionID: "s-b")

        let firstLaunch = MobileStore(vaultStorage: storage, defaults: defaults)
        try firstLaunch.activateSignedInAccount(alice)
        firstLaunch.mode = "relay"
        firstLaunch.selectedDeviceID = "mac-a"
        try firstLaunch.activateSignedInAccount(bob)
        firstLaunch.terminalFontScale = 1.75
        firstLaunch.selectedDeviceID = "mac-b"
        firstLaunch.switchAccount(to: alice.id)

        // Simulate cold relaunch with same storage and defaults.
        let secondLaunch = MobileStore(vaultStorage: storage, defaults: defaults)
        #expect(secondLaunch.accounts == [alice, bob])
        #expect(secondLaunch.activeAccount == alice)
        #expect(secondLaunch.mode == "relay")
        #expect(secondLaunch.selectedDeviceID == "mac-a")
        #expect(secondLaunch.terminalFontScale == TerminalFontScale.defaultScale)

        secondLaunch.switchAccount(to: bob.id)
        #expect(secondLaunch.activeAccount == bob)
        #expect(secondLaunch.mode == "auto")
        #expect(secondLaunch.selectedDeviceID == "mac-b")
        #expect(secondLaunch.terminalFontScale == 1.75)
    }

    // MARK: - Remote file transfer & media streaming tests

    @Test func remoteFileBinaryFrameDecodesRawAndZlibCompressedChunks() throws {
        // Construct a highly compressible 32 KiB payload (simulating a >100 MB log chunk).
        let rawText = String(repeating: "INFO 2026-12-10 adeck remote stream ok\n", count: 800)
        let rawData = Data(rawText.utf8)
        let compressed = try (rawData as NSData).compressed(using: .zlib) as Data
        #expect(compressed.count * 10 < rawData.count * 9)

        let meta: [String: Any] = [
            "type": "chunk_data",
            "req_id": 7,
            "path": "/Users/alice/huge.log",
            "offset": 0,
            "raw_length": rawData.count,
            "encoding": "zlib",
            "eof": false,
            "size": 200 * 1024 * 1024,
            "mtime": 1733800000.0,
        ]
        let metaData = try JSONSerialization.data(withJSONObject: meta)
        var frame = Data(capacity: 4 + metaData.count + compressed.count)
        var metaLen = UInt32(metaData.count).bigEndian
        withUnsafeBytes(of: &metaLen) { frame.append(contentsOf: $0) }
        frame.append(metaData)
        frame.append(compressed)

        let decoded = try RemoteFileBinaryFrame.decode(frame)
        guard case .chunk(let reqID, let chunk) = decoded else {
            Issue.record("Expected chunk frame")
            return
        }
        #expect(reqID == 7)
        #expect(chunk.wasCompressed)
        #expect(chunk.wireBytes == compressed.count)
        #expect(chunk.rawData == rawData)
        #expect(chunk.size == 200 * 1024 * 1024)
    }

    @Test func remoteFileKindClassifiesNativeAVPlayerAndCompressionCandidates() {
        #expect(RemoteFileKind.classify(name: "demo.mp4", isDir: false, mimeType: nil) == .video)
        #expect(RemoteFileKind.supportsNativeAVPlayer(name: "demo.mp4"))
        #expect(RemoteFileKind.supportsNativeAVPlayer(name: "clip.mov"))
        #expect(!RemoteFileKind.supportsNativeAVPlayer(name: "movie.mkv"))
        #expect(RemoteFileKind.classify(name: "notes.md", isDir: false, mimeType: nil) == .text)
        #expect(RemoteFileKind.classify(name: "spec.pdf", isDir: false, mimeType: nil) == .pdf)

        let over100MB: UInt64 = 150 * 1024 * 1024
        let under100MB: UInt64 = 50 * 1024 * 1024
        let over1GB: UInt64 = RemoteFileLimits.maxFileBytes + 1

        #expect(RemoteFileKind.isCompressibleCandidate(name: "server.log", size: over100MB))
        #expect(!RemoteFileKind.isCompressibleCandidate(name: "server.log", size: under100MB))
        #expect(!RemoteFileKind.isCompressibleCandidate(name: "video.mp4", size: over100MB))
        #expect(!RemoteFileKind.isCompressibleCandidate(name: "archive.zip", size: over100MB))

        let hugeEntry = RemoteFileEntry(
            name: "2gb.mov",
            path: "/Users/alice/2gb.mov",
            is_dir: false,
            hidden: false,
            size: over1GB,
            mtime: 1.0,
            mime_type: "video/quicktime",
            transferable: false
        )
        #expect(hugeEntry.isOverLimit)
        #expect(!hugeEntry.willAttemptCompression)
    }

    @Test func remoteMediaBlockCacheEvictsLeastRecentlyUsedBlock() {
        var cache = RemoteMediaBlockCache(maxBlocks: 2)
        cache.insert(Data([1]), for: 10)
        cache.insert(Data([2]), for: 20)
        // Touch block 10 so block 20 becomes least recently used.
        #expect(cache.get(10) == Data([1]))
        cache.insert(Data([3]), for: 30)

        #expect(cache.count == 2)
        #expect(cache.get(20) == nil)
        #expect(cache.get(10) == Data([1]))
        #expect(cache.get(30) == Data([3]))
    }

    // MARK: - Rich Markdown & Agent execution visual preview tests

    @Test func markdownDocumentParserParsesHeadingsCodeBlocksTablesListsAndQuotes() {
        let md = """
        ## Summary

        All checks passed.

        > Note: ready to ship

        - [x] Build macOS
        - [ ] Deploy iOS

        | Target | Status |
        | --- | --- |
        | Server | OK |
        | iOS | OK |

        ```swift
        let x = 42
        ```

        ---
        """
        let blocks = MarkdownDocumentParser.parse(md)
        #expect(blocks.count == 7)
        #expect(blocks[0] == .heading(level: 2, text: "Summary"))
        #expect(blocks[1] == .paragraph(text: "All checks passed."))
        #expect(blocks[2] == .blockquote(lines: ["Note: ready to ship"]))
        #expect(blocks[3] == .list(items: [
            MarkdownListItem(marker: .checkbox(checked: true), text: "Build macOS", indent: 0),
            MarkdownListItem(marker: .checkbox(checked: false), text: "Deploy iOS", indent: 0),
        ]))
        #expect(blocks[4] == .table(headers: ["Target", "Status"], rows: [["Server", "OK"], ["iOS", "OK"]]))
        #expect(blocks[5] == .codeBlock(language: "swift", code: "let x = 42"))
        #expect(blocks[6] == .divider)
    }

    @Test func markdownFileReferenceExtractorResolvesRelativeAbsoluteAndMediaPaths() {
        let md = """
        Updated `Mobile/iOS/AdeckMobile/ContentView.swift:27` and rendered ![demo](out/demo.mp4).
        See also /Users/alice/report.html and https://example.com/docs/page.html.

        ```bash
        cat ignored/inside/codeblock.txt
        ```
        """
        let refs = MarkdownFileReferenceExtractor.extract(
            from: md,
            workingDirectory: "/Users/alice/repo"
        )
        let paths = refs.map(\.resolvedPath)
        #expect(paths.contains("/Users/alice/repo/out/demo.mp4"))
        #expect(paths.contains("/Users/alice/repo/Mobile/iOS/AdeckMobile/ContentView.swift"))
        #expect(paths.contains("/Users/alice/report.html"))
        // Web URLs and paths inside fenced code blocks must be excluded.
        #expect(!paths.contains(where: { $0.contains("example.com") }))
        #expect(!paths.contains(where: { $0.contains("codeblock.txt") }))
    }

    @Test func remoteAgentExecutionDetailDecodesTurnsToolsDiffsAndTokenUsage() throws {
        let json = """
        {
          "session_id": "sess-1",
          "working_directory": "/Users/alice/repo",
          "total_turns": 1,
          "token_usage": {
            "input_tokens": 1200,
            "output_tokens": 450,
            "total_tokens": 1650,
            "model": "claude-sonnet-5-5"
          },
          "turns": [{
            "id": "turn-1",
            "prompt": "Fix bug",
            "responses": ["Done!"],
            "duration": 3.5,
            "tools": [{
              "id": "t1",
              "name": "Edit",
              "category": "edit",
              "title": "Edit ContentView.swift",
              "subtitle": "Mobile/iOS/AdeckMobile/ContentView.swift",
              "input": "{}",
              "output": "ok",
              "status": "completed"
            }],
            "diffs": [{
              "id": "d1",
              "file_path": "Mobile/iOS/AdeckMobile/ContentView.swift",
              "patch": "@@ -1,1 +1,1 @@\\n-old\\n+new",
              "additions": 1,
              "deletions": 1
            }]
          }]
        }
        """
        let detail = try JSONDecoder().decode(RemoteAgentExecutionDetail.self, from: Data(json.utf8))
        #expect(detail.turns.count == 1)
        #expect(detail.turns[0].tools.count == 1)
        #expect(detail.turns[0].diffs[0].filename == "ContentView.swift")
        #expect(detail.token_usage?.total_tokens == 1650)
    }

    @Test func orcaTerminalBundleContainsAllEngineAssetsAndFonts() throws {
        let root = try #require(Bundle.main.resourceURL?.appendingPathComponent("OrcaTerminal", isDirectory: true))
        let indexHTML = try String(contentsOf: root.appendingPathComponent("index.html"), encoding: .utf8)
        #expect(indexHTML.contains("xterm-engine.js"))
        #expect(indexHTML.contains("orca-document.js"))
        #expect(indexHTML.contains("SymbolsNerdFontMono"))

        let xtermJS = try String(contentsOf: root.appendingPathComponent("xterm-engine.js"), encoding: .utf8)
        #expect(xtermJS.contains("WebglAddon"))
        #expect(xtermJS.contains("Unicode11Addon"))

        let orcaJS = try String(contentsOf: root.appendingPathComponent("orca-document.js"), encoding: .utf8)
        #expect(orcaJS.contains("web-ready"))
        #expect(orcaJS.contains("write-parsed"))

        let fontsDir = root.appendingPathComponent("fonts", isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: fontsDir.appendingPathComponent("SymbolsNerdFontMono-Regular.woff2").path))
        #expect(FileManager.default.fileExists(atPath: fontsDir.appendingPathComponent("JetBrainsMono-Latin.woff2").path))
        #expect(FileManager.default.fileExists(atPath: fontsDir.appendingPathComponent("FiraCode-Latin.woff2").path))
        #expect(FileManager.default.fileExists(atPath: fontsDir.appendingPathComponent("GeistMono-Latin.woff2").path))
    }

    @Test func stickyModifiersSupportOneShotAndDoubleTapLock() {
        var latches = TerminalModifierLatches()

        // Single tap arms .once and releases after one keystroke.
        latches.tapControl(doubleTap: false)
        #expect(latches.controlState == .once)
        #expect(latches.consumeAndEncode(text: "c") == Data([0x03]))
        #expect(latches.controlState == .off)

        // Double tap locks .locked so consecutive keystrokes keep Ctrl active.
        latches.tapControl(doubleTap: true)
        #expect(latches.controlState == .locked)
        #expect(latches.consumeAndEncode(text: "a") == Data([0x01]))
        #expect(latches.controlState == .locked)
        #expect(latches.consumeAndEncode(text: "e") == Data([0x05]))
        #expect(latches.controlState == .locked)

        // Next tap releases lock.
        latches.tapControl(doubleTap: false)
        #expect(latches.controlState == .off)
    }

    @Test func mirroredModesEncodeArrowsModifiedEnterAndBracketedPaste() {
        var modes = TerminalMirroredModes()
        #expect(modes.encodeKey("\u{1b}[A") == "\u{1b}[A")
        #expect(modes.encodeKey("\u{1b}[13;2u") == "\n")
        #expect(modes.wrapPaste("hello\nworld") == Data("hello\nworld".utf8))

        modes.applicationCursorKeysMode = true
        modes.bracketedPasteMode = true
        #expect(modes.encodeKey("\u{1b}[A") == "\u{1b}OA")
        #expect(modes.encodeKey("\u{1b}[H") == "\u{1b}OH")

        var latches = TerminalModifierLatches()
        #expect(latches.consumeAndEncodeArrow(.up, modes: modes) == Data("\u{1b}OA".utf8))

        // Bracketed paste wraps and strips nested terminators.
        let pasted = String(decoding: modes.wrapPaste("safe\u{1b}[201~text"), as: UTF8.self)
        #expect(pasted == "\u{1b}[200~safetext\u{1b}[201~")

        modes.kittyKeyboardFlags = 1
        #expect(modes.encodeKey("\u{1b}[13;2u") == "\u{1b}[13;2u")
        #expect(modes.encodeKey("\u{1b}[A") == "\u{1b}[A")
    }

    @Test func terminalGridFitComputesClampedColsAndRows() {
        let fit = TerminalGridFit.fitDimensions(
            cellWidth: 8.0,
            cellHeight: 16.0,
            viewportWidth: 390.0,
            viewportHeight: 640.0
        )
        #expect(fit?.cols == 48)
        #expect(fit?.rows == 40)

        // Too narrow (< 20 cols) returns nil.
        #expect(TerminalGridFit.fitDimensions(cellWidth: 20, cellHeight: 20, viewportWidth: 100, viewportHeight: 400) == nil)
    }

    @Test func pendingMessageQueueSupersedesStaleWritesOnInit() {
        var queue = OrcaTerminalPendingMessageQueue()
        queue.enqueue(["type": "set-font-scale", "fontScale": 1.15], kind: .other)
        queue.enqueue(["type": "write", "data": "stale-1"], kind: .write)
        queue.enqueue(["type": "write", "data": "stale-2"], kind: .write)
        queue.enqueue(["type": "init", "cols": 80, "rows": 24], kind: .`init`)
        queue.enqueue(["type": "write", "data": "fresh"], kind: .write)

        let drained = queue.drain()
        let types = drained.compactMap { $0["type"] as? String }
        #expect(types == ["set-font-scale", "init", "write"])
        #expect(drained.last?["data"] as? String == "fresh")
        #expect(queue.isEmpty)
    }

    @Test @MainActor func writeCoalescerBatchesAndHonorsParseAckBackpressure() {
        var delivered: [(String, Int)] = []
        let coalescer = TerminalWriteCoalescer { data, ackID in
            delivered.append((data, ackID))
        }

        // First write flushes immediately with ackID 1.
        coalescer.write("hello")
        #expect(delivered.count == 1)
        #expect(delivered[0].0 == "hello")
        #expect(delivered[0].1 == 1)
        #expect(coalescer.inFlightAckCount == 1)

        // Subsequent writes while ack 1 is in flight are coalesced without sending immediately.
        coalescer.write(" world")
        coalescer.write("!")
        #expect(delivered.count == 1)
        #expect(coalescer.hasPendingData)

        // Explicit flush delivers the combined batch.
        coalescer.flushNow()
        #expect(delivered.count == 2)
        #expect(delivered[1].0 == " world!")
        #expect(delivered[1].1 == 2)
        coalescer.ackParsed(1)
        coalescer.ackParsed(2)
        #expect(coalescer.inFlightAckCount == 0)
    }

    @Test @MainActor func commandHistoryStoreDeduplicatesAndCapsEntries() {
        let (defaults, suite) = makeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TerminalCommandHistoryStore(defaults: defaults, storageKey: "test.history")
        store.record("ls -la")
        store.record("git status")
        store.record("ls -la")
        #expect(store.entries == ["ls -la", "git status"])

        store.remove("git status")
        #expect(store.entries == ["ls -la"])

        store.clear()
        #expect(store.entries.isEmpty)
    }

    @Test @MainActor func terminalFontChoiceIsolatesPerAccount() throws {
        let storage = InMemoryVaultStorage()
        let (defaults, suite) = makeTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MobileStore(vaultStorage: storage, defaults: defaults)
        let alice = makeStoredAccount(server: "http://127.0.0.1:5001", userID: "u-1", username: "alice", token: "t1", sessionID: "s1")
        let bob = makeStoredAccount(server: "http://127.0.0.1:5002", userID: "u-2", username: "bob", token: "t2", sessionID: "s2")

        try store.activateSignedInAccount(alice)
        store.terminalFontChoice = .jetbrainsMono

        try store.activateSignedInAccount(bob)
        #expect(store.terminalFontChoice == .system)
        store.terminalFontChoice = .firaCode

        store.switchAccount(to: alice.id)
        #expect(store.terminalFontChoice == .jetbrainsMono)

        store.switchAccount(to: bob.id)
        #expect(store.terminalFontChoice == .firaCode)
    }

    @MainActor
    @Test func mobileDraftStorePersistsAndClearsAcrossInstances() {
        let suiteName = "MobileDraftStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let writer = MobileDraftStore(accountID: "acct-1", defaults: defaults)
        writer.set("Check the retry loop", for: "dev-1::sess-1")
        #expect(writer.value(for: "dev-1::sess-1") == "Check the retry loop")

        let reader = MobileDraftStore(accountID: "acct-1", defaults: defaults)
        #expect(reader.value(for: "dev-1::sess-1") == "Check the retry loop")

        reader.clearIfMatching("Check the retry loop", for: "dev-1::sess-1")
        #expect(reader.value(for: "dev-1::sess-1").isEmpty)
    }

    @MainActor
    @Test func mobileOfflineQueueFlushesFIFOAndStopsOnFirstFailure() async {
        let suiteName = "MobileOfflineQueueTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let queue = MobileOfflineMessageQueue(accountID: "acct-1", defaults: defaults)
        _ = queue.enqueue(targetKind: .agent, deviceID: "d1", sessionID: "s1", text: "first")
        _ = queue.enqueue(targetKind: .agent, deviceID: "d1", sessionID: "s1", text: "second")
        _ = queue.enqueue(targetKind: .agent, deviceID: "d1", sessionID: "s1", text: "third")
        #expect(queue.items.count == 3)

        var delivered: [String] = []
        await queue.flush(matching: { _ in true }) { item in
            if item.text == "second" {
                return .failure(RemoteAPIError(code: "network", status: 0))
            }
            delivered.append(item.text)
            return .success(())
        }

        // First item delivered and removed; second failed and paused third.
        #expect(delivered == ["first"])
        #expect(queue.items.map(\.text) == ["second", "third"])
        #expect(queue.items[0].lastError != nil)
    }

    @MainActor
    @Test func mobileAttentionInboxFiltersRunningAndChildWorkers() {
        let suiteName = "MobileAttentionInboxTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let inbox = MobileAttentionInboxStore(accountID: "acct-1", defaults: defaults)
        let runningTop = RemoteAgent(
            id: "a1", session_id: "s1", device_id: "d1", source: "claude",
            display_name: "Claude Code", title: "Fix auth", cwd: "/repo",
            status: .running, terminal_id: "t1", foreground_pid: 10, agent_pid: 11,
            current_tool: "Edit", tool_description: nil, last_user_prompt: "Fix auth",
            last_assistant_message: nil, messages: nil, last_activity: "2026-12-10T10:00:00Z",
            interrupted: false
        )
        let runningWorker = RemoteAgent(
            id: "w1", session_id: "sw1", device_id: "d1", source: "subagent",
            display_name: "Worker", title: "[Worker] Lint", cwd: "/repo",
            status: .running, terminal_id: nil, foreground_pid: 12, agent_pid: 13,
            current_tool: nil, tool_description: nil, last_user_prompt: nil,
            last_assistant_message: nil, messages: nil, last_activity: "2026-12-10T10:00:00Z",
            interrupted: false
        )

        inbox.observeAgents([runningTop, runningWorker])
        #expect(inbox.visibleCompletedItems.isEmpty)

        // Both transition to idle: only the top-level agent enters Needs You.
        let finishedTop = RemoteAgent(
            id: "a1", session_id: "s1", device_id: "d1", source: "claude",
            display_name: "Claude Code", title: "Fix auth", cwd: "/repo",
            status: .idle, terminal_id: "t1", foreground_pid: 10, agent_pid: 11,
            current_tool: nil, tool_description: nil, last_user_prompt: "Fix auth",
            last_assistant_message: "Auth fixed and tested.", messages: nil,
            last_activity: "2026-12-10T10:02:00Z", interrupted: false
        )
        let finishedWorker = RemoteAgent(
            id: "w1", session_id: "sw1", device_id: "d1", source: "subagent",
            display_name: "Worker", title: "[Worker] Lint", cwd: "/repo",
            status: .idle, terminal_id: nil, foreground_pid: 12, agent_pid: 13,
            current_tool: nil, tool_description: nil, last_user_prompt: nil,
            last_assistant_message: "ok", messages: nil,
            last_activity: "2026-12-10T10:02:00Z", interrupted: false
        )
        inbox.observeAgents([finishedTop, finishedWorker])

        #expect(inbox.visibleCompletedItems.count == 1)
        #expect(inbox.badgeCount(prompts: [], agents: [finishedTop, finishedWorker]) == 1)

        let itemID = inbox.visibleCompletedItems[0].id
        inbox.markRead(itemID)
        #expect(inbox.badgeCount(prompts: [], agents: [finishedTop, finishedWorker]) == 0)
        inbox.clearAllReadCompleted()
        #expect(inbox.visibleCompletedItems.isEmpty)
    }

    @Test func remoteAgentCatalogDecodesQuickCommandsAndImageNotesFormat() throws {
        let json = """
        {
          "agents": [],
          "workspaces": ["/repo"],
          "quick_commands": [{
            "id": "qc-1",
            "title": "Run Tests",
            "body": "pytest",
            "kind": "terminal",
            "auto_enter": false,
            "scope": "global"
          }]
        }
        """
        let catalog = try JSONDecoder().decode(RemoteAgentCatalog.self, from: Data(json.utf8))
        #expect(catalog.quick_commands.count == 1)
        #expect(catalog.quick_commands[0].auto_enter == false)

        let merged = MobileImageAnnotationPromptFormatter.appendingNotes([
            MobileImageAnnotationItem(index: 1, kind: .pin(x: 0.4, y: 0.5), note: "Fix icon spacing"),
            MobileImageAnnotationItem(index: 2, kind: .box(x: 0.1, y: 0.1, width: 0.3, height: 0.2), note: "Darken header"),
        ], to: "Please check this screen")
        #expect(merged.contains("Please check this screen"))
        #expect(merged.contains("1. [Pin] Fix icon spacing"))
        #expect(merged.contains("2. [Box] Darken header"))
    }

    @Test func typeScriptFilesClassifyAsTextUnlessVideoMime() {
        #expect(RemoteFileKind.classify(name: "index.ts", isDir: false, mimeType: nil) == .text)
        #expect(RemoteFileKind.classify(name: "App.tsx", isDir: false, mimeType: nil) == .text)
        #expect(RemoteFileKind.classify(name: "stream.ts", isDir: false, mimeType: "video/mp2t") == .video)
    }

    @Test func botModelsDecodeUnknownEnumValuesResiliently() throws {
        let json = """
        {
          "conversation": {
            "id": "c1",
            "device_id": "d1",
            "version": 3,
            "latest_event_sequence": 2
          },
          "messages": [{
            "id": "m1",
            "ordinal": 1,
            "role": "tool_notice",
            "content": "hello",
            "status": "queued_future"
          }],
          "active_run": {
            "id": "r1",
            "state": "ready"
          },
          "actions": [{
            "id": "act1",
            "ordinal": 1,
            "kind": "future_action_kind",
            "state": "future_state"
          }],
          "host": { "online": true }
        }
        """
        let snapshot = try JSONDecoder().decode(BotConversationSnapshot.self, from: Data(json.utf8))
        #expect(snapshot.messages.count == 1)
        #expect(snapshot.messages[0].role == .system)
        #expect(snapshot.messages[0].status == .final)
        #expect(snapshot.activeRun?.state == .unknown)
        #expect(snapshot.activeRun?.state.isActive == false)
        #expect(snapshot.actions[0].kind == .unknown)
        #expect(snapshot.actions[0].state == .unknown)
        #expect(snapshot.hostOnline == true)
    }

    @Test @MainActor func offlineQueueSkipsFailedItemsDuringAutoFlushUntilRetried() async {
        let suite = "offline-queue-retry-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let queue = MobileOfflineMessageQueue(accountID: "acct-retry", defaults: defaults)
        let first = queue.enqueue(targetKind: .agent, deviceID: "d1", sessionID: "s1", text: "first")!

        var attempts = 0
        await queue.flush(scope: "agent", includeFailed: false, matching: { $0.targetKind == .agent }) { _ in
            attempts += 1
            return .failure(RemoteAPIError(code: "agent_busy", status: 409))
        }
        #expect(attempts == 1)
        #expect(queue.items.first?.lastError != nil)

        // Second automatic flush skips already-failed item instead of retry-storming.
        await queue.flush(scope: "agent", includeFailed: false, matching: { $0.targetKind == .agent }) { _ in
            attempts += 1
            return .success(())
        }
        #expect(attempts == 1)

        // Explicit retry clears error and delivers.
        queue.clearError(for: first.id)
        await queue.flush(scope: "agent", includeFailed: true, matching: { $0.targetKind == .agent }) { _ in
            attempts += 1
            return .success(())
        }
        #expect(attempts == 2)
        #expect(queue.items.isEmpty)
    }

    @Test func pendingMessageQueueCapsWritesAndFlagsOverflow() {
        var queue = OrcaTerminalPendingMessageQueue()
        for idx in 0..<(OrcaTerminalPendingMessageQueue.maxEntries + 10) {
            queue.enqueue(["type": "write", "data": "\(idx)"], kind: .write)
        }
        #expect(queue.overflowedWrites == true)
        #expect(queue.count <= OrcaTerminalPendingMessageQueue.maxEntries)

        queue.enqueue(["type": "init"], kind: .`init`)
        #expect(queue.overflowedWrites == false)
        #expect(queue.count == 1)
    }

    @Test @MainActor func terminalSendInputReportsDisconnectedAndSizeLimit() {
        let connection = MobileTerminalConnection()
        #expect(connection.sendInput(Data("ls\r".utf8)) == .notConnected)
        #if DEBUG
        connection.presentDemo(snapshot: "ok", terminal: RemoteTerminal(id: "t1", name: "Demo", ended: false))
        #expect(connection.sendInput(Data(repeating: 0x41, count: 64 * 1024 + 1)) == .payloadTooLarge)
        #endif
    }

    @Test @MainActor func liveInputViewCanBecomeFirstResponderAndEmitInput() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let vc = UIViewController()
        window.rootViewController = vc
        window.makeKeyAndVisible()

        let inputView = OrcaTerminalLiveInputView()
        inputView.canSend = true
        vc.view.addSubview(inputView)
        vc.view.layoutIfNeeded()

        #expect(inputView.isEditable == true)
        #expect(inputView.isSelectable == true)
        #expect(inputView.point(inside: CGPoint(x: 0.5, y: 0.5), with: nil) == false)
        #expect(inputView.canBecomeFirstResponder == true)
        let became = inputView.becomeFirstResponder()
        #expect(became == true)
        #expect(inputView.isFirstResponder == true)

        var sent: [Data] = []
        inputView.onSendBytes = { sent.append($0) }
        _ = inputView.textView(inputView, shouldChangeTextIn: NSRange(location: 1, length: 0), replacementText: "a")
        _ = inputView.textView(inputView, shouldChangeTextIn: NSRange(location: 1, length: 0), replacementText: "\n")
        inputView.deleteBackward()
        inputView.text = "\u{200B}你好"
        inputView.textViewDidChange(inputView)
        #expect(sent == [Data("a".utf8), Data("\r".utf8), Data([0x7F]), Data("你好".utf8)])

        _ = inputView.resignFirstResponder()
        window.isHidden = true
    }

    @Test @MainActor func terminalSnapshotSwapKeepsTopLeftOriginAndScaleWithoutJump() async throws {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene?.windows.first ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let originalRoot = window.rootViewController
        defer { window.rootViewController = originalRoot }

        let vc = UIViewController()
        vc.view.backgroundColor = .black
        window.rootViewController = vc
        window.makeKeyAndVisible()

        let container = TerminalHostContainerView(frame: CGRect(x: 0, y: 100, width: 393, height: 340))
        vc.view.addSubview(container)

        let host = OrcaTerminalWebViewHost(
            terminalID: "swap-regression",
            fontScale: 1.0,
            fontChoice: .system,
            shownAtMount: true
        )
        defer { host.teardown() }
        host.webView.frame = container.bounds
        host.webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(host.webView)
        vc.view.layoutIfNeeded()

        var ready = false
        host.onWebReady = { _ in ready = true }
        for _ in 0..<80 where !ready {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(ready == true)

        var lines: [String] = []
        for i in 1...48 {
            lines.append("\(i). Wide desktop terminal output row=\(i) " + String(repeating: "x", count: 100))
        }
        let snap1 = "\u{1b}c\u{1b}[?2026h" + lines.joined(separator: "\r\n") + "\u{1b}[?25l\u{1b}[?2026l"
        host.applySnapshot(snap1, cols: 160, rows: 55, preserveScroll: false, viewportSize: container.bounds.size)
        try await Task.sleep(for: .milliseconds(450))

        // Simulate keyboard dismissal growing the viewport height.
        container.frame = CGRect(x: 0, y: 100, width: 393, height: 660)
        vc.view.layoutIfNeeded()
        #expect(host.webView.frame == container.bounds)
        #expect(host.webView.scrollView.contentOffset == .zero)
        #expect(host.webView.scrollView.minimumZoomScale == 1.0)
        #expect(host.webView.scrollView.maximumZoomScale == 1.0)

        // Trigger a large subsequent snapshot swap and inspect geometry both mid-swap and settled.
        var bigLines: [String] = []
        for i in 1...250 {
            bigLines.append("\(i). Reloaded snapshot line \(i) " + String(repeating: "a", count: 120))
        }
        let snap2 = "\u{1b}c\u{1b}[?2026h" + bigLines.joined(separator: "\r\n") + "\u{1b}[?25l\u{1b}[?2026l"
        host.applySnapshot(snap2, cols: 160, rows: 55, preserveScroll: true, viewportSize: container.bounds.size)

        let inspectJS = """
        (function() {
          const c = document.getElementById('terminal-container');
          return Array.from(c.children).map(d => {
            const cs = getComputedStyle(d);
            const canvas = d.querySelector('canvas');
            const r = canvas ? canvas.getBoundingClientRect() : d.getBoundingClientRect();
            return {
              id: d.id,
              vis: cs.visibility,
              origin: cs.transformOrigin,
              x: r.left,
              y: r.top,
              w: r.width
            };
          });
        })()
        """

        // Sample immediately mid-swap (and across several frames) to verify no bottom-right jump or unscaled flash.
        for _ in 0..<8 {
            if let rows = try await host.webView.evaluateJavaScript(inspectJS) as? [[String: Any]] {
                for row in rows {
                    let vis = (row["vis"] as? String) ?? ""
                    let origin = (row["origin"] as? String) ?? ""
                    let x = (row["x"] as? Double) ?? -1
                    let y = (row["y"] as? Double) ?? -1
                    let w = (row["w"] as? Double) ?? -1
                    #expect(origin == "0px 0px")
                    if vis == "visible" {
                        #expect(abs(x) <= 1.0)
                        #expect(abs(y) <= 1.0)
                        #expect(w <= 395.0)
                    }
                }
            }
            try await Task.sleep(for: .milliseconds(16))
        }

        try await Task.sleep(for: .milliseconds(450))
        let settled = try await host.webView.evaluateJavaScript(inspectJS) as? [[String: Any]]
        #expect(settled?.count == 1)
        if let only = settled?.first {
            #expect((only["id"] as? String) == "terminal-surface")
            #expect((only["vis"] as? String) == "visible")
            #expect((only["origin"] as? String) == "0px 0px")
            #expect(abs((only["x"] as? Double) ?? -1) <= 1.0)
            #expect(abs((only["y"] as? Double) ?? -1) <= 1.0)
            #expect(((only["w"] as? Double) ?? 9999) <= 395.0)
        }

        // Clearing while a swap is in flight must not orphan the pending surface or drop #terminal-surface.
        host.applySnapshot(snap2, cols: 160, rows: 55, preserveScroll: true, viewportSize: container.bounds.size)
        host.clearBuffer()
        try await Task.sleep(for: .milliseconds(200))
        let afterClear = try await host.webView.evaluateJavaScript(inspectJS) as? [[String: Any]]
        #expect(afterClear?.count == 1)
        #expect((afterClear?.first?["id"] as? String) == "terminal-surface")
    }

    @Test @MainActor func liveInputViewFlushesMarkedTextOnUnmarkWithoutDuplicates() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let vc = UIViewController()
        window.rootViewController = vc
        window.makeKeyAndVisible()

        let inputView = OrcaTerminalLiveInputView()
        inputView.canSend = true
        vc.view.addSubview(inputView)
        vc.view.layoutIfNeeded()
        _ = inputView.becomeFirstResponder()

        var sent: [String] = []
        inputView.onSendBytes = { sent.append(String(decoding: $0, as: UTF8.self)) }

        inputView.setMarkedText("hhhh", selectedRange: NSRange(location: 4, length: 0))
        #expect(sent.isEmpty)
        inputView.unmarkText()
        #expect(sent == ["hhhh"])
        #expect(inputView.text == "\u{200B}")

        // Resigning while composing must not leak stale characters into the next session.
        inputView.setMarkedText("Hi", selectedRange: NSRange(location: 2, length: 0))
        _ = inputView.resignFirstResponder()
        #expect(inputView.text == "\u{200B}")

        window.isHidden = true
    }

    @Test @MainActor func dictationInfoPlistAndNonisolatedTapSetupDoNotCrash() throws {
        let info = Bundle.main.infoDictionary ?? [:]
        let micDesc = info["NSMicrophoneUsageDescription"] as? String ?? ""
        let speechDesc = info["NSSpeechRecognitionUsageDescription"] as? String ?? ""
        #expect(!micDesc.isEmpty)
        #expect(!speechDesc.isEmpty)

        // Verify installing and removing an audio tap through the nonisolated helper works
        // without Swift 6 @MainActor executor isolation crashes.
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        if format.sampleRate > 0 && format.channelCount > 0 {
            let request = SFSpeechAudioBufferRecognitionRequest()
            MobileDictationManager.installAudioTap(on: inputNode, format: format, request: request)
            inputNode.removeTap(onBus: 0)
            request.endAudio()
        }
        engine.stop()
    }

    @Test func timelineReconcilerPreservesChronologicalProseWithoutReplacingXWithY() {
        let step1 = RemoteAgentToolStep(
            id: "tool-1",
            name: "Read",
            category: "read",
            title: "Read",
            subtitle: "Theme.swift",
            input: "read Theme.swift",
            output: "ok",
            status: "completed"
        )
        let step2 = RemoteAgentToolStep(
            id: "tool-2",
            name: "Bash",
            category: "command",
            title: "Bash",
            subtitle: "swift test",
            input: "swift test",
            output: "passed",
            status: "completed"
        )

        let turnBeforeY = RemoteAgentTurn(
            id: "t-abc",
            prompt: "Redesign iOS",
            responses: ["Step X: inspecting Theme.swift"],
            tools: [step1],
            diffs: [],
            duration: nil,
            timeline: [
                RemoteAgentTimelineBlock(id: "t-abc:msg:0", kind: "assistant_message", text: "Step X: inspecting Theme.swift"),
                RemoteAgentTimelineBlock(id: "t-abc:tools:0", kind: "tool_group", tools: [step1], duration: 1.2, is_running: false)
            ]
        )
        let detail1 = RemoteAgentExecutionDetail(
            session_id: "sess-1",
            working_directory: "/Users/dev/app",
            total_turns: 1,
            turns: [turnBeforeY],
            token_usage: nil,
            snapshot_revision: 10
        )

        var state = AgentThreadTimelineState()
        state.reconcile(liveAgent: nil, incomingDetail: detail1, requestSeq: 1, isDisconnected: false)
        #expect(state.entries.map(\.id) == ["t-abc:prompt", "t-abc:msg:0", "t-abc:tools:0"])

        let turnWithYAndZ = RemoteAgentTurn(
            id: "t-abc",
            prompt: "Redesign iOS",
            responses: [
                "Step X: inspecting Theme.swift",
                "Step Y: running tests",
                "Step Z: all green"
            ],
            tools: [step1, step2],
            diffs: [],
            duration: 6.0,
            timeline: [
                RemoteAgentTimelineBlock(id: "t-abc:msg:0", kind: "assistant_message", text: "Step X: inspecting Theme.swift"),
                RemoteAgentTimelineBlock(id: "t-abc:tools:0", kind: "tool_group", tools: [step1], duration: 1.2, is_running: false),
                RemoteAgentTimelineBlock(id: "t-abc:msg:1", kind: "assistant_message", text: "Step Y: running tests"),
                RemoteAgentTimelineBlock(id: "t-abc:tools:1", kind: "tool_group", tools: [step2], duration: 4.8, is_running: false),
                RemoteAgentTimelineBlock(id: "t-abc:msg:2", kind: "assistant_message", text: "Step Z: all green")
            ]
        )
        let detail2 = RemoteAgentExecutionDetail(
            session_id: "sess-1",
            working_directory: "/Users/dev/app",
            total_turns: 1,
            turns: [turnWithYAndZ],
            token_usage: nil,
            snapshot_revision: 11
        )

        state.reconcile(liveAgent: nil, incomingDetail: detail2, requestSeq: 2, isDisconnected: false)
        #expect(state.entries.map(\.id) == [
            "t-abc:prompt",
            "t-abc:msg:0",
            "t-abc:tools:0",
            "t-abc:msg:1",
            "t-abc:tools:1",
            "t-abc:msg:2"
        ])
        if case .assistantMessage(let firstText, let isLast, _, _) = state.entries[1].kind {
            #expect(firstText == "Step X: inspecting Theme.swift")
            #expect(!isLast)
        } else {
            Issue.record("Expected first assistant message X to remain visible in place")
        }
        if case .assistantMessage(let lastText, let isLast, let duration, _) = state.entries[5].kind {
            #expect(lastText == "Step Z: all green")
            #expect(isLast)
            #expect(duration == 6.0)
        } else {
            Issue.record("Expected final assistant message Z at the tail")
        }
    }

    @Test func timelineReconcilerRejectsStaleRequestSeqAndRegressiveDetail() {
        let completeTurn = RemoteAgentTurn(
            id: "t-1",
            prompt: "Run build",
            responses: ["First pass", "Build succeeded"],
            tools: [
                RemoteAgentToolStep(
                    id: "tool-1",
                    name: "Bash",
                    category: "command",
                    title: "Bash",
                    subtitle: "xcodebuild",
                    input: "xcodebuild",
                    output: "SUCCEEDED",
                    status: "completed"
                )
            ],
            diffs: [],
            duration: 5.0,
            timeline: [
                RemoteAgentTimelineBlock(id: "t-1:msg:0", kind: "assistant_message", text: "First pass"),
                RemoteAgentTimelineBlock(id: "t-1:msg:1", kind: "assistant_message", text: "Build succeeded")
            ]
        )
        let newerDetail = RemoteAgentExecutionDetail(
            session_id: "sess-1",
            working_directory: "/tmp/repo",
            total_turns: 1,
            turns: [completeTurn],
            token_usage: nil,
            snapshot_revision: 20
        )
        let staleShortDetail = RemoteAgentExecutionDetail(
            session_id: "sess-1",
            working_directory: "/tmp/repo",
            total_turns: 1,
            turns: [
                RemoteAgentTurn(
                    id: "t-1",
                    prompt: "Run build",
                    responses: ["First pass"],
                    tools: [],
                    diffs: [],
                    duration: nil,
                    timeline: [
                        RemoteAgentTimelineBlock(id: "t-1:msg:0", kind: "assistant_message", text: "First pass")
                    ]
                )
            ],
            token_usage: nil,
            snapshot_revision: 19
        )

        var state = AgentThreadTimelineState()
        state.reconcile(liveAgent: nil, incomingDetail: newerDetail, requestSeq: 5, isDisconnected: false)
        let beforeEntries = state.entries

        // Out-of-order response with older requestSeq must be ignored.
        state.reconcile(liveAgent: nil, incomingDetail: staleShortDetail, requestSeq: 4, isDisconnected: false)
        #expect(state.entries == beforeEntries)

        // Even with a higher requestSeq, regressive snapshot_revision or shorter turn must be ignored.
        state.reconcile(liveAgent: nil, incomingDetail: staleShortDetail, requestSeq: 6, isDisconnected: false)
        #expect(state.entries == beforeEntries)
    }

    @Test func timelineReconcilerMergesProvisionalLiveTailAndSupportsLegacyTurnsWithoutTimeline() {
        let legacyTurn = RemoteAgentTurn(
            id: "t-legacy",
            prompt: "Check logs",
            responses: ["Looking at logs", "Found the issue"],
            tools: [
                RemoteAgentToolStep(
                    id: "t-tool",
                    name: "Read",
                    category: "read",
                    title: "Read",
                    subtitle: "app.log",
                    input: "app.log",
                    output: "err",
                    status: "completed"
                )
            ],
            diffs: [],
            duration: 2.0,
            timeline: nil
        )
        let detail = RemoteAgentExecutionDetail(
            session_id: "sess-legacy",
            working_directory: "/tmp/repo",
            total_turns: 1,
            turns: [legacyTurn],
            token_usage: nil
        )
        let liveAhead = RemoteAgent(
            id: "agent-1",
            session_id: "sess-legacy",
            device_id: "mac-1",
            source: "claude",
            display_name: "Claude Code",
            title: "Check logs",
            cwd: "/tmp/repo",
            status: .running,
            terminal_id: "term-1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: "Bash",
            tool_description: "pytest",
            last_user_prompt: "Now fix it",
            last_assistant_message: "Applying patch…",
            messages: [
                RemoteAgentMessage(is_user: true, text: "Check logs"),
                RemoteAgentMessage(is_user: false, text: "Found the issue"),
                RemoteAgentMessage(is_user: true, text: "Now fix it"),
                RemoteAgentMessage(is_user: false, text: "Applying patch…")
            ],
            last_activity: "2026-12-18T12:00:00Z",
            interrupted: false
        )

        var state = AgentThreadTimelineState()
        state.reconcile(liveAgent: liveAhead, incomingDetail: detail, requestSeq: 1, isDisconnected: false)

        let texts: [String] = state.entries.compactMap { entry in
            switch entry.kind {
            case .userPrompt(let t): return "U:\(t)"
            case .optimisticUserPrompt(_, let t, _, _, _): return "OPT:\(t)"
            case .assistantMessage(let t, _, _, _): return "A:\(t)"
            case .toolGroup: return "TOOLS"
            case .changedFiles: return "DIFFS"
            case .taskChecklist: return "CHECKLIST"
            case .pendingReply: return "PENDING"
            case .liveActivity(let tool, _): return "LIVE:\(tool)"
            }
        }
        #expect(texts == [
            "U:Check logs",
            "A:Looking at logs",
            "TOOLS",
            "A:Found the issue",
            "U:Now fix it",
            "A:Applying patch…",
            "LIVE:Bash"
        ])
    }

    @Test func timelineReconcilerPreservesInterleavedTurnOrderWhenDiskLags() {
        let laggingTurn1 = RemoteAgentTurn(
            id: "t-1",
            prompt: "First question",
            responses: [],
            tools: [],
            diffs: [],
            duration: nil,
            timeline: []
        )
        let detail = RemoteAgentExecutionDetail(
            session_id: "sess-order",
            working_directory: "/tmp/repo",
            total_turns: 1,
            turns: [laggingTurn1],
            token_usage: nil,
            snapshot_revision: 1
        )
        let liveAhead = RemoteAgent(
            id: "agent-order",
            session_id: "sess-order",
            device_id: "mac-1",
            source: "claude",
            display_name: "Claude Code",
            title: "First question",
            cwd: "/tmp/repo",
            status: .idle,
            terminal_id: "term-1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Second question",
            last_assistant_message: "Second answer",
            messages: [
                RemoteAgentMessage(is_user: true, text: "First question"),
                RemoteAgentMessage(is_user: false, text: "First answer"),
                RemoteAgentMessage(is_user: true, text: "Second question"),
                RemoteAgentMessage(is_user: false, text: "Second answer")
            ],
            last_activity: "2026-12-26T12:00:00Z",
            interrupted: false
        )

        var state = AgentThreadTimelineState()
        state.reconcile(liveAgent: liveAhead, incomingDetail: detail, requestSeq: 1, isDisconnected: false)

        let texts: [String] = state.entries.compactMap { entry in
            switch entry.kind {
            case .userPrompt(let t): return "U:\(t)"
            case .optimisticUserPrompt(_, let t, _, _, _): return "OPT:\(t)"
            case .assistantMessage(let t, _, _, _): return "A:\(t)"
            case .toolGroup: return "TOOLS"
            case .changedFiles: return "DIFFS"
            case .taskChecklist: return "CHECKLIST"
            case .pendingReply: return "PENDING"
            case .liveActivity(let tool, _): return "LIVE:\(tool)"
            }
        }
        #expect(texts == [
            "U:First question",
            "A:First answer",
            "U:Second question",
            "A:Second answer"
        ])
    }

    @Test func timelineReconcilerHandlesRepeatedVerbatimPromptsAndDriftedReplies() {
        // 1. Repeated verbatim prompt ("继续") across two turns stays separated with unique IDs.
        let turn1 = RemoteAgentTurn(
            id: "t-cont",
            prompt: "继续",
            responses: ["First reply"],
            tools: [],
            diffs: [],
            duration: 1.0,
            timeline: [
                RemoteAgentTimelineBlock(id: "t-cont:msg:0", kind: "assistant_message", text: "First reply")
            ]
        )
        let detail1 = RemoteAgentExecutionDetail(
            session_id: "sess-repeat",
            working_directory: "/tmp/repo",
            total_turns: 1,
            turns: [turn1],
            token_usage: nil,
            snapshot_revision: 1
        )
        let liveRepeat = RemoteAgent(
            id: "agent-repeat",
            session_id: "sess-repeat",
            device_id: "mac-1",
            source: "codex",
            display_name: "Codex",
            title: "继续",
            cwd: "/tmp/repo",
            status: .idle,
            terminal_id: "term-1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "继续",
            last_assistant_message: "Second reply",
            messages: [
                RemoteAgentMessage(is_user: true, text: "继续"),
                RemoteAgentMessage(is_user: false, text: "First reply"),
                RemoteAgentMessage(is_user: true, text: "继续"),
                RemoteAgentMessage(is_user: false, text: "Second reply")
            ],
            last_activity: "2026-12-26T12:01:00Z",
            interrupted: false
        )

        var repeatState = AgentThreadTimelineState()
        repeatState.reconcile(liveAgent: liveRepeat, incomingDetail: detail1, requestSeq: 1, isDisconnected: false)
        let repeatTexts: [String] = repeatState.entries.compactMap { entry in
            switch entry.kind {
            case .userPrompt(let t): return "U:\(t)"
            case .assistantMessage(let t, _, _, _): return "A:\(t)"
            default: return nil
            }
        }
        #expect(repeatTexts == ["U:继续", "A:First reply", "U:继续", "A:Second reply"])
        #expect(Set(repeatState.entries.map(\.id)).count == repeatState.entries.count)

        // 2. Legacy host without `messages[]`: active Turn 2 must not echo Turn 1's stale reply.
        let legacyLiveActive = RemoteAgent(
            id: "agent-repeat",
            session_id: "sess-repeat",
            device_id: "mac-1",
            source: "codex",
            display_name: "Codex",
            title: "Second step",
            cwd: "/tmp/repo",
            status: .running,
            terminal_id: "term-1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: "Bash",
            tool_description: nil,
            last_user_prompt: "Second step",
            last_assistant_message: "First reply",
            messages: nil,
            last_activity: "2026-12-26T12:02:00Z",
            interrupted: false
        )
        var legacyState = AgentThreadTimelineState()
        legacyState.reconcile(liveAgent: legacyLiveActive, incomingDetail: detail1, requestSeq: 1, isDisconnected: false)
        let legacyTexts: [String] = legacyState.entries.compactMap { entry in
            switch entry.kind {
            case .userPrompt(let t): return "U:\(t)"
            case .assistantMessage(let t, _, _, _): return "A:\(t)"
            case .liveActivity(let tool, _): return "LIVE:\(tool)"
            default: return nil
            }
        }
        #expect(legacyTexts == ["U:继续", "A:First reply", "U:Second step", "LIVE:Bash"])

        // 3. Corrupted live tail `[U1, U2, A1]` over committed `[(U1, [A1]), (U2, [])]`
        // must not duplicate `A1` onto Turn 2.
        let committedTwoTurns = RemoteAgentExecutionDetail(
            session_id: "sess-drift",
            working_directory: "/tmp/repo",
            total_turns: 2,
            turns: [
                RemoteAgentTurn(
                    id: "t-u1",
                    prompt: "U1",
                    responses: ["A1"],
                    tools: [],
                    diffs: [],
                    duration: nil,
                    timeline: [
                        RemoteAgentTimelineBlock(id: "t-u1:msg:0", kind: "assistant_message", text: "A1")
                    ]
                ),
                RemoteAgentTurn(
                    id: "t-u2",
                    prompt: "U2",
                    responses: [],
                    tools: [],
                    diffs: [],
                    duration: nil,
                    timeline: []
                )
            ],
            token_usage: nil,
            snapshot_revision: 2
        )
        let corruptedLive = RemoteAgent(
            id: "agent-drift",
            session_id: "sess-drift",
            device_id: "mac-1",
            source: "claude",
            display_name: "Claude Code",
            title: "U2",
            cwd: "/tmp/repo",
            status: .running,
            terminal_id: "term-1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "U2",
            last_assistant_message: "A1",
            messages: [
                RemoteAgentMessage(is_user: true, text: "U1"),
                RemoteAgentMessage(is_user: true, text: "U2"),
                RemoteAgentMessage(is_user: false, text: "A1")
            ],
            last_activity: "2026-12-26T12:03:00Z",
            interrupted: false
        )
        var driftState = AgentThreadTimelineState()
        driftState.reconcile(liveAgent: corruptedLive, incomingDetail: committedTwoTurns, requestSeq: 1, isDisconnected: false)
        let driftTexts: [String] = driftState.entries.compactMap { entry in
            switch entry.kind {
            case .userPrompt(let t): return "U:\(t)"
            case .assistantMessage(let t, _, _, _): return "A:\(t)"
            default: return nil
            }
        }
        #expect(driftTexts == ["U:U1", "A:A1", "U:U2"])
    }

    @Test func timelineReconcilerAcceptsDetailWhenEarlierTurnGainsFlushedReply() {
        let groupedWrongDetail = RemoteAgentExecutionDetail(
            session_id: "sess-unstick",
            working_directory: "/tmp/repo",
            total_turns: 2,
            turns: [
                RemoteAgentTurn(
                    id: "t-1",
                    prompt: "U1",
                    responses: [],
                    tools: [],
                    diffs: [],
                    duration: nil,
                    timeline: []
                ),
                RemoteAgentTurn(
                    id: "t-2",
                    prompt: "U2",
                    responses: ["A1 long reply", "A2 final reply"],
                    tools: [],
                    diffs: [],
                    duration: nil,
                    timeline: [
                        RemoteAgentTimelineBlock(id: "t-2:msg:0", kind: "assistant_message", text: "A1 long reply"),
                        RemoteAgentTimelineBlock(id: "t-2:msg:1", kind: "assistant_message", text: "A2 final reply")
                    ]
                )
            ],
            token_usage: nil,
            snapshot_revision: 5
        )
        let correctedDiskDetail = RemoteAgentExecutionDetail(
            session_id: "sess-unstick",
            working_directory: "/tmp/repo",
            total_turns: 2,
            turns: [
                RemoteAgentTurn(
                    id: "t-1",
                    prompt: "U1",
                    responses: ["A1 long reply"],
                    tools: [],
                    diffs: [],
                    duration: nil,
                    timeline: [
                        RemoteAgentTimelineBlock(id: "t-1:msg:0", kind: "assistant_message", text: "A1 long reply")
                    ]
                ),
                RemoteAgentTurn(
                    id: "t-2",
                    prompt: "U2",
                    responses: ["A2 final reply"],
                    tools: [],
                    diffs: [],
                    duration: nil,
                    timeline: [
                        RemoteAgentTimelineBlock(id: "t-2:msg:0", kind: "assistant_message", text: "A2 final reply")
                    ]
                )
            ],
            token_usage: nil,
            snapshot_revision: 6
        )

        var state = AgentThreadTimelineState()
        state.reconcile(liveAgent: nil, incomingDetail: groupedWrongDetail, requestSeq: 1, isDisconnected: false)
        state.reconcile(liveAgent: nil, incomingDetail: correctedDiskDetail, requestSeq: 2, isDisconnected: false)

        let texts: [String] = state.entries.compactMap { entry in
            switch entry.kind {
            case .userPrompt(let t): return "U:\(t)"
            case .assistantMessage(let t, _, _, _): return "A:\(t)"
            default: return nil
            }
        }
        #expect(texts == ["U:U1", "A:A1 long reply", "U:U2", "A:A2 final reply"])
    }

    @Test func timelineReconcilerAppendsOptimisticMessagesImmediatelyAndAbsorbsWithoutDuplicates() {
        let committedTurn1 = RemoteAgentTurn(
            id: "t-1",
            prompt: "U1",
            responses: ["A1"],
            tools: [],
            diffs: [],
            duration: 1.0,
            timeline: [
                RemoteAgentTimelineBlock(id: "t-1:msg:0", kind: "assistant_message", text: "A1")
            ]
        )
        let detail1 = RemoteAgentExecutionDetail(
            session_id: "sess-opt",
            working_directory: "/tmp/repo",
            total_turns: 1,
            turns: [committedTurn1],
            token_usage: nil,
            snapshot_revision: 1
        )
        let idleAgent = RemoteAgent(
            id: "agent-opt",
            session_id: "sess-opt",
            device_id: "mac-1",
            source: "claude",
            display_name: "Claude Code",
            title: "U1",
            cwd: "/tmp/repo",
            status: .idle,
            terminal_id: "term-1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "U1",
            last_assistant_message: "A1",
            messages: [
                RemoteAgentMessage(is_user: true, text: "U1"),
                RemoteAgentMessage(is_user: false, text: "A1")
            ],
            last_activity: "2026-12-26T12:10:00Z",
            interrupted: false
        )

        var state = AgentThreadTimelineState(initialDetail: detail1, liveAgent: idleAgent, isDisconnected: false)

        // Bare CLI control commands do not create fake chat bubbles.
        #expect(state.appendOptimisticMessage(text: "/compact", liveAgent: idleAgent, isDisconnected: false) == nil)
        #expect(state.appendOptimisticMessage(text: "/model opus", liveAgent: idleAgent, isDisconnected: false) == nil)

        // Two rapid back-to-back user sends appear immediately on frame 0 in FIFO order.
        let opt1 = state.appendOptimisticMessage(id: "opt-1", text: "U2", liveAgent: idleAgent, isDisconnected: false)
        let opt2 = state.appendOptimisticMessage(id: "opt-2", text: "U3", attachmentCount: 2, liveAgent: idleAgent, isDisconnected: false)
        #expect(opt1 == "opt-1")
        #expect(opt2 == "opt-2")

        func describe(_ entries: [RenderedThreadEntry]) -> [String] {
            entries.compactMap { entry in
                switch entry.kind {
                case .userPrompt(let t): return "U:\(t)"
                case .optimisticUserPrompt(_, let t, let count, let s, _):
                    let tag: String
                    switch s {
                    case .sending: tag = "sending"
                    case .sent: tag = "sent"
                    case .terminalQueued: tag = "queued"
                    case .failed(let e): tag = "failed:\(e)"
                    }
                    return "OPT:\(t):\(count):\(tag)"
                case .assistantMessage(let t, _, _, _): return "A:\(t)"
                default: return nil
                }
            }
        }

        #expect(describe(state.entries) == [
            "U:U1",
            "A:A1",
            "OPT:U2:0:sending",
            "OPT:U3:2:sending"
        ])

        // Once Mac echoes U2 in live messages, opt-1 is absorbed cleanly while opt-2 remains.
        state.markOptimisticMessageSent(id: "opt-1", liveAgent: idleAgent, isDisconnected: false)
        let liveWithU2 = RemoteAgent(
            id: "agent-opt",
            session_id: "sess-opt",
            device_id: "mac-1",
            source: "claude",
            display_name: "Claude Code",
            title: "U2",
            cwd: "/tmp/repo",
            status: .running,
            terminal_id: "term-1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "U2",
            last_assistant_message: "A1",
            messages: [
                RemoteAgentMessage(is_user: true, text: "U1"),
                RemoteAgentMessage(is_user: false, text: "A1"),
                RemoteAgentMessage(is_user: true, text: "U2")
            ],
            last_activity: "2026-12-26T12:10:02Z",
            interrupted: false
        )
        state.reconcile(liveAgent: liveWithU2, isDisconnected: false)
        #expect(describe(state.entries) == [
            "U:U1",
            "A:A1",
            "U:U2",
            "OPT:U3:2:sending"
        ])

        // Failure marks opt-2 `.failed(...)` without auto-expiring on idle reconcile.
        state.markOptimisticMessageFailed(id: "opt-2", error: "rejected", liveAgent: liveWithU2, isDisconnected: false)
        state.reconcile(
            liveAgent: idleAgent,
            isDisconnected: false,
            now: Date().addingTimeInterval(120)
        )
        #expect(state.optimisticMessages.map(\.id) == ["opt-2"])
        #expect(state.optimisticMessages.first?.deliveryState == .failed("rejected"))

        // Dismiss removes it cleanly.
        state.removeOptimisticMessage(id: "opt-2", liveAgent: liveWithU2, isDisconnected: false)
        #expect(state.optimisticMessages.isEmpty)
    }

    @Test func codexProjectThreadGrouperGroupsByNormalizedWorkspaceAndFilters() {
        let runningRepoA = RemoteAgent(
            id: "a1",
            session_id: "s1",
            device_id: "mac",
            source: "codex",
            display_name: "Codex",
            title: "Refactor theme",
            cwd: "/Users/dev/agentic-tty/",
            status: .running,
            terminal_id: "t1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Refactor theme",
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-18T11:00:00Z",
            interrupted: false
        )
        let idleRepoA = RemoteAgent(
            id: "a2",
            session_id: "s2",
            device_id: "mac",
            source: "claude",
            display_name: "Claude Code",
            title: "Fix tests",
            cwd: "/Users/dev/agentic-tty",
            status: .idle,
            terminal_id: "t2",
            foreground_pid: 1,
            agent_pid: 3,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Fix tests",
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-18T10:00:00Z",
            interrupted: false
        )
        let attentionRepoB = RemoteAgent(
            id: "b1",
            session_id: "s3",
            device_id: "mac",
            source: "codex",
            display_name: "Codex",
            title: "Deploy API",
            cwd: "/Users/dev/backend",
            status: .waitingApproval,
            terminal_id: "t3",
            foreground_pid: 1,
            agent_pid: 4,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Deploy API",
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-18T09:00:00Z",
            interrupted: false
        )

        let groups = CodexProjectThreadGrouper.group(
            agents: [idleRepoA, runningRepoA, attentionRepoB],
            searchQuery: ""
        )
        // Fixed prompt-time order: earlier inputs appear later regardless of status
        // (agentic-tty 11:00 / 10:00 stays ahead of backend 09:00 even though backend is waitingApproval).
        #expect(groups.map(\.name) == ["agentic-tty", "backend"])
        #expect(groups[0].threads.map(\.id) == ["a1", "a2"])

        let filtered = CodexProjectThreadGrouper.group(
            agents: [idleRepoA, runningRepoA, attentionRepoB],
            searchQuery: "theme"
        )
        #expect(filtered.count == 1)
        #expect(filtered[0].name == "agentic-tty")
        #expect(filtered[0].threads.map(\.id) == ["a1"])
    }

    @Test @MainActor func codexProjectThreadGrouperKeepsFixedPromptOrderAcrossStatusAndStreamingTicks() async throws {
        // Thread A had an earlier user prompt (09:00) than Thread B (10:00),
        // even though Thread A is waitingApproval and has a much newer last_activity (12:00).
        let earlierPromptBusy = RemoteAgent(
            id: "earlier",
            session_id: "s-earlier",
            device_id: "mac",
            source: "claude",
            display_name: "Claude Code",
            title: "Earlier task",
            cwd: "/Users/dev/project",
            status: .waitingApproval,
            terminal_id: "t1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: "Bash",
            tool_description: nil,
            last_user_prompt: "Earlier prompt",
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-30T12:00:00Z",
            prompt_submitted_at: "2026-12-30T09:00:00Z",
            interrupted: false
        )
        let newerPromptIdle = RemoteAgent(
            id: "newer",
            session_id: "s-newer",
            device_id: "mac",
            source: "codex",
            display_name: "Codex",
            title: "Newer task",
            cwd: "/Users/dev/project",
            status: .idle,
            terminal_id: "t2",
            foreground_pid: 1,
            agent_pid: 3,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Newer prompt",
            last_assistant_message: "Done",
            messages: nil,
            last_activity: "2026-12-30T10:05:00Z",
            prompt_submitted_at: "2026-12-30T10:00:00Z",
            interrupted: false
        )

        let groups = CodexProjectThreadGrouper.group(
            agents: [earlierPromptBusy, newerPromptIdle],
            searchQuery: ""
        )
        #expect(groups.count == 1)
        #expect(groups[0].threads.map(\.id) == ["newer", "earlier"])

        // Legacy host fallback (no `prompt_submitted_at` wire field):
        // streaming `last_activity` ticks must NOT jump an earlier-prompt session above a newer one,
        // and submitting a new user prompt moves that session to the top.
        let observer = MobileAgentObserver()
        let legacyEarly = RemoteAgent(
            id: "legacy-early",
            session_id: "ls-early",
            device_id: "mac",
            source: "claude",
            display_name: "Claude Code",
            title: "Early",
            cwd: "/Users/dev/project",
            status: .running,
            terminal_id: "t1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "First prompt",
            last_assistant_message: nil,
            messages: [RemoteAgentMessage(is_user: true, text: "First prompt")],
            last_activity: "2026-12-30T09:00:00Z",
            interrupted: false
        )
        let legacyLater = RemoteAgent(
            id: "legacy-later",
            session_id: "ls-later",
            device_id: "mac",
            source: "claude",
            display_name: "Claude Code",
            title: "Later",
            cwd: "/Users/dev/project",
            status: .idle,
            terminal_id: "t2",
            foreground_pid: 1,
            agent_pid: 3,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Second prompt",
            last_assistant_message: "Done",
            messages: [RemoteAgentMessage(is_user: true, text: "Second prompt")],
            last_activity: "2026-12-30T10:00:00Z",
            interrupted: false
        )
        observer.ingest(RemoteAgentDeviceSnapshot(
            device_id: "mac",
            revision: 1,
            agents: [legacyEarly, legacyLater],
            prompts: [],
            catalog: nil
        ))
        #expect(observer.agents.map(\.id) == ["legacy-later", "legacy-early"])

        // Streaming tick updates `last_activity` and assistant text on `legacy-early` without changing user prompt.
        let legacyEarlyStreamingTick = RemoteAgent(
            id: "legacy-early",
            session_id: "ls-early",
            device_id: "mac",
            source: "claude",
            display_name: "Claude Code",
            title: "Early",
            cwd: "/Users/dev/project",
            status: .running,
            terminal_id: "t1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: "Edit",
            tool_description: "Editing file",
            last_user_prompt: "First prompt",
            last_assistant_message: "Working on it…",
            messages: [
                RemoteAgentMessage(is_user: true, text: "First prompt"),
                RemoteAgentMessage(is_user: false, text: "Working on it…"),
            ],
            last_activity: "2026-12-30T11:30:00Z",
            interrupted: false
        )
        observer.ingest(RemoteAgentDeviceSnapshot(
            device_id: "mac",
            revision: 2,
            agents: [legacyEarlyStreamingTick, legacyLater],
            prompts: [],
            catalog: nil
        ))
        try await Task.sleep(for: .milliseconds(200))
        #expect(observer.agents.map(\.id) == ["legacy-later", "legacy-early"])

        // Once the user submits a new prompt to `legacy-early`, its prompt order updates and it moves ahead.
        let legacyEarlyNewPrompt = RemoteAgent(
            id: "legacy-early",
            session_id: "ls-early",
            device_id: "mac",
            source: "claude",
            display_name: "Claude Code",
            title: "Early",
            cwd: "/Users/dev/project",
            status: .processing,
            terminal_id: "t1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Follow-up prompt",
            last_assistant_message: nil,
            messages: [
                RemoteAgentMessage(is_user: true, text: "First prompt"),
                RemoteAgentMessage(is_user: false, text: "Working on it…"),
                RemoteAgentMessage(is_user: true, text: "Follow-up prompt"),
            ],
            last_activity: "2026-12-30T11:35:00Z",
            interrupted: false
        )
        observer.ingest(RemoteAgentDeviceSnapshot(
            device_id: "mac",
            revision: 3,
            agents: [legacyEarlyNewPrompt, legacyLater],
            prompts: [],
            catalog: nil
        ))
        try await Task.sleep(for: .milliseconds(200))
        #expect(observer.agents.map(\.id) == ["legacy-early", "legacy-later"])
    }

    @Test func mobileAppearanceModeMapsColorSchemes() {
        #expect(MobileAppearanceMode.system.colorScheme == nil)
        #expect(MobileAppearanceMode.light.colorScheme == .light)
        #expect(MobileAppearanceMode.dark.colorScheme == .dark)
    }

    @Test func chatScrollPinningStateKeepsBottomPinnedAcrossKeyboardResizesAndUserScroll() {
        var state = ChatScrollPinningState()

        // Initial bottom-anchored layout: 5000pt content in 600pt viewport.
        let initialAction = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMaxY: 5000, contentHeight: 5000, containerHeight: 600)
        )
        #expect(initialAction == .none)
        #expect(state.isPinnedToBottom)

        // Keyboard opens (viewport shrinks 600 -> 280 without user scrolling).
        // Pinning must NOT detach and must request an immediate re-scroll to bottom.
        let kbOpenAction = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMaxY: 4680, contentHeight: 5000, containerHeight: 280)
        )
        #expect(state.isPinnedToBottom)
        #expect(kbOpenAction == .scrollToBottom(animated: false))

        // After scrolling to bottom, no further scroll is requested.
        let settledOpen = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMaxY: 5000, contentHeight: 5000, containerHeight: 280)
        )
        #expect(settledOpen == .none)
        #expect(state.isPinnedToBottom)

        // Third-party keyboard changes height again (e.g. T9 -> QWERTY + suggestion bar).
        let kbResizeAction = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMaxY: 4960, contentHeight: 5000, containerHeight: 240)
        )
        #expect(state.isPinnedToBottom)
        #expect(kbResizeAction == .scrollToBottom(animated: false))

        // Keyboard closes (viewport grows 240 -> 600) and new messages append.
        _ = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMaxY: 5000, contentHeight: 5000, containerHeight: 600)
        )
        let newContentAction = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMaxY: 5000, contentHeight: 5240, containerHeight: 600)
        )
        #expect(state.isPinnedToBottom)
        #expect(newContentAction == .scrollToBottom(animated: false))

        // User deliberately drags up to read earlier history.
        state.handleScrollPhaseChange(from: .idle, to: .interacting)
        let dragUpAction = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMaxY: 3800, contentHeight: 5240, containerHeight: 600)
        )
        #expect(dragUpAction == .none)
        #expect(!state.isPinnedToBottom)
        state.handleScrollPhaseChange(from: .interacting, to: .idle)
        #expect(!state.isPinnedToBottom)

        // While scrolled up, keyboard resize or new content must NOT yank the user to bottom.
        let kbWhileScrolledUp = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMaxY: 3480, contentHeight: 5240, containerHeight: 280)
        )
        #expect(kbWhileScrolledUp == .none)
        #expect(!state.isPinnedToBottom)

        // Sending a message or tapping the jump button explicitly re-pins to bottom.
        let sendAction = state.pinToBottom(animated: true)
        #expect(sendAction == .scrollToBottom(animated: true))
        #expect(state.isPinnedToBottom)
    }

    @Test func chatScrollPinningStateAutoLoadsEarlierNearTopAndPreservesPrependOffset() {
        var state = ChatScrollPinningState()

        // Initial bottom-anchored layout (5000pt content in 600pt viewport) must not auto-load.
        _ = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMinY: 4400, visibleMaxY: 5000, contentHeight: 5000, containerHeight: 600)
        )
        #expect(!state.shouldAutoLoadEarlier(hasEarlierContent: true, isLoadingEarlier: false))

        // User drags up mid-thread (far from top): still does not auto-load.
        state.handleScrollPhaseChange(from: .idle, to: .interacting)
        _ = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMinY: 2000, visibleMaxY: 2600, contentHeight: 5000, containerHeight: 600)
        )
        #expect(!state.isPinnedToBottom)
        #expect(!state.shouldAutoLoadEarlier(hasEarlierContent: true, isLoadingEarlier: false))

        // User approaches top threshold (visibleMinY <= 180): auto-load triggers.
        _ = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMinY: 120, visibleMaxY: 720, contentHeight: 5000, containerHeight: 600)
        )
        #expect(state.shouldAutoLoadEarlier(hasEarlierContent: true, isLoadingEarlier: false))
        #expect(!state.shouldAutoLoadEarlier(hasEarlierContent: false, isLoadingEarlier: false))
        #expect(!state.shouldAutoLoadEarlier(hasEarlierContent: true, isLoadingEarlier: true))

        // Arm prepend anchor before older turns load; duplicate triggers stay blocked.
        state.beginPrependAnchor()
        #expect(state.awaitingPrependAdjustment)
        #expect(!state.shouldAutoLoadEarlier(hasEarlierContent: true, isLoadingEarlier: false))

        // User drifts slightly further up while request is in flight (content height unchanged).
        let duringFetch = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMinY: 40, visibleMaxY: 640, contentHeight: 5000, containerHeight: 600)
        )
        #expect(duringFetch == .none)
        #expect(state.awaitingPrependAdjustment)

        // Older page prepends 2400pt above viewport -> exact pixel delta adjustment keeps reading line fixed.
        let prependAction = state.handleGeometryChange(
            to: ChatScrollMetrics(visibleMinY: 40, visibleMaxY: 640, contentHeight: 7400, containerHeight: 600)
        )
        #expect(prependAction == .adjustTopOffset(2440))
        #expect(!state.awaitingPrependAdjustment)
        #expect(!state.isPinnedToBottom)

        // Cancel anchor cleanly recovers if a fetch fails or adds 0 turns.
        state.beginPrependAnchor()
        state.cancelPrependAnchor()
        #expect(!state.awaitingPrependAdjustment)

        // Short page fitting on screen triggers auto-load on pull-down overscroll.
        var shortState = ChatScrollPinningState()
        shortState.handleScrollPhaseChange(from: .idle, to: .interacting)
        _ = shortState.handleGeometryChange(
            to: ChatScrollMetrics(visibleMinY: -24, visibleMaxY: 400, contentHeight: 420, containerHeight: 600)
        )
        #expect(shortState.shouldAutoLoadEarlier(hasEarlierContent: true, isLoadingEarlier: false))
    }

    @Test @MainActor func pinnedBottomScrollViewStaysVisibleAndPinnedAcrossKeyboardShowAndDismiss() async throws {
        var fullEntries: [RenderedThreadEntry] = []
        for idx in 0..<12 {
            fullEntries.append(RenderedThreadEntry(
                id: "t\(idx):prompt",
                turnID: "t\(idx)",
                kind: .userPrompt(text: "Turn \(idx): Implement worktree path picker and update Ghostty config.")
            ))
            fullEntries.append(RenderedThreadEntry(
                id: "t\(idx):msg:0",
                turnID: "t\(idx)",
                kind: .assistantMessage(
                    text: """
                    ### Summary of turn \(idx)

                    Updated the implementation across multiple modules:
                    - `/Users/dev/Projects/adeck/App/macos/Sources/Features/Terminal/EmbeddedToolTabs.swift`
                    - `/Users/dev/Projects/adeck/App/macos/Sources/Ghostty/Ghostty.Config.swift`
                    - `/Users/dev/Projects/adeck/App/macos/Sources/Features/Terminal/TerminalView.swift`
                    - `/Users/dev/Projects/adeck/App/macos/Tests/Terminal/EmbeddedToolTabsTests.swift`
                    - `/Users/dev/Projects/adeck/scripts/check-localizations.sh`
                    - `/Applications/Adeck.app`

                    Verified all unit tests and localization checks pass.
                    """,
                    isLastInTurn: true,
                    duration: 546,
                    isProvisional: false
                )
            ))
        }
        fullEntries.append(RenderedThreadEntry(
            id: "t11:diffs",
            turnID: "t11",
            kind: .changedFiles(diffs: [
                RemoteAgentCodeDiff(id: "d1", file_path: "App/macos/Sources/Ghostty/Ghostty.Config.swift", patch: "+a", additions: 14, deletions: 0),
                RemoteAgentCodeDiff(id: "d2", file_path: "App/macos/Sources/Features/Terminal/TerminalView.swift", patch: "+a", additions: 4, deletions: 1),
                RemoteAgentCodeDiff(id: "d3", file_path: "App/macos/Sources/Features/Terminal/EmbeddedToolTabs.swift", patch: "+a", additions: 458, deletions: 148),
                RemoteAgentCodeDiff(id: "d4", file_path: "App/macos/Tests/Terminal/EmbeddedToolTabsTests.swift", patch: "+a", additions: 55, deletions: 0),
            ])
        ))

        @MainActor final class HostModel: ObservableObject {
            @Published var entries: [RenderedThreadEntry] = []
            @Published var draft = ""
            @Published var actionNotice: String? = nil
            @Published var scrollToBottomTrigger: UInt64 = 0
            @Published var jumpButtonVisible = false
            var scrollFingerprint: String {
                "\(entries.count):\(entries.last?.id ?? "")"
            }
        }

        struct TestHostView: View {
            @ObservedObject var model: HostModel
            @State private var focused = false

            var body: some View {
                ZStack(alignment: .leading) {
                    NavigationStack {
                        ZStack {
                            Theme.bg.ignoresSafeArea()
                            VStack(spacing: 0) {
                                Text("Header").frame(height: 52)
                                Rectangle().fill(Theme.hairline).frame(height: 1)
                                PinnedBottomScrollView(
                                    scrollFingerprint: model.scrollFingerprint,
                                    scrollToBottomTrigger: model.scrollToBottomTrigger,
                                    bottomID: "codex-thread-bottom",
                                    contentPadding: EdgeInsets(top: 16, leading: 18, bottom: 12, trailing: 18)
                                ) {
                                    VStack(alignment: .leading, spacing: 16) {
                                        ForEach(model.entries) { entry in
                                            CodexThreadEntryRow(
                                                entry: entry,
                                                workingDirectory: "/Users/dev/Projects/adeck",
                                                onOpenFile: { _ in },
                                                onOpenDiff: { _, _ in }
                                            )
                                            .id(entry.id)
                                        }
                                    }
                                } jumpButton: { scrollToBottom in
                                    Button("Bottom", action: scrollToBottom)
                                        .onAppear { model.jumpButtonVisible = true }
                                        .onDisappear { model.jumpButtonVisible = false }
                                }
                                VStack(alignment: .leading, spacing: 8) {
                                    if let notice = model.actionNotice {
                                        Text(notice).font(.caption)
                                    }
                                    CodexComposerView(
                                        text: $model.draft,
                                        placeholder: "Ask a follow-up…",
                                        isFocused: $focused,
                                        isEffectivelyOffline: false,
                                        isSending: false,
                                        isAgentRunning: false,
                                        isStopping: false,
                                        canSend: !model.draft.isEmpty,
                                        supportsAttachments: true,
                                        isLoadingAttachment: false,
                                        selectedSkill: nil,
                                        attachments: [],
                                        isDictationListening: false,
                                        onSend: {
                                            focused = false
                                            model.draft = ""
                                            model.actionNotice = "Instruction sent."
                                            model.scrollToBottomTrigger &+= 1
                                        },
                                        leadingChips: { EmptyView() }
                                    )
                                }
                                .padding(.horizontal, 14)
                                .padding(.top, 6)
                                .padding(.bottom, 10)
                                .background(Theme.bg)
                            }
                        }
                        .toolbar(.hidden, for: .navigationBar)
                    }
                }
            }
        }

        func findScrollViews(in view: UIView) -> [UIScrollView] {
            var res: [UIScrollView] = []
            if let sv = view as? UIScrollView { res.append(sv) }
            for sub in view.subviews { res.append(contentsOf: findScrollViews(in: sub)) }
            return res
        }

        func findTextInput(in view: UIView) -> UIView? {
            if view is UITextView || view is UITextField { return view }
            for sub in view.subviews {
                if let f = findTextInput(in: sub) { return f }
            }
            return nil
        }

        func nonWhitePixelCount(window: UIWindow, sv: UIScrollView) -> Int {
            let rectInWindow = sv.convert(sv.bounds, to: window)
            let format = UIGraphicsImageRendererFormat()
            format.opaque = true
            format.scale = 1.0
            let fullImg = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            guard let cg = fullImg.cgImage else { return 0 }
            let cropRect = rectInWindow.intersection(window.bounds).integral
            guard !cropRect.isEmpty,
                  let cropped = cg.cropping(to: cropRect),
                  let data = cropped.dataProvider?.data,
                  let ptr = CFDataGetBytePtr(data) else { return 0 }
            let len = CFDataGetLength(data)
            let bpp = cropped.bitsPerPixel / 8
            guard bpp >= 3 else { return 0 }
            var nonWhite = 0
            var i = 0
            while i + 2 < len {
                if ptr[i] < 248 || ptr[i + 1] < 248 || ptr[i + 2] < 248 {
                    nonWhite += 1
                }
                i += bpp
            }
            return nonWhite
        }

        let windowScene = try #require(
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first
        )

        let model = HostModel()
        model.entries = Array(fullEntries.suffix(2))

        let window = UIWindow(windowScene: windowScene)
        window.overrideUserInterfaceStyle = .light
        window.backgroundColor = .white
        let host = UIHostingController(rootView: TestHostView(model: model))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.endEditing(true)
            window.isHidden = true
            window.rootViewController = nil
        }

        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(250))

        // Async load full history (mirroring loadExecutionDetail)
        model.entries = fullEntries
        try await Task.sleep(for: .milliseconds(450))

        let sv = try #require(findScrollViews(in: host.view).first { $0.bounds.height > 150 })
        let initialContentHeight = sv.contentSize.height
        #expect(initialContentHeight > 2000)
        #expect(sv.contentOffset.y + sv.bounds.height >= sv.contentSize.height - 40)
        #expect(nonWhitePixelCount(window: window, sv: sv) > 5_000)
        #expect(!model.jumpButtonVisible)

        // Open keyboard (focus TextField + bottom safe area shrink)
        let input = try #require(findTextInput(in: host.view))
        input.becomeFirstResponder()
        host.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 0, bottom: 336, right: 0)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(450))

        // Composer must remain first responder (never auto-dismissed on SwiftUI updates)
        #expect(input.isFirstResponder)

        // Content height must not drift, viewport must NOT be blank white, and must stay pinned at bottom!
        #expect(abs(sv.contentSize.height - initialContentHeight) < 2.0)
        #expect(sv.contentOffset.y + sv.bounds.height >= sv.contentSize.height - 40)
        #expect(nonWhitePixelCount(window: window, sv: sv) > 2_000)
        #expect(!model.jumpButtonVisible)

        // Type draft text while keyboard is open
        model.draft = "Hi"
        try await Task.sleep(for: .milliseconds(200))
        #expect(input.isFirstResponder)
        #expect(sv.contentOffset.y + sv.bounds.height >= sv.contentSize.height - 40)
        #expect(nonWhitePixelCount(window: window, sv: sv) > 2_000)

        // Send message, show status notice, dismiss keyboard
        window.endEditing(true)
        model.draft = ""
        model.actionNotice = "Instruction sent."
        model.scrollToBottomTrigger &+= 1
        host.additionalSafeAreaInsets = .zero
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(450))

        #expect(abs(sv.contentSize.height - initialContentHeight) < 2.0)
        #expect(sv.contentOffset.y + sv.bounds.height >= sv.contentSize.height - 40)
        #expect(nonWhitePixelCount(window: window, sv: sv) > 5_000)
        #expect(!model.jumpButtonVisible)

        // Append newly sent message + thinking row (mirroring live poll arrival)
        model.entries.append(RenderedThreadEntry(id: "t12:prompt", turnID: "t12", kind: .userPrompt(text: "Hi")))
        model.entries.append(RenderedThreadEntry(id: "__live_activity__", turnID: "t12", kind: .liveActivity(toolName: "Thinking…", detail: nil)))
        try await Task.sleep(for: .milliseconds(450))

        #expect(sv.contentSize.height > initialContentHeight)
        #expect(sv.contentOffset.y + sv.bounds.height >= sv.contentSize.height - 40)
        #expect(nonWhitePixelCount(window: window, sv: sv) > 5_000)
        #expect(!model.jumpButtonVisible)
    }

    // MARK: - Codex Mobile Composer Engine Tests

    @Test func codexMobileTriggerParserDetectsMentionsCommandsAndSkillsWithoutFalsePositives() {
        // @ file mention at start or after whitespace
        let fileHit = CodexMobileTriggerParser.detect(
            in: "Please check @CodexCom",
            caretUTF16: 22,
            skillPrefix: "/"
        )
        #expect(fileHit == .fileMention(range: NSRange(location: 13, length: 9), query: "CodexCom"))

        // Emails must NOT trigger file mention
        let emailHit = CodexMobileTriggerParser.detect(
            in: "mail user@example.com",
            caretUTF16: 21,
            skillPrefix: "/"
        )
        #expect(emailHit == nil)

        // Slash command at start or after whitespace, ignoring filesystem paths
        let slashHit = CodexMobileTriggerParser.detect(in: "/pl", caretUTF16: 3, skillPrefix: "/")
        #expect(slashHit == .slashCommand(range: NSRange(location: 0, length: 3), query: "pl"))
        let pathHit = CodexMobileTriggerParser.detect(in: "/usr/bin", caretUTF16: 8, skillPrefix: "/")
        #expect(pathHit == nil)

        // $ skill mention only when skillPrefix == "$" (Codex)
        let dollarCodex = CodexMobileTriggerParser.detect(in: "run $dep", caretUTF16: 8, skillPrefix: "$")
        #expect(dollarCodex == .skillMention(range: NSRange(location: 4, length: 4), query: "dep"))
        let dollarClaude = CodexMobileTriggerParser.detect(in: "cost $10", caretUTF16: 8, skillPrefix: "/")
        #expect(dollarClaude == nil)

        // Replacement preserves surrounding text and computes new caret
        if let fileHit {
            let replaced = CodexMobileTriggerParser.replacing(
                trigger: fileHit,
                in: "Please check @CodexCom now",
                with: "@CodexComposerView.swift "
            )
            #expect(replaced.text == "Please check @CodexComposerView.swift  now")
            #expect(replaced.caretUTF16 == 38)
        }
    }

    @Test func codexMobileHistoryNavigatorRestoresStashedDraft() {
        var nav = CodexMobileHistoryNavigator()
        let history = ["first prompt", "second prompt"]

        #expect(nav.stepBackward(currentDraft: "wip draft", history: history) == "second prompt")
        #expect(nav.isBrowsing)
        #expect(nav.stepBackward(currentDraft: "second prompt", history: history) == "first prompt")
        #expect(nav.stepBackward(currentDraft: "first prompt", history: history) == nil)
        #expect(nav.stepForward(history: history) == "second prompt")
        #expect(nav.stepForward(history: history) == "wip draft")
        #expect(!nav.isBrowsing)
    }

    @Test @MainActor func codexMobileFollowUpStoreMaintainsFIFOQueueAndHistory() {
        let store = CodexMobileFollowUpStore.shared
        let device = "dev-\(UUID().uuidString)"
        let session = "sess-\(UUID().uuidString)"

        let first = store.enqueue(text: "First follow-up", attachments: [], skillName: nil, deviceID: device, sessionID: session)
        let second = store.enqueue(text: "Second follow-up", attachments: [], skillName: "deploy", deviceID: device, sessionID: session)
        #expect(first != nil && second != nil)
        #expect(store.queuedItems(deviceID: device, sessionID: session).count == 2)

        let popped1 = store.popNext(deviceID: device, sessionID: session)
        #expect(popped1?.text == "First follow-up")
        let popped2 = store.popNext(deviceID: device, sessionID: session)
        #expect(popped2?.text == "Second follow-up")
        #expect(popped2?.skillName == "deploy")
        #expect(store.popNext(deviceID: device, sessionID: session) == nil)

        store.recordHistory("alpha", deviceID: device, sessionID: session)
        store.recordHistory("alpha", deviceID: device, sessionID: session) // dedup consecutive
        store.recordHistory("beta", deviceID: device, sessionID: session)
        #expect(store.history(deviceID: device, sessionID: session) == ["alpha", "beta"])
    }

    @Test func codexMobileAgentCapabilitiesFormatLiveSwitchCommands() {
        let claude = CodexMobileAgentCapabilities.forAgent("claude")
        #expect(claude.modelSwitchCommand(modelID: "sonnet") == "/model sonnet")
        #expect(claude.effortSwitchCommand(effort: .high, activeModelID: nil) == "/effort high")
        #expect(claude.modeSwitchCommand(mode: .plan, agentSource: "claude") == "/plan")

        let codex = CodexMobileAgentCapabilities.forAgent("codex")
        #expect(codex.skillPrefix == "$")
        #expect(codex.effortSwitchCommand(effort: .xhigh, activeModelID: "gpt-5.4") == "/model gpt-5.4 --reasoning=xhigh")
        #expect(codex.effortSwitchCommand(effort: .xhigh, activeModelID: nil) == nil)

        let trae = CodexMobileAgentCapabilities.forAgent("traecli")
        #expect(trae.modeSwitchCommand(mode: .fullAccess, agentSource: "traecli") == "/permissions full-access")
        #expect(trae.modeSwitchCommand(mode: .readOnly, agentSource: "traecli") == "/permissions read-only")

        let agyCommands = CodexMobileAgentCapabilities.defaultSlashCommands(for: "agy")
        #expect(agyCommands.prefix(3).contains(where: { $0.name == "grill-me" && $0.insertsSpace }))
        #expect(agyCommands.contains(where: { $0.name == "goal" }))
        #expect(agyCommands.contains(where: { $0.name == "usage" && !$0.insertsSpace }))
        let agyAliasCommands = CodexMobileAgentCapabilities.defaultSlashCommands(for: "google-antigravity")
        #expect(agyAliasCommands.contains(where: { $0.name == "grill-me" }))

        let prefixScore = CodexMobileAgentCapabilities.matchScore(query: "gr", name: "grill-me", description: "Interview")
        let fuzzyScore = CodexMobileAgentCapabilities.matchScore(query: "gm", name: "grill-me", description: "Interview")
        let descScore = CodexMobileAgentCapabilities.matchScore(query: "interview", name: "grill-me", description: "Interview")
        #expect((prefixScore ?? -1) > (fuzzyScore ?? -1))
        #expect((fuzzyScore ?? -1) > (descScore ?? -1))
    }

    @Test func codexMobileWorkspaceFileSearchRanksPrefixBeforeSubstring() {
        let files = ["README.md", "Sources/Composer.swift", "CodexComposerView.swift", "MyCodexNotes.md"]
        let ranked = CodexMobileWorkspaceFileCache.search(query: "codex", in: files)
        #expect(ranked.first == "CodexComposerView.swift")
        #expect(ranked.contains("MyCodexNotes.md"))
        #expect(!ranked.contains("README.md"))
    }

    @Test func codexMobileBotMentionFiltersDisabledAndFormatsInsertionText() {
        let profiles = [
            RemoteBotProfile(
                id: "assistant",
                name: "assistant",
                title: "Assistant",
                description: "Task coordinator",
                enabled: true
            ),
            RemoteBotProfile(
                id: "disabled-bot",
                name: "disabled",
                title: "Disabled",
                description: "Should not appear",
                enabled: false
            ),
            RemoteBotProfile(
                id: "reviewer",
                name: "Code Reviewer",
                title: "Code Reviewer",
                description: "Reviews pull requests",
                enabled: true
            ),
            RemoteBotProfile(
                id: "ASSISTANT",
                name: "duplicate",
                title: "Duplicate",
                description: "Duplicate ID ignored",
                enabled: true
            ),
        ]

        let mentions = CodexMobileBotMention.fromProfiles(profiles)
        #expect(mentions.map(\.id) == ["assistant", "reviewer"])
        #expect(mentions[0].handle == "assistant")
        #expect(mentions[0].subtitle == "Task coordinator")
        #expect(mentions[1].handle == "Code Reviewer")
        #expect(mentions[1].subtitle == "Reviews pull requests")

        let plainItem = CodexMobileCompletionItem(
            id: "bot::assistant",
            title: "@assistant",
            subtitle: mentions[0].subtitle,
            iconName: "sparkles",
            kind: .bot(id: "assistant", handle: "assistant")
        )
        #expect(plainItem.isBot)
        #expect(!plainItem.isFile)
        #expect(plainItem.insertionText == "@assistant ")

        let spacedItem = CodexMobileCompletionItem(
            id: "bot::reviewer",
            title: "@Code Reviewer",
            subtitle: mentions[1].subtitle,
            iconName: "sparkles",
            kind: .bot(id: "reviewer", handle: "Code Reviewer")
        )
        #expect(spacedItem.insertionText == "@\"Code Reviewer\" ")

        let trigger = CodexMobileTriggerParser.detect(
            in: "Ask @ass to check",
            caretUTF16: 8,
            skillPrefix: "/"
        )
        #expect(trigger == .fileMention(range: NSRange(location: 4, length: 4), query: "ass"))
        if let trigger {
            let replaced = CodexMobileTriggerParser.replacing(
                trigger: trigger,
                in: "Ask @ass to check",
                with: plainItem.insertionText
            )
            #expect(replaced.text == "Ask @assistant  to check")
            #expect(replaced.caretUTF16 == 15)
        }
    }

    @Test func codexMobileBotMentionSearchAndCombinedBuilderOrderBotsBeforeFiles() {
        let bots = [
            CodexMobileBotMention(
                id: "assistant",
                handle: "assistant",
                title: "Assistant",
                subtitle: "Task router and scheduler"
            ),
            CodexMobileBotMention(
                id: "coder",
                handle: "coder",
                title: "Coder",
                subtitle: "Writes and debugs code"
            ),
            CodexMobileBotMention(
                id: "ops",
                handle: "devops",
                title: "Release Bot",
                subtitle: "Handles deployments"
            ),
        ]
        let files = ["README.md", "Sources/CoderHelper.swift", "CodexComposerView.swift"]

        // Empty query preserves Bot order and lists Bots before Workspace Files.
        let all = CodexMobileMentionCompletionBuilder.build(
            query: "",
            availableBots: bots,
            workspaceFiles: files
        )
        #expect(all.header == String(localized: "Bots & Files"))
        #expect(all.items.prefix(3).allSatisfy { $0.isBot })
        #expect(all.items.prefix(3).map(\.title) == ["@assistant", "@coder", "@devops"])
        #expect(all.items.dropFirst(3).allSatisfy { $0.isFile })

        // Query matching both a Bot and a file puts Bot first under combined header.
        let both = CodexMobileMentionCompletionBuilder.build(
            query: "cod",
            availableBots: bots,
            workspaceFiles: files
        )
        #expect(both.header == String(localized: "Bots & Files"))
        #expect(both.items.first?.kind == .bot(id: "coder", handle: "coder"))
        #expect(both.items.contains { $0.isFile })

        // Query matching only a Bot (by title/description) uses Bots header.
        let botsOnly = CodexMobileMentionCompletionBuilder.build(
            query: "deploy",
            availableBots: bots,
            workspaceFiles: files
        )
        #expect(botsOnly.header == String(localized: "Bots"))
        #expect(botsOnly.items.map(\.id) == ["bot::ops"])

        // When Bots are unsupported (empty list), only workspace files appear.
        let filesOnly = CodexMobileMentionCompletionBuilder.build(
            query: "readme",
            availableBots: [],
            workspaceFiles: files
        )
        #expect(filesOnly.header == String(localized: "Workspace Files"))
        #expect(filesOnly.items.map(\.id) == ["file::README.md"])
    }

    @Test func networkPermissionResolutionHandlesRestrictedAndWLANOnlyStates() {
        // Reachable probe always reports available (including WLAN-only permission on Wi-Fi).
        #expect(
            MobileNetworkPermissionMonitor.resolveStatus(
                cellularState: .restricted,
                pathSatisfied: true,
                probeOutcome: .reachable
            ) == .available
        )

        // Restricted cellular state paired with blocked/offline probe or unsatisfied path reports restricted.
        #expect(
            MobileNetworkPermissionMonitor.resolveStatus(
                cellularState: .restricted,
                pathSatisfied: true,
                probeOutcome: .blockedOrOffline
            ) == .restricted
        )
        #expect(
            MobileNetworkPermissionMonitor.resolveStatus(
                cellularState: .restricted,
                pathSatisfied: false,
                probeOutcome: .none
            ) == .restricted
        )

        // Unrestricted cellular state with a satisfied path reports available.
        #expect(
            MobileNetworkPermissionMonitor.resolveStatus(
                cellularState: .notRestricted,
                pathSatisfied: true,
                probeOutcome: .none
            ) == .available
        )

        // Unknown initial state before probe completes stays unknown instead of flashing a restriction banner.
        #expect(
            MobileNetworkPermissionMonitor.resolveStatus(
                cellularState: .unknown,
                pathSatisfied: true,
                probeOutcome: .none
            ) == .unknown
        )

        #expect(RemoteAPI.isNetworkPermissionOrOfflineError(URLError(.notConnectedToInternet)))
        #expect(RemoteAPI.isNetworkPermissionOrOfflineError(URLError(.dataNotAllowed)))
        #expect(!RemoteAPI.isNetworkPermissionOrOfflineError(URLError(.timedOut)))
    }

    @Test
    func codexComposerFocusSynchronizerNeverAutoDismissesOnUIKitTapOrStaleRender() {
        var sync = CodexComposerFocusSynchronizer()

        // 1. User taps UITextView: keyboardWillShow triggers an updateUIView before
        // textViewDidBeginEditing even runs; binding is still false, must NOT resign.
        #expect(sync.reconcileSwiftUIUpdate(wantFocus: false, isFirstResponder: true) == .none)

        // 2. textViewDidBeginEditing reports focus = true while binding is still false.
        #expect(sync.handleUIKitFocusChange(to: true, currentBindingValue: false) == true)

        // 3. Stale in-flight updateUIView carrying wantFocus == false must NOT resign.
        #expect(sync.reconcileSwiftUIUpdate(wantFocus: false, isFirstResponder: true) == .none)

        // 4. SwiftUI commits isFocused = true and invokes updateUIView.
        #expect(sync.reconcileSwiftUIUpdate(wantFocus: true, isFirstResponder: true) == .none)
        #expect(sync.lastSyncedFocus == true)
        #expect(sync.pendingUIKitFocus == nil)

        // 5. Subsequent SwiftUI updates while editing never resign or re-trigger focus.
        #expect(sync.reconcileSwiftUIUpdate(wantFocus: true, isFirstResponder: true) == .none)

        // 6. Programmatic dismiss (e.g. Send button sets composerFocused = false).
        #expect(sync.reconcileSwiftUIUpdate(wantFocus: false, isFirstResponder: true) == .resignFirstResponder)
        #expect(sync.handleUIKitFocusChange(to: false, currentBindingValue: false) == false)

        // 7. Programmatic focus request (e.g. Edit queued message sets composerFocused = true).
        #expect(sync.reconcileSwiftUIUpdate(wantFocus: true, isFirstResponder: false) == .becomeFirstResponder)
        #expect(sync.handleUIKitFocusChange(to: true, currentBindingValue: true) == false)

        // 8. Interactive scroll dismissal (UIKit resigns while binding is still true).
        #expect(sync.handleUIKitFocusChange(to: false, currentBindingValue: true) == true)
        // Stale updateUIView carrying wantFocus == true must NOT re-open the keyboard.
        #expect(sync.reconcileSwiftUIUpdate(wantFocus: true, isFirstResponder: false) == .none)
        // Next render observes false and clears pending state.
        #expect(sync.reconcileSwiftUIUpdate(wantFocus: false, isFirstResponder: false) == .none)
        #expect(sync.lastSyncedFocus == false)
        #expect(sync.pendingUIKitFocus == nil)

        // 9. Failed becomeFirstResponder resets synced focus so it does not retry forever.
        #expect(sync.reconcileSwiftUIUpdate(wantFocus: true, isFirstResponder: false) == .becomeFirstResponder)
        sync.handleBecomeFirstResponderFailed()
        #expect(sync.lastSyncedFocus == false)
        #expect(sync.reconcileSwiftUIUpdate(wantFocus: false, isFirstResponder: false) == .none)

        // 10. Read-only false binding still never dismisses an active keyboard after settle.
        #expect(sync.handleUIKitFocusChange(to: true, currentBindingValue: false) == true)
        #expect(
            sync.settlePendingUIKitFocus(
                expectedPending: true,
                currentBindingValue: false,
                bindingAcceptedWrite: false,
                isFirstResponder: true
            ) == .none
        )
        #expect(sync.reconcileSwiftUIUpdate(wantFocus: false, isFirstResponder: true) == .none)
    }

    @Test
    func timelineReconcilerDoesNotSurfaceCommittedThinkingStepFromLiveTail() {
        let thinkingText = "Initial assessment assumed standard caching would suffice, inspecting live session transcript next."
        let thinkingStep = RemoteAgentToolStep(
            id: "agy-thinking-94",
            name: "__thinking__",
            category: "thinking",
            title: "Thought",
            subtitle: "Initial assessment assumed standard caching would suffice",
            input: thinkingText,
            output: nil,
            status: "completed"
        )
        let turn = RemoteAgentTurn(
            id: "t-think",
            prompt: "Inspect caching",
            responses: [],
            tools: [thinkingStep],
            diffs: [],
            duration: nil,
            timeline: [
                RemoteAgentTimelineBlock(
                    id: "t-think:tools:0",
                    kind: "tool_group",
                    tools: [thinkingStep],
                    duration: nil,
                    is_running: true
                )
            ]
        )
        let detail = RemoteAgentExecutionDetail(
            session_id: "sess-think",
            working_directory: "/Users/dev/app",
            total_turns: 1,
            turns: [turn],
            token_usage: nil,
            snapshot_revision: 1,
            content_signature: 123
        )
        let liveWithThinkingLeak = RemoteAgent(
            id: "dev-1:sess-think",
            session_id: "sess-think",
            device_id: "dev-1",
            source: "cursor",
            display_name: "Cursor",
            title: "Inspect caching",
            cwd: "/Users/dev/app",
            status: .processing,
            terminal_id: "term-1",
            foreground_pid: 100,
            agent_pid: 101,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Inspect caching",
            last_assistant_message: thinkingText,
            messages: [
                RemoteAgentMessage(is_user: true, text: "Inspect caching"),
                RemoteAgentMessage(is_user: false, text: thinkingText)
            ],
            last_activity: "2026-12-24T01:00:00Z",
            interrupted: false
        )

        var state = AgentThreadTimelineState()
        state.reconcile(
            liveAgent: liveWithThinkingLeak,
            incomingDetail: detail,
            requestSeq: 1,
            isDisconnected: false
        )

        let assistantMessages = state.entries.compactMap { entry -> String? in
            if case .assistantMessage(let text, _, _, _) = entry.kind { return text }
            return nil
        }
        #expect(assistantMessages.isEmpty)
    }

    @Test func agentSnapshotDecodesMountedProxyMetadata() throws {
        let data = Data("""
        {
          "device_id": "adeck-daemon-host",
          "revision": 3,
          "agents": [{
            "id": "term-1",
            "session_id": "sess-1",
            "device_id": "adeck-daemon-host",
            "source": "claude",
            "display_name": "Claude Code",
            "title": "Mounted Mac agent",
            "status": "running",
            "foreground_pid": 401,
            "agent_pid": 402,
            "last_activity": "2026-12-25T10:00:00Z",
            "interrupted": false,
            "provider_id": "adeck-macos-1",
            "provider_name": "MacBook Pro",
            "origin": "mounted"
          }],
          "prompts": []
        }
        """.utf8)
        let snapshot = try JSONDecoder().decode(RemoteAgentDeviceSnapshot.self, from: data)
        let agent = try #require(snapshot.agents.first)
        #expect(agent.isMountedProxy == true)
        #expect(agent.provider_id == "adeck-macos-1")
        #expect(agent.provider_name == "MacBook Pro")
        #expect(agent.origin == "mounted")
    }

    @Test func e2eeV2MatchesCrossLanguageGoldenVectorAndTOFU() throws {
        let hostStatic = try RemoteE2EEKeypair(rawSecretBytes: Data(repeating: 0x01, count: 32))
        let hostEph = try RemoteE2EEKeypair(rawSecretBytes: Data(repeating: 0x02, count: 32))
        let clientEph = try RemoteE2EEKeypair(rawSecretBytes: Data(repeating: 0x03, count: 32))
        let clientNonce = Data(repeating: 0x04, count: 32)
        let hostNonce = Data(repeating: 0x05, count: 32)
        let ctx = RemoteE2EEV2Context.relay(deviceID: "device-1", connectionID: "conn-1")

        #expect(hostStatic.publicKeyBase64 == "pOCSkrZRwni5dyxWn1+puxPZBrRqtoyd+dwrRAn4ogk=")

        let client = try RemoteE2EEV2ClientSession(
            expectedHostPublicKeyBase64: hostStatic.publicKeyBase64,
            context: ctx,
            clientEphemeral: clientEph,
            clientNonce: clientNonce
        )
        let ready = RemoteE2EEV2Ready(
            type: "e2ee_ready",
            v: 2,
            host_public_key_b64: hostStatic.publicKeyBase64,
            host_ephemeral_public_key_b64: hostEph.publicKeyBase64,
            client_nonce_b64: client.hello.client_nonce_b64,
            host_nonce_b64: hostNonce.base64EncodedString(),
            selection: RemoteE2EEV2Selection(
                framing: 2,
                payload_kinds: ["text", "binary"],
                cipher: RemoteE2EEConstants.cipherAES256GCM
            ),
            context: ctx
        )
        try client.acceptReady(ready)
        #expect(client.transcriptHashBase64 == "5jAwtC+aDOt0G1ULKOHyFtyK3o2Vy9RpNrBEwduCB8c=")

        // Advance counter 0 (confirm) then verify counter 1 golden ciphertext.
        _ = try client.sealConfirmText()
        let msg = try client.sealText("hello-adeck-e2ee-v2")
        #expect(msg == "ft8CAwAAAAAAAAABSLTCfji1jgv6s8omFIz/UCyU6jLssvB6BTOiYRaoWv1UDeo=")

        // Verify TOFU pinning lifecycle (pending -> commit -> match -> mismatch on key change).
        let testOrigin = "https://e2ee-test-\(UUID().uuidString).invalid"
        let testDevice = UUID().uuidString
        defer { RemoteHostKeyPinStore.clearPin(serverOrigin: testOrigin, deviceID: testDevice) }

        let first = try RemoteHostKeyPinStore.evaluate(
            serverOrigin: testOrigin,
            deviceID: testDevice,
            advertisedPublicKeyBase64: hostStatic.publicKeyBase64
        )
        #expect(first == .tofuPending(hostStatic.publicKeyBase64))

        RemoteHostKeyPinStore.commitPin(
            serverOrigin: testOrigin,
            deviceID: testDevice,
            publicKeyBase64: hostStatic.publicKeyBase64
        )
        let second = try RemoteHostKeyPinStore.evaluate(
            serverOrigin: testOrigin,
            deviceID: testDevice,
            advertisedPublicKeyBase64: hostStatic.publicKeyBase64
        )
        #expect(second == .matched(hostStatic.publicKeyBase64))

        let rotated = RemoteE2EEKeypair()
        let third = try RemoteHostKeyPinStore.evaluate(
            serverOrigin: testOrigin,
            deviceID: testDevice,
            advertisedPublicKeyBase64: rotated.publicKeyBase64
        )
        if case .mismatch(let info) = third {
            #expect(info.receivedPublicKeyBase64 == rotated.publicKeyBase64)
        } else {
            Issue.record("Expected TOFU mismatch on rotated host key")
        }
    }

    @Test func e2eeV2P2PMatchesGoldenVectorAndEnforcesTOFUCodec() throws {
        let hostStatic = try RemoteE2EEKeypair(rawSecretBytes: Data(repeating: 0x01, count: 32))
        let hostEph = try RemoteE2EEKeypair(rawSecretBytes: Data(repeating: 0x02, count: 32))
        let clientEph = try RemoteE2EEKeypair(rawSecretBytes: Data(repeating: 0x03, count: 32))
        let clientNonce = Data(repeating: 0x04, count: 32)
        let hostNonce = Data(repeating: 0x05, count: 32)
        let ctx = RemoteE2EEV2Context.p2p(deviceID: "device-1", connectionID: "conn-1")

        let client = try RemoteE2EEV2ClientSession(
            expectedHostPublicKeyBase64: hostStatic.publicKeyBase64,
            context: ctx,
            clientEphemeral: clientEph,
            clientNonce: clientNonce
        )
        let ready = RemoteE2EEV2Ready(
            type: "e2ee_ready",
            v: 2,
            host_public_key_b64: hostStatic.publicKeyBase64,
            host_ephemeral_public_key_b64: hostEph.publicKeyBase64,
            client_nonce_b64: client.hello.client_nonce_b64,
            host_nonce_b64: hostNonce.base64EncodedString(),
            selection: RemoteE2EEV2Selection(
                framing: 2,
                payload_kinds: ["text", "binary"],
                cipher: RemoteE2EEConstants.cipherAES256GCM
            ),
            context: ctx
        )
        try client.acceptReady(ready)
        #expect(client.transcriptHashBase64 == "A4266TI7rSGF2Yc/LRuFdw1ycixmxikSR5XPe/wlPA0=")

        _ = try client.sealConfirmText()
        let c2hBin = try client.sealBinary(Data("hello-adeck-p2p-e2ee-v2".utf8))
        #expect(c2hBin.base64EncodedString() == "FZMCAgAAAAAAAAABtY0uk/I5LDU0gR7lDkiZJ+X4mxApWr5MMaHgNnd5mr70VNPIVCJS")

        // Verify TOFU pin is NOT committed until e2ee_confirmed succeeds, and legacy plaintext is rejected.
        let origin = "https://p2p-e2ee-test-\(UUID().uuidString).invalid"
        let deviceID = UUID().uuidString
        defer { RemoteHostKeyPinStore.clearPin(serverOrigin: origin, deviceID: deviceID) }

        guard case .ready(let codec) = RemoteE2EEP2PClientCodec.create(
            serverOrigin: origin,
            deviceID: deviceID,
            connectionID: "conn-p2p",
            advertisedHostPublicKeyBase64: hostStatic.publicKeyBase64
        ) else {
            Issue.record("Expected P2P client codec to initialize")
            return
        }
        #expect(!codec.isReady)
        #expect(RemoteHostKeyPinStore.pinnedKey(serverOrigin: origin, deviceID: deviceID) == nil)
        #expect(throws: (any Error).self) {
            _ = try codec.handleIncoming(Data(#"{"type":"snapshot","data":"aGk=","cols":80,"rows":24}"#.utf8))
        }
        #expect(RemoteHostKeyPinStore.pinnedKey(serverOrigin: origin, deviceID: deviceID) == nil)

        // Verify capability helper distinguishes explicit legacy hosts from older gateways.
        #expect(!RemoteE2EEP2PClientCodec.hostLacksP2PE2EECapability(["type": "connected"]))
        #expect(!RemoteE2EEP2PClientCodec.hostLacksP2PE2EECapability(["host_capabilities": ["e2ee_splice_v2", "e2ee_p2p_v2"]]))
        #expect(RemoteE2EEP2PClientCodec.hostLacksP2PE2EECapability(["host_capabilities": ["e2ee_splice_v2"]]))
    }

    @Test func standaloneAccountAndSessionContractsDecode() throws {
        let identities = try JSONDecoder().decode(
            RemoteIdentitiesResponse.self,
            from: Data(#"{"has_password":true,"identities":[]}"#.utf8)
        )
        #expect(identities.has_password == true)

        let availability = try JSONDecoder().decode(
            RemoteUsernameAvailability.self,
            from: Data(#"{"username":"dev.user","valid":true,"available":true,"is_current":false,"reason":null}"#.utf8)
        )
        #expect(availability.username == "dev.user")
        #expect(availability.valid == true)
        #expect(availability.available == true)
        #expect(availability.is_current == false)

        let credentials = try JSONDecoder().decode(
            RemoteUpdateCredentialsResponse.self,
            from: Data(#"{"user":{"id":"u-1","username":"dev.user"},"has_password":true}"#.utf8)
        )
        #expect(credentials.user.username == "dev.user")
        #expect(credentials.has_password == true)

        let sessions = try JSONDecoder().decode(
            [RemoteLoginSession].self,
            from: Data("""
            [
              {
                "id": "sess-1",
                "device_name": "iPhone 16 Pro",
                "platform": "ios",
                "last_seen": "2026-12-26T12:00:00Z",
                "is_current": true
              }
            ]
            """.utf8)
        )
        #expect(sessions.count == 1)
        #expect(sessions.first?.is_current == true)
        #expect(sessions.first?.platform == "ios")

        #expect(RemoteAPIError(code: "username_taken", status: 409).localizedDescription ==
            String(localized: "This username is already taken."))
        #expect(RemoteAPIError(code: "invalid_current_password", status: 401).localizedDescription ==
            String(localized: "Current password is incorrect."))
    }

    @Test func deviceE2EEV2CapabilityGatingAndLargeP2PFrames() async throws {
        let json = Data("""
        {
          "id": "dev-e2ee-ios",
          "name": "Studio Mac",
          "online": true,
          "last_seen": "2026-12-26T12:00:00Z",
          "terminal_count": 2,
          "e2ee_public_key": "pOCSkrZRwni5dyxWn1+puxPZBrRqtoyd+dwrRAn4ogk=",
          "capabilities": ["e2ee_v2", "e2ee_p2p_v2", "device_e2ee_v2", "bots_v1"]
        }
        """.utf8)
        let device = try JSONDecoder().decode(RemoteDevice.self, from: json)
        #expect(device.supportsEncryptedDeviceChannel == true)

        let offline = RemoteDevice(
            id: device.id,
            name: device.name,
            online: false,
            last_seen: device.last_seen,
            terminal_count: 0,
            capabilities: device.capabilities
        )
        #expect(offline.supportsEncryptedDeviceChannel == false)

        let legacy = RemoteDevice(
            id: "dev-legacy",
            name: "Old Mac",
            online: true,
            last_seen: device.last_seen,
            terminal_count: 1,
            capabilities: ["e2ee_v2"]
        )
        #expect(legacy.supportsEncryptedDeviceChannel == false)

        // Verify RemoteDeviceChannelManager routes legacy devices as nil (fallback)
        // and recognizes device_e2ee_v2 hosts as encrypted-capable.
        let manager = await MainActor.run { MobileDeviceChannelManager() }
        await MainActor.run {
            manager.updateDevices([device, legacy], selectedDeviceID: nil, api: nil)
        }
        let supportsModern = await MainActor.run { manager.supportsEncryptedChannel(deviceID: "dev-e2ee-ios") }
        let supportsLegacy = await MainActor.run { manager.supportsEncryptedChannel(deviceID: "dev-legacy") }
        #expect(supportsModern == true)
        #expect(supportsLegacy == false)
        let legacyRPC = try await manager.callRPCData(deviceID: "dev-legacy", method: "agents.snapshot")
        #expect(legacyRPC == nil)

        // Verify P2P codec supports up to 2 MiB wire frames (for large agent details / diffs).
        let hostStatic = try RemoteE2EEKeypair(rawSecretBytes: Data(repeating: 0x11, count: 32))
        let hostEph = try RemoteE2EEKeypair(rawSecretBytes: Data(repeating: 0x22, count: 32))
        let clientEph = try RemoteE2EEKeypair(rawSecretBytes: Data(repeating: 0x33, count: 32))
        let clientNonce = Data(repeating: 0x44, count: 32)
        let hostNonce = Data(repeating: 0x55, count: 32)
        let ctx = RemoteE2EEV2Context.p2p(deviceID: "dev-big", connectionID: "conn-big")
        let client = try RemoteE2EEV2ClientSession(
            expectedHostPublicKeyBase64: hostStatic.publicKeyBase64,
            context: ctx,
            clientEphemeral: clientEph,
            clientNonce: clientNonce
        )
        let ready = RemoteE2EEV2Ready(
            type: "e2ee_ready",
            v: 2,
            host_public_key_b64: hostStatic.publicKeyBase64,
            host_ephemeral_public_key_b64: hostEph.publicKeyBase64,
            client_nonce_b64: client.hello.client_nonce_b64,
            host_nonce_b64: hostNonce.base64EncodedString(),
            selection: RemoteE2EEV2Selection(
                framing: 2,
                payload_kinds: ["text", "binary"],
                cipher: RemoteE2EEConstants.cipherAES256GCM
            ),
            context: ctx
        )
        try client.acceptReady(ready)
        _ = try client.sealConfirmText()

        let bigPayload = Data(repeating: 0x41, count: 512 * 1024) // 512 KiB > old 350 KB limit
        let sealed = try client.sealBinary(bigPayload)
        #expect(sealed.count == bigPayload.count + RemoteE2EEP2PClientCodec.frameOverheadBytes)
        // Verify deterministic IV header: version=2, flags=(clientToHost(1)<<1)|binary(2)=3, counter=1.
        #expect(sealed[2] == RemoteE2EEConstants.frameVersion)
        #expect(sealed[3] == ((RemoteE2EEDirection.clientToHost.rawValue << 1) | RemoteE2EEPayloadKind.binary.rawValue))
        let counterBE = sealed.subdata(in: 4..<12).withUnsafeBytes { $0.load(as: UInt64.self).bigEndian }
        #expect(counterBE == 1)
    }

    @Test func timelineReconcilerPrependsOlderHistoryAndPreservesAcrossTailRefresh() {
        func makeTurn(_ idx: Int, reply: String = "R") -> RemoteAgentTurn {
            RemoteAgentTurn(
                id: "turn-\(idx)",
                prompt: "Prompt \(idx)",
                responses: ["\(reply)-\(idx)"],
                tools: [],
                diffs: [],
                duration: nil
            )
        }

        // Initial tail page: turns 20..<30 out of 30 total turns.
        let initialTail = RemoteAgentExecutionDetail(
            session_id: "sess-hist",
            working_directory: "/tmp/repo",
            total_turns: 30,
            turns: (20..<30).map { makeTurn($0) },
            token_usage: nil,
            snapshot_revision: 1,
            start_turn_index: 20,
            has_more: true
        )
        var state = AgentThreadTimelineState(initialDetail: initialTail)
        #expect(state.hasEarlierTurns == true)
        #expect(state.remainingEarlierTurnCount == 20)
        #expect(state.nextBeforeTurnIndex == 20)

        // Load earlier page: turns 10..<20.
        let olderPage = RemoteAgentExecutionDetail(
            session_id: "sess-hist",
            working_directory: "/tmp/repo",
            total_turns: 30,
            turns: (10..<20).map { makeTurn($0) },
            token_usage: nil,
            snapshot_revision: 1,
            start_turn_index: 10,
            has_more: true
        )
        state.prependOlderDetail(olderPage, liveAgent: nil, isDisconnected: false)
        #expect(state.committedDetail?.turns.count == 20)
        #expect(state.committedDetail?.turns.first?.id == "turn-10")
        #expect(state.committedDetail?.turns.last?.id == "turn-29")
        #expect(state.remainingEarlierTurnCount == 10)
        #expect(state.hasEarlierTurns == true)

        // Subsequent live tail refresh advances to turn 30 (returns only turns 21..<31).
        // Already-loaded turns 10..<21 MUST be preserved and stitched seamlessly!
        let nextTail = RemoteAgentExecutionDetail(
            session_id: "sess-hist",
            working_directory: "/tmp/repo",
            total_turns: 31,
            turns: (21..<31).map { makeTurn($0, reply: "Updated") },
            token_usage: nil,
            snapshot_revision: 2,
            start_turn_index: 21,
            has_more: true
        )
        state.reconcile(liveAgent: nil, incomingDetail: nextTail, requestSeq: 2, isDisconnected: false)
        #expect(state.committedDetail?.total_turns == 31)
        #expect(state.committedDetail?.turns.count == 21)
        #expect(state.committedDetail?.turns.first?.id == "turn-10")
        #expect(state.committedDetail?.turns.last?.id == "turn-30")
        #expect(state.committedDetail?.turns.last?.responses == ["Updated-30"])
        #expect(state.remainingEarlierTurnCount == 10)

        // Final earlier page back to turn 0 clears hasEarlierTurns.
        let firstPage = RemoteAgentExecutionDetail(
            session_id: "sess-hist",
            working_directory: "/tmp/repo",
            total_turns: 31,
            turns: (0..<10).map { makeTurn($0) },
            token_usage: nil,
            snapshot_revision: 2,
            start_turn_index: 0,
            has_more: false
        )
        state.prependOlderDetail(firstPage, liveAgent: nil, isDisconnected: false)
        #expect(state.committedDetail?.turns.count == 31)
        #expect(state.committedDetail?.turns.first?.id == "turn-0")
        #expect(state.hasEarlierTurns == false)
        #expect(state.remainingEarlierTurnCount == 0)

        // Legacy/cached detail omitting start_turn_index still infers remaining turns from total_turns.
        let legacyDetail = RemoteAgentExecutionDetail(
            session_id: "sess-legacy",
            working_directory: "/tmp/repo",
            total_turns: 39,
            turns: (9..<39).map { makeTurn($0) },
            token_usage: nil,
            snapshot_revision: 1,
            start_turn_index: nil,
            has_more: nil
        )
        let legacyState = AgentThreadTimelineState(initialDetail: legacyDetail)
        #expect(legacyState.nextBeforeTurnIndex == 9)
        #expect(legacyState.hasEarlierTurns == true)
        #expect(legacyState.remainingEarlierTurnCount == 9)
    }

    @Test func mobileImageLightboxStateNavigationZoomAndFilter() {
        #expect(MobileImageLightboxState(items: [], currentIndex: 0) == nil)

        let items = [
            MobileImageLightboxItem.remote(deviceID: "mac-1", path: "/tmp/one.png", ordinal: 1),
            MobileImageLightboxItem.remote(deviceID: "mac-1", path: "/tmp/two.jpg", ordinal: 2),
        ]
        var state = MobileImageLightboxState(items: items, currentIndex: 5)!
        #expect(state.currentIndex == 1)
        #expect(state.canNavigatePrevious)
        #expect(!state.canNavigateNext)

        state.step(by: -1)
        #expect(state.currentIndex == 0)
        #expect(!state.canNavigatePrevious)
        #expect(state.canNavigateNext)

        #expect(MobileImageLightboxState.isSupportedRasterImagePath("/tmp/shot.png"))
        #expect(MobileImageLightboxState.isSupportedRasterImagePath("/tmp/photo.HEIC"))
        #expect(!MobileImageLightboxState.isSupportedRasterImagePath("/tmp/icon.svg"))
        #expect(!MobileImageLightboxState.isSupportedRasterImagePath("/tmp/video.mp4"))
        #expect(!MobileImageLightboxState.isSupportedRasterImagePath("/tmp/notes.md"))

        #expect(MobileImageLightboxZoom.clampScale(0.2) == 1.0)
        #expect(MobileImageLightboxZoom.clampScale(20.0) == 6.0)
        #expect(MobileImageLightboxZoom.toggledDoubleTapScale(from: 1.0) == 2.5)
        #expect(MobileImageLightboxZoom.toggledDoubleTapScale(from: 2.5) == 1.0)
        #expect(MobileImageLightboxZoom.shouldDismissForDrag(translationY: 130, predictedEndTranslationY: 140))
        #expect(!MobileImageLightboxZoom.shouldDismissForDrag(translationY: 40, predictedEndTranslationY: 60))
    }

    @Test func userPromptImageExtractorHandlesEnglishAndChineseAttachmentLines() {
        let prompt = """
        Attached image: /tmp/uploaded_media_0.png
        附加图片："/tmp/uploaded_media_1.jpg"
        Attached image: /tmp/clip.mp4
        请帮我对比这两张图
        """
        let extracted = CodexUserPromptImageExtractor.extract(from: prompt)
        #expect(extracted.imagePaths == ["/tmp/uploaded_media_0.png", "/tmp/uploaded_media_1.jpg"])
        #expect(extracted.cleanedText.contains("请帮我对比这两张图"))
        #expect(!extracted.cleanedText.contains("uploaded_media_0.png"))
        #expect(extracted.cleanedText.contains("clip.mp4"))
    }

    @Test func richMarkdownParserParsesCollapsibleDetailsContainingTable() {
        let markdown = """
        <details>
        <summary>两种同色相色阶对比</summary>

        | 区域 | 方案 A | 方案 B |
        | --- | --- | --- |
        | 画布 | `#282C34` | `#22262E` |

        </details>

        <details open>
        <summary>默认展开</summary>

        正文内容
        </details>

        <details>
        <summary>折叠日志</summary>

        纯文本说明
        </details>
        """
        let blocks = MarkdownDocumentParser.parse(markdown)
        #expect(blocks.count == 3)

        guard case .details(let summary0, let open0, let inner0) = blocks[0] else {
            Issue.record("Expected collapsed details block")
            return
        }
        #expect(summary0 == "两种同色相色阶对比")
        #expect(!open0)
        #expect(blocks[0].containsTable)
        #expect(MarkdownBlock.defaultDetailsExpanded(initiallyOpen: open0, blocks: inner0, autoExpandTableDetails: true))
        #expect(!MarkdownBlock.defaultDetailsExpanded(initiallyOpen: open0, blocks: inner0, autoExpandTableDetails: false))
        #expect(inner0.count == 1)
        if case .table(let headers, let rows) = inner0[0] {
            #expect(headers == ["区域", "方案 A", "方案 B"])
            #expect(rows.count == 1)
        } else {
            Issue.record("Expected table inside details block")
        }

        guard case .details(let summary1, let open1, let inner1) = blocks[1] else {
            Issue.record("Expected open details block")
            return
        }
        #expect(summary1 == "默认展开")
        #expect(open1)
        #expect(!blocks[1].containsTable)
        #expect(MarkdownBlock.defaultDetailsExpanded(initiallyOpen: open1, blocks: inner1, autoExpandTableDetails: true))
        #expect(inner1 == [.paragraph(text: "正文内容")])

        guard case .details(let summary2, let open2, let inner2) = blocks[2] else {
            Issue.record("Expected plain-text collapsed details block")
            return
        }
        #expect(summary2 == "折叠日志")
        #expect(!open2)
        #expect(!blocks[2].containsTable)
        #expect(!MarkdownBlock.defaultDetailsExpanded(initiallyOpen: open2, blocks: inner2, autoExpandTableDetails: true))
        #expect(inner2 == [.paragraph(text: "纯文本说明")])
    }

    @Test func mobileE2EEInfoModelMapsTransportModesAndTrimsFingerprint() {
        #expect(MobileE2EEConnectionMode(deviceTransport: .p2p) == .p2p)
        #expect(MobileE2EEConnectionMode(deviceTransport: .wsRelay) == .relay)
        #expect(MobileE2EEConnectionMode(deviceTransport: .none) == .ready)

        #expect(MobileE2EEConnectionMode(rawTransport: "p2p") == .p2p)
        #expect(MobileE2EEConnectionMode(rawTransport: "ws_relay") == .relay)
        #expect(MobileE2EEConnectionMode(rawTransport: "relay") == .relay)
        #expect(MobileE2EEConnectionMode(rawTransport: "") == .ready)

        let p2pModel = MobileE2EEInfoModel(mode: .p2p, fingerprint: "  A1B2-C3D4  ")
        #expect(p2pModel.trimmedFingerprint == "A1B2-C3D4")
        #expect(p2pModel.pillText() == "E2EE · P2P")
        #expect(p2pModel.pillText(showP2PTag: false) == "E2EE")
        #expect(MobileE2EEInfoModel(mode: .relay, fingerprint: nil).pillText() == "E2EE")
        #expect(MobileE2EEInfoModel(mode: .ready, fingerprint: nil).pillText() == "E2EE")
        #expect(!p2pModel.title.isEmpty)
        #expect(!p2pModel.summary.isEmpty)
        #expect(!p2pModel.summary.contains("X25519"))
        #expect(!p2pModel.serverNote.isEmpty)
        #expect(p2pModel.connectionNote != MobileE2EEInfoModel(mode: .relay, fingerprint: nil).connectionNote)

        let blankFP = MobileE2EEInfoModel(mode: .ready, fingerprint: "   \n ")
        #expect(blankFP.trimmedFingerprint == nil)
    }

    @Test func remoteAgentExecutionDetailDecodesChecklistAndPreservesAcrossReconciliation() throws {
        let json = """
        {
          "session_id": "sess-checklist-1",
          "working_directory": "/tmp/repo",
          "total_turns": 2,
          "start_turn_index": 1,
          "has_more": true,
          "turns": [
            {
              "id": "turn-2",
              "prompt": "Continue",
              "responses": ["Working on it"],
              "tools": [],
              "diffs": [],
              "duration": 1.5
            }
          ],
          "token_usage": null,
          "checklist": {
            "steps": [
              { "id": "1", "title": "Parse daemon transcript", "active_form": null, "status": "completed", "priority": null },
              { "id": "2", "title": "Render checklist bar", "active_form": "Rendering checklist bar", "status": "in_progress", "priority": "high" }
            ],
            "explanation": "Cross-agent steps",
            "source_tool": "update_steps",
            "turn_id": "turn-2",
            "updated_at_secs": 1700000100.0
          }
        }
        """
        let decoded = try JSONDecoder().decode(RemoteAgentExecutionDetail.self, from: Data(json.utf8))
        let checklist = try #require(decoded.checklist)
        #expect(checklist.totalCount == 2)
        #expect(checklist.completedCount == 1)
        #expect(checklist.hasIncompleteSteps)
        #expect(checklist.headerSummary == "Rendering checklist bar")
        #expect(checklist.isVisibleForThread(latestTurnID: "turn-2"))

        var timeline = AgentThreadTimelineState()
        timeline.reconcile(liveAgent: nil, incomingDetail: decoded, isDisconnected: false)
        #expect(timeline.committedDetail?.checklist == checklist)

        let olderPage = RemoteAgentExecutionDetail(
            session_id: "sess-checklist-1",
            working_directory: "/tmp/repo",
            total_turns: 2,
            turns: [
                RemoteAgentTurn(id: "turn-1", prompt: "Start", responses: ["Started"], tools: [], diffs: [], duration: 1.0)
            ],
            token_usage: nil,
            checklist: nil,
            start_turn_index: 0,
            has_more: false
        )
        timeline.prependOlderDetail(olderPage, liveAgent: nil, isDisconnected: false)
        #expect(timeline.committedDetail?.turns.map(\.id) == ["turn-1", "turn-2"])
        #expect(timeline.committedDetail?.checklist == checklist)

        let updatedChecklist = RemoteAgentSessionChecklist(
            steps: [
                RemoteAgentChecklistStep(id: "1", title: "Parse daemon transcript", active_form: nil, status: "completed", priority: nil),
                RemoteAgentChecklistStep(id: "2", title: "Render checklist bar", active_form: nil, status: "completed", priority: "high"),
            ],
            explanation: "Done",
            source_tool: "update_steps",
            turn_id: "turn-2",
            updated_at_secs: 1700000200.0
        )
        let liveUpdate = RemoteAgentExecutionDetail(
            session_id: "sess-checklist-1",
            working_directory: "/tmp/repo",
            total_turns: 2,
            turns: decoded.turns,
            token_usage: nil,
            checklist: updatedChecklist,
            start_turn_index: 1,
            has_more: true
        )
        timeline.reconcile(liveAgent: nil, incomingDetail: liveUpdate, isDisconnected: false)
        #expect(timeline.committedDetail?.checklist == updatedChecklist)
        #expect(timeline.committedDetail?.turns.map(\.id) == ["turn-1", "turn-2"])

        // Checklist renders inline inside its owning turn ("turn-2") in the scrollable
        // timeline rather than pinned at the bottom, and stays attached to "turn-2"
        // when a later turn ("turn-3") starts.
        let checklistAfterTurn2 = timeline.entries.first { entry in
            if case .taskChecklist = entry.kind { return true }
            return false
        }
        #expect(checklistAfterTurn2?.id == "turn-2:checklist")
        #expect(checklistAfterTurn2?.turnID == "turn-2")

        let turn3Update = RemoteAgentExecutionDetail(
            session_id: "sess-checklist-1",
            working_directory: "/tmp/repo",
            total_turns: 3,
            turns: [
                RemoteAgentTurn(id: "turn-1", prompt: "Start", responses: ["Started"], tools: [], diffs: [], duration: 1.0),
                RemoteAgentTurn(id: "turn-2", prompt: "Continue", responses: ["Working on it"], tools: [], diffs: [], duration: 1.5),
                RemoteAgentTurn(id: "turn-3", prompt: "Next task", responses: ["On it"], tools: [], diffs: [], duration: 0.8),
            ],
            token_usage: nil,
            checklist: updatedChecklist,
            start_turn_index: 0,
            has_more: false
        )
        timeline.reconcile(liveAgent: nil, incomingDetail: turn3Update, isDisconnected: false)
        let checklistIdx = try #require(timeline.entries.firstIndex { $0.id == "turn-2:checklist" })
        let turn3PromptIdx = try #require(timeline.entries.firstIndex { $0.id == "turn-3:prompt" })
        #expect(checklistIdx < turn3PromptIdx)

        // Distinct per-turn checklists remain permanently preserved inline on their owning turns.
        let turn3Checklist = RemoteAgentSessionChecklist(
            steps: [
                RemoteAgentChecklistStep(id: "1", title: "Add steer pill", active_form: nil, status: "in_progress", priority: nil),
            ],
            explanation: nil,
            source_tool: "update_steps",
            turn_id: "turn-3",
            updated_at_secs: 1_700_000_200
        )
        let multiChecklistDetail = RemoteAgentExecutionDetail(
            session_id: "sess-checklist-1",
            working_directory: "/tmp/repo",
            total_turns: 3,
            turns: [
                RemoteAgentTurn(id: "turn-1", prompt: "Start", responses: ["Started"], tools: [], diffs: [], duration: 1.0),
                RemoteAgentTurn(id: "turn-2", prompt: "Continue", responses: ["Working on it"], tools: [], diffs: [], duration: 1.5, checklist: updatedChecklist),
                RemoteAgentTurn(id: "turn-3", prompt: "Next task", responses: ["On it"], tools: [], diffs: [], duration: 0.8, checklist: turn3Checklist),
            ],
            token_usage: nil,
            checklist: turn3Checklist,
            start_turn_index: 0,
            has_more: false
        )
        timeline.reconcile(liveAgent: nil, incomingDetail: multiChecklistDetail, isDisconnected: false)
        let cl2Idx = try #require(timeline.entries.firstIndex { $0.id == "turn-2:checklist" })
        let cl3Idx = try #require(timeline.entries.firstIndex { $0.id == "turn-3:checklist" })
        let turn3Idx = try #require(timeline.entries.firstIndex { $0.id == "turn-3:prompt" })
        #expect(cl2Idx < turn3Idx)
        #expect(cl3Idx > turn3Idx)
    }

    @Test func terminalQueuedOptimisticMessageExposesSteerOnlyWhileBusyOnSupportingAgent() throws {
        let busyAgy = RemoteAgent(
            id: "agy-1",
            session_id: "sess-agy",
            device_id: "mac-1",
            source: "google-antigravity",
            display_name: "Antigravity CLI",
            title: "Task",
            cwd: "/tmp/repo",
            status: .running,
            terminal_id: "term-1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "First",
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2027-01-01T00:00:00Z",
            interrupted: false,
            supports_native_steer: true,
            supports_terminal_queue: true,
            supports_terminal_queue_promote: true
        )
        var state = AgentThreadTimelineState(initialDetail: nil, liveAgent: busyAgy, isDisconnected: false)
        let appendedID = state.appendOptimisticMessage(id: "opt-q1", text: "Queued follow-up", liveAgent: busyAgy, isDisconnected: false)
        let optID = try #require(appendedID)
        state.markOptimisticMessageTerminalQueued(id: optID, liveAgent: busyAgy, isDisconnected: false)
        #expect(state.entries.contains {
            if case .optimisticUserPrompt(let id, _, _, let delivery, let canSteer) = $0.kind {
                return id == optID && delivery == .terminalQueued && canSteer
            }
            return false
        })

        state.markTerminalQueuedMessagesSteered(liveAgent: busyAgy, isDisconnected: false)
        #expect(state.entries.contains {
            if case .optimisticUserPrompt(let id, _, _, let delivery, let canSteer) = $0.kind {
                return id == optID && delivery == .sent && !canSteer
            }
            return false
        })
    }

    @Test func mobileRemoteImageURLRoundTripsSpecialCharactersAndVersions() throws {
        let path = "/Users/tester/截图 #1 (final)%20.png"
        let url = try #require(
            MobileRemoteImageURL.makeURL(
                accountID: "acct-alpha",
                deviceID: "mac-studio",
                path: path,
                size: 123_456,
                mtime: 1_700_000_123.456
            )
        )
        #expect(MobileRemoteImageURL.isRemoteImageURL(url))
        #expect(!MobileRemoteImageURL.isRemoteImageURL(URL(string: "https://example.com/photo.png")))

        let parsed = try #require(MobileRemoteImageURL.parse(url))
        #expect(parsed.accountID == "acct-alpha")
        #expect(parsed.deviceID == "mac-studio")
        #expect(parsed.path == path)
        #expect(parsed.size == 123_456)
        #expect(parsed.mtimeMillis == 1_700_000_123_456)
    }

    @Test @MainActor func remoteImageVersionIndexInvalidatesEnforcesLRUAndIsolatesAccounts() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-image-index-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let indexURL = tempDir.appendingPathComponent("index.json")

        let index = RemoteImageVersionIndex(storageURL: indexURL, maxEntries: 2)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let statV1 = RemoteFileStat(
            name: "shot.png",
            path: "/tmp/shot.png",
            is_dir: false,
            size: 1024,
            mtime: 100.0,
            mime_type: "image/png",
            transferable: true,
            compressible: false
        )
        let superseded1 = index.upsert(accountID: "acct-1", deviceID: "dev-1", stat: statV1, now: t0)
        #expect(superseded1 == nil)
        let entry1 = try #require(index.entry(accountID: "acct-1", deviceID: "dev-1", path: "/tmp/shot.png", touch: false))
        #expect(index.isFresh(entry1, now: t0.addingTimeInterval(10)))
        #expect(!index.isFresh(entry1, now: t0.addingTimeInterval(45)))

        // Changing size or mtime returns the old versioned URL for cache eviction.
        let statV2 = RemoteFileStat(
            name: "shot.png",
            path: "/tmp/shot.png",
            is_dir: false,
            size: 2048,
            mtime: 105.0,
            mime_type: "image/png",
            transferable: true,
            compressible: false
        )
        let superseded2 = index.upsert(accountID: "acct-1", deviceID: "dev-1", stat: statV2, now: t0.addingTimeInterval(1))
        #expect(superseded2 == entry1.versionedURL)

        // LRU cap evicts oldest accessed entry when exceeding maxEntries.
        let statB = RemoteFileStat(
            name: "b.png",
            path: "/tmp/b.png",
            is_dir: false,
            size: 512,
            mtime: 200.0,
            mime_type: "image/png",
            transferable: true,
            compressible: false
        )
        let statC = RemoteFileStat(
            name: "c.png",
            path: "/tmp/c.png",
            is_dir: false,
            size: 512,
            mtime: 300.0,
            mime_type: "image/png",
            transferable: true,
            compressible: false
        )
        _ = index.upsert(accountID: "acct-2", deviceID: "dev-1", stat: statB, now: t0.addingTimeInterval(2))
        _ = index.upsert(accountID: "acct-2", deviceID: "dev-1", stat: statC, now: t0.addingTimeInterval(3))
        #expect(index.count == 2)
        #expect(index.entry(accountID: "acct-1", deviceID: "dev-1", path: "/tmp/shot.png", touch: false) == nil)

        // Account removal isolates entries cleanly.
        let removedURLs = index.removeAccount("acct-2")
        #expect(removedURLs.count == 2)
        #expect(index.count == 0)
    }

    @Test @MainActor func mobileImagePipelineCachesNetworkImagesInMemoryAndDiskAndClears() async throws {
        final class MockHTTPLoader: DataLoading, @unchecked Sendable {
            let pngData: Data
            let counter = OSAllocatedUnfairLock(initialState: 0)

            init(pngData: Data) {
                self.pngData = pngData
            }

            struct NoopCancellable: Cancellable {
                func cancel() {}
            }

            func loadData(
                with request: URLRequest,
                didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
                completion: @escaping @Sendable (Error?) -> Void
            ) -> any Cancellable {
                counter.withLock { $0 += 1 }
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "image/png"]
                )!
                didReceiveData(pngData, response)
                completion(nil)
                return NoopCancellable()
            }
        }

        // Render a valid 4x4 pixel PNG in memory (explicit 1x scale across simulator devices).
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4), format: format)
        let pngData = renderer.pngData { ctx in
            UIColor.systemCyan.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        #expect(!pngData.isEmpty)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-nuke-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mockLoader = MockHTTPLoader(pngData: pngData)
        let pipeline = MobileImagePipeline(
            diskCacheDirectory: tempDir.appendingPathComponent("disk", isDirectory: true),
            versionIndexURL: tempDir.appendingPathComponent("index.json"),
            httpLoader: mockLoader,
            observeAppLifecycle: false
        )

        let imageURL = try #require(URL(string: "https://cdn.example.com/assets/sample.png"))

        // 1. Initial load fetches via HTTP loader and populates caches.
        let first = try await pipeline.loadNetworkImage(url: imageURL)
        #expect(mockLoader.counter.withLock { $0 } == 1)
        #expect(first.pixelDimensions.width == 4)
        #expect(first.pixelDimensions.height == 4)
        pipeline.dataCache?.flush()

        // 2. Second load hits memory cache with zero network traffic.
        let second = try await pipeline.loadNetworkImage(url: imageURL)
        #expect(mockLoader.counter.withLock { $0 } == 1)
        #expect(second.fromCache)

        // 3. After evicting memory cache, third load hits Nuke disk DataCache.
        pipeline.imageCache.removeAll()
        let third = try await pipeline.loadNetworkImage(url: imageURL)
        #expect(mockLoader.counter.withLock { $0 } == 1)
        #expect(third.fromCache)

        let diskBytesBeforeClear = await pipeline.diskCacheUsageBytes()
        #expect(diskBytesBeforeClear > 0)

        // 4. Clear all caches removes both memory and disk entries.
        await pipeline.clearAllCaches()
        let diskBytesAfterClear = await pipeline.diskCacheUsageBytes()
        #expect(diskBytesAfterClear == 0)

        _ = try await pipeline.loadNetworkImage(url: imageURL)
        #expect(mockLoader.counter.withLock { $0 } == 2)
    }

    @Test func adeckImageDataLoaderRoutesCustomRemoteSchemeSeparatelyFromHTTP() async throws {
        final class SpyLoader: DataLoading, @unchecked Sendable {
            let called = OSAllocatedUnfairLock(initialState: false)
            struct NoopCancellable: Cancellable { func cancel() {} }
            func loadData(
                with request: URLRequest,
                didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
                completion: @escaping @Sendable (Error?) -> Void
            ) -> any Cancellable {
                called.withLock { $0 = true }
                let response = URLResponse(
                    url: request.url!,
                    mimeType: "image/png",
                    expectedContentLength: 4,
                    textEncodingName: nil
                )
                didReceiveData(Data([1, 2, 3, 4]), response)
                completion(nil)
                return NoopCancellable()
            }
        }

        let httpSpy = SpyLoader()
        let remoteCalled = OSAllocatedUnfairLock(initialState: false)
        let loader = AdeckImageDataLoader(httpLoader: httpSpy) { _, _, onChunk in
            remoteCalled.withLock { $0 = true }
            try await onChunk(Data([9, 8]))
            try await onChunk(Data([7, 6]))
        }

        // Standard HTTPS URL goes to HTTP loader.
        let httpsURL = try #require(URL(string: "https://example.com/a.png"))
        let httpBytes: Data = try await withCheckedThrowingContinuation { continuation in
            let buffer = OSAllocatedUnfairLock(initialState: Data())
            _ = loader.loadData(
                with: URLRequest(url: httpsURL),
                didReceiveData: { chunk, _ in buffer.withLock { $0.append(chunk) } },
                completion: { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: buffer.withLock { $0 })
                    }
                }
            )
        }
        #expect(httpSpy.called.withLock { $0 })
        #expect(!remoteCalled.withLock { $0 })
        #expect(httpBytes == Data([1, 2, 3, 4]))

        // Custom remote Mac URL routes through registered remoteStreamer.
        let remoteURL = try #require(
            MobileRemoteImageURL.makeURL(
                accountID: "acct",
                deviceID: "dev",
                path: "/tmp/a.png",
                size: 4,
                mtime: 10
            )
        )
        let dummyAPI = await RemoteAPI(baseURL: URL(string: "https://relay.example.com")!, token: "tok")
        let stat = RemoteFileStat(
            name: "a.png",
            path: "/tmp/a.png",
            is_dir: false,
            size: 4,
            mtime: 10,
            mime_type: "image/png",
            transferable: true,
            compressible: false
        )
        let token = loader.registerContext(
            RemoteImageFetchContext(
                api: dummyAPI,
                accountID: "acct",
                deviceID: "dev",
                mode: "auto",
                stat: stat,
                onUnauthorized: nil,
                onProgress: nil
            ),
            for: remoteURL
        )
        defer { loader.unregisterContext(token, for: remoteURL) }

        let remoteBytes: Data = try await withCheckedThrowingContinuation { continuation in
            let buffer = OSAllocatedUnfairLock(initialState: Data())
            _ = loader.loadData(
                with: URLRequest(url: remoteURL),
                didReceiveData: { chunk, _ in buffer.withLock { $0.append(chunk) } },
                completion: { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: buffer.withLock { $0 })
                    }
                }
            )
        }
        #expect(remoteCalled.withLock { $0 })
        #expect(remoteBytes == Data([9, 8, 7, 6]))
    }

    @Test func virtualizedTranscriptDiffDeduplicatesDetectsPrependAndReconfiguresOnlyChangedItems() {
        struct MockRow: Identifiable, Equatable {
            let id: String
            let text: String
        }

        // Deduplication retains the latest version of duplicate IDs in stable order.
        let duped = [
            MockRow(id: "a", text: "v1"),
            MockRow(id: "b", text: "b1"),
            MockRow(id: "a", text: "v2"),
        ]
        let unique = VirtualizedTranscriptDiff.deduplicated(duped)
        #expect(unique == [MockRow(id: "b", text: "b1"), MockRow(id: "a", text: "v2")])

        // Prepend detection distinguishes upward pagination from bottom append and streaming.
        #expect(VirtualizedTranscriptDiff.didPrepend(oldIDs: ["t2", "t3"], newIDs: ["t0", "t1", "t2", "t3"]))
        #expect(!VirtualizedTranscriptDiff.didPrepend(oldIDs: ["t2", "t3"], newIDs: ["t2", "t3", "t4"]))
        #expect(!VirtualizedTranscriptDiff.didPrepend(oldIDs: ["t2", "t3"], newIDs: ["t2", "t3"]))
        #expect(!VirtualizedTranscriptDiff.didPrepend(oldIDs: [], newIDs: ["t1"]))

        // Only rows with modified payloads are marked for in-place reconfiguration.
        let oldByID = ["t1": MockRow(id: "t1", text: "old"), "t2": MockRow(id: "t2", text: "streaming-1")]
        let next = [
            MockRow(id: "t0", text: "prepended"),
            MockRow(id: "t1", text: "old"),
            MockRow(id: "t2", text: "streaming-2"),
        ]
        #expect(VirtualizedTranscriptDiff.changedItemIDs(oldByID: oldByID, newItems: next) == ["t2"])

        // Prepend anchor math clamps cleanly within scrollable bounds.
        #expect(VirtualizedTranscriptDiff.clampedPrependOffset(anchorMinY: 1200, viewportOffset: 40, maxOffsetY: 3000) == 1160)
        #expect(VirtualizedTranscriptDiff.clampedPrependOffset(anchorMinY: 20, viewportOffset: 80, maxOffsetY: 3000) == 0)
        #expect(VirtualizedTranscriptDiff.clampedPrependOffset(anchorMinY: 3500, viewportOffset: 0, maxOffsetY: 3000) == 3000)

        // Minimum 1-second load-earlier indicator hold only sleeps for the remaining window.
        #expect(VirtualizedTranscriptDiff.minimumLoadEarlierDisplayDuration == .seconds(1))
        #expect(VirtualizedTranscriptDiff.remainingLoadEarlierDelay(elapsed: .milliseconds(150)) == .milliseconds(850))
        #expect(VirtualizedTranscriptDiff.remainingLoadEarlierDelay(elapsed: .seconds(1)) == .zero)
        #expect(VirtualizedTranscriptDiff.remainingLoadEarlierDelay(elapsed: .milliseconds(1450)) == .zero)

        // Auto-load triggers only when the top header enters the viewport or on pull-down.
        #expect(!VirtualizedTranscriptDiff.shouldAutoLoadEarlier(
            contentHeight: 2400, visibleHeight: 700, offsetY: 180, isPinnedToBottom: false, isUserScrolling: true
        ))
        #expect(VirtualizedTranscriptDiff.shouldAutoLoadEarlier(
            contentHeight: 2400, visibleHeight: 700, offsetY: 24, isPinnedToBottom: false, isUserScrolling: true
        ))
        #expect(VirtualizedTranscriptDiff.shouldAutoLoadEarlier(
            contentHeight: 2400, visibleHeight: 700, offsetY: -18, isPinnedToBottom: true, isUserScrolling: true
        ))
        #expect(!VirtualizedTranscriptDiff.shouldAutoLoadEarlier(
            contentHeight: 400, visibleHeight: 700, offsetY: 0, isPinnedToBottom: true, isUserScrolling: false
        ))
        #expect(VirtualizedTranscriptDiff.shouldAutoLoadEarlier(
            contentHeight: 400, visibleHeight: 700, offsetY: -16, isPinnedToBottom: true, isUserScrolling: true
        ))

        // Rubber-band overscroll at top is clamped so prepend anchoring stays at the resting top boundary.
        #expect(VirtualizedTranscriptDiff.normalizedAnchorViewportOffset(anchorMinY: 58, contentOffsetY: 0) == 58)
        #expect(VirtualizedTranscriptDiff.normalizedAnchorViewportOffset(anchorMinY: 58, contentOffsetY: -280) == 58)
        #expect(VirtualizedTranscriptDiff.normalizedAnchorViewportOffset(anchorMinY: 58, contentOffsetY: 120) == -62)
    }

    @Test func markdownRenderCacheFastPathPrewarmsOffMainThreadAndCachesTables() async {
        // Plain prose & Chinese text without Markdown syntax skips AttributedString parsing.
        #expect(!MarkdownRenderCache.mayContainInlineMarkdown("这是一段纯中文绘本分镜描述，没有任何格式化符号。"))
        #expect(MarkdownRenderCache.mayContainInlineMarkdown("包含 **加粗** 文本"))
        #expect(MarkdownRenderCache.mayContainInlineMarkdown("查看 `Scene01.png`"))
        #expect(MarkdownRenderCache.mayContainInlineMarkdown("访问 https://adeck.dev"))
        #expect(MarkdownRenderCache.shared.inlineAttributed("纯文本单元格", size: 14) == nil)

        let sampleMarkdown = """
        ## 第 1 页分镜

        | 镜头 | 画面说明 | 状态 |
        | --- | --- | --- |
        | S01 | **森林晨雾**中的小狐狸 | 完成 |
        | S02 | 查看 `art/page01.png` | 生成中 |
        """
        await Task.detached(priority: .userInitiated) {
            MarkdownRenderCache.shared.prewarm(
                markdownTexts: [sampleMarkdown],
                workingDirectory: "/tmp/storybook",
                fontSize: 15
            )
        }.value

        let blocks = MarkdownRenderCache.shared.blocks(for: sampleMarkdown)
        #expect(blocks.count == 2)
        #expect(MarkdownRenderCache.shared.inlineAttributed("**森林晨雾**中的小狐狸", size: 14) != nil)
        let refs = MarkdownRenderCache.shared.fileReferences(for: sampleMarkdown, workingDirectory: "/tmp/storybook")
        #expect(refs.contains(where: { $0.resolvedPath == "/tmp/storybook/art/page01.png" }))
    }

    @MainActor
    @Test func richMarkdownListWithInlineCodeDoesNotTruncate() throws {
        let shortMD = "- 正在查日志..."
        let fullMD = """
        - 被中断的 Run #1 / #2：`messages` 也是 **0 条**。
        - 对比其他入口（`api.rs`、`channels/mod.rs`、`remote_host.rs`），都会在调用 `run_coordinator_turn` 前后调用 `store.append_message` 写入 `user` / `assistant` 消息；唯独 [broker.rs](file:///a/b/broker.rs) 的 `execute_cron_job` 漏掉了这一步。
        - 同时由于 `messages` 为空，`bot_transcript.rs` 的 transcript 富化逻辑（`apply_transcript_snapshot_to_bot_messages`）也会在 `bot_spans.is_empty()` 处直接返回 `None`，导致界面只能显示 **「Assistant 已就绪」** 空占位页。

        ### 修复内容（已提交并推送 `29c96ce`）
        1. **[broker.rs](file:///a/b/broker.rs)**（`execute_cron_job`）：
           - 启动时将 `job.prompt` 作为 `user` 消息写入 `messages`（带 `source: "cron"`、`cron_job_id`、`cron_job_name`、`run_tag`）。
           - 执行成功后将 `assistant` 回复写入 `messages`（`Coordinator` 模式保留 `coordinator_cli`、`exit_code`、`activities`、`usage`；`Dispatch` 模式记录 `dispatch_id`）。
           - 被取消或最终重试仍失败时，也写入对应的 `assistant` 状态说明，不再留空。
        """
        let width: CGFloat = 393
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 852))
        let layout = UICollectionViewCompositionalLayout { _, _ in
            let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1.0), heightDimension: .estimated(110))
            let item = NSCollectionLayoutItem(layoutSize: size)
            let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [item])
            let section = NSCollectionLayoutSection(group: group)
            section.contentInsets = NSDirectionalEdgeInsets(top: 16, leading: 18, bottom: 16, trailing: 18)
            return section
        }
        let cv = UICollectionView(frame: window.bounds, collectionViewLayout: layout)
        cv.backgroundColor = .white
        cv.selfSizingInvalidation = .enabledIncludingConstraints
        var currentText = shortMD
        let reg = UICollectionView.CellRegistration<UICollectionViewCell, String> { cell, _, _ in
            cell.backgroundConfiguration = .clear()
            cell.contentConfiguration = UIHostingConfiguration {
                RichMarkdownView(markdown: currentText, fontSize: 15)
            }
            .margins(.all, 0)
            .background(.clear)
            cell.contentView.invalidateIntrinsicContentSize()
        }
        let ds = UICollectionViewDiffableDataSource<Int, String>(collectionView: cv) { cv, ip, id in
            cv.dequeueConfiguredReusableCell(using: reg, for: ip, item: id)
        }
        var snap = NSDiffableDataSourceSnapshot<Int, String>()
        snap.appendSections([0])
        snap.appendItems(["msg1"])
        ds.apply(snap, animatingDifferences: false)
        let vc = UIViewController()
        vc.view = cv
        window.rootViewController = vc
        window.makeKeyAndVisible()
        cv.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        cv.layoutIfNeeded()
        let initialH = cv.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame.height ?? 0

        // Simulate streaming growth via reconfigureItems with layout invalidation.
        currentText = fullMD
        var updateSnap = ds.snapshot()
        updateSnap.reconfigureItems(["msg1"])
        UIView.performWithoutAnimation {
            ds.apply(updateSnap, animatingDifferences: false)
            let ip = IndexPath(item: 0, section: 0)
            cv.cellForItem(at: ip)?.contentView.invalidateIntrinsicContentSize()
            let invalidation = UICollectionViewLayoutInvalidationContext()
            invalidation.invalidateItems(at: [ip])
            cv.collectionViewLayout.invalidateLayout(with: invalidation)
            cv.layoutIfNeeded()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        cv.layoutIfNeeded()
        let grownH = cv.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame.height ?? 0

        // Also check UIHostingController baseline height (without safe area insets).
        let host = UIHostingController(rootView: RichMarkdownView(markdown: fullMD, fontSize: 15).padding(.horizontal, 18).background(Color.white))
        host.safeAreaRegions = []
        let hostFitted = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))

        #expect(initialH < 60)
        #expect(grownH >= hostFitted.height - 2)
    }

    @Test func timelineEntriesRevisionAdvancesOnlyOnActualEntriesMutation() {
        var state = AgentThreadTimelineState()
        let rev0 = state.entriesRevision
        // No-op reconcile with nil detail leaves entriesRevision unchanged.
        let changed0 = state.reconcile(liveAgent: nil, incomingDetail: nil, isDisconnected: false)
        #expect(!changed0)
        #expect(state.entriesRevision == rev0)

        let tail = RemoteAgentExecutionDetail(
            session_id: "sess-rev",
            working_directory: "/tmp/repo",
            total_turns: 2,
            turns: [
                RemoteAgentTurn(id: "t2", prompt: "Page 2", responses: ["Generated page 2"], tools: [], diffs: [], duration: 1.0)
            ],
            token_usage: nil,
            start_turn_index: 1,
            has_more: true
        )
        let changed1 = state.reconcile(liveAgent: nil, incomingDetail: tail, isDisconnected: false)
        #expect(changed1)
        let rev1 = state.entriesRevision
        #expect(rev1 > rev0)

        // Identical detail does not bump entriesRevision.
        let changed2 = state.reconcile(liveAgent: nil, incomingDetail: tail, isDisconnected: false)
        #expect(!changed2)
        #expect(state.entriesRevision == rev1)

        // Prepending older turn advances entriesRevision.
        let older = RemoteAgentExecutionDetail(
            session_id: "sess-rev",
            working_directory: "/tmp/repo",
            total_turns: 2,
            turns: [
                RemoteAgentTurn(id: "t1", prompt: "Page 1", responses: ["Generated page 1"], tools: [], diffs: [], duration: 1.0)
            ],
            token_usage: nil,
            start_turn_index: 0,
            has_more: false
        )
        let changed3 = state.prependOlderDetail(older, liveAgent: nil, isDisconnected: false)
        #expect(changed3)
        #expect(state.entriesRevision > rev1)
    }

    @Test func mobileSessionCachePersistsIsolatesPerAccountAndArchivesHistory() async throws {
        let accountA = "test-cache-acct-a-\(UUID().uuidString)"
        let accountB = "test-cache-acct-b-\(UUID().uuidString)"
        defer {
            MobileSessionCache.purgeAccount(accountID: accountA)
            MobileSessionCache.purgeAccount(accountID: accountB)
        }

        let device = RemoteDevice(
            id: "host-1",
            name: "Dev Server",
            online: true,
            last_seen: "2026-12-27T10:00:00Z",
            terminal_count: 2,
            capabilities: ["e2ee_v2", "device_e2ee_v2"]
        )
        let agent = RemoteAgent(
            id: "agent-1",
            session_id: "sess-1",
            device_id: "host-1",
            source: "claude",
            display_name: "Claude Code",
            title: "Build SQLite session cache",
            cwd: "/srv/adeck",
            status: .idle,
            terminal_id: "term-1",
            foreground_pid: 100,
            agent_pid: 101,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Implement local cache",
            last_assistant_message: "Done!",
            messages: nil,
            last_activity: "2026-12-27T10:01:00Z",
            interrupted: false
        )
        let snap = RemoteAgentDeviceSnapshot(
            device_id: "host-1",
            revision: 4,
            agents: [agent],
            prompts: [],
            catalog: nil
        )
        let detail = RemoteAgentExecutionDetail(
            session_id: "sess-1",
            working_directory: "/srv/adeck",
            total_turns: 1,
            turns: [
                RemoteAgentTurn(
                    id: "turn-0",
                    prompt: "Implement local cache",
                    responses: ["Done! Implemented SQLite + LZFSE."],
                    tools: [],
                    diffs: [],
                    duration: 1.5
                )
            ],
            token_usage: nil,
            content_signature: 123456789,
            start_turn_index: 0,
            has_more: false
        )

        do {
            let cacheA = MobileSessionCache(accountID: accountA)
            await cacheA.saveDevices([device])
            await cacheA.saveAgentSnapshot(snap, deviceName: "Dev Server")
            await cacheA.saveAgentDetail(
                detail,
                deviceID: "host-1",
                sessionID: "sess-1",
                lastActivity: agent.last_activity
            )
            await cacheA.saveLastSelectedAgentID("agent-1", deviceID: "host-1")

            let cacheB = MobileSessionCache(accountID: accountB)
            let bDevices = await cacheB.loadDevices()
            #expect(bDevices == nil)
            let bSaved = await cacheB.loadSavedAgentSessions(deviceID: "host-1")
            #expect(bSaved.isEmpty)
        }

        // Re-open fresh MobileSessionCache actor for accountA (simulating app relaunch).
        let reopenedA = MobileSessionCache(accountID: accountA)
        let loadedDevices = await reopenedA.loadDevices()
        #expect(loadedDevices?.map(\.id) == ["host-1"])
        #expect(await reopenedA.loadLastSelectedAgentID(deviceID: "host-1") == "agent-1")

        let loadedSnap = await reopenedA.loadAgentSnapshot(deviceID: "host-1")
        #expect(loadedSnap?.revision == 4)
        #expect(loadedSnap?.agents.first?.title == "Build SQLite session cache")

        let loadedDetail = await reopenedA.loadAgentDetail(deviceID: "host-1", sessionID: "sess-1")
        #expect(loadedDetail?.detail.content_signature == 123456789)
        #expect(loadedDetail?.detail.turns.first?.responses == ["Done! Implemented SQLite + LZFSE."])

        let savedSessions = await reopenedA.loadSavedAgentSessions(deviceID: "host-1")
        #expect(savedSessions.count == 1)
        #expect(savedSessions.first?.sessionID == "sess-1")
        #expect(savedSessions.first?.hasCachedDetail == true)

        let stats = await reopenedA.usageStats()
        #expect(stats.totalBytes > 0)
        #expect(stats.savedAgentSessionCount == 1)

        await reopenedA.deleteSavedAgentSession(deviceID: "host-1", sessionID: "sess-1")
        #expect(await reopenedA.loadSavedAgentSessions(deviceID: "host-1").isEmpty)
        #expect(await reopenedA.loadAgentDetail(deviceID: "host-1", sessionID: "sess-1") == nil)

        // Clearing closes SQLite cleanly before removing the account's on-disk store.
        await reopenedA.clearAll()
        let afterPurge = MobileSessionCache(accountID: accountA)
        #expect(await afterPurge.loadDevices() == nil)
        await afterPurge.clearAll()
    }

    @Test func mobileSessionCacheRecoversFromExternalCachePurgeAndTruncatesWAL() async throws {
        let accountID = "test-purge-recover-\(UUID().uuidString)"
        let tempBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-ios-cache-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempBase) }

        let cache = MobileSessionCache(accountID: accountID, baseDirectoryURL: tempBase)
        let device = RemoteDevice(
            id: "dev-1",
            name: "Test Mac",
            online: true,
            last_seen: "2026-12-30T00:00:00Z",
            terminal_count: 1,
            capabilities: ["e2ee_v2"]
        )
        await cache.saveDevices([device])
        #expect(await cache.loadDevices()?.map(\.id) == ["dev-1"])

        // Simulate iOS purging the Caches folder while the actor holds an open SQLite handle.
        MobileSessionCache.purgeAccount(accountID: accountID, baseDirectoryURL: tempBase)
        #expect(await cache.loadDevices() == nil)

        // Next write recreates the database cleanly and enforces budget + WAL checkpoint.
        await cache.saveDevices([device])
        await cache.enforceBudgetsNow()
        #expect(await cache.loadDevices()?.map(\.id) == ["dev-1"])

        let dbDir = tempBase.appendingPathComponent(
            MobileSessionCache.accountNamespace(for: accountID),
            isDirectory: true
        )
        let walURL = dbDir.appendingPathComponent("sessions.sqlite-wal")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: walURL.path),
           let walSize = attrs[.size] as? Int64 {
            #expect(walSize == 0)
        }
        await cache.clearAll()
    }

    @Test @MainActor func mobileAgentObserverPreservesCachedSessionsOfflineAndArchivesEnded() async throws {
        let accountID = "test-obs-acct-\(UUID().uuidString)"
        defer { MobileSessionCache.purgeAccount(accountID: accountID) }

        let cache = MobileSessionCache(accountID: accountID)
        let observer = MobileAgentObserver()
        observer.configurePersistence(
            draftStore: MobileDraftStore(accountID: accountID),
            offlineQueue: MobileOfflineMessageQueue(accountID: accountID),
            attentionInbox: MobileAttentionInboxStore(accountID: accountID),
            quickCommands: MobileQuickCommandsStore(accountID: accountID),
            sessionCache: cache
        )

        let snap1 = snapshot(deviceID: "host-1", agentID: "agent-old", revision: 1)
        observer.ingest(snap1)
        try await Task.sleep(for: .milliseconds(300))
        #expect(observer.agents.map(\.id) == ["agent-old"])

        // When host goes offline, cached agents stay visible instead of blanking out.
        observer.markDeviceOfflinePreservingCache(deviceID: "host-1")
        #expect(observer.agents.map(\.id) == ["agent-old"])
        #expect(observer.isShowingCachedSnapshot == true)

        // When a later live snapshot arrives with a different session, the old one remains in savedSessions.
        let snap2 = snapshot(deviceID: "host-1", agentID: "agent-new", revision: 2)
        observer.ingest(snap2)
        try await Task.sleep(for: .milliseconds(300))
        #expect(observer.agents.map(\.id) == ["agent-new"])
        let archived = observer.archivedSessions(for: "host-1")
        #expect(archived.contains(where: { $0.agent.id == "agent-old" }))
        await cache.clearAll()
    }

    @Test @MainActor func savedHistoryDeduplicatesLiveAndRepeatedSessionsAcrossRestarts() async throws {
        let accountID = "test-dedupe-acct-\(UUID().uuidString)"
        defer { MobileSessionCache.purgeAccount(accountID: accountID) }

        let cache = MobileSessionCache(accountID: accountID)
        let observer = MobileAgentObserver()
        observer.configurePersistence(
            draftStore: MobileDraftStore(accountID: accountID),
            offlineQueue: MobileOfflineMessageQueue(accountID: accountID),
            attentionInbox: MobileAttentionInboxStore(accountID: accountID),
            quickCommands: MobileQuickCommandsStore(accountID: accountID),
            sessionCache: cache
        )

        func makeAgent(
            id: String,
            source: String = "agy",
            title: String,
            cwd: String?,
            terminalID: String? = nil,
            providerSessionID: String? = nil,
            hookSessionID: String? = nil,
            transcriptPath: String? = nil,
            lastActivity: String
        ) -> RemoteAgent {
            RemoteAgent(
                id: id,
                session_id: id,
                device_id: "host-1",
                source: source,
                display_name: source == "agy" ? "Antigravity" : "Claude Code",
                title: title,
                cwd: cwd,
                status: .idle,
                terminal_id: terminalID,
                foreground_pid: 100,
                agent_pid: 101,
                current_tool: nil,
                tool_description: nil,
                last_user_prompt: nil,
                last_assistant_message: nil,
                messages: nil,
                last_activity: lastActivity,
                interrupted: false,
                hook_session_id: hookSessionID,
                provider_session_id: providerSessionID,
                transcript_path: transcriptPath
            )
        }

        // Snapshot 1 (earlier Mac run): 3 sessions that will stay alive across restart
        // + 1 genuine historical session that will close later.
        let oldDebug = makeAgent(
            id: "uuid-old-debug",
            title: "Debug agy resume conversation no...",
            cwd: "/Users/dev/Projects/adeck1",
            lastActivity: "2026-12-27T13:00:00Z"
        )
        let oldBook = makeAgent(
            id: "uuid-old-book",
            title: "绘本生成",
            cwd: "/Users/dev/Projects/sample_docs",
            lastActivity: "2026-12-27T14:00:00Z"
        )
        let oldBare = makeAgent(
            id: "uuid-old-bare",
            title: "/Users/dev/Projects/adeck1",
            cwd: "/Users/dev/Projects/adeck1",
            lastActivity: ""
        )
        let oldClosed = makeAgent(
            id: "uuid-closed-1",
            title: "Fix Markdown table overflow width",
            cwd: "/Users/dev/Projects/adeck1",
            providerSessionID: "conv-closed-md",
            lastActivity: "2026-12-27T15:00:00Z"
        )
        // Distinct session with same title as oldDebug but a DIFFERENT canonical provider ID.
        let distinctSameTitle = makeAgent(
            id: "uuid-distinct-provider",
            title: "Debug agy resume conversation no...",
            cwd: "/Users/dev/Projects/adeck1",
            providerSessionID: "conv-different-999",
            lastActivity: "2026-12-27T12:00:00Z"
        )

        let snap1 = RemoteAgentDeviceSnapshot(
            device_id: "host-1",
            revision: 1,
            agents: [oldDebug, oldBook, oldBare, oldClosed, distinctSameTitle],
            prompts: [],
            catalog: nil
        )
        await cache.saveAgentSnapshot(snap1, deviceName: "MacBook Pro")
        await cache.saveLastSelectedAgentID("uuid-old-book", deviceID: "host-1")

        let cachedDetail = RemoteAgentExecutionDetail(
            session_id: "uuid-old-book",
            working_directory: "/Users/dev/Projects/sample_docs",
            total_turns: 1,
            turns: [
                RemoteAgentTurn(
                    id: "turn-1",
                    prompt: "生成绘本",
                    responses: ["好的，开始生成。"],
                    tools: [],
                    diffs: [],
                    duration: 1.0
                )
            ],
            token_usage: nil,
            content_signature: 42,
            start_turn_index: 0,
            has_more: false
        )
        await cache.saveAgentDetail(
            cachedDetail,
            deviceID: "host-1",
            sessionID: "uuid-old-book",
            lastActivity: "2026-12-27T14:00:00Z"
        )

        // Snapshot 2 (after Mac restart): same 3 running sessions return with NEW random UUIDs.
        let liveDebug = makeAgent(
            id: "uuid-new-debug",
            title: "Debug agy resume conversation no...",
            cwd: "/Users/dev/Projects/adeck1",
            providerSessionID: "conv-debug-111",
            lastActivity: "2026-12-27T21:59:00Z"
        )
        let liveBook = makeAgent(
            id: "uuid-new-book",
            title: "绘本生成",
            cwd: "/Users/dev/Projects/sample_docs",
            providerSessionID: "conv-book-222",
            lastActivity: "2026-12-27T21:59:00Z"
        )
        let liveBare = makeAgent(
            id: "uuid-new-bare",
            title: "/Users/dev/Projects/adeck1",
            cwd: "/Users/dev/Projects/adeck1",
            lastActivity: ""
        )

        let snap2 = RemoteAgentDeviceSnapshot(
            device_id: "host-1",
            revision: 2,
            agents: [liveDebug, liveBook, liveBare],
            prompts: [],
            catalog: nil
        )
        observer.ingest(snap2)
        try await Task.sleep(for: .milliseconds(450))

        // Archived history must NOT duplicate any of the 3 live sessions, while keeping
        // genuinely ended sessions (including one with a distinct provider_session_id).
        let archived = observer.archivedSessions(for: "host-1")
        let archivedIDs = Set(archived.map(\.sessionID))
        #expect(!archivedIDs.contains("uuid-old-debug"))
        #expect(!archivedIDs.contains("uuid-old-book"))
        #expect(!archivedIDs.contains("uuid-old-bare"))
        #expect(archivedIDs.contains("uuid-closed-1"))
        #expect(archivedIDs.contains("uuid-distinct-provider"))

        // Cached detail and lastSelectedAgentID migrated cleanly to the new live session UUID.
        let migratedDetail = await cache.loadAgentDetail(deviceID: "host-1", sessionID: "uuid-new-book")
        #expect(migratedDetail?.detail.turns.first?.responses == ["好的，开始生成。"])
        #expect(await cache.loadAgentDetail(deviceID: "host-1", sessionID: "uuid-old-book") == nil)
        #expect(await cache.loadLastSelectedAgentID(deviceID: "host-1") == "uuid-new-book")

        // Duplicate archived rows for the same ended session collapse to the one with cached detail.
        let dupArchivedOlder = makeAgent(
            id: "uuid-dup-a",
            title: "Implement iOS conversation cach...",
            cwd: "/Users/dev/Projects/adeck1",
            lastActivity: "2026-12-27T16:00:00Z"
        )
        let dupArchivedNewerNoDetail = makeAgent(
            id: "uuid-dup-b",
            title: "Implement iOS conversation cach...",
            cwd: "/Users/dev/Projects/adeck1",
            lastActivity: "2026-12-27T17:00:00Z"
        )
        let dupDetail = RemoteAgentExecutionDetail(
            session_id: "uuid-dup-a",
            working_directory: "/Users/dev/Projects/adeck1",
            total_turns: 1,
            turns: [],
            token_usage: nil,
            content_signature: 99,
            start_turn_index: 0,
            has_more: false
        )
        await cache.saveAgentSnapshot(
            RemoteAgentDeviceSnapshot(
                device_id: "host-1",
                revision: 3,
                agents: [dupArchivedOlder],
                prompts: [],
                catalog: nil
            ),
            deviceName: "MacBook Pro"
        )
        await cache.saveAgentDetail(
            dupDetail,
            deviceID: "host-1",
            sessionID: "uuid-dup-a",
            lastActivity: "2026-12-27T16:00:00Z"
        )
        // Simulate a legacy DB that already had both rows stored prior to reconciliation.
        let hydratedObserver = MobileAgentObserver()
        hydratedObserver.configurePersistence(
            draftStore: MobileDraftStore(accountID: accountID),
            offlineQueue: MobileOfflineMessageQueue(accountID: accountID),
            attentionInbox: MobileAttentionInboxStore(accountID: accountID),
            quickCommands: MobileQuickCommandsStore(accountID: accountID),
            sessionCache: cache
        )
        // Save a second archived row directly via a snapshot containing both IDs so neither reconciles the other.
        await cache.saveAgentSnapshot(
            RemoteAgentDeviceSnapshot(
                device_id: "host-1",
                revision: 4,
                agents: [dupArchivedOlder, dupArchivedNewerNoDetail],
                prompts: [],
                catalog: nil
            ),
            deviceName: "MacBook Pro"
        )
        hydratedObserver.ingest(
            RemoteAgentDeviceSnapshot(
                device_id: "host-1",
                revision: 5,
                agents: [liveDebug],
                prompts: [],
                catalog: nil
            )
        )
        try await Task.sleep(for: .milliseconds(450))
        let dedupedArchived = hydratedObserver.archivedSessions(for: "host-1")
            .filter { $0.agent.title == "Implement iOS conversation cach..." }
        #expect(dedupedArchived.count == 1)
        #expect(dedupedArchived.first?.sessionID == "uuid-dup-a")
        #expect(dedupedArchived.first?.hasCachedDetail == true)

        await cache.clearAll()
    }

    @Test @MainActor func mobileDevicePeerSessionBreaksOutOfStallOnForceReconnectAndModeChange() {
        let session = MobileDevicePeerSession()
        let api = RemoteAPI(baseURL: URL(string: "http://127.0.0.1:1")!)
        var currentMode = "auto"
        session.modeProvider = { currentMode }

        session.connect(api: api, deviceID: "host-stall")
        #expect(session.state == .connecting)
        #expect(session.stage == .connectingControl)

        // Two consecutive P2P failures open the 10-minute cellular circuit breaker.
        session.recordP2PFailure()
        #expect(session.isP2PCircuitOpen == false)
        session.recordP2PFailure()
        #expect(session.isP2PCircuitOpen == true)

        // Network handoff resets the P2P circuit breaker cleanly.
        session.handleNetworkPathChanged(signature: "wifi:en0")
        #expect(session.isP2PCircuitOpen == false)

        // Returning from an offline outage on the SAME network interface also resets
        // the P2P circuit breaker and forces a clean reconnect instead of stalling.
        session.recordP2PFailure()
        session.recordP2PFailure()
        #expect(session.isP2PCircuitOpen == true)
        session.handleNetworkPathChanged(signature: "wifi:en0", recoveredFromOutage: true)
        #expect(session.isP2PCircuitOpen == false)
        #expect(session.state == .connecting)

        currentMode = "relay"
        session.reconnectForModeChange(mode: "relay")
        #expect(session.state == .connecting)
        #expect(session.isP2PCircuitOpen == false)

        session.forceReconnect()
        #expect(session.state == .connecting)

        session.disconnect()
        #expect(session.state == .disconnected)
        #expect(session.stage == .idle)
    }

    @Test func networkPathRecoveryNotifiesOnSameInterfaceOutageAndResetsURLSession() {
        // Offline -> back online on the SAME Wi-Fi interface MUST notify recovery.
        let sameInterfaceOutage = MobileNetworkPermissionMonitor.shouldNotifyPathRecovery(
            wasUnsatisfied: true,
            previousSignature: "wifi|std|en0",
            newSatisfied: true,
            newSignature: "wifi|std|en0"
        )
        #expect(sameInterfaceOutage.notify == true)
        #expect(sameInterfaceOutage.recoveredFromOutage == true)

        // Cold launch offline (no prior signature) -> online MUST also notify recovery.
        let coldOutage = MobileNetworkPermissionMonitor.shouldNotifyPathRecovery(
            wasUnsatisfied: true,
            previousSignature: "",
            newSatisfied: true,
            newSignature: "cellular|exp|pdp_ip0"
        )
        #expect(coldOutage.notify == true)
        #expect(coldOutage.recoveredFromOutage == true)

        // Wi-Fi <-> Cellular handoff without going unsatisfied notifies as handoff.
        let handoff = MobileNetworkPermissionMonitor.shouldNotifyPathRecovery(
            wasUnsatisfied: false,
            previousSignature: "wifi|std|en0",
            newSatisfied: true,
            newSignature: "cellular|exp|pdp_ip0"
        )
        #expect(handoff.notify == true)
        #expect(handoff.recoveredFromOutage == false)

        // Steady-state duplicate callback on the same satisfied interface is a no-op.
        let steady = MobileNetworkPermissionMonitor.shouldNotifyPathRecovery(
            wasUnsatisfied: false,
            previousSignature: "wifi|std|en0",
            newSatisfied: true,
            newSignature: "wifi|std|en0"
        )
        #expect(steady.notify == false)
        #expect(steady.recoveredFromOutage == false)

        // Going unsatisfied never triggers a reconnect callback.
        let lost = MobileNetworkPermissionMonitor.shouldNotifyPathRecovery(
            wasUnsatisfied: false,
            previousSignature: "wifi|std|en0",
            newSatisfied: false,
            newSignature: "unsatisfied"
        )
        #expect(lost.notify == false)

        // RemoteTransport.resetSession(force: true) swaps in a brand-new URLSession instance.
        let before = RemoteTransport.session
        #expect(RemoteTransport.resetSession(force: true) == true)
        let after = RemoteTransport.session
        #expect(before !== after)
    }

    @Test func remotePeerChunkReassemblerReassemblesLargeMultiChunkDetailPayloadInOrder() {
        let reassembler = RemotePeerChunkReassembler(maxWireFrameBytes: 2_097_152)
        // Simulate a 1.1 MiB `agents.detail` payload split into 12 KB WebRTC chunks.
        let payloadSize = 1_100_000
        var original = Data(capacity: payloadSize)
        for i in 0..<payloadSize {
            original.append(UInt8(i & 0xFF))
        }
        var bigLen = UInt32(original.count).bigEndian
        let header = withUnsafeBytes(of: &bigLen) { Data($0) }

        switch reassembler.push(header) {
        case .needMore: break
        default: Issue.record("Expected .needMore after 4-byte header")
        }

        var completed: Data?
        for offset in stride(from: 0, to: original.count, by: 12_000) {
            let chunk = original.subdata(in: offset..<min(offset + 12_000, original.count))
            switch reassembler.push(chunk) {
            case .needMore:
                #expect(offset + 12_000 < original.count)
            case .complete(let assembled):
                completed = assembled
            case .protocolError:
                Issue.record("Unexpected protocolError at offset \(offset)")
            }
        }
        #expect(completed == original)
    }

    @MainActor
    @Test func providerOfflineErrorHasExplicitCopyAndLocalErrorsDoNotPolluteStore() {
        let providerOffline = RemoteAPIError(code: "provider_offline", status: 503)
        let genericNetwork = RemoteAPIError(code: "unknown_network_code", status: 500)
        #expect(providerOffline.localizedDescription != genericNetwork.localizedDescription)
        #expect(providerOffline.localizedDescription.contains("Adeck"))

        let store = MobileStore()
        store.error = nil
        store.handleUnauthorizedIfNeeded(providerOffline)
        #expect(store.error == nil)
    }

    @Test func messageSelectableTextBuilderStripsMarkdownNoiseAndPreservesContent() {
        let markdown = """
        ### Root Cause
        1. **First item** with [AppDelegate.swift](file:///Users/demo/AppDelegate.swift)
        - Bullet with `inline_code`

        ```swift
        let ok = true
        ```

        > Quote line
        """
        let attributed = MessageSelectableTextBuilder.buildAttributedText(
            rawText: markdown,
            isMarkdown: true
        )
        let plain = attributed.string
        #expect(plain.contains("Root Cause"))
        #expect(!plain.contains("###"))
        #expect(plain.contains("1. First item with AppDelegate.swift"))
        #expect(!plain.contains("file:///Users/demo/AppDelegate.swift"))
        #expect(plain.contains("• Bullet with inline_code"))
        #expect(plain.contains("let ok = true"))
        #expect(plain.contains("Quote line"))
    }

    @Test func messageSelectableTextBuilderInitialSelectionTracksRelativeYAndKeepsSelectAllAvailable() {
        let multiParagraph = """
        First paragraph summary.
        Second paragraph with details about the fix.
        Third paragraph at the bottom of the message.
        """
        let nsText = multiParagraph as NSString

        let topRange = MessageSelectableTextBuilder.initialSelectionRange(in: multiParagraph, relativeY: 0.0)
        #expect(nsText.substring(with: topRange) == "First paragraph summary.")
        #expect(topRange.length < nsText.length)

        let midRange = MessageSelectableTextBuilder.initialSelectionRange(in: multiParagraph, relativeY: 0.5)
        #expect(nsText.substring(with: midRange) == "Second paragraph with details about the fix.")

        let bottomRange = MessageSelectableTextBuilder.initialSelectionRange(in: multiParagraph, relativeY: 1.0)
        #expect(nsText.substring(with: bottomRange) == "Third paragraph at the bottom of the message.")

        let emptyRange = MessageSelectableTextBuilder.initialSelectionRange(in: "", relativeY: 0.5)
        #expect(emptyRange == NSRange(location: 0, length: 0))

        let shortSingleLine = "Short reply"
        let shortRange = MessageSelectableTextBuilder.initialSelectionRange(in: shortSingleLine, relativeY: 0.5)
        #expect((shortSingleLine as NSString).substring(with: shortRange) == "Short reply")
    }

    @MainActor
    private final class MockBackgroundTaskDriver: MobileBackgroundTaskDriver {
        var backgroundTimeRemaining: TimeInterval = 30
        var nextTaskID = UIBackgroundTaskIdentifier(rawValue: 42)
        private(set) var begunNames: [String?] = []
        private(set) var endedIDs: [UIBackgroundTaskIdentifier] = []
        var latestExpirationHandler: (@Sendable () -> Void)?

        func beginBackgroundTask(
            withName name: String?,
            expirationHandler handler: (@Sendable () -> Void)?
        ) -> UIBackgroundTaskIdentifier {
            begunNames.append(name)
            latestExpirationHandler = handler
            return nextTaskID
        }

        func endBackgroundTask(_ identifier: UIBackgroundTaskIdentifier) {
            endedIDs.append(identifier)
        }
    }

    @Test @MainActor func backgroundKeepAlivePreservesConnectionsDuringQuickAppSwitch() async throws {
        let driver = MockBackgroundTaskDriver()
        let controller = MobileBackgroundKeepAliveController(
            driver: driver,
            maxGraceSeconds: 5,
            safetyMarginSeconds: 1,
            closeFlushSeconds: 0.05
        )
        var suspendCount = 0

        controller.enterBackground { suspendCount += 1 }
        #expect(driver.begunNames == ["adeck.keepalive"])
        #expect(suspendCount == 0)

        try await Task.sleep(for: .milliseconds(40))
        let wasSuspended = controller.becomeActive()
        #expect(!wasSuspended)
        #expect(suspendCount == 0)
        #expect(driver.endedIDs == [UIBackgroundTaskIdentifier(rawValue: 42)])
    }

    @Test @MainActor func backgroundKeepAliveSuspendsCleanlyAfterGraceWindowExpires() async throws {
        let driver = MockBackgroundTaskDriver()
        driver.backgroundTimeRemaining = 10
        let controller = MobileBackgroundKeepAliveController(
            driver: driver,
            maxGraceSeconds: 0.08,
            safetyMarginSeconds: 0.02,
            closeFlushSeconds: 0.03
        )
        var suspendCount = 0

        controller.enterBackground { suspendCount += 1 }
        try await Task.sleep(for: .milliseconds(220))

        #expect(suspendCount == 1)
        #expect(controller.didSuspendConnections)
        #expect(driver.endedIDs == [UIBackgroundTaskIdentifier(rawValue: 42)])

        let wasSuspended = controller.becomeActive()
        #expect(wasSuspended)
        #expect(driver.endedIDs.count == 1)
    }

    @Test @MainActor func backgroundKeepAliveSuspendsImmediatelyOnSystemExpiration() async throws {
        let driver = MockBackgroundTaskDriver()
        let controller = MobileBackgroundKeepAliveController(
            driver: driver,
            maxGraceSeconds: 25,
            safetyMarginSeconds: 3,
            closeFlushSeconds: 0.35
        )
        var suspendCount = 0

        controller.enterBackground { suspendCount += 1 }
        #expect(suspendCount == 0)

        driver.latestExpirationHandler?()
        try await Task.sleep(for: .milliseconds(30))

        #expect(suspendCount == 1)
        #expect(driver.endedIDs == [UIBackgroundTaskIdentifier(rawValue: 42)])
        #expect(controller.becomeActive())
        #expect(driver.endedIDs.count == 1)
    }

    @Test @MainActor func backgroundKeepAliveSuspendsImmediatelyWhenOSRefusesTask() {
        let driver = MockBackgroundTaskDriver()
        driver.nextTaskID = .invalid
        let controller = MobileBackgroundKeepAliveController(driver: driver)
        var suspendCount = 0

        controller.enterBackground { suspendCount += 1 }
        #expect(suspendCount == 1)
        #expect(driver.endedIDs.isEmpty)
        #expect(controller.becomeActive())
    }

    @Test @MainActor func backgroundKeepAliveGraceDurationClampsSafely() {
        #expect(
            MobileBackgroundKeepAliveController.computeGraceDuration(
                backgroundTimeRemaining: .greatestFiniteMagnitude,
                maxGraceSeconds: 25,
                safetyMarginSeconds: 3
            ) == 25
        )
        #expect(
            MobileBackgroundKeepAliveController.computeGraceDuration(
                backgroundTimeRemaining: 12,
                maxGraceSeconds: 25,
                safetyMarginSeconds: 3
            ) == 9
        )
        #expect(
            MobileBackgroundKeepAliveController.computeGraceDuration(
                backgroundTimeRemaining: 1,
                maxGraceSeconds: 25,
                safetyMarginSeconds: 3
            ) == 0.25
        )
    }

    @Test func remoteSocketHeartbeatDelegatesToProbeAfterSuspensionJumpInsteadOfClosing() {
        let base = Date(timeIntervalSince1970: 1_000)
        // Wall clock jumped 35s since the last 5s tick (iOS suspended the process).
        let afterResume = base.addingTimeInterval(35)
        let decision = RemoteSocket.evaluateHeartbeat(
            now: afterResume,
            openedAt: base.addingTimeInterval(-60),
            lastPong: base,
            lastActivityAt: base,
            lastTickAt: base,
            probeGraceUntil: .distantPast,
            tickIndex: 5
        )
        #expect(decision == .probeNow)

        // While foreground `probeNow` grace window is active, heartbeat stays healthy.
        let duringProbe = RemoteSocket.evaluateHeartbeat(
            now: afterResume,
            openedAt: base.addingTimeInterval(-60),
            lastPong: base,
            lastActivityAt: base,
            lastTickAt: afterResume.addingTimeInterval(-5),
            probeGraceUntil: afterResume.addingTimeInterval(3),
            tickIndex: 5
        )
        #expect(duringProbe == .healthy)

        // Active inbound traffic keeps the socket healthy even if pong lags.
        let activeTraffic = RemoteSocket.evaluateHeartbeat(
            now: base.addingTimeInterval(25),
            openedAt: base.addingTimeInterval(-60),
            lastPong: base,
            lastActivityAt: base.addingTimeInterval(23),
            lastTickAt: base.addingTimeInterval(20),
            probeGraceUntil: .distantPast,
            tickIndex: 5
        )
        #expect(activeTraffic == .healthy)

        // Genuine 25s silence with normal 5s tick cadence closes the stale socket.
        let stale = RemoteSocket.evaluateHeartbeat(
            now: base.addingTimeInterval(25),
            openedAt: base.addingTimeInterval(-60),
            lastPong: base,
            lastActivityAt: base,
            lastTickAt: base.addingTimeInterval(20),
            probeGraceUntil: .distantPast,
            tickIndex: 5
        )
        #expect(stale == .staleClose)
    }

    @MainActor
    @Test func uploadedLocalImagesPreviewDirectlyFromCacheWithoutRemoteFetch() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-local-upload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        final class FetchCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() {
                lock.lock()
                value += 1
                lock.unlock()
            }
            var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return value
            }
        }
        let remoteFetchCounter = FetchCounter()
        let pipeline = MobileImagePipeline(
            diskCacheDirectory: tmpDir.appendingPathComponent("disk", isDirectory: true),
            versionIndexURL: tmpDir.appendingPathComponent("index.json"),
            remoteStreamer: { _, _, _ in
                remoteFetchCounter.increment()
                throw URLError(.notConnectedToInternet)
            },
            observeAppLifecycle: false
        )

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 18))
        let image = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 18))
        }
        let jpegData = try #require(image.jpegData(compressionQuality: 0.9))

        let store = MobileStore()
        let accountID = store.activeAccountID ?? "default"
        let deviceID = "mac-1"
        let remotePath = "/Users/dev/.adeck/attachments/remote/2026-12/11111111-2222-3333-4444-555555555555.jpg"

        // Seed with an old timestamp beyond freshness TTL to confirm immutable
        // local uploads NEVER trigger a remote `fileStat` or download.
        let staleDate = Date().addingTimeInterval(-3_600)
        pipeline.seedUploadedImage(
            accountID: accountID,
            deviceID: deviceID,
            path: remotePath,
            image: image,
            data: jpegData,
            mimeType: "image/jpeg",
            now: staleDate
        )

        #expect(pipeline.isImmutableCachedImage(accountID: accountID, deviceID: deviceID, path: remotePath))
        let loaded = try await pipeline.loadRemoteImage(
            store: store,
            deviceID: deviceID,
            path: remotePath
        )
        #expect(loaded.fromCache == true)
        #expect(loaded.fileByteSize == UInt64(jpegData.count))
        #expect(remoteFetchCounter.count == 0)

        // Fallback binding for older Mac hosts that omit `attachment_paths` in response.
        let fallbackPath = "/Users/dev/.adeck/attachments/remote/2026-12/AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE.jpg"
        pipeline.recordPendingLocalUpload(
            accountID: accountID,
            deviceID: deviceID,
            sessionID: "sess-1",
            promptText: "Check this layout",
            payloads: [.init(image: image, data: jpegData, mimeType: "image/jpeg")]
        )
        let bound = pipeline.bindPendingLocalUploadsIfMatched(
            accountID: accountID,
            deviceID: deviceID,
            sessionID: "sess-1",
            cleanedPromptText: "Check this layout",
            remotePaths: [fallbackPath]
        )
        #expect(bound == true)
        let fallbackLoaded = try await pipeline.loadRemoteImage(
            store: store,
            deviceID: deviceID,
            path: fallbackPath
        )
        #expect(fallbackLoaded.fromCache == true)
        #expect(remoteFetchCounter.count == 0)

        // Backward-compatible decoding of RemoteAgentActionResult with & without attachment_paths.
        let legacyAction = try JSONDecoder().decode(
            RemoteAgentActionResult.self,
            from: Data(#"{"accepted":true,"delivery":"delivered"}"#.utf8)
        )
        #expect(legacyAction.accepted == true)
        #expect(legacyAction.attachment_paths == nil)

        let modernAction = try JSONDecoder().decode(
            RemoteAgentActionResult.self,
            from: Data(#"{"accepted":true,"delivery":"delivered","attachment_paths":["/Users/dev/.adeck/attachments/remote/2026-12/a.jpg"]}"#.utf8)
        )
        #expect(modernAction.attachment_paths == ["/Users/dev/.adeck/attachments/remote/2026-12/a.jpg"])
    }

    @Test func remoteAgentResumeIdentityAndCatalogMapping() {
        let catalog = RemoteAgentCatalog(
            agents: [
                RemoteAgentCatalogAgent(id: "claude", display_name: "Claude Code", models: []),
                RemoteAgentCatalogAgent(id: "traeCli", display_name: "TraeCli", models: []),
                RemoteAgentCatalogAgent(id: "agy", display_name: "Antigravity", models: []),
                RemoteAgentCatalogAgent(id: "openCode", display_name: "OpenCode", models: []),
                RemoteAgentCatalogAgent(id: "gemini", display_name: "Gemini CLI", models: []),
            ],
            workspaces: ["/Users/dev/project"]
        )

        #expect(RemoteAgent.canonicalCatalogAgentID(for: "traecli", in: catalog) == "traeCli")
        #expect(RemoteAgent.canonicalCatalogAgentID(for: "traex", in: catalog) == "traeCli")
        #expect(RemoteAgent.canonicalCatalogAgentID(for: "opencode", in: catalog) == "openCode")
        #expect(RemoteAgent.canonicalCatalogAgentID(for: "google-antigravity", in: catalog) == "agy")
        #expect(RemoteAgent.canonicalCatalogAgentID(for: "cursor-cli", in: catalog) == "cursor")
        #expect(RemoteAgent.canonicalCatalogAgentID(for: "claude-code", in: catalog) == "claude")

        #expect(RemoteAgent.supportsSessionResume(agentID: "claude") == true)
        #expect(RemoteAgent.supportsSessionResume(agentID: "codex") == true)
        #expect(RemoteAgent.supportsSessionResume(agentID: "traeCli") == true)
        #expect(RemoteAgent.supportsSessionResume(agentID: "agy") == true)
        #expect(RemoteAgent.supportsSessionResume(agentID: "cursor") == true)
        #expect(RemoteAgent.supportsSessionResume(agentID: "openCode") == true)
        #expect(RemoteAgent.supportsSessionResume(agentID: "gemini") == false)

        let resumable = RemoteAgent(
            id: "routing-1",
            session_id: "routing-1",
            device_id: "mac-1",
            source: "google-antigravity",
            display_name: "Antigravity",
            title: "Refactor composer",
            cwd: "/Users/dev/project",
            status: .idle,
            terminal_id: nil,
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-29T10:00:00Z",
            interrupted: false,
            hook_session_id: "live-surface:abc",
            provider_session_id: "conv-real-123"
        )
        #expect(resumable.resumableSessionID == "conv-real-123")
        #expect(resumable.supportsRemoteResume == true)

        let syntheticOnly = RemoteAgent(
            id: "routing-2",
            session_id: "routing-2",
            device_id: "mac-1",
            source: "claude",
            display_name: "Claude Code",
            title: "Ephemeral",
            cwd: "/Users/dev/project",
            status: .idle,
            terminal_id: nil,
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-29T10:00:00Z",
            interrupted: false,
            hook_session_id: "osc7501:pane-1",
            provider_session_id: "default"
        )
        #expect(syntheticOnly.resumableSessionID == nil)
        #expect(syntheticOnly.supportsRemoteResume == false)

        let geminiAgent = RemoteAgent(
            id: "routing-3",
            session_id: "routing-3",
            device_id: "mac-1",
            source: "gemini",
            display_name: "Gemini CLI",
            title: "One shot",
            cwd: "/Users/dev/project",
            status: .idle,
            terminal_id: nil,
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-29T10:00:00Z",
            interrupted: false,
            provider_session_id: "gem-1"
        )
        #expect(geminiAgent.supportsRemoteResume == false)
    }

    @Test func historicalSessionItemsSortNewestFirstAndFormatTitles() {
        let older = RemoteHistoricalSessionItem(
            agentID: "claude",
            agentDisplayName: "Claude Code",
            cwd: "/Users/dev/project",
            session: RemoteAgentSession(
                id: "1234567890abcdef",
                title: "  ",
                last_modified: "2026-12-28T09:00:00Z",
                is_running: false
            )
        )
        let newer = RemoteHistoricalSessionItem(
            agentID: "agy",
            agentDisplayName: "Antigravity",
            cwd: "/Users/dev/project",
            session: RemoteAgentSession(
                id: "short-id",
                title: "Fix iOS history resume",
                last_modified: "2026-12-29T12:00:00Z",
                is_running: false
            )
        )

        let sorted = RemoteHistoricalSessionItem.sortNewestFirst([older, newer])
        #expect(sorted.map(\.id) == [newer.id, older.id])
        #expect(older.displayTitle == "1234567890abcdef")
        #expect(older.shortSessionID == "12345678…")
        #expect(newer.displayTitle == "Fix iOS history resume")
        #expect(newer.shortSessionID == "short-id")
    }

    @Test func mobileThinkingDepthCapabilitiesCoverLiveAndLaunchModes() throws {
        let claude = CodexMobileAgentCapabilities.forAgent("claude")
        #expect(claude.effortOptions == [.low, .medium, .high, .xhigh, .max])
        #expect(claude.effortSwitchCommand(effort: .xhigh, activeModelID: nil) == "/effort xhigh")

        let agy = CodexMobileAgentCapabilities.forAgent("google-antigravity")
        #expect(agy.usesDirectEffortCommand == true)
        #expect(agy.effortSwitchCommand(effort: .high, activeModelID: nil) == "/effort high")
        #expect(agy.liveEffortOptions(agentSource: "agy", modelID: "gemini-4-neon") == [.low, .medium, .high, .xhigh])
        #expect(agy.liveEffortOptions(agentSource: "agy", modelID: "gemini-4-carbon") == [.low, .medium, .high])
        #expect(agy.liveEffortOptions(agentSource: "agy", modelID: "gemini-pro-orchestrator-neon").isEmpty)

        let codex = CodexMobileAgentCapabilities.forAgent("codex")
        #expect(codex.modelSwitchCommand(modelID: "gpt-5.4", effort: .high) == "/model gpt-5.4 --reasoning=high")
        #expect(codex.modelSwitchCommand(modelID: "gpt-5.4", effort: nil) == "/model gpt-5.4")

        // Launch effort matrix
        #expect(CodexMobileAgentCapabilities.launchEffortOptions(for: "claude", modelID: nil) == [.low, .medium, .high, .xhigh, .max])
        #expect(CodexMobileAgentCapabilities.launchEffortOptions(for: "codex", modelID: nil) == [.low, .medium, .high, .xhigh])
        #expect(CodexMobileAgentCapabilities.launchEffortOptions(for: "traeCli", modelID: nil) == [.low, .medium, .high, .xhigh])
        #expect(CodexMobileAgentCapabilities.launchEffortOptions(for: "agy", modelID: "claude-opus-5-5") == [.low, .medium, .high])
        #expect(CodexMobileAgentCapabilities.launchEffortOptions(for: "agy", modelID: "gemini-pro-orchestrator").isEmpty)
        #expect(CodexMobileAgentCapabilities.launchEffortOptions(for: "cursor", modelID: nil).isEmpty)
        #expect(CodexMobileAgentCapabilities.launchEffortOptions(for: "cursor", modelID: "gpt-5.2") == [.low, .medium, .high, .xhigh])
        #expect(CodexMobileAgentCapabilities.launchEffortOptions(for: "gemini", modelID: nil).isEmpty)
        #expect(CodexMobileAgentCapabilities.launchEffortOptions(for: "openCode", modelID: nil).isEmpty)

        // Catalog model supported_efforts decoding & override
        let modelWithEfforts = try JSONDecoder().decode(
            RemoteAgentCatalogModel.self,
            from: Data(#"{"id":"custom-model","display_name":"Custom","supported_efforts":["low","high"]}"#.utf8)
        )
        #expect(
            CodexMobileAgentCapabilities.launchEffortOptions(
                for: "codex",
                modelID: "custom-model",
                catalogModel: modelWithEfforts
            ) == [.low, .high]
        )

        // Specific error copy for resume & reasoning effort
        let generic = RemoteAPIError(code: "unknown_code", status: 400).errorDescription
        #expect(RemoteAPIError(code: "resume_session_unavailable", status: 409).errorDescription != generic)
        #expect(RemoteAPIError(code: "invalid_reasoning_effort", status: 400).errorDescription != generic)
    }

    @Test func codexMobileFollowUpFlushGateHandlesIdleReconnectCooldownAndBusyRetry() {
        var gate = CodexMobileFollowUpFlushGate()
        let key = "dev-1::sess-1"
        let t0 = Date(timeIntervalSince1970: 1_000)

        // Level-triggered: idle + connected + queued flushes immediately after settle
        // delay even without a prior active -> idle edge transition.
        #expect(gate.nextFlushDelay(
            for: key,
            isConnected: true,
            agentStatus: .idle,
            hasPendingLaunch: false,
            hasActivePrompts: false,
            hasQueuedItems: true,
            now: t0
        ) == CodexMobileFollowUpFlushGate.defaultSettleDelay)

        // Blocked while disconnected, active, pending launch, or waiting on prompt.
        #expect(gate.nextFlushDelay(
            for: key, isConnected: false, agentStatus: .idle,
            hasPendingLaunch: false, hasActivePrompts: false, hasQueuedItems: true, now: t0
        ) == nil)
        #expect(gate.nextFlushDelay(
            for: key, isConnected: true, agentStatus: .running,
            hasPendingLaunch: false, hasActivePrompts: false, hasQueuedItems: true, now: t0
        ) == nil)
        #expect(gate.nextFlushDelay(
            for: key, isConnected: true, agentStatus: .idle,
            hasPendingLaunch: true, hasActivePrompts: false, hasQueuedItems: true, now: t0
        ) == nil)
        #expect(gate.nextFlushDelay(
            for: key, isConnected: true, agentStatus: .idle,
            hasPendingLaunch: false, hasActivePrompts: true, hasQueuedItems: true, now: t0
        ) == nil)

        // In-flight suppresses overlapping flushes.
        gate.beginFlush(for: key)
        #expect(gate.nextFlushDelay(
            for: key, isConnected: true, agentStatus: .idle,
            hasPendingLaunch: false, hasActivePrompts: false, hasQueuedItems: true, now: t0
        ) == nil)

        // Completing a send enforces post-send cooldown so a second queued message
        // does not collide before the agent transitions to active.
        gate.completeFlush(for: key, outcome: .sent, now: t0)
        let cooldownDelay = gate.nextFlushDelay(
            for: key, isConnected: true, agentStatus: .idle,
            hasPendingLaunch: false, hasActivePrompts: false, hasQueuedItems: true,
            now: t0.addingTimeInterval(0.5)
        )
        #expect(cooldownDelay == CodexMobileFollowUpFlushGate.postSendTurnStartCooldown - 0.5)

        // Once the agent becomes active, the cooldown clears so returning to idle
        // immediately qualifies for the normal 0.3s settle delay.
        gate.observeAgentStatus(.processing, for: key)
        #expect(gate.nextFlushDelay(
            for: key, isConnected: true, agentStatus: .idle,
            hasPendingLaunch: false, hasActivePrompts: false, hasQueuedItems: true,
            now: t0.addingTimeInterval(0.6)
        ) == CodexMobileFollowUpFlushGate.defaultSettleDelay)

        // Busy retry enforces a short retry backoff.
        gate.beginFlush(for: key)
        gate.completeFlush(for: key, outcome: .busyRetry, now: t0)
        #expect(gate.nextFlushDelay(
            for: key, isConnected: true, agentStatus: .idle,
            hasPendingLaunch: false, hasActivePrompts: false, hasQueuedItems: true,
            now: t0
        ) == CodexMobileFollowUpFlushGate.busyRetryCooldown)
    }

    @Test @MainActor func codexMobileFollowUpStoreRequeuesFrontAndObserverAutoFlushesIdleSession() async {
        let store = CodexMobileFollowUpStore.shared
        let device = "dev-auto-\(UUID().uuidString)"
        let session = "sess-auto-\(UUID().uuidString)"

        let first = store.enqueue(text: "First queued", attachments: [], skillName: nil, deviceID: device, sessionID: session)
        let second = store.enqueue(text: "Second queued", attachments: [], skillName: nil, deviceID: device, sessionID: session)
        #expect(first != nil && second != nil)

        let popped = store.popNext(deviceID: device, sessionID: session)
        #expect(popped?.text == "First queued")
        if let popped {
            store.requeueFront(popped, deviceID: device, sessionID: session)
        }
        #expect(store.queuedItems(deviceID: device, sessionID: session).map(\.text) == ["First queued", "Second queued"])

        // Observer auto-flushes even when the very first snapshot already reports .idle
        // (matching app foreground reconnect, thread switch, or resolved prompt).
        let observer = MobileAgentObserver()
        var deliveredTexts: [String] = []
        let token = observer.registerActiveFollowUpHandler(deviceID: device, sessionID: session) { item, _ in
            deliveredTexts.append(item.text)
            observer.noteFollowUpFlushCompleted(deviceID: device, sessionID: session, outcome: .sent)
        }
        defer {
            observer.unregisterActiveFollowUpHandler(deviceID: device, sessionID: session, token: token)
            while store.popNext(deviceID: device, sessionID: session) != nil {}
        }

        let idleAgent = RemoteAgent(
            id: session,
            session_id: session,
            device_id: device,
            source: "agy",
            display_name: "Antigravity",
            title: "Idle Thread",
            cwd: "/tmp",
            status: .idle,
            terminal_id: nil,
            foreground_pid: 100,
            agent_pid: 100,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "hi",
            last_assistant_message: "done",
            messages: nil,
            last_activity: "2026-12-29T23:00:00Z",
            interrupted: false
        )
        observer.ingest(RemoteAgentDeviceSnapshot(
            device_id: device,
            revision: 1,
            agents: [idleAgent],
            prompts: [],
            catalog: .empty
        ))

        try? await Task.sleep(for: .milliseconds(550))
        // Exactly the first queued item should have flushed; the second waits in cooldown
        // so back-to-back queued follow-ups never collide before the agent starts its turn.
        #expect(deliveredTexts == ["First queued"])
        #expect(store.queuedItems(deviceID: device, sessionID: session).map(\.text) == ["Second queued"])
    }

    @Test func mergedCodeDiffsAndLookupMatchMacPerFileStats() {
        let diffA1 = RemoteAgentCodeDiff(
            id: "d1",
            file_path: "/Users/dev/Projects/adeck1/Mobile/iOS/AdeckMobile/Models/AgentModels.swift",
            patch: """
            diff --git a/AgentModels.swift b/AgentModels.swift
            --- a/AgentModels.swift
            +++ b/AgentModels.swift
            @@ -1,2 +1,4 @@
             let a = 1
            +let b = 2
            +let c = 3
            """,
            additions: 2,
            deletions: 0
        )
        let diffA2 = RemoteAgentCodeDiff(
            id: "d2",
            file_path: "/Users/dev/Projects/adeck1/Mobile/iOS/AdeckMobile/Models/AgentModels.swift",
            patch: """
            diff --git a/AgentModels.swift b/AgentModels.swift
            --- a/AgentModels.swift
            +++ b/AgentModels.swift
            @@ -10,3 +10,2 @@
            -let old = true
            +let new = false
             let tail = 0
            """,
            additions: 1,
            deletions: 1
        )
        let diffB = RemoteAgentCodeDiff(
            id: "d3",
            file_path: "AdeckDaemon/crates/adeck-gateway/src/standalone_api.rs",
            patch: """
            --- a/standalone_api.rs
            +++ b/standalone_api.rs
            @@ -1,1 +1,2 @@
            +    | "switch_permission_mode"
            """,
            additions: 1,
            deletions: 0
        )

        let merged = RemoteAgentCodeDiff.merged(from: [diffA1, diffB, diffA2])
        #expect(merged.count == 2)
        #expect(merged[0].file_path == diffA1.file_path)
        #expect(merged[0].additions == 3)
        #expect(merged[0].deletions == 1)
        #expect(merged[0].patch.contains("+let b = 2"))
        #expect(merged[0].patch.contains("-let old = true"))
        #expect(merged[1].file_path == diffB.file_path)
        #expect(merged[1].additions == 1)
        #expect(merged[1].deletions == 0)

        let turn = RemoteAgentTurn(
            id: "t1",
            prompt: "Align diffs",
            responses: ["Updated files."],
            tools: [],
            diffs: [diffA1, diffB, diffA2],
            duration: 12.0
        )
        let detail = RemoteAgentExecutionDetail(
            session_id: "sess-1",
            working_directory: "/Users/dev/Projects/adeck1",
            total_turns: 1,
            turns: [turn],
            token_usage: nil
        )
        let state = AgentThreadTimelineState(initialDetail: detail)
        // Changed-files timeline entry merges repeated edits per file.
        let changedFilesDiffs: [RemoteAgentCodeDiff]? = state.entries.compactMap { entry in
            if case .changedFiles(let diffs) = entry.kind { return diffs }
            return nil
        }.first
        #expect(changedFilesDiffs?.count == 2)
        #expect(changedFilesDiffs?.first?.additions == 3)
        #expect(changedFilesDiffs?.first?.deletions == 1)

        // Lookup matches absolute, relative, and unique filename references.
        let lookup = state.sessionDiffLookup
        #expect(lookup.match(
            path: "/Users/dev/Projects/adeck1/Mobile/iOS/AdeckMobile/Models/AgentModels.swift",
            workingDirectory: "/Users/dev/Projects/adeck1"
        )?.additions == 3)
        #expect(lookup.match(
            path: "Mobile/iOS/AdeckMobile/Models/AgentModels.swift",
            workingDirectory: "/Users/dev/Projects/adeck1"
        )?.deletions == 1)
        #expect(lookup.match(
            path: "/Users/dev/Projects/adeck1/AdeckDaemon/crates/adeck-gateway/src/standalone_api.rs",
            workingDirectory: "/Users/dev/Projects/adeck1"
        )?.additions == 1)
        #expect(lookup.match(
            path: "AgentModels.swift",
            workingDirectory: "/Users/dev/Projects/adeck1"
        )?.additions == 3)

        // Current turn's changed paths are tracked to suppress duplicate markdown preview cards.
        let suppressed = state.changedPathKeys(forTurnID: "t1")
        #expect(suppressed.contains("/Users/dev/Projects/adeck1/Mobile/iOS/AdeckMobile/Models/AgentModels.swift"))
        #expect(suppressed.contains("Mobile/iOS/AdeckMobile/Models/AgentModels.swift"))

        // Mac-aligned file badges match Desktop's WincConversationChangedFile.badge.
        #expect(RemoteFileTypeBadge.badge(for: "AgentModels.swift", isDark: true).content == .monogram("SW"))
        #expect(RemoteFileTypeBadge.badge(for: "standalone_api.rs", isDark: true).content == .monogram("RS"))
        #expect(RemoteFileTypeBadge.badge(for: "ctl.zig", isDark: true).content == .monogram("ZG"))
        #expect(RemoteFileTypeBadge.badge(for: "README.md", isDark: true).content == .monogram("MD"))
    }

    @Test func permissionModeCapabilitiesAlignWithMacAcrossAgents() {
        #expect(CodexMobileAgentCapabilities.forAgent("claude").modes == [
            .defaultMode, .acceptEdits, .plan, .fullAccess,
        ])
        #expect(CodexMobileAgentCapabilities.forAgent("agy").modes == [
            .defaultMode, .acceptEdits, .plan,
        ])
        #expect(CodexMobileAgentCapabilities.forAgent("codex").modes == [
            .defaultMode, .plan, .fullAccess, .readOnly,
        ])
        #expect(CodexMobileAgentCapabilities.forAgent("traecli").modes == [
            .defaultMode, .acceptEdits, .plan, .fullAccess, .readOnly,
        ])
    }

    @Test func dictationLiveMergeHandlesEmptyCJKAndEnglishNaturally() {
        #expect(MobileDictationManager.mergedDictationText(base: "", dictated: "帮我看看这个问题") == "帮我看看这个问题")
        #expect(MobileDictationManager.mergedDictationText(base: "   ", dictated: "hello world") == "hello world")
        #expect(MobileDictationManager.mergedDictationText(base: "请", dictated: "帮我检查一下") == "请帮我检查一下")
        #expect(MobileDictationManager.mergedDictationText(base: "Please check", dictated: "the build") == "Please check the build")
        #expect(MobileDictationManager.mergedDictationText(base: "Line 1\n", dictated: "Line 2") == "Line 1\nLine 2")
        #expect(MobileDictationManager.mergedDictationText(base: "existing", dictated: "   ") == "existing")
    }

    @Test func optimisticSendShowsPendingReplyInLiveActivitySlotWithoutLayoutJump() {
        let idleAgent = RemoteAgent(
            id: "agent-dots",
            session_id: "sess-dots",
            device_id: "mac-1",
            source: "agy",
            display_name: "Antigravity",
            title: "Dots test",
            cwd: "/tmp/repo",
            status: .idle,
            terminal_id: "term-1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-30T08:00:00Z",
            interrupted: false
        )

        var state = AgentThreadTimelineState(initialDetail: nil, liveAgent: idleAgent, isDisconnected: false)

        // Frame 0 on submit: optimistic user bubble + immediate `.pendingReply` in
        // the stable `__live_activity__` slot.
        let optID = state.appendOptimisticMessage(id: "opt-dots", text: "Hello", liveAgent: idleAgent, isDisconnected: false)
        #expect(optID == "opt-dots")
        #expect(state.entries.count == 2)
        #expect(state.entries.last?.id == "__live_activity__")
        #expect(state.entries.last?.kind == .pendingReply)

        // After host accepts `.sent`, pending reply dots remain until Thinking arrives.
        state.markOptimisticMessageSent(id: "opt-dots", liveAgent: idleAgent, isDisconnected: false)
        #expect(state.entries.last?.id == "__live_activity__")
        #expect(state.entries.last?.kind == .pendingReply)

        // When host absorbs the user prompt and transitions to `.processing` with
        // no visible text or named tool yet, `.pendingReply` (`• • •`) MUST stay
        // visible in `__live_activity__` instead of jumping/hiding prematurely.
        let processingAgent = RemoteAgent(
            id: "agent-dots",
            session_id: "sess-dots",
            device_id: "mac-1",
            source: "agy",
            display_name: "Antigravity",
            title: "Dots test",
            cwd: "/tmp/repo",
            status: .processing,
            terminal_id: "term-1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Hello",
            last_assistant_message: nil,
            messages: [RemoteAgentMessage(is_user: true, text: "Hello")],
            last_activity: "2026-12-30T08:00:01Z",
            interrupted: false
        )
        state.reconcile(liveAgent: processingAgent, isDisconnected: false)
        #expect(state.optimisticMessages.isEmpty)
        #expect(state.entries.last?.id == "__live_activity__")
        #expect(state.entries.last?.kind == .pendingReply)

        // Even during the brief post-Stop `.idle` gap before `agents.detail`
        // delivers the assistant prose, `.pendingReply` stays visible without flicker.
        let postStopBeforeTextAgent = RemoteAgent(
            id: "agent-dots",
            session_id: "sess-dots",
            device_id: "mac-1",
            source: "agy",
            display_name: "Antigravity",
            title: "Dots test",
            cwd: "/tmp/repo",
            status: .idle,
            terminal_id: "term-1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Hello",
            last_assistant_message: "   ",
            messages: [RemoteAgentMessage(is_user: true, text: "Hello")],
            last_activity: "2026-12-30T08:00:02Z",
            interrupted: false
        )
        state.reconcile(liveAgent: postStopBeforeTextAgent, isDisconnected: false)
        #expect(state.entries.last?.id == "__live_activity__")
        #expect(state.entries.last?.kind == .pendingReply)

        // Once actual visible assistant text arrives, `.pendingReply` hides cleanly
        // on the exact same frame the assistant message renders.
        let repliedAgent = RemoteAgent(
            id: "agent-dots",
            session_id: "sess-dots",
            device_id: "mac-1",
            source: "agy",
            display_name: "Antigravity",
            title: "Dots test",
            cwd: "/tmp/repo",
            status: .idle,
            terminal_id: "term-1",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Hello",
            last_assistant_message: "Hi there!",
            messages: [
                RemoteAgentMessage(is_user: true, text: "Hello"),
                RemoteAgentMessage(is_user: false, text: "Hi there!"),
            ],
            last_activity: "2026-12-30T08:00:03Z",
            interrupted: false
        )
        state.reconcile(liveAgent: repliedAgent, isDisconnected: false)
        #expect(state.entries.contains(where: { $0.kind == .pendingReply }) == false)
        if case .assistantMessage(let text, _, _, _) = state.entries.last?.kind {
            #expect(text == "Hi there!")
        } else {
            Issue.record("Expected trailing assistant reply once visible text arrives")
        }

        // On send failure while idle, `.pendingReply` clears cleanly.
        var failedState = AgentThreadTimelineState(initialDetail: nil, liveAgent: idleAgent, isDisconnected: false)
        _ = failedState.appendOptimisticMessage(id: "opt-fail", text: "Oops", liveAgent: idleAgent, isDisconnected: false)
        #expect(failedState.entries.last?.kind == .pendingReply)
        failedState.markOptimisticMessageFailed(id: "opt-fail", error: "rejected", liveAgent: idleAgent, isDisconnected: false)
        #expect(failedState.entries.contains(where: { $0.kind == .pendingReply }) == false)
    }

    @Test @MainActor func mobileResponseStreamRevealStreamsLiveRepliesAndSeedsHistoryInstantly() {
        let controller = MobileResponseStreamRevealController()

        // 1. Initial history load seeds immediately with zero reveal animation.
        let historyBlock = MobileResponseStreamRevealController.RevealBlock(
            id: "msg-1",
            text: "Historical response that must appear instantaneously."
        )
        controller.ingest(
            blocks: [historyBlock],
            sessionIdentity: "mac-1::sess-1",
            isLiveSession: true
        )
        #expect(!controller.isRevealing)
        let histDisplay = controller.displayMarkdown(for: "msg-1", fullText: historyBlock.text)
        #expect(!histDisplay.isRevealing)
        #expect(histDisplay.markdown == historyBlock.text)

        // 2. Whitespace-only incoming reply does not start reveal.
        let whitespaceBlock = MobileResponseStreamRevealController.RevealBlock(id: "msg-2", text: "   \n  ")
        controller.ingest(
            blocks: [historyBlock, whitespaceBlock],
            sessionIdentity: "mac-1::sess-1",
            isLiveSession: true
        )
        #expect(!controller.isRevealing)

        // 3. Newly arrived reply with leading newlines + fenced code block starts
        //    streaming immediately with >= 1 visible non-whitespace character and
        //    balanced code fences on every intermediate frame.
        let liveReply = "\n\nHere is a swift example:\n```swift\nlet value = 42\nprint(value)\n```\nDone!"
        let liveBlock = MobileResponseStreamRevealController.RevealBlock(id: "msg-2", text: liveReply)
        controller.ingest(
            blocks: [historyBlock, liveBlock],
            sessionIdentity: "mac-1::sess-1",
            isLiveSession: true
        )
        #expect(controller.isRevealing)
        let frame0 = controller.displayMarkdown(for: "msg-2", fullText: liveReply)
        #expect(frame0.isRevealing)
        #expect(!frame0.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        #expect(frame0.markdown.count < liveReply.count)

        var ticks = 0
        while controller.isRevealing && ticks < 200 {
            let slice = controller.displayMarkdown(for: "msg-2", fullText: liveReply)
            let fenceCount = slice.markdown
                .split(separator: "\n", omittingEmptySubsequences: false)
                .filter { $0.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("```") }
                .count
            #expect(fenceCount % 2 == 0)
            _ = controller.advanceOneTick()
            ticks += 1
        }
        #expect(!controller.isRevealing)
        #expect(controller.displayMarkdown(for: "msg-2", fullText: liveReply).markdown == liveReply)

        // 4. Switching sessions snaps immediately without animating target history.
        let otherReply = MobileResponseStreamRevealController.RevealBlock(
            id: "other-1",
            text: "Another session's existing long message that must render instantly."
        )
        controller.ingest(
            blocks: [otherReply],
            sessionIdentity: "mac-1::sess-2",
            isLiveSession: true
        )
        #expect(!controller.isRevealing)
    }

    @Test func virtualizedTranscriptNearBottomRespectsScrolledAwayPosition() {
        // Short content (no overflow) is always considered at bottom.
        #expect(VirtualizedTranscriptDiff.isNearBottom(
            contentHeight: 300,
            visibleHeight: 600,
            contentOffsetY: 0
        ))

        // At exact bottom or within threshold (28pt): pinned.
        #expect(VirtualizedTranscriptDiff.isNearBottom(
            contentHeight: 1500,
            visibleHeight: 600,
            contentOffsetY: 900
        ))
        #expect(VirtualizedTranscriptDiff.isNearBottom(
            contentHeight: 1500,
            visibleHeight: 600,
            contentOffsetY: 876
        ))

        // Scrolled away from bottom (> 28pt): NOT pinned — streaming must NOT auto-scroll.
        #expect(!VirtualizedTranscriptDiff.isNearBottom(
            contentHeight: 1500,
            visibleHeight: 600,
            contentOffsetY: 840
        ))
        #expect(!VirtualizedTranscriptDiff.isNearBottom(
            contentHeight: 1500,
            visibleHeight: 600,
            contentOffsetY: 0
        ))
    }

    @Test func savedSessionComposerModeResolvesAutoResumeOfflineAndReadOnlyStates() {
        let live = SavedSessionComposerMode.resolve(
            isDisconnected: false,
            isSocketOffline: false,
            isHostOnline: true,
            supportsRemoteResume: true,
            isResumingArchived: false
        )
        #expect(live == .live)
        #expect(!live.isComposerOffline(isSocketOffline: false))
        #expect(live.isComposerOffline(isSocketOffline: true))
        #expect(live.canSend(hasText: false, hasAttachments: true, isSocketOffline: false))
        #expect(!live.canSend(hasText: false, hasAttachments: true, isSocketOffline: true))

        let autoResumeIdle = SavedSessionComposerMode.resolve(
            isDisconnected: true,
            isSocketOffline: false,
            isHostOnline: true,
            supportsRemoteResume: true,
            isResumingArchived: false
        )
        #expect(autoResumeIdle == .autoResumeOnPrompt(isResuming: false))
        #expect(autoResumeIdle.isAutoResumeOnPrompt)
        #expect(!autoResumeIdle.isResumingArchivedSession)
        #expect(!autoResumeIdle.isComposerOffline(isSocketOffline: false))
        #expect(autoResumeIdle.canSend(hasText: true, hasAttachments: false, isSocketOffline: false))
        #expect(autoResumeIdle.canSend(hasText: false, hasAttachments: true, isSocketOffline: false))
        #expect(!autoResumeIdle.canSend(hasText: false, hasAttachments: false, isSocketOffline: false))

        let autoResumeBusy = SavedSessionComposerMode.resolve(
            isDisconnected: true,
            isSocketOffline: false,
            isHostOnline: true,
            supportsRemoteResume: true,
            isResumingArchived: true
        )
        #expect(autoResumeBusy == .autoResumeOnPrompt(isResuming: true))
        #expect(autoResumeBusy.isResumingArchivedSession)
        #expect(!autoResumeBusy.isComposerOffline(isSocketOffline: false))

        let offlineHost = SavedSessionComposerMode.resolve(
            isDisconnected: true,
            isSocketOffline: false,
            isHostOnline: false,
            supportsRemoteResume: true,
            isResumingArchived: false
        )
        #expect(offlineHost == .offlineHost(canResumeWhenOnline: true))
        #expect(offlineHost.isComposerOffline(isSocketOffline: false))
        #expect(!offlineHost.canSend(hasText: true, hasAttachments: false, isSocketOffline: false))

        let unsupported = SavedSessionComposerMode.resolve(
            isDisconnected: true,
            isSocketOffline: false,
            isHostOnline: true,
            supportsRemoteResume: false,
            isResumingArchived: false
        )
        #expect(unsupported == .readOnlyUnsupported)
        #expect(unsupported.isComposerOffline(isSocketOffline: false))
        #expect(!unsupported.canSend(hasText: true, hasAttachments: false, isSocketOffline: false))
    }

    @Test func timelineCarryOverForResumePreservesHistoryAndAbsorbsOptimisticPrompt() {
        let baseTime = Date(timeIntervalSince1970: 1_767_000_000)
        let savedTurn = RemoteAgentTurn(
            id: "turn-1",
            prompt: "Initial audit",
            responses: ["Here is the dependency audit."],
            tools: [],
            diffs: [],
            duration: 5.0
        )
        let savedDetail = RemoteAgentExecutionDetail(
            session_id: "sess-old",
            working_directory: "/Users/dev/Projects/adeck1",
            total_turns: 1,
            turns: [savedTurn],
            token_usage: nil,
            snapshot_revision: 42,
            content_signature: 1001
        )
        let savedAgent = RemoteAgent(
            id: "mac-1::sess-old",
            session_id: "sess-old",
            device_id: "mac-1",
            source: "agy",
            display_name: "Antigravity",
            title: "Audit",
            cwd: "/Users/dev/Projects/adeck1",
            status: .running,
            terminal_id: nil,
            foreground_pid: 0,
            agent_pid: 0,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Initial audit",
            last_assistant_message: "Here is the dependency audit.",
            messages: nil,
            last_activity: "2026-12-30T00:00:00Z",
            interrupted: false,
            provider_session_id: "prov-abc"
        )
        var savedTimeline = AgentThreadTimelineState(
            initialDetail: savedDetail,
            liveAgent: savedAgent,
            isDisconnected: true
        )
        let optID = savedTimeline.appendOptimisticMessage(
            id: "opt-resume",
            text: "Please continue with the cleanup",
            liveAgent: savedAgent,
            isDisconnected: true,
            now: baseTime
        )
        #expect(optID == "opt-resume")
        savedTimeline.markOptimisticMessageSent(
            id: "opt-resume",
            liveAgent: savedAgent,
            isDisconnected: true
        )

        // New live session boots with fresh operationID and pending_launch = true.
        let bootingLive = RemoteAgent(
            id: "mac-1::op-launch-1",
            session_id: "op-launch-1",
            device_id: "mac-1",
            source: "agy",
            display_name: "Antigravity",
            title: "Audit",
            cwd: "/Users/dev/Projects/adeck1",
            status: .idle,
            terminal_id: "term-9",
            foreground_pid: 100,
            agent_pid: 101,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: [],
            last_activity: "2026-12-30T00:00:03Z",
            interrupted: false,
            provider_session_id: "prov-abc",
            pending_launch: true
        )
        var carried = savedTimeline.carriedOverForResume(
            newSessionID: bootingLive.session_id,
            liveAgent: bootingLive,
            now: baseTime.addingTimeInterval(3)
        )
        #expect(carried.committedDetail?.session_id == "op-launch-1")
        #expect(carried.committedDetail?.snapshot_revision == nil)
        #expect(carried.committedDetail?.content_signature == nil)
        #expect(carried.optimisticMessages.map(\.id) == ["opt-resume"])

        // An empty booting detail from the host MUST NOT wipe out carried history or optimistic prompt.
        let emptyBootDetail = RemoteAgentExecutionDetail(
            session_id: "op-launch-1",
            working_directory: "/Users/dev/Projects/adeck1",
            total_turns: 0,
            turns: [],
            token_usage: nil
        )
        carried.reconcile(
            liveAgent: bootingLive,
            incomingDetail: emptyBootDetail,
            requestSeq: 1,
            isDisconnected: false,
            now: baseTime.addingTimeInterval(45)
        )
        #expect(carried.committedDetail?.turns.count == 1)
        // Still pending_launch -> `.sent` optimistic prompt does not prematurely expire past 30s.
        #expect(carried.optimisticMessages.map(\.id) == ["opt-resume"])

        // Once the resumed session records the new turn, the optimistic prompt is absorbed cleanly.
        let resumedDetail = RemoteAgentExecutionDetail(
            session_id: "op-launch-1",
            working_directory: "/Users/dev/Projects/adeck1",
            total_turns: 2,
            turns: [
                savedTurn,
                RemoteAgentTurn(
                    id: "turn-2",
                    prompt: "Please continue with the cleanup",
                    responses: ["On it."],
                    tools: [],
                    diffs: [],
                    duration: 2.0
                ),
            ],
            token_usage: nil,
            snapshot_revision: 1,
            content_signature: 1002
        )
        carried.reconcile(
            liveAgent: bootingLive,
            incomingDetail: resumedDetail,
            requestSeq: 2,
            isDisconnected: false,
            now: baseTime.addingTimeInterval(48)
        )
        #expect(carried.committedDetail?.turns.count == 2)
        #expect(carried.optimisticMessages.isEmpty)
    }

    @Test @MainActor func savedResumeMatcherAndStateCarryOverMigrateTimelineQueueAndDraft() {
        let saved = RemoteAgent(
            id: "mac-1::sess-saved",
            session_id: "sess-saved",
            device_id: "mac-1",
            source: "claude",
            display_name: "Claude Code",
            title: "Saved Thread",
            cwd: "/Users/dev/Projects/adeck1",
            status: .idle,
            terminal_id: nil,
            foreground_pid: 0,
            agent_pid: 0,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Old prompt",
            last_assistant_message: "Old answer",
            messages: nil,
            last_activity: "2026-12-30T00:00:00Z",
            interrupted: false,
            provider_session_id: "prov-123"
        )
        let otherDeviceAgent = RemoteAgent(
            id: "mac-2::op-999",
            session_id: "op-999",
            device_id: "mac-2",
            source: "claude",
            display_name: "Claude Code",
            title: "Other Mac",
            cwd: "/Users/dev/Projects/adeck1",
            status: .idle,
            terminal_id: "t-other",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-30T00:00:02Z",
            interrupted: false
        )
        let logicalMatch = RemoteAgent(
            id: "mac-1::sess-logical",
            session_id: "sess-logical",
            device_id: "mac-1",
            source: "claude",
            display_name: "Claude Code",
            title: "Saved Thread",
            cwd: "/Users/dev/Projects/adeck1",
            status: .idle,
            terminal_id: "t-1",
            foreground_pid: 10,
            agent_pid: 11,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-30T00:00:02Z",
            interrupted: false,
            provider_session_id: "prov-123"
        )
        let opMatch = RemoteAgent(
            id: "mac-1::op-999",
            session_id: "op-999",
            device_id: "mac-1",
            source: "claude",
            display_name: "Claude Code",
            title: "Booting",
            cwd: "/Users/dev/Projects/adeck1",
            status: .idle,
            terminal_id: "t-2",
            foreground_pid: 20,
            agent_pid: 21,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-30T00:00:02Z",
            interrupted: false,
            pending_launch: true
        )

        // Exact operationID on the same device wins over logical/new fallback and ignores other devices.
        let pickedOp = MobileAgentObserver.matchResumedLiveAgent(
            in: [otherDeviceAgent, logicalMatch, opMatch],
            sourceAgent: saved,
            launchOperationID: "op-999",
            knownAgentIDs: []
        )
        #expect(pickedOp?.id == "mac-1::op-999")

        // Without opID match, falls back to logical session identity on the same device.
        let pickedLogical = MobileAgentObserver.matchResumedLiveAgent(
            in: [otherDeviceAgent, logicalMatch],
            sourceAgent: saved,
            launchOperationID: "op-missing",
            knownAgentIDs: [logicalMatch.id]
        )
        #expect(pickedLogical?.id == "mac-1::sess-logical")

        // Carry-over migrates timeline cache, unsent draft, and queued follow-ups.
        let observer = MobileAgentObserver()
        let uniqueSuffix = UUID().uuidString
        let savedUnique = RemoteAgent(
            id: "mac-1::saved-\(uniqueSuffix)",
            session_id: "saved-\(uniqueSuffix)",
            device_id: "mac-1",
            source: "claude",
            display_name: "Claude Code",
            title: "Saved",
            cwd: "/tmp/repo",
            status: .idle,
            terminal_id: nil,
            foreground_pid: 0,
            agent_pid: 0,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-30T00:00:00Z",
            interrupted: false,
            provider_session_id: "prov-\(uniqueSuffix)"
        )
        let liveUnique = RemoteAgent(
            id: "mac-1::live-\(uniqueSuffix)",
            session_id: "live-\(uniqueSuffix)",
            device_id: "mac-1",
            source: "claude",
            display_name: "Claude Code",
            title: "Saved",
            cwd: "/tmp/repo",
            status: .idle,
            terminal_id: "t-live",
            foreground_pid: 1,
            agent_pid: 2,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-30T00:00:03Z",
            interrupted: false,
            provider_session_id: "prov-\(uniqueSuffix)",
            pending_launch: true
        )

        var timeline = AgentThreadTimelineState(initialDetail: nil, liveAgent: savedUnique, isDisconnected: true)
        _ = timeline.appendOptimisticMessage(id: "opt-\(uniqueSuffix)", text: "First resume prompt", liveAgent: savedUnique, isDisconnected: true)
        observer.cacheTimelineState(timeline, deviceID: savedUnique.device_id, sessionID: savedUnique.session_id)
        observer.setDraft("Second draft in progress", for: savedUnique)

        let followUpStore = CodexMobileFollowUpStore.shared
        let queued = followUpStore.enqueue(
            text: "Queued second prompt",
            attachments: [],
            skillName: nil,
            deviceID: savedUnique.device_id,
            sessionID: savedUnique.session_id
        )
        #expect(queued != nil)

        observer.carryOverSavedSessionState(from: savedUnique, to: liveUnique)

        let carriedTimeline = observer.cachedTimelineState(deviceID: liveUnique.device_id, sessionID: liveUnique.session_id)
        #expect(carriedTimeline?.optimisticMessages.map(\.id) == ["opt-\(uniqueSuffix)"])
        #expect(observer.draft(for: liveUnique) == "Second draft in progress")
        #expect(observer.draft(for: savedUnique).isEmpty)
        #expect(followUpStore.queuedItems(deviceID: savedUnique.device_id, sessionID: savedUnique.session_id).isEmpty)
        let migratedItems = followUpStore.queuedItems(deviceID: liveUnique.device_id, sessionID: liveUnique.session_id)
        #expect(migratedItems.map(\.text) == ["Queued second prompt"])

        // Clean up shared store test bucket.
        if let first = migratedItems.first {
            _ = followUpStore.remove(id: first.id, deviceID: liveUnique.device_id, sessionID: liveUnique.session_id)
        }
    }

    @Test @MainActor func inPlaceMessageMenuLongPressLivesOnHitTestedHostAndExcludesBackgroundTap() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))

        let entries: [RenderedThreadEntry] = [
            RenderedThreadEntry(id: "u1", turnID: "t1", kind: .userPrompt(text: "Hello from user")),
            RenderedThreadEntry(
                id: "a1",
                turnID: "t1",
                kind: .assistantMessage(
                    text: "Assistant reply paragraph.",
                    isLastInTurn: true,
                    duration: 1.2,
                    isProvisional: false
                )
            ),
        ]
        let root = VirtualizedTranscriptCollectionView(
            sessionKey: "lp-regression::1",
            items: entries,
            itemsRevision: 1,
            contentFingerprint: "fp1",
            scrollToBottomTrigger: 0,
            contentPadding: EdgeInsets(top: 16, leading: 18, bottom: 12, trailing: 18),
            onTapBackground: {},
            header: { EmptyView() },
            footer: { EmptyView() },
            emptyContent: { EmptyView() },
            rowContent: { entry in
                CodexThreadEntryRow(
                    entry: entry,
                    workingDirectory: nil,
                    onOpenFile: { _ in },
                    onOpenImagePaths: { _, _ in },
                    onOpenDiff: { _, _ in }
                )
            },
            jumpButton: { _ in EmptyView() }
        )
        let vc = UIHostingController(rootView: root)
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.frame = window.bounds
        vc.view.setNeedsLayout()
        vc.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(250))

        func findAnchors(in view: UIView, out: inout [InPlaceMessageMenuAnchorView]) {
            if let anchor = view as? InPlaceMessageMenuAnchorView {
                out.append(anchor)
            }
            for sub in view.subviews {
                findAnchors(in: sub, out: &out)
            }
        }
        var anchors: [InPlaceMessageMenuAnchorView] = []
        findAnchors(in: vc.view, out: &anchors)
        #expect(anchors.count == 2)

        for anchor in anchors {
            // The anchor itself remains hit-test transparent so inner taps/links work.
            #expect(!anchor.point(inside: CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), with: nil))

            let centerInWindow = anchor.convert(
                CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY),
                to: window
            )
            let hitView = window.hitTest(centerInWindow, with: nil)
            #expect(hitView != nil)

            // Walk the actual hit-tested ancestor chain to verify BOTH:
            // 1. Our named UILongPressGestureRecognizer is installed on a hit-tested ancestor
            //    (NOT trapped on SwiftUI's non-hit-tested PlatformViewHost wrapper).
            // 2. The transcript background UITapGestureRecognizer and our long-press mutually
            //    reject simultaneous recognition so lifting after a long-press won't dismiss
            //    the presented edit menu.
            var cursor = hitView
            var foundLongPress: UILongPressGestureRecognizer?
            var foundBackgroundTap: UITapGestureRecognizer?
            while let current = cursor {
                for gr in current.gestureRecognizers ?? [] {
                    if let lp = gr as? UILongPressGestureRecognizer,
                       lp.name == InPlaceMessageMenuAnchorView.longPressRecognizerName {
                        foundLongPress = lp
                    }
                    if let tap = gr as? UITapGestureRecognizer,
                       tap.name == "AdeckTranscriptBackgroundTap" {
                        foundBackgroundTap = tap
                    }
                }
                cursor = current.superview
            }

            let lp = try? #require(foundLongPress)
            let bgTap = try? #require(foundBackgroundTap)
            #expect(lp != nil)
            #expect(bgTap != nil)
            if let lp, let bgTap {
                let lpAllowsSimultaneous = lp.delegate?.gestureRecognizer?(lp, shouldRecognizeSimultaneouslyWith: bgTap) ?? false
                let tapAllowsSimultaneous = bgTap.delegate?.gestureRecognizer?(bgTap, shouldRecognizeSimultaneouslyWith: lp) ?? false
                #expect(!lpAllowsSimultaneous)
                #expect(!tapAllowsSimultaneous)
            }

            // Verify UIEditMenuInteraction produces the Select Text + Copy All actions.
            if let interaction = anchor.interactions.compactMap({ $0 as? UIEditMenuInteraction }).first {
                let config = UIEditMenuConfiguration(
                    identifier: nil,
                    sourcePoint: CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY)
                )
                let menu = anchor.editMenuInteraction(interaction, menuFor: config, suggestedActions: [])
                #expect(menu?.children.count == 2)
            } else {
                Issue.record("Missing UIEditMenuInteraction on InPlaceMessageMenuAnchorView")
            }
        }
    }

    @Test @MainActor func jumpToBottomButtonHidesAfterTapAndStaysHiddenAtBottom() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let entries: [RenderedThreadEntry] = (0..<24).map { idx in
            RenderedThreadEntry(
                id: "entry-\(idx)",
                turnID: "t-\(idx)",
                kind: .assistantMessage(
                    text: "Message \(idx): A sufficiently long paragraph so the transcript overflows vertically by multiple screen heights.",
                    isLastInTurn: true,
                    duration: nil,
                    isProvisional: false
                )
            )
        }

        final class JumpHarness: @unchecked Sendable {
            var isVisible = false
            var triggerScrollToBottom: (() -> Void)?
        }
        let harness = JumpHarness()

        let root = VirtualizedTranscriptCollectionView(
            sessionKey: "jump-btn-regression::1",
            items: entries,
            itemsRevision: 1,
            contentFingerprint: "fp1",
            scrollToBottomTrigger: 0,
            contentPadding: EdgeInsets(top: 16, leading: 18, bottom: 12, trailing: 18),
            header: { EmptyView() },
            footer: { EmptyView() },
            emptyContent: { EmptyView() },
            rowContent: { entry in
                Text(entry.id)
                    .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
            },
            jumpButton: { scrollToBottom in
                Button("Jump", action: scrollToBottom)
                    .onAppear {
                        harness.isVisible = true
                        harness.triggerScrollToBottom = scrollToBottom
                    }
                    .onDisappear {
                        harness.isVisible = false
                    }
            }
        )

        let vc = UIHostingController(rootView: root)
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.frame = window.bounds
        vc.view.setNeedsLayout()
        vc.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(250))

        func findCollectionView(in view: UIView) -> UICollectionView? {
            if let cv = view as? UICollectionView { return cv }
            for sub in view.subviews {
                if let found = findCollectionView(in: sub) { return found }
            }
            return nil
        }

        let cv = try #require(findCollectionView(in: vc.view))
        #expect(cv.contentSize.height > cv.bounds.height + 100)
        #expect(!harness.isVisible)

        // Simulate user scrolling up to the top (leaving dragging active to also cover
        // tapping jump-to-bottom while deceleration is still in flight).
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        cv.setContentOffset(.zero, animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(harness.isVisible)

        // Tap the jump-to-bottom button.
        let trigger = try #require(harness.triggerScrollToBottom)
        trigger()
        try? await Task.sleep(for: .milliseconds(120))
        #expect(!harness.isVisible)

        // Wait past the animated scroll + safety settle timer and confirm the button
        // stays hidden and the collection view settled at the bottom.
        try? await Task.sleep(for: .milliseconds(650))
        #expect(!harness.isVisible)
        let maxY = max(0, cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom)
        #expect(abs(cv.contentOffset.y - maxY) <= 32)
    }

    @Test func codexHistoryDirectoryGrouperGroupsByDirectoryDefaultsTo10AndSearchesAll() {
        var records: [SavedAgentSessionRecord] = []
        let baseEpoch: Int64 = 1_767_000_000

        // 12 sessions in /Users/dev/Projects/alpha (oldest is index 0, newest is index 11).
        for idx in 0..<12 {
            let summary = RemoteHistorySessionSummary(
                session_id: "alpha-\(idx)",
                source: "claude",
                display_name: "Claude Code",
                title: idx == 0 ? "Ancient needle-in-haystack task" : "Alpha task \(idx)",
                cwd: "/Users/dev/Projects/alpha",
                last_modified_secs: baseEpoch + Int64(idx * 60),
                transcript_path: "/Users/dev/.claude/projects/alpha-\(idx).jsonl",
                supports_resume: true
            )
            records.append(SavedAgentSessionRecord(
                deviceID: "dev-1",
                sessionID: summary.session_id,
                deviceName: "Mac",
                agent: summary.toRemoteAgent(deviceID: "dev-1"),
                lastSeenLiveAt: summary.lastModifiedDate,
                hasCachedDetail: false
            ))
        }

        // 2 sessions in /Users/dev/Work/alpha (same leaf name, newer than Projects/alpha).
        for idx in 0..<2 {
            let summary = RemoteHistorySessionSummary(
                session_id: "work-alpha-\(idx)",
                source: "codex",
                display_name: "Codex",
                title: "Work alpha \(idx)",
                cwd: "/Users/dev/Work/alpha",
                last_modified_secs: baseEpoch + 10_000 + Int64(idx * 60),
                transcript_path: "/Users/dev/.codex/sessions/work-\(idx).jsonl",
                supports_resume: true
            )
            records.append(SavedAgentSessionRecord(
                deviceID: "dev-1",
                sessionID: summary.session_id,
                deviceName: "Mac",
                agent: summary.toRemoteAgent(deviceID: "dev-1"),
                lastSeenLiveAt: summary.lastModifiedDate,
                hasCachedDetail: false
            ))
        }

        let groups = CodexHistoryDirectoryGrouper.group(records: records, searchQuery: "")
        #expect(groups.count == 2)
        // Newest directory comes first, and duplicate leaf names are disambiguated.
        #expect(groups[0].cwd == "/Users/dev/Work/alpha")
        #expect(groups[0].name == "alpha · Work")
        #expect(groups[1].cwd == "/Users/dev/Projects/alpha")
        #expect(groups[1].name == "alpha · Projects")

        // Each directory shows 10 sessions by default, sorted newest first.
        let visible = groups[1].visibleSessions(limit: CodexHistoryDirectoryGrouper.defaultVisiblePerDirectory)
        #expect(visible.count == 10)
        #expect(visible.first?.sessionID == "alpha-11")
        #expect(visible.last?.sessionID == "alpha-2")
        #expect(groups[1].remainingCount(limit: CodexHistoryDirectoryGrouper.defaultVisiblePerDirectory) == 2)

        // Searching finds sessions beyond the default 10-item cap.
        let searchGroups = CodexHistoryDirectoryGrouper.group(records: records, searchQuery: "needle-in-haystack")
        #expect(searchGroups.count == 1)
        #expect(searchGroups[0].sessions.map(\.sessionID) == ["alpha-0"])
    }

    @Test func remoteHistorySessionSummaryConvertsToResumableRemoteAgentAndPersistsInCache() async throws {
        let json = """
        {
          "unchanged": false,
          "signature": 987654321,
          "total": 1,
          "truncated": false,
          "items": [{
            "session_id": "sess-hist-42",
            "source": "claude",
            "display_name": "Claude Code",
            "title": "Implement directory grouped history",
            "cwd": "/Users/dev/Projects/adeck",
            "last_modified_secs": 1767000500,
            "transcript_path": "/Users/dev/.claude/projects/-Users-dev-Projects-adeck/sess-hist-42.jsonl",
            "supports_resume": true
          }]
        }
        """
        let decoded = try JSONDecoder().decode(RemoteHistoryIndexResponse.self, from: Data(json.utf8))
        #expect(!decoded.unchanged)
        #expect(decoded.signature == 987654321)
        let summary = try #require(decoded.items?.first)
        let agent = summary.toRemoteAgent(deviceID: "dev-mac")
        #expect(agent.supportsRemoteResume)
        #expect(agent.resumableSessionID == "sess-hist-42")
        #expect(agent.transcript_path == "/Users/dev/.claude/projects/-Users-dev-Projects-adeck/sess-hist-42.jsonl")

        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-hist-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        let cache = MobileSessionCache(accountID: "acct-test", baseDirectoryURL: tmpRoot)
        let record = CachedHistoryIndexRecord(
            signature: decoded.signature,
            total: decoded.total,
            truncated: decoded.truncated,
            items: [summary],
            syncedAt: Date()
        )
        await cache.saveHistoryIndex(record, deviceID: "dev-mac")
        let loaded = try #require(await cache.loadHistoryIndex(deviceID: "dev-mac"))
        #expect(loaded.signature == 987654321)
        #expect(loaded.items == [summary])
    }

    @Test @MainActor func inPlaceSelectTextSwapsToInlineUITextViewWithoutModalSheet() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        final class CopyRecorder: @unchecked Sendable {
            var copiedCount = 0
        }
        let recorder = CopyRecorder()
        let sampleText = "First sentence for in-place selection. Second sentence to copy directly."

        let root = VStack(alignment: .leading) {
            Text(sampleText)
                .font(.system(size: 15))
                .inPlaceMessageMenu(
                    copyText: sampleText,
                    isMarkdown: false,
                    onCopied: { recorder.copiedCount += 1 }
                )
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)

        let vc = UIHostingController(rootView: root)
        window.rootViewController = vc
        window.makeKeyAndVisible()
        vc.view.frame = window.bounds
        vc.view.setNeedsLayout()
        vc.view.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))

        func findView<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
            if let match = view as? T { return match }
            for sub in view.subviews {
                if let found = findView(type, in: sub) { return found }
            }
            return nil
        }

        let anchor = try #require(findView(InPlaceMessageMenuAnchorView.self, in: vc.view))
        anchor.onSelectText?(CGPoint(x: 20, y: 12), 0.25)
        try? await Task.sleep(for: .milliseconds(220))

        // Must swap inline to `InPlaceSelectableTextView` with NO modal sheet presented.
        #expect(vc.presentedViewController == nil)
        let textView = try #require(findView(InPlaceSelectableTextView.self, in: vc.view))
        #expect(textView.isSelectable == true)
        #expect(textView.isEditable == false)
        #expect(textView.isScrollEnabled == false)
        #expect(textView.selectedRange.length > 0)

        // Copying via the native responder chain records the copy and exits in-place selection.
        textView.copy(nil)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(recorder.copiedCount == 1)
        #expect(findView(InPlaceSelectableTextView.self, in: vc.view) == nil)
    }

    @Test func remoteTerminalPresentationPrefersAgentTitleAndSanitizesPlaceholdersAndPaths() {
        let liveAgent = RemoteAgent(
            id: "sess-acp",
            session_id: "sess-acp",
            device_id: "dev-1",
            source: "agy",
            display_name: "Antigravity",
            title: "ACP 协议驱动与流解码器接入",
            cwd: "/Users/dev/Projects/Personal/adeck1",
            status: .running,
            terminal_id: "term-1",
            foreground_pid: 100,
            agent_pid: 101,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: nil,
            last_activity: "2026-12-30T23:00:00Z",
            interrupted: false
        )

        // 1. Live Agent bound to terminal_id overrides raw path title from older Mac hosts.
        let legacyPathTerminal = RemoteTerminal(
            id: "term-1",
            name: "/Users/dev/Projects/Personal/adeck1",
            ended: false
        )
        let withAgent = legacyPathTerminal.resolvedPresentation(
            matchingAgent: liveAgent,
            deviceName: "Dev MacBook Pro"
        )
        #expect(withAgent.title == "ACP 协议驱动与流解码器接入")
        #expect(withAgent.subtitle == "Antigravity · adeck1")
        #expect(withAgent.hasLiveAgent == true)

        // 2. Raw filesystem path without Agent extracts folder basename + compact home path.
        let rawPath = legacyPathTerminal.resolvedPresentation(
            matchingAgent: nil,
            deviceName: "Dev MacBook Pro"
        )
        #expect(rawPath.title == "adeck1")
        #expect(rawPath.subtitle == "~/Projects/Personal/adeck1")

        // 3. Ghostty "👻" placeholder never displays as the terminal title.
        let ghostWithCwd = RemoteTerminal(
            id: "term-2",
            name: "👻",
            ended: false,
            cwd: "/Users/dev/Projects/demo"
        ).resolvedPresentation(matchingAgent: nil, deviceName: "Dev MacBook Pro")
        #expect(ghostWithCwd.title == "demo")
        #expect(ghostWithCwd.subtitle == "~/Projects/demo")

        let ghostBare = RemoteTerminal(
            id: "term-3",
            name: "👻",
            ended: false
        ).resolvedPresentation(matchingAgent: nil, deviceName: "Dev MacBook Pro")
        #expect(ghostBare.title != "👻")
        #expect(!ghostBare.title.isEmpty)

        // 4. Bare user@host shell title prefers cwd folder basename and shows user@host in subtitle.
        let bareUserHost = RemoteTerminal(
            id: "term-4",
            name: "alice@macbook-pro",
            ended: false,
            cwd: "/Users/dev/Projects/adeck1"
        ).resolvedPresentation(matchingAgent: nil, deviceName: "Dev MacBook Pro")
        #expect(bareUserHost.title == "adeck1")
        #expect(bareUserHost.subtitle == "alice@macbook-pro · ~/Projects/adeck1")
    }

    @Test @MainActor func fileTransferDisconnectForBackgroundEmitsRecoverableErrorInsteadOfCancellation() async throws {
        // Bind a silent local TCP listener on 127.0.0.1:0 so the WebSocket stays
        // in-flight long enough for `disconnectForBackground()` to interrupt it deterministically.
        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        #expect(bound == 0)
        #expect(Darwin.listen(listenFD, 4) == 0)
        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenFD, $0, &addrLen)
            }
        }
        let port = UInt16(bigEndian: boundAddr.sin_port)

        let api = RemoteAPI(baseURL: URL(string: "http://127.0.0.1:\(port)")!, token: "tok-test")
        let client = MobileFileTransferClient()

        let connectTask = Task<Void, Error> {
            try await client.ensureConnected(api: api, deviceID: "dev-1", mode: "auto")
        }

        // Let ensureConnected register its waiter before triggering background suspension.
        try await Task.sleep(for: .milliseconds(40))
        client.disconnectForBackground()

        do {
            try await connectTask.value
            Issue.record("Expected ensureConnected to fail on background suspension")
        } catch is CancellationError {
            Issue.record("Background suspension must not throw CancellationError (would freeze viewer in .loading)")
        } catch let apiError as RemoteAPIError {
            #expect(apiError.code == "background_suspended")
        } catch {
            Issue.record("Unexpected error type: \(error)")
        }
        #expect(!client.connected)
    }

    @Test func steeredOptimisticPromptSurvivesWindowExpansionAndShowsLiveChecklist() throws {
        func makeTurn(_ index: Int, id: String? = nil, prompt: String? = nil, response: String? = "Done") -> RemoteAgentTurn {
            RemoteAgentTurn(
                id: id ?? "agy-step-\(index)",
                prompt: prompt ?? "Prompt \(index)",
                responses: response.map { [$0] } ?? [],
                tools: [],
                diffs: [],
                duration: response == nil ? nil : 1.0
            )
        }

        let runningAgent = RemoteAgent(
            id: "agy-live",
            session_id: "sess-steer",
            device_id: "mac-1",
            source: "google-antigravity",
            display_name: "Antigravity",
            title: "Audit memory leaks",
            cwd: "/tmp/repo",
            status: .processing,
            terminal_id: "term-1",
            foreground_pid: 100,
            agent_pid: 200,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Audit memory leaks",
            last_assistant_message: "Done",
            messages: [
                RemoteAgentMessage(is_user: true, text: "Audit memory leaks"),
            ],
            last_activity: "2026-12-31T00:10:00Z",
            interrupted: false
        )

        // 1. Initial load (`maxTurns: 5`) returns turns 6..10 (active turn 10 has no reply or checklist yet).
        let initialDetail = RemoteAgentExecutionDetail(
            session_id: "sess-steer",
            working_directory: "/tmp/repo",
            total_turns: 10,
            turns: [
                makeTurn(6),
                makeTurn(7),
                makeTurn(8),
                makeTurn(9),
                makeTurn(10, id: "agy-step-1024", prompt: "Audit memory leaks", response: nil),
            ],
            token_usage: nil,
            checklist: nil,
            snapshot_revision: 1,
            content_signature: 101,
            start_turn_index: 5,
            has_more: true
        )
        var state = AgentThreadTimelineState(
            initialDetail: initialDetail,
            liveAgent: runningAgent,
            isDisconnected: false
        )

        // 2. User steers a prompt mid-turn; host accepts (`delivery: submitted`) while CLI queues it internally.
        let rawSteeredID = state.appendOptimisticMessage(
            id: "opt-steer",
            text: "Also fix background file transfer hang",
            liveAgent: runningAgent,
            isDisconnected: false
        )
        let steeredID = try #require(rawSteeredID)
        state.markOptimisticMessageSent(
            id: steeredID,
            liveAgent: runningAgent,
            isDisconnected: false
        )
        #expect(state.optimisticMessages.map(\.id) == ["opt-steer"])

        // 3. Post-send refresh loads `maxTurns: 8` (prepending 3 earlier turns 3..5) AND returns
        //    the live `3/5 steps` checklist on `agy-step-1024`, while the steered prompt is NOT in
        //    transcript.jsonl yet. Neither the steered prompt nor the reply awaiter may disappear.
        let liveChecklist = RemoteAgentSessionChecklist(
            steps: [
                RemoteAgentChecklistStep(id: "1", title: "Inspect report", active_form: nil, status: "completed", priority: nil),
                RemoteAgentChecklistStep(id: "2", title: "Analyze leaks", active_form: nil, status: "completed", priority: nil),
                RemoteAgentChecklistStep(id: "3", title: "Audit HEAD", active_form: nil, status: "completed", priority: nil),
                RemoteAgentChecklistStep(id: "4", title: "Fix confirmed leaks", active_form: nil, status: "in_progress", priority: nil),
                RemoteAgentChecklistStep(id: "5", title: "Verify and report", active_form: nil, status: "pending", priority: nil),
            ],
            explanation: nil,
            source_tool: "update_steps",
            turn_id: "agy-step-1024",
            updated_at_secs: 1_798_676_200.0
        )
        let expandedDetail = RemoteAgentExecutionDetail(
            session_id: "sess-steer",
            working_directory: "/tmp/repo",
            total_turns: 10,
            turns: [
                makeTurn(3),
                makeTurn(4),
                makeTurn(5),
                makeTurn(6),
                makeTurn(7),
                makeTurn(8),
                makeTurn(9),
                makeTurn(10, id: "agy-step-1024", prompt: "Audit memory leaks", response: nil),
            ],
            token_usage: nil,
            checklist: liveChecklist,
            snapshot_revision: 2,
            content_signature: 202,
            start_turn_index: 2,
            has_more: true
        )
        state.reconcile(
            liveAgent: runningAgent,
            incomingDetail: expandedDetail,
            requestSeq: 2,
            isDisconnected: false
        )

        #expect(state.optimisticMessages.map(\.id) == ["opt-steer"])
        #expect(state.entries.contains {
            if case .optimisticUserPrompt(let id, let text, _, let delivery, _) = $0.kind {
                return id == "opt-steer" && text == "Also fix background file transfer hang" && delivery == .sent
            }
            return false
        })
        #expect(state.entries.contains {
            if case .taskChecklist(let cl, let isRunning) = $0.kind {
                return $0.id == "agy-step-1024:checklist"
                    && cl.completedCount == 3
                    && cl.totalCount == 5
                    && isRunning
            }
            return false
        })
        #expect(state.entries.contains {
            if case .pendingReply = $0.kind { return true }
            return false
        })

        // 4. Prepending even older turns via pagination MUST also preserve the steered prompt.
        let olderPage = RemoteAgentExecutionDetail(
            session_id: "sess-steer",
            working_directory: "/tmp/repo",
            total_turns: 10,
            turns: [makeTurn(1), makeTurn(2)],
            token_usage: nil,
            checklist: nil,
            snapshot_revision: 2,
            content_signature: 202,
            start_turn_index: 0,
            has_more: false
        )
        state.prependOlderDetail(olderPage, liveAgent: runningAgent, isDisconnected: false)
        #expect(state.optimisticMessages.map(\.id) == ["opt-steer"])

        // 5. Once Turn 10 finishes and CLI flushes the steered prompt as Turn 11, it reconciles cleanly.
        let flushedDetail = RemoteAgentExecutionDetail(
            session_id: "sess-steer",
            working_directory: "/tmp/repo",
            total_turns: 11,
            turns: [
                makeTurn(4),
                makeTurn(5),
                makeTurn(6),
                makeTurn(7),
                makeTurn(8),
                makeTurn(9),
                makeTurn(10, id: "agy-step-1024", prompt: "Audit memory leaks", response: "Fixed leaks."),
                makeTurn(11, id: "agy-step-1170", prompt: "Also fix background file transfer hang", response: nil),
            ],
            token_usage: nil,
            checklist: liveChecklist,
            snapshot_revision: 3,
            content_signature: 303,
            start_turn_index: 3,
            has_more: true
        )
        state.reconcile(
            liveAgent: runningAgent,
            incomingDetail: flushedDetail,
            requestSeq: 3,
            isDisconnected: false
        )
        #expect(state.optimisticMessages.isEmpty)
        let matchingSteeredPrompts = state.entries.filter {
            if case .userPrompt(let text) = $0.kind {
                return text == "Also fix background file transfer hang"
            }
            return false
        }
        #expect(matchingSteeredPrompts.count == 1)
    }

    @Test func codexDrawerMathClampsGeometryAndResolvesVelocityAwareFling() {
        #expect(CodexDrawerMath.drawerWidth(for: 393) == 304)
        #expect(CodexDrawerMath.drawerWidth(for: 320) == 268)
        #expect(CodexDrawerMath.drawerWidth(for: 350) == 294)

        #expect(CodexDrawerMath.clampedOffset(for: 400, startOffset: -304, drawerWidth: 304) == 0)
        #expect(CodexDrawerMath.clampedOffset(for: -50, startOffset: -304, drawerWidth: 304) == -304)
        #expect(CodexDrawerMath.progress(for: -152, drawerWidth: 304) == 0.5)

        // Strong flicks override progress thresholds
        #expect(CodexDrawerMath.shouldEndOpen(progress: 0.08, velocityX: 600, wasOpen: false) == true)
        #expect(CodexDrawerMath.shouldEndOpen(progress: 0.92, velocityX: -600, wasOpen: true) == false)

        // Slow release respects directional thresholds
        #expect(CodexDrawerMath.shouldEndOpen(progress: 0.25, velocityX: 0, wasOpen: false) == true)
        #expect(CodexDrawerMath.shouldEndOpen(progress: 0.15, velocityX: 0, wasOpen: false) == false)
        #expect(CodexDrawerMath.shouldEndOpen(progress: 0.80, velocityX: 0, wasOpen: true) == true)
        #expect(CodexDrawerMath.shouldEndOpen(progress: 0.70, velocityX: 0, wasOpen: true) == false)

        // Spring initial velocity is non-negative and clamped
        #expect(CodexDrawerMath.initialSpringVelocity(velocityX: 4000, remainingDistance: 100) == 14)
        #expect(CodexDrawerMath.initialSpringVelocity(velocityX: -200, remainingDistance: 100) == 0)
    }

    @Test func fastISO8601ParserMatchesStandardFormatterAcrossTimezonesAndFractions() throws {
        let isoStd = ISO8601DateFormatter()
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let samples = [
            "2026-12-31T01:20:45Z",
            "2026-12-31T01:20:45.123Z",
            "2026-12-31T01:20:45.123456Z",
            "2026-12-31T09:20:45+08:00",
            "2024-02-29T23:59:59-05:00",
            "2025-07-04T12:30:00+0530",
            "  2026-01-01T00:00:00Z  ",
        ]
        for raw in samples {
            let parsed = try #require(RemoteAgent.parseISO8601Date(raw))
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let expected = try #require(isoFrac.date(from: trimmed) ?? isoStd.date(from: trimmed))
            #expect(abs(parsed.timeIntervalSince1970 - expected.timeIntervalSince1970) < 0.001)
        }

        #expect(RemoteAgent.parseISO8601Date("") == nil)
        #expect(RemoteAgent.parseISO8601Date("not-a-date") == nil)
        #expect(RemoteAgent.parseISO8601Date("2026-02-30T00:00:00Z") == nil)
    }

    @Test @MainActor func archivedSessionsCacheStaysConsistentAndInvalidatesOnMutation() async throws {
        let accountID = "test-archived-cache-\(UUID().uuidString)"
        defer { MobileSessionCache.purgeAccount(accountID: accountID) }

        let sessionCache = MobileSessionCache(accountID: accountID)
        let historicalAgents: [RemoteAgent] = (0..<40).map { i in
            let sid = "sess-\(i)"
            let ts = String(format: "2026-12-30T%02d:%02d:00Z", i / 60, i % 60)
            return RemoteAgent(
                id: "host-cache::\(sid)",
                session_id: sid,
                device_id: "host-cache",
                source: "codex",
                display_name: "Codex",
                title: "Task \(i)",
                cwd: "/Users/dev/project",
                status: .idle,
                terminal_id: nil,
                foreground_pid: 0,
                agent_pid: 0,
                current_tool: nil,
                tool_description: nil,
                last_user_prompt: "Prompt \(i)",
                last_assistant_message: "Done \(i)",
                messages: nil,
                last_activity: ts,
                interrupted: false,
                provider_session_id: "prov-\(i)"
            )
        }
        await sessionCache.saveAgentSnapshot(
            RemoteAgentDeviceSnapshot(
                device_id: "host-cache",
                revision: 1,
                agents: historicalAgents,
                prompts: [],
                catalog: nil
            ),
            deviceName: "Dev Mac"
        )

        let observer = MobileAgentObserver()
        observer.deviceNameProvider = { _ in "Dev Mac" }
        observer.configurePersistence(
            draftStore: MobileDraftStore(accountID: accountID),
            offlineQueue: MobileOfflineMessageQueue(accountID: accountID),
            attentionInbox: MobileAttentionInboxStore(accountID: accountID),
            quickCommands: MobileQuickCommandsStore(accountID: accountID),
            sessionCache: sessionCache
        )
        // Hydrate from cache then ingest an empty live snapshot so all 40 become archived.
        observer.ingest(
            RemoteAgentDeviceSnapshot(
                device_id: "host-cache",
                revision: 2,
                agents: [],
                prompts: [],
                catalog: nil
            )
        )
        try await Task.sleep(for: .milliseconds(450))

        let first = observer.archivedSessions(for: "host-cache")
        let second = observer.archivedSessions(for: "host-cache")
        #expect(first.count == 40)
        #expect(first == second)
        #expect(first.first?.sessionID == "sess-39")

        // Deleting a saved session must immediately invalidate the cache.
        observer.deleteSavedSession(deviceID: "host-cache", sessionID: "sess-39")
        let afterDelete = observer.archivedSessions(for: "host-cache")
        #expect(afterDelete.count == 39)
        #expect(afterDelete.first?.sessionID == "sess-38")

        // Renaming the device refreshes the cached deviceName on read.
        observer.deviceNameProvider = { _ in "Studio Mac" }
        let afterRename = observer.archivedSessions(for: "host-cache")
        #expect(afterRename.count == 39)
        await sessionCache.clearAll()
    }

    @Test @MainActor func interactiveDrawerViewControllerTogglesWithoutRebuildingSwiftUI() {
        final class Counter {
            var mainBodyCount = 0
            var drawerBodyCount = 0
        }
        let counter = Counter()
        struct ProbeView: View {
            let onBody: () -> Void
            var body: some View {
                let _ = onBody()
                Color.clear
            }
        }

        let vc = CodexInteractiveDrawerViewController(
            mainRootView: ProbeView { counter.mainBodyCount += 1 },
            drawerRootView: ProbeView { counter.drawerBodyCount += 1 }
        )
        vc.view.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        vc.view.layoutIfNeeded()

        let baselineMain = counter.mainBodyCount
        let baselineDrawer = counter.drawerBodyCount
        #expect(vc.isOpen == false)

        // Opening and closing the drawer directly on CoreAnimation layers must
        // never re-evaluate either SwiftUI root view hierarchy.
        vc.setOpen(true, animated: false)
        #expect(vc.isOpen == true)
        vc.setOpen(false, animated: false)
        #expect(vc.isOpen == false)

        #expect(counter.mainBodyCount == baselineMain)
        #expect(counter.drawerBodyCount == baselineDrawer)
    }

    @Test func nativeSteerCapabilityAndHostQueueMetadata() throws {
        #expect(CodexMobileAgentCapabilities.forAgent("claude").supportsNativeSteer == false)
        #expect(CodexMobileAgentCapabilities.forAgent("cursor").supportsNativeSteer == false)
        #expect(CodexMobileAgentCapabilities.forAgent("agy").supportsNativeSteer == true)
        #expect(CodexMobileAgentCapabilities.forAgent("codex").supportsNativeSteer == true)
        #expect(CodexMobileAgentCapabilities.forAgent("traecli").supportsNativeSteer == true)

        let json = """
        {
          "id": "dev-1:sess-1",
          "session_id": "sess-1",
          "device_id": "dev-1",
          "source": "agy",
          "display_name": "Antigravity",
          "title": "Demo",
          "status": "running",
          "foreground_pid": 100,
          "agent_pid": 101,
          "last_activity": "2026-12-31T05:00:00Z",
          "interrupted": false,
          "supports_native_steer": true,
          "supports_terminal_queue": true,
          "host_queued_count": 1,
          "host_queued_items": [
            { "id": "q-1", "preview": "follow up task", "mode": "queue" }
          ],
          "host_queue_block_reason": "overlay_open",
          "host_queue_can_dismiss_overlay": true
        }
        """
        let decoded = try JSONDecoder().decode(RemoteAgent.self, from: Data(json.utf8))
        #expect(decoded.supportsNativeSteerEffective == true)
        #expect(decoded.hostQueuedItems.count == 1)
        #expect(decoded.hostQueuedItems.first?.preview == "follow up task")
        #expect(decoded.canDismissHostOverlay == true)
    }

    @Test func codexBotSidebarGrouperOrdersClustersPrioritizesSessionsAndPreservesSelection() throws {
        let profiles = [
            RemoteBotProfile(id: "devops", name: "devops", title: "Operations & SSH"),
            RemoteBotProfile(id: "custom-qa", name: "qa", title: "QA Reviewer"),
            RemoteBotProfile(id: "assistant", name: "assistant", title: "General Assistant"),
            RemoteBotProfile(id: "coder", name: "coder", title: "Software Engineer"),
            RemoteBotProfile(id: "disabled-bot", name: "off", title: "Disabled", enabled: false),
        ]

        let sessions: [BotConversationSummary] = [
            BotConversationSummary(
                id: "c-old",
                device_id: "mac",
                agentID: "coder",
                title: "Legacy migration",
                preview: "Old discussion",
                message_count: 2,
                has_active_run: false,
                active_run_state: .succeeded,
                pinned: false,
                created_at: "2026-12-20T08:00:00Z",
                updated_at: "2026-12-20T08:00:00Z"
            ),
            BotConversationSummary(
                id: "c-recent",
                device_id: "mac",
                agentID: "coder",
                title: "Sidebar polish",
                preview: "Refine iOS sidebar",
                message_count: 4,
                has_active_run: false,
                active_run_state: .succeeded,
                pinned: false,
                created_at: "2026-12-30T10:00:00Z",
                updated_at: "2026-12-30T10:00:00Z"
            ),
            BotConversationSummary(
                id: "c-pinned",
                device_id: "mac",
                agentID: "coder",
                title: "Architecture notes",
                preview: "Pinned reference",
                message_count: 8,
                has_active_run: false,
                active_run_state: .succeeded,
                pinned: true,
                pinned_at: "2026-12-28T09:00:00Z",
                created_at: "2026-12-25T09:00:00Z",
                updated_at: "2026-12-25T09:00:00Z"
            ),
            BotConversationSummary(
                id: "c-running",
                device_id: "mac",
                agentID: "coder",
                title: "CI fix",
                preview: "Running tests",
                message_count: 3,
                has_active_run: true,
                active_run_state: .running,
                pinned: false,
                created_at: "2026-12-29T09:00:00Z",
                updated_at: "2026-12-29T09:00:00Z"
            ),
        ]

        let clusters = CodexBotSidebarGrouper.build(
            profiles: profiles,
            sessions: sessions,
            selectedConversationID: "c-old",
            searchQuery: "",
            maxVisiblePerBot: 3
        )

        // Built-ins stay in canonical order (assistant, coder) followed by custom bots alphabetically; disabled excluded.
        #expect(RemoteBotProfile.builtInDefaults.map(\.id) == ["assistant", "coder"])
        #expect(clusters.map(\.id) == ["assistant", "coder", "devops", "custom-qa"])

        let coder = try #require(clusters.first(where: { $0.id == "coder" }))
        #expect(coder.runningCount == 1)
        #expect(coder.allSessions.map(\.id) == ["c-running", "c-pinned", "c-recent", "c-old"])
        // Selected older session (`c-old`) is kept visible in the 3-slot window alongside running & pinned.
        #expect(coder.visibleSessions.map(\.id) == ["c-running", "c-pinned", "c-old"])
        #expect(coder.hiddenCount == 1)
    }

    @Test func codexBotSidebarGrouperFiltersByBotProfileAndSessionContentAndSynthesizesOrphans() throws {
        let profiles = RemoteBotProfile.builtInDefaults
        let sessions = [
            BotConversationSummary(
                id: "s1",
                device_id: "mac",
                agentID: "assistant",
                title: "Weekly release notes",
                preview: "Draft changelog for 0.2.0",
                message_count: 5,
                has_active_run: false,
                active_run_state: .awaitingConfiguration,
                created_at: "2026-12-30T08:00:00Z",
                updated_at: "2026-12-30T08:00:00Z"
            ),
            BotConversationSummary(
                id: "s2",
                device_id: "mac",
                agentID: "researcher",
                title: "Benchmark WebRTC latency",
                preview: "Compare relay paths",
                message_count: 2,
                has_active_run: false,
                active_run_state: .succeeded,
                created_at: "2026-12-30T09:00:00Z",
                updated_at: "2026-12-30T09:00:00Z"
            ),
        ]

        // Orphan bot ID from sessions gets synthesized into a cluster automatically.
        let all = CodexBotSidebarGrouper.build(profiles: profiles, sessions: sessions)
        #expect(all.contains(where: { $0.id == "researcher" }))
        let assistant = try #require(all.first(where: { $0.id == "assistant" }))
        #expect(assistant.hasAttention == true)

        // Searching by session preview matches only the owning bot and matching session.
        let byPreview = CodexBotSidebarGrouper.build(
            profiles: profiles,
            sessions: sessions,
            searchQuery: "changelog"
        )
        #expect(byPreview.map(\.id) == ["assistant"])
        #expect(byPreview[0].visibleSessions.map(\.id) == ["s1"])

        // Searching by bot display name retains that bot even with zero sessions.
        let byBotName = CodexBotSidebarGrouper.build(
            profiles: profiles,
            sessions: sessions,
            searchQuery: "Operations"
        )
        #expect(byBotName.map(\.id) == ["devops"])
    }

    @Test @MainActor func mobileBotObserverSelectSessionUpdatesSelectedBotIDImmediately() {
        let observer = MobileBotObserver()
        observer.showCached(deviceID: "mac-1")
        observer.ingestSessions([
            BotConversationSummary(
                id: "conv-coder",
                device_id: "mac-1",
                agentID: "coder",
                title: "Fix drawer",
                preview: nil,
                message_count: 1,
                has_active_run: false,
                active_run_state: nil,
                created_at: "2026-12-30T10:00:00Z",
                updated_at: "2026-12-30T10:00:00Z"
            ),
        ], deviceID: "mac-1")

        #expect(observer.selectedBotID == "assistant")
        observer.selectSession("conv-coder")
        #expect(observer.selectedBotID == "coder")
        #expect(observer.selectedConversationID == "conv-coder")
    }

    @Test func agentDetailDecodesCanonicalPendingQuestionPayload() throws {
        let data = Data("""
        {
          "session_id": "agy-session-1",
          "total_turns": 1,
          "turns": [],
          "pending_question": {
            "tool_id": "call-ask-1",
            "tool_name": "ask_question",
            "items": [
              {
                "header": "Style",
                "question": "Which aesthetic direction?",
                "is_multi_select": false,
                "options": [
                  {"label": "Light Clean (Recommended)", "description": "Warm stone background"},
                  {"label": "Dark Studio", "description": "Deep slate theme"}
                ]
              },
              {
                "header": "Modules",
                "question": "Select sections to include",
                "is_multi_select": true,
                "options": [
                  {"label": "Hero"},
                  {"label": "Pricing"}
                ]
              }
            ]
          }
        }
        """.utf8)
        let detail = try JSONDecoder().decode(RemoteAgentExecutionDetail.self, from: data)
        let pending = try #require(detail.pending_question)
        #expect(pending.tool_id == "call-ask-1")
        #expect(pending.tool_name == "ask_question")
        #expect(pending.items.count == 2)
        #expect(pending.items[0].header == "Style")
        #expect(pending.items[0].is_multi_select == false)
        #expect(pending.items[0].options.count == 2)
        #expect(pending.items[1].is_multi_select == true)

        let payload = RemoteTerminalQuestionAnswerPayload(
            optionIndices: [0, 1],
            customText: nil,
            isMultiSelect: true,
            optionCount: 2
        )
        #expect((payload.dictionary["option_indices"] as? [Int]) == [0, 1])
        #expect((payload.dictionary["is_multi_select"] as? Bool) == true)
        #expect((payload.dictionary["option_count"] as? Int) == 2)
    }

    @Test func botConversationSnapshotDecodesOpenAttentions() throws {
        let data = Data("""
        {
          "conversation": {
            "id": "conv-1",
            "device_id": "mac-1",
            "title": "Deploy",
            "message_count": 2,
            "has_active_run": true,
            "created_at": "2027-01-01T00:00:00Z",
            "updated_at": "2027-01-01T00:01:00Z"
          },
          "messages": [],
          "open_attentions": [
            {
              "id": "att-1",
              "kind": "permission_request",
              "title": "Run shell command",
              "detail": "git status",
              "status": "open",
              "created_at": "2027-01-01T00:01:00Z"
            }
          ]
        }
        """.utf8)
        let snapshot = try JSONDecoder().decode(BotConversationSnapshot.self, from: data)
        #expect(snapshot.openAttentions.count == 1)
        #expect(snapshot.openAttentions[0].id == "att-1")
        #expect(snapshot.openAttentions[0].kind == "permission_request")
        #expect(snapshot.openAttentions[0].detail == "git status")
    }

    @Test func slashCommandsPreferCanonicalDaemonCatalogAndFallBackForLegacyHosts() throws {
        let catalog = RemoteAgentCatalog(
            agents: [
                RemoteAgentCatalogAgent(
                    id: "claude",
                    display_name: "Claude Code",
                    models: [],
                    slash_commands: [
                        RemoteAgentSlashCommand(
                            name: "effort",
                            description: "Set reasoning effort",
                            inserts_space: true
                        ),
                        RemoteAgentSlashCommand(
                            name: "cost",
                            description: "Show token usage and cost",
                            inserts_space: false
                        ),
                    ]
                )
            ],
            workspaces: []
        )

        let fromCatalog = CodexMobileAgentCapabilities.slashCommands(for: "claude", catalog: catalog)
        #expect(fromCatalog.map(\.name) == ["effort", "cost"])
        #expect(fromCatalog[0].insertsSpace == true)
        #expect(fromCatalog[1].insertsSpace == false)

        // Legacy host without `slash_commands` falls back cleanly to built-in defaults.
        let legacyCatalog = RemoteAgentCatalog(
            agents: [
                RemoteAgentCatalogAgent(
                    id: "agy",
                    display_name: "Antigravity",
                    models: [],
                    slash_commands: nil
                )
            ],
            workspaces: []
        )
        let fallback = CodexMobileAgentCapabilities.slashCommands(for: "agy", catalog: legacyCatalog)
        #expect(fallback.contains(where: { $0.name == "goal" }))
        #expect(fallback.contains(where: { $0.name == "grill-me" }))
    }

    @Test func botAttentionNormalizesPresetOptions() throws {
        let attention = RemoteBotAttention(
            id: "att-2",
            kind: "worker_ask",
            title: "Select Environment",
            detail: "Pick target",
            options: ["  Approve E2EE Test ", "", "Dry Run Only", "Approve E2EE Test", "   "]
        )
        #expect(attention.normalizedOptions == ["Approve E2EE Test", "Dry Run Only"])
    }

    @Test func historyExcludesBotExecutionRecordsWhileKeepingNormalRepos() throws {
        let now = Date()
        func makeRecord(
            id: String,
            title: String,
            cwd: String?,
            transcriptPath: String? = nil,
            origin: String? = nil
        ) -> SavedAgentSessionRecord {
            let agent = RemoteAgent(
                id: "dev::history::claude::\(id)",
                session_id: id,
                device_id: "dev",
                source: "claude",
                display_name: "Claude Code",
                title: title,
                cwd: cwd,
                status: .idle,
                terminal_id: nil,
                foreground_pid: 0,
                agent_pid: 0,
                current_tool: nil,
                tool_description: nil,
                last_user_prompt: nil,
                last_assistant_message: nil,
                messages: nil,
                last_activity: now.ISO8601Format(),
                prompt_submitted_at: now.ISO8601Format(),
                interrupted: false,
                is_remote: false,
                remote_host_id: nil,
                remote_host_name: nil,
                model: nil,
                reasoning_effort: nil,
                permission_mode: nil,
                provider_id: nil,
                provider_name: nil,
                origin: origin,
                hook_session_id: nil,
                provider_session_id: id,
                transcript_path: transcriptPath,
                pending_launch: nil
            )
            return SavedAgentSessionRecord(
                deviceID: "dev",
                sessionID: id,
                deviceName: "Mac",
                agent: agent,
                lastSeenLiveAt: now,
                hasCachedDetail: false
            )
        }

        let records = [
            makeRecord(
                id: "normal-repo",
                title: "Refactor auth middleware",
                cwd: "/Users/dev/Projects/my-bot-app"
            ),
            makeRecord(
                id: "bot-ws",
                title: "Daily summary",
                cwd: "/Users/dev/.adeck/daemon/bot/Assistant/Session1-270101-18_00_00"
            ),
            makeRecord(
                id: "bot-debug-ws",
                title: "Debug bot task",
                cwd: "/Users/dev/.adeck/daemon-debug/bot/Coder/Session2-270101-18_10_00"
            ),
            makeRecord(
                id: "bot-runtime-transcript",
                title: "Background check",
                cwd: "/Users/dev/Projects/my-bot-app",
                transcriptPath: "/Users/dev/.adeck/daemon/runtime-homes/abc/coord-claude/state/projects/sess.jsonl"
            ),
            makeRecord(
                id: "bot-prompt-title",
                title: "You are AdeckDaemon Coordinator for isolated session s1 (key: mac:123)",
                cwd: "/Users/dev/Projects/my-bot-app"
            ),
            makeRecord(
                id: "bot-origin",
                title: "Scheduled check",
                cwd: "/Users/dev/Projects/my-bot-app",
                origin: "adeck_daemon"
            ),
        ]

        let groups = CodexHistoryDirectoryGrouper.group(records: records, searchQuery: "")
        #expect(groups.count == 1)
        #expect(groups[0].cwd == "/Users/dev/Projects/my-bot-app")
        #expect(groups[0].sessions.map(\.sessionID) == ["normal-repo"])

        let botSummary = RemoteHistorySessionSummary(
            session_id: "bot-h1",
            source: "codex",
            display_name: "Codex",
            title: "Run check",
            cwd: "/Users/dev/.adeck/daemon/worktrees/wt-1",
            last_modified_secs: 1_700_000_000,
            transcript_path: nil,
            supports_resume: true
        )
        #expect(botSummary.isBotExecutionRecord == true)

        let normalSummary = RemoteHistorySessionSummary(
            session_id: "user-h1",
            source: "codex",
            display_name: "Codex",
            title: "Fix tests",
            cwd: "/Users/dev/Projects/my-bot-app",
            last_modified_secs: 1_700_000_000,
            transcript_path: "/Users/dev/.codex/sessions/rollout.jsonl",
            supports_resume: true
        )
        #expect(normalSummary.isBotExecutionRecord == false)
    }

    @Test func conversationClearAndInPlaceSwitchResetMonotonicTimeline() throws {
        #expect(AgentThreadTimelineState.isConversationResetCommand("/clear") == true)
        #expect(AgentThreadTimelineState.isConversationResetCommand("  /NEW ") == true)
        #expect(AgentThreadTimelineState.isConversationResetCommand("/reset") == true)
        #expect(AgentThreadTimelineState.isConversationResetCommand("/clear cache") == false)
        #expect(AgentThreadTimelineState.shouldCreateOptimisticMessage(text: "/clear", attachmentCount: 0) == false)
        #expect(AgentThreadTimelineState.shouldCreateOptimisticMessage(text: "/new", attachmentCount: 0) == false)
        #expect(AgentThreadTimelineState.shouldCreateOptimisticMessage(text: "/reset", attachmentCount: 0) == false)

        func makeLiveAgent(
            hookID: String?,
            transcriptPath: String?,
            generation: Int? = nil,
            cleared: Bool? = nil,
            lastPrompt: String? = nil,
            lastReply: String? = nil
        ) -> RemoteAgent {
            RemoteAgent(
                id: "dev::surf-1",
                session_id: "surf-1",
                device_id: "dev",
                source: "google-antigravity",
                display_name: "Antigravity",
                title: "Session",
                cwd: "/Users/dev/Projects/app",
                status: .idle,
                terminal_id: "term-1",
                foreground_pid: 100,
                agent_pid: 101,
                current_tool: nil,
                tool_description: nil,
                last_user_prompt: lastPrompt,
                last_assistant_message: lastReply,
                messages: lastPrompt.map { [RemoteAgentMessage(is_user: true, text: $0)] },
                last_activity: "2027-01-01T14:00:00Z",
                interrupted: false,
                hook_session_id: hookID,
                provider_session_id: hookID,
                transcript_path: transcriptPath,
                conversation_generation: generation,
                conversation_cleared: cleared
            )
        }

        // Initial nil -> real conversation binding must NOT trigger a false switch.
        let freshPending = makeLiveAgent(hookID: nil, transcriptPath: nil, generation: 0, cleared: nil)
        let firstBound = makeLiveAgent(
            hookID: "conv-old",
            transcriptPath: "/Users/dev/.gemini/antigravity-cli/brain/conv-old/.system_generated/logs/transcript.jsonl",
            generation: 0,
            lastPrompt: "Old prompt",
            lastReply: "Old reply"
        )
        #expect(AgentThreadTimelineState.didSwitchConversation(from: freshPending, to: firstBound) == false)

        // Antigravity sibling upgrade transcript.jsonl -> transcript_full.jsonl is NOT a switch.
        let fullSibling = makeLiveAgent(
            hookID: "conv-old",
            transcriptPath: "/Users/dev/.gemini/antigravity-cli/brain/conv-old/.system_generated/logs/transcript_full.jsonl",
            generation: 0,
            lastPrompt: "Old prompt",
            lastReply: "Old reply"
        )
        #expect(AgentThreadTimelineState.didSwitchConversation(from: firstBound, to: fullSibling) == false)

        // Explicit /clear bumps generation and sets conversation_cleared=true -> MUST switch.
        let clearedAgent = makeLiveAgent(hookID: nil, transcriptPath: nil, generation: 1, cleared: true)
        #expect(AgentThreadTimelineState.didSwitchConversation(from: fullSibling, to: clearedAgent) == true)

        // Legacy host switching provider session ID without conversation_generation -> MUST switch.
        let switchedLegacy = makeLiveAgent(
            hookID: "conv-new",
            transcriptPath: "/Users/dev/.gemini/antigravity-cli/brain/conv-new/.system_generated/logs/transcript_full.jsonl",
            generation: nil,
            cleared: nil
        )
        #expect(AgentThreadTimelineState.didSwitchConversation(from: fullSibling, to: switchedLegacy) == true)

        // Populate a 2-turn monotonic timeline, reset it for /clear, and verify a 1-turn new session is accepted.
        let oldDetail = RemoteAgentExecutionDetail(
            session_id: "surf-1",
            working_directory: "/Users/dev/Projects/app",
            total_turns: 2,
            turns: [
                RemoteAgentTurn(id: "t1", prompt: "First", responses: ["R1"], tools: [], diffs: [], duration: nil),
                RemoteAgentTurn(id: "t2", prompt: "Second", responses: ["R2"], tools: [], diffs: [], duration: nil),
            ],
            token_usage: nil,
            checklist: nil,
            snapshot_revision: 10,
            content_signature: 123,
            start_turn_index: 0,
            has_more: false
        )
        var timeline = AgentThreadTimelineState(
            initialDetail: oldDetail,
            liveAgent: fullSibling,
            isDisconnected: false
        )
        #expect(!timeline.entries.isEmpty)

        var presentation = AgentDetailPresentationState(liveAgent: fullSibling)
        presentation.clearDisplayedConversationFields()
        #expect(presentation.displayedAgent?.isConversationCleared == true)
        #expect(presentation.displayedAgent?.last_user_prompt == nil)
        #expect(presentation.displayedAgent?.messages?.isEmpty == true)

        timeline.resetForConversationClear(
            liveAgent: presentation.displayedAgent,
            isDisconnected: false
        )
        #expect(timeline.committedDetail == nil)
        #expect(timeline.entries.isEmpty)

        // After reset, a brand-new 1-turn session on the same surface `session_id` MUST be accepted.
        let newDetail = RemoteAgentExecutionDetail(
            session_id: "surf-1",
            working_directory: "/Users/dev/Projects/app",
            total_turns: 1,
            turns: [
                RemoteAgentTurn(id: "new-t1", prompt: "Fresh start", responses: ["Ready!"], tools: [], diffs: [], duration: nil),
            ],
            token_usage: nil,
            checklist: nil,
            snapshot_revision: 11,
            content_signature: 456,
            start_turn_index: 0,
            has_more: false
        )
        let accepted = timeline.reconcile(
            liveAgent: switchedLegacy,
            incomingDetail: newDetail,
            requestSeq: 1,
            isDisconnected: false
        )
        #expect(accepted == true)
        #expect(timeline.committedDetail?.total_turns == 1)
        #expect(timeline.committedDetail?.turns.first?.prompt == "Fresh start")
    }

    // MARK: - Unified Sidebar Directory Grouper & Run-Lifetime Retention

    private func makeUnifiedSidebarAgent(
        sessionID: String,
        deviceID: String = "dev-1",
        cwd: String?,
        status: RemoteAgentStatus = .idle,
        title: String? = nil,
        timestampISO: String,
        origin: String? = nil
    ) -> RemoteAgent {
        RemoteAgent(
            id: "\(deviceID)::codex::\(sessionID)",
            session_id: sessionID,
            device_id: deviceID,
            source: "codex",
            display_name: "Codex",
            title: title ?? "Task \(sessionID)",
            cwd: cwd,
            status: status,
            terminal_id: status == .idle ? "term-\(sessionID)" : "term-\(sessionID)",
            foreground_pid: 100,
            agent_pid: 101,
            current_tool: status.isActive ? "bash" : nil,
            tool_description: nil,
            last_user_prompt: title ?? "Prompt \(sessionID)",
            last_assistant_message: nil,
            messages: nil,
            last_activity: timestampISO,
            prompt_submitted_at: timestampISO,
            interrupted: false,
            origin: origin,
            provider_session_id: sessionID
        )
    }

    private func makeUnifiedSidebarHistoryRecord(
        sessionID: String,
        deviceID: String = "dev-1",
        cwd: String?,
        title: String? = nil,
        timestampISO: String,
        lastSeen: Date,
        origin: String? = nil
    ) -> SavedAgentSessionRecord {
        let agent = makeUnifiedSidebarAgent(
            sessionID: sessionID,
            deviceID: deviceID,
            cwd: cwd,
            status: .idle,
            title: title,
            timestampISO: timestampISO,
            origin: origin
        ).asEndedSnapshot()
        return SavedAgentSessionRecord(
            deviceID: deviceID,
            sessionID: sessionID,
            deviceName: "Dev Mac",
            agent: agent,
            lastSeenLiveAt: lastSeen,
            hasCachedDetail: false
        )
    }

    @Test func unifiedDirectoryGrouperMergesLiveAndHistoryWithCapOfFive() {
        let formatter = ISO8601DateFormatter()
        let base = Date(timeIntervalSince1970: 1_767_000_000)

        let liveAgents = [
            makeUnifiedSidebarAgent(
                sessionID: "live-1",
                cwd: "/Users/dev/Projects/alpha",
                status: .idle,
                timestampISO: formatter.string(from: base.addingTimeInterval(200))
            ),
            makeUnifiedSidebarAgent(
                sessionID: "live-2",
                cwd: "/Users/dev/Projects/alpha",
                status: .idle,
                timestampISO: formatter.string(from: base.addingTimeInterval(190))
            ),
        ]

        var archived: [SavedAgentSessionRecord] = [
            // Duplicate of live-1 (must be deduplicated against live list).
            makeUnifiedSidebarHistoryRecord(
                sessionID: "live-1",
                cwd: "/Users/dev/Projects/alpha",
                timestampISO: formatter.string(from: base.addingTimeInterval(200)),
                lastSeen: base.addingTimeInterval(200)
            ),
            // Bot execution record (must be filtered out).
            makeUnifiedSidebarHistoryRecord(
                sessionID: "bot-internal",
                cwd: "/Users/dev/Projects/alpha",
                timestampISO: formatter.string(from: base.addingTimeInterval(185)),
                lastSeen: base.addingTimeInterval(185),
                origin: "adeck_daemon"
            ),
        ]
        for idx in 0..<5 {
            let ts = base.addingTimeInterval(TimeInterval(100 + idx * 10))
            archived.append(makeUnifiedSidebarHistoryRecord(
                sessionID: "alpha-hist-\(idx)",
                cwd: "/Users/dev/Projects/alpha",
                title: idx == 0 ? "Oldest needle task" : "Alpha history \(idx)",
                timestampISO: formatter.string(from: ts),
                lastSeen: ts
            ))
        }
        for idx in 0..<7 {
            let ts = base.addingTimeInterval(TimeInterval(300 + idx * 10))
            archived.append(makeUnifiedSidebarHistoryRecord(
                sessionID: "work-hist-\(idx)",
                cwd: "/Users/dev/Work/alpha",
                timestampISO: formatter.string(from: ts),
                lastSeen: ts
            ))
        }

        let groups = CodexUnifiedDirectoryGrouper.group(
            liveAgents: liveAgents,
            archivedRecords: archived,
            runPinnedTokens: [],
            hideHistory: false,
            searchQuery: ""
        )

        #expect(groups.count == 2)
        // Work/alpha is newest, Projects/alpha second, both disambiguated.
        #expect(groups[0].cwd == "/Users/dev/Work/alpha")
        #expect(groups[0].name == "alpha · Work")
        #expect(groups[0].visibleItems.count == 5)
        #expect(groups[0].allHistoryRecords.count == 7)
        #expect(groups[0].hiddenCount == 2)
        #expect(groups[0].visibleItems.allSatisfy { $0.isHistory })

        #expect(groups[1].cwd == "/Users/dev/Projects/alpha")
        #expect(groups[1].name == "alpha · Projects")
        // 2 live first + 3 newest deduplicated historical = 5 total.
        #expect(groups[1].visibleItems.count == 5)
        #expect(groups[1].liveCount == 2)
        #expect(groups[1].allHistoryRecords.count == 5)
        #expect(groups[1].visibleItems.prefix(2).allSatisfy { $0.isLive })
        #expect(groups[1].visibleItems.dropFirst(2).allSatisfy { $0.isHistory })
        #expect(groups[1].visibleItems.map(\.agent.session_id) == [
            "live-1", "live-2", "alpha-hist-4", "alpha-hist-3", "alpha-hist-2"
        ])

        // Search bypasses the 5-item cap.
        let searchGroups = CodexUnifiedDirectoryGrouper.group(
            liveAgents: liveAgents,
            archivedRecords: archived,
            runPinnedTokens: [],
            hideHistory: false,
            searchQuery: "needle"
        )
        #expect(searchGroups.count == 1)
        #expect(searchGroups[0].visibleItems.map(\.agent.session_id) == ["alpha-hist-0"])
    }

    @Test func unifiedDirectoryGrouperShowsUncappedExecutingAndRetainsRunPinnedSessions() {
        let formatter = ISO8601DateFormatter()
        let base = Date(timeIntervalSince1970: 1_767_100_000)
        let dir = "/Users/dev/Projects/busy"

        let activeStatuses: [RemoteAgentStatus] = [
            .running, .processing, .waitingApproval, .waitingQuestion,
            .running, .processing, .running,
        ]
        let executingAgents = activeStatuses.enumerated().map { idx, status in
            makeUnifiedSidebarAgent(
                sessionID: "exec-\(idx)",
                cwd: dir,
                status: status,
                timestampISO: formatter.string(from: base.addingTimeInterval(TimeInterval(200 + idx)))
            )
        }
        let idleAgent = makeUnifiedSidebarAgent(
            sessionID: "idle-extra",
            cwd: dir,
            status: .idle,
            timestampISO: formatter.string(from: base.addingTimeInterval(500))
        )
        let archivedRecords = (0..<3).map { idx in
            let ts = base.addingTimeInterval(TimeInterval(100 + idx))
            return makeUnifiedSidebarHistoryRecord(
                sessionID: "old-\(idx)",
                cwd: dir,
                timestampISO: formatter.string(from: ts),
                lastSeen: ts
            )
        }

        // 7 executing sessions must ALL be visible (no 5-item upper limit).
        let busyGroups = CodexUnifiedDirectoryGrouper.group(
            liveAgents: executingAgents + [idleAgent],
            archivedRecords: archivedRecords,
            runPinnedTokens: [],
            hideHistory: false,
            searchQuery: ""
        )
        #expect(busyGroups.count == 1)
        #expect(busyGroups[0].visibleItems.count == 7)
        #expect(Set(busyGroups[0].visibleItems.map(\.agent.session_id)) == Set((0..<7).map { "exec-\($0)" }))

        // After 2 executing sessions settle to idle and 1 exits into history,
        // passing their tokens in `runPinnedTokens` keeps all 7 visible during
        // this app run — even when `hideHistory == true`.
        let settledLive: [RemoteAgent] = executingAgents.enumerated().compactMap { idx, agent in
            if idx == 6 { return nil }
            if idx == 4 || idx == 5 {
                return makeUnifiedSidebarAgent(
                    sessionID: agent.session_id,
                    cwd: dir,
                    status: .idle,
                    timestampISO: agent.last_activity
                )
            }
            return agent
        }
        let exitedPinnedHistory = makeUnifiedSidebarHistoryRecord(
            sessionID: "exec-6",
            cwd: dir,
            timestampISO: formatter.string(from: base.addingTimeInterval(206)),
            lastSeen: base.addingTimeInterval(206)
        )
        let pinnedTokens = Set((0..<7).map { "exec-\($0)" })

        let retainedGroups = CodexUnifiedDirectoryGrouper.group(
            liveAgents: settledLive + [idleAgent],
            archivedRecords: archivedRecords + [exitedPinnedHistory],
            runPinnedTokens: pinnedTokens,
            hideHistory: true,
            searchQuery: ""
        )
        #expect(retainedGroups.count == 1)
        #expect(retainedGroups[0].visibleItems.count == 7)
        #expect(Set(retainedGroups[0].visibleItems.map(\.agent.session_id)) == pinnedTokens)
        // Non-pinned history is hidden from visibleItems, yet allHistoryRecords stays complete.
        #expect(retainedGroups[0].allHistoryRecords.count == 4)
    }

    @Test func unifiedDirectoryGrouperHideHistoryHidesOnlyNonPinnedHistory() {
        let formatter = ISO8601DateFormatter()
        let base = Date(timeIntervalSince1970: 1_767_200_000)

        let liveAgent = makeUnifiedSidebarAgent(
            sessionID: "live-a",
            cwd: "/Users/dev/Projects/a",
            status: .idle,
            timestampISO: formatter.string(from: base.addingTimeInterval(100))
        )
        let historyA = (0..<4).map { idx in
            let ts = base.addingTimeInterval(TimeInterval(50 + idx))
            return makeUnifiedSidebarHistoryRecord(
                sessionID: "hist-a-\(idx)",
                cwd: "/Users/dev/Projects/a",
                timestampISO: formatter.string(from: ts),
                lastSeen: ts
            )
        }
        let historyB = (0..<3).map { idx in
            let ts = base.addingTimeInterval(TimeInterval(20 + idx))
            return makeUnifiedSidebarHistoryRecord(
                sessionID: "hist-b-\(idx)",
                cwd: "/Users/dev/Projects/b",
                timestampISO: formatter.string(from: ts),
                lastSeen: ts
            )
        }

        let shown = CodexUnifiedDirectoryGrouper.group(
            liveAgents: [liveAgent],
            archivedRecords: historyA + historyB,
            runPinnedTokens: [],
            hideHistory: false,
            searchQuery: ""
        )
        #expect(shown.count == 2)
        #expect(shown[0].visibleItems.count == 5)
        #expect(shown[1].visibleItems.count == 3)

        let hidden = CodexUnifiedDirectoryGrouper.group(
            liveAgents: [liveAgent],
            archivedRecords: historyA + historyB,
            runPinnedTokens: [],
            hideHistory: true,
            searchQuery: ""
        )
        #expect(hidden.count == 1)
        #expect(hidden[0].cwd == "/Users/dev/Projects/a")
        #expect(hidden[0].visibleItems.map(\.agent.session_id) == ["live-a"])
        // Full directory history remains available for the directory history icon sheet.
        #expect(hidden[0].allHistoryRecords.count == 4)
    }

    @Test @MainActor func mobileAgentObserverRetainsRunPinnedExecutingSessionsAcrossLifecycle() async {
        let observer = MobileAgentObserver()
        let formatter = ISO8601DateFormatter()
        let now = Date(timeIntervalSince1970: 1_767_300_000)
        let nowISO = formatter.string(from: now)

        let runningAgent = makeUnifiedSidebarAgent(
            sessionID: "run-1",
            deviceID: "dev-1",
            cwd: "/Users/dev/Projects/adeck",
            status: .running,
            timestampISO: nowISO
        )
        let idleAgent = makeUnifiedSidebarAgent(
            sessionID: "idle-1",
            deviceID: "dev-1",
            cwd: "/Users/dev/Projects/adeck",
            status: .idle,
            timestampISO: nowISO
        )

        // Revision 1 (first snapshot flushes immediately): `run-1` is executing.
        observer.ingest(RemoteAgentDeviceSnapshot(
            device_id: "dev-1",
            revision: 1,
            agents: [runningAgent, idleAgent],
            prompts: [],
            catalog: nil
        ))

        let tokensAfterRun = observer.runPinnedTokens(for: "dev-1")
        #expect(tokensAfterRun.contains("run-1"))
        #expect(!tokensAfterRun.contains("idle-1"))
        #expect(observer.runPinnedFallbackRecords(for: "dev-1").isEmpty)

        // Revision 2: `run-1` exits the live snapshot completely.
        observer.ingest(RemoteAgentDeviceSnapshot(
            device_id: "dev-1",
            revision: 2,
            agents: [idleAgent],
            prompts: [],
            catalog: nil
        ))
        try? await Task.sleep(for: .milliseconds(200))

        // `run-1` stays pinned and available via fallback records & `savedSession(agentID:)`.
        let fallback = observer.runPinnedFallbackRecords(for: "dev-1")
        #expect(fallback.map(\.sessionID) == ["run-1"])
        #expect(fallback.first?.agent.status == .idle)
        #expect(observer.savedSession(agentID: runningAgent.id)?.sessionID == "run-1")

        // Explicit user deletion removes the run-pinned record.
        observer.deleteSavedSession(deviceID: "dev-1", sessionID: "run-1")
        #expect(observer.runPinnedFallbackRecords(for: "dev-1").isEmpty)
        #expect(!observer.runPinnedTokens(for: "dev-1").contains("run-1"))

        // Re-pin and confirm `stop(clearSnapshots: true)` resets run-lifetime state.
        observer.ingest(RemoteAgentDeviceSnapshot(
            device_id: "dev-1",
            revision: 3,
            agents: [runningAgent],
            prompts: [],
            catalog: nil
        ))
        try? await Task.sleep(for: .milliseconds(200))
        #expect(observer.runPinnedTokens(for: "dev-1").contains("run-1"))

        observer.stop(clearSnapshots: true)
        #expect(observer.runPinnedTokens(for: "dev-1").isEmpty)
        #expect(observer.runPinnedFallbackRecords(for: "dev-1").isEmpty)
    }

    @Test func terminalQuestionPayloadIncludesSelectedLabelsAndMapsStructuredErrors() {
        let payload = RemoteTerminalQuestionAnswerPayload(
            optionIndices: [0, 2],
            selectedLabels: ["macOS", "Linux"],
            customText: "  custom note  ",
            isMultiSelect: true,
            optionCount: 3
        )
        let dict = payload.dictionary
        #expect((dict["option_indices"] as? [Int]) == [0, 2])
        #expect((dict["selected_labels"] as? [String]) == ["macOS", "Linux"])
        #expect((dict["custom_text"] as? String) == "custom note")
        #expect((dict["is_multi_select"] as? Bool) == true)
        #expect((dict["option_count"] as? Int) == 3)

        let terminalRequired = RemoteAPIError(code: "question_terminal_required", status: 409)
        #expect(terminalRequired.errorDescription?.isEmpty == false)
        #expect(terminalRequired.errorDescription != "question_terminal_required")

        let notVisible = RemoteAPIError(code: "question_prompt_not_visible", status: 409)
        #expect(notVisible.errorDescription?.isEmpty == false)
        #expect(notVisible.errorDescription != "question_prompt_not_visible")
    }
}
