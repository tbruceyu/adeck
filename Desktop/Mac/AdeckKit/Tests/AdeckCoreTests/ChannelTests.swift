import XCTest
@testable import AdeckHUD
import AdeckCore

final class ChannelTests: XCTestCase {
    override func setUp() {
        super.setUp()
        WeChatChannelStore.clearAll()
    }

    override func tearDown() {
        WeChatChannelStore.clearAll()
        super.tearDown()
    }

    func testTrustedWeChatDomains() throws {
        XCTAssertEqual(try WeChatAPI.validatedBaseURL("https://ilinkai.weixin.qq.com/"),
                       "https://ilinkai.weixin.qq.com")
        XCTAssertThrowsError(try WeChatAPI.validatedBaseURL("http://ilinkai.weixin.qq.com"))
        XCTAssertThrowsError(try WeChatAPI.validatedBaseURL("https://weixin.qq.com.example.com"))
    }

    func testInboundMessagesOnlyAcceptBoundUserAndTextOrVoice() throws {
        let data = Data("""
        [{"message_id":1,"from_user_id":"owner","message_type":1,"context_token":"ctx",
          "item_list":[{"type":1,"text_item":{"text":"hello"}},{"type":3,"voice_item":{"text":"world"}}]},
         {"message_id":2,"from_user_id":"other","message_type":1,"item_list":[{"type":1,"text_item":{"text":"ignore"}}]},
         {"message_id":3,"from_user_id":"owner","message_type":1,"item_list":[{"type":2}]}]
        """.utf8)
        let wire = try JSONDecoder().decode([WeChatWireMessage].self, from: data)
        let messages = WeChatAPI.inboundMessages(wire, allowedUserID: "owner")
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0].text, "hello\nworld")
        XCTAssertFalse(messages[0].hasUnsupportedMedia)
        XCTAssertTrue(messages[1].hasUnsupportedMedia)
    }

    func testTranscriptBackfillIgnoresInternalClaudeRequestContext() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("jsonl")
        defer { try? FileManager.default.removeItem(at: url) }

        let transcript = """
        {"type":"user","origin":{"kind":"human"},"promptSource":"typed","turnOrigin":"human","message":{"role":"user","content":"你好"}}
        {"type":"api-request-blob","message":{"role":"user","content":[{"type":"text","text":"<system-reminder>private context</system-reminder>"},{"type":"text","text":"你好"}]}}
        {"type":"assistant","message":{"role":"assistant","model":"claude-opus-5-5","content":[{"type":"text","text":"你好！有什么我可以帮你的吗？"}]}}
        """
        try transcript.write(to: url, atomically: true, encoding: .utf8)

        let (model, messages) = AppState.readRecentFromTranscript(path: url.path)

        XCTAssertEqual(model, "claude-opus-5-5")
        XCTAssertEqual(messages.count, 2)
        XCTAssertTrue(messages[0].isUser)
        XCTAssertEqual(messages[0].text, "你好")
        XCTAssertFalse(messages[1].isUser)
        XCTAssertEqual(messages[1].text, "你好！有什么我可以帮你的吗？")
    }

    @MainActor
    func testMessageSplittingPreservesAllText() {
        let text = String(repeating: "paragraph\n", count: 1_000)
        let chunks = ChannelCoordinator.split(text, limit: 500)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 500 })
        XCTAssertEqual(chunks.joined(), text)
    }

    @MainActor
    func testWeChatInboundHandlerForwardsDirectlyToAdeckDaemon() async {
        let suiteName = "ChannelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let coordinator = ChannelCoordinator(defaults: defaults)
        var receivedText: String?
        var receivedUnsupportedMedia: Bool?
        coordinator.integration.onWeChatInboundMessage = { text, hasUnsupportedMedia in
            receivedText = text
            receivedUnsupportedMedia = hasUnsupportedMedia
        }

        await coordinator.integration.onWeChatInboundMessage?("continue yesterday's bug fix", false)
        XCTAssertEqual(receivedText, "continue yesterday's bug fix")
        XCTAssertEqual(receivedUnsupportedMedia, false)
    }

    @MainActor
    func testProcessFirstDiscoveryWorksBeforeHooksAndKeepsStableIdentity() throws {
        let terminal = ChannelTerminalIdentity(
            surfaceID: "SURFACE-1", coreSurfaceID: "99", foregroundPID: 42,
            executablePath: "/Users/test/.local/bin/traex",
            arguments: ["traex", "--model", "GPT-5.6-Sol"],
            processes: [ChannelProcessIdentity(
                pid: 42, executablePath: "/Users/test/.local/bin/traex",
                arguments: ["traex", "--model", "GPT-5.6-Sol"])],
            title: "Agent terminal", cwd: "/Users/test/project")

        let processOnly = try XCTUnwrap(ChannelCoordinator.discoverLocalAgents(
            terminals: [terminal], sessions: [:]).first)
        XCTAssertEqual(processOnly.source, "traecli")
        XCTAssertNil(processOnly.hookSessionID)
        XCTAssertEqual(processOnly.sessionID, "local:surface-1:42")
        XCTAssertEqual(processOnly.agentPID, 42)

        var hook = SessionSnapshot()
        hook.adeckSurfaceId = "surface-1"
        hook.cliPid = 42
        hook.source = "traecli"
        hook.status = .processing
        hook.sessionTitle = "Implement feature"
        let enriched = try XCTUnwrap(ChannelCoordinator.discoverLocalAgents(
            terminals: [terminal], sessions: ["hook-session": hook]).first)

        XCTAssertEqual(enriched.sessionID, processOnly.sessionID)
        XCTAssertEqual(enriched.hookSessionID, "hook-session")
        XCTAssertEqual(enriched.title, "Implement feature")
        guard case .processing = enriched.status else {
            return XCTFail("Hook state should enrich the process-backed Agent")
        }
    }

    @MainActor
    func testProcessGroupDiscoveryFindsAgentBehindLoginLeader() throws {
        let terminal = ChannelTerminalIdentity(
            surfaceID: "surface-2", coreSurfaceID: "100", foregroundPID: 50,
            executablePath: "/usr/bin/login",
            arguments: ["login", "-flp", "user"],
            processes: [
                ChannelProcessIdentity(
                    pid: 50, executablePath: "/usr/bin/login",
                    arguments: ["login", "-c", "exec /Users/test/.local/bin/traex"]),
                ChannelProcessIdentity(
                    pid: 51, executablePath: "/Users/test/.local/bin/traex",
                    arguments: ["traex", "--model", "GPT-5.6-Sol"]),
            ],
            title: "Agent terminal", cwd: "/Users/test/project")
        var hook = SessionSnapshot()
        hook.adeckSurfaceId = "surface-2"
        hook.cliPid = 51
        hook.source = "traecli"
        hook.status = .running

        let discovered = try XCTUnwrap(ChannelCoordinator.discoverLocalAgents(
            terminals: [terminal], sessions: ["hook": hook]).first)
        XCTAssertEqual(discovered.source, "traecli")
        XCTAssertEqual(discovered.hookSessionID, "hook")
        XCTAssertEqual(discovered.foregroundPID, 50)
        XCTAssertEqual(discovered.agentPID, 51)
    }

    @MainActor
    func testProcessGroupDiscoveryIgnoresStaleLoginArguments() {
        let terminal = ChannelTerminalIdentity(
            surfaceID: "surface-3", coreSurfaceID: "101", foregroundPID: 60,
            executablePath: "/usr/bin/login",
            arguments: ["login", "-c", "exec /Users/test/.local/bin/traex"],
            processes: [ChannelProcessIdentity(
                pid: 60, executablePath: "/usr/bin/login",
                arguments: ["login", "-c", "exec /Users/test/.local/bin/traex"])],
            title: "Shell", cwd: "/Users/test/project")

        XCTAssertTrue(ChannelCoordinator.discoverLocalAgents(
            terminals: [terminal], sessions: [:]).isEmpty)
    }

    @MainActor
    func testGenericRuntimeRequiresHookPIDInsideForegroundGroup() throws {
        let terminal = ChannelTerminalIdentity(
            surfaceID: "surface-4", coreSurfaceID: "102", foregroundPID: 70,
            executablePath: "/usr/bin/login", arguments: ["login"],
            processes: [
                ChannelProcessIdentity(
                    pid: 70, executablePath: "/usr/bin/login", arguments: ["login"]),
                ChannelProcessIdentity(
                    pid: 71, executablePath: "/opt/homebrew/bin/node", arguments: ["node", "custom.js"]),
            ],
            title: "Agent terminal", cwd: "/Users/test/project")
        var matchingHook = SessionSnapshot()
        matchingHook.adeckSurfaceId = "surface-4"
        matchingHook.cliPid = 71
        matchingHook.source = "claude"
        let discovered = try XCTUnwrap(ChannelCoordinator.discoverLocalAgents(
            terminals: [terminal], sessions: ["matching": matchingHook]).first)
        XCTAssertEqual(discovered.source, "claude")
        XCTAssertEqual(discovered.agentPID, 71)

        matchingHook.cliPid = 999
        XCTAssertTrue(ChannelCoordinator.discoverLocalAgents(
            terminals: [terminal], sessions: ["stale": matchingHook]).isEmpty)
    }

    @MainActor
    func testRemoteSnapshotIncludesAllAdeckSurfaces() {
        let firstMobileAgent = channelAgent(surfaceID: "mobile-surface-1", sessionID: "local-1")
        let secondMobileAgent = channelAgent(surfaceID: "mobile-surface-2", sessionID: "local-2")
        let desktopAgent = channelAgent(surfaceID: "desktop-surface", sessionID: "desktop")

        let bindings = ChannelCoordinator.remoteSessionBindings(
            for: [desktopAgent, firstMobileAgent, secondMobileAgent],
            existing: [
                "mobile-surface-1": "mobile-session-1",
                "mobile-surface-2": "mobile-session-2",
                "stale-surface": "stale-session",
            ]
        )
        let result = ChannelCoordinator.remoteAgents(
            [desktopAgent, firstMobileAgent, secondMobileAgent],
            sessionIDsBySurface: bindings
        )

        XCTAssertNotNil(bindings["desktop-surface"])
        XCTAssertEqual(bindings["mobile-surface-1"], "mobile-session-1")
        XCTAssertEqual(bindings["mobile-surface-2"], "mobile-session-2")
        XCTAssertNil(bindings["stale-surface"])
        XCTAssertEqual(
            result.map(\.agent.surfaceID),
            ["desktop-surface", "mobile-surface-1", "mobile-surface-2"]
        )
    }

    @MainActor
    func testRemoteConversationPreservesOrderAndBoundsHistory() {
        let messages = (0..<(SessionSnapshot.conversationMessageLimit + 2)).map { index in
            ChatMessage(isUser: index.isMultiple(of: 2), text: "message-\(index)")
        }

        let conversation = ChannelCoordinator.remoteConversation(messages)

        XCTAssertEqual(conversation.count, SessionSnapshot.conversationMessageLimit)
        XCTAssertEqual(conversation.first?["text"] as? String, "message-2")
        XCTAssertEqual(conversation.last?["text"] as? String, "message-201")
        XCTAssertEqual(conversation.first?["is_user"] as? Bool, true)
        XCTAssertEqual(conversation.last?["is_user"] as? Bool, false)
    }

    @MainActor
    func testRemoteConversationOmitsPersistedInternalUserMessages() {
        let messages = [
            ChatMessage(isUser: true, text: "real prompt"),
            ChatMessage(
                isUser: true,
                text: "<task-notification>\n<status>completed</status>\n</task-notification>"
            ),
            ChatMessage(isUser: false, text: "real response"),
            ChatMessage(isUser: true, text: "<system-reminder>private context</system-reminder>"),
        ]

        let conversation = ChannelCoordinator.remoteConversation(messages)

        XCTAssertEqual(conversation.count, 2)
        XCTAssertEqual(conversation[0]["text"] as? String, "real prompt")
        XCTAssertEqual(conversation[0]["is_user"] as? Bool, true)
        XCTAssertEqual(conversation[1]["text"] as? String, "real response")
        XCTAssertEqual(conversation[1]["is_user"] as? Bool, false)
    }

    @MainActor
    func testRemoteSubmissionRecoversWhenIdleAcknowledgementTimesOut() {
        let now = Date()

        XCTAssertFalse(ChannelCoordinator.remoteSubmissionIsReady(
            status: .running,
            deadline: nil,
            now: now
        ))
        XCTAssertFalse(ChannelCoordinator.remoteSubmissionIsReady(
            status: .idle,
            deadline: now.addingTimeInterval(1),
            now: now
        ))
        XCTAssertTrue(ChannelCoordinator.remoteSubmissionIsReady(
            status: .idle,
            deadline: now.addingTimeInterval(-1),
            now: now
        ))
        XCTAssertFalse(ChannelCoordinator.remoteSubmissionIsReady(
            status: .idle,
            deadline: nil,
            now: now,
            hasPendingLaunchTask: true
        ))

        // Explicit force (Steer / --force) bypasses active status and cooldown,
        // while still respecting an unfinished initial launch handoff.
        XCTAssertTrue(ChannelCoordinator.remoteSubmissionIsReady(
            status: .running,
            deadline: now.addingTimeInterval(2),
            now: now,
            force: true
        ))
        XCTAssertFalse(ChannelCoordinator.remoteSubmissionIsReady(
            status: .running,
            deadline: nil,
            now: now,
            hasPendingLaunchTask: true,
            force: true
        ))
    }

    func testAccountAndQueueStorageUsesOwnerOnlyPermissions() throws {
        let account = WeChatAccount(
            botToken: "secret", accountID: "bot-test",
            baseURL: "https://ilinkai.weixin.qq.com", userID: "owner", createdAt: Date())
        try WeChatChannelStore.saveAccount(account)
        let loaded = try XCTUnwrap(WeChatChannelStore.loadAccount())
        XCTAssertEqual(loaded.botToken, account.botToken)
        XCTAssertEqual(loaded.accountID, account.accountID)
        XCTAssertEqual(loaded.baseURL, account.baseURL)
        XCTAssertEqual(loaded.userID, account.userID)
        XCTAssertEqual(loaded.createdAt.timeIntervalSince1970, account.createdAt.timeIntervalSince1970, accuracy: 1)
        let channelDirectory = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.adeck.mac")
            .appendingPathComponent("channels/wechat")
        let accountURL = channelDirectory.appendingPathComponent("account.json")
        let attributes = try FileManager.default.attributesOfItem(atPath: accountURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testInboxAndDedupStateRoundTrip() {
        let message = WeChatInboundMessage(
            id: 42, fromUserID: "owner", contextToken: "ctx",
            text: "status", hasUnsupportedMedia: false)
        WeChatChannelStore.saveInbox([message])
        WeChatChannelStore.saveMessageIDs([1, 42])
        XCTAssertEqual(WeChatChannelStore.loadInbox(), [message])
        XCTAssertEqual(WeChatChannelStore.loadMessageIDs(), [1, 42])
    }

    @MainActor
    func testPermissionResolutionUsesRequestID() async throws {
        let state = AppState()
        let firstData = Data(#"{"hook_event_name":"PermissionRequest","session_id":"one","tool_name":"Bash"}"#.utf8)
        let secondData = Data(#"{"hook_event_name":"PermissionRequest","session_id":"two","tool_name":"Read"}"#.utf8)
        let firstEvent = try XCTUnwrap(HookEvent(from: firstData))
        let secondEvent = try XCTUnwrap(HookEvent(from: secondData))
        let firstID = UUID()
        let secondID = UUID()
        let first = Task { @MainActor in
            await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
                state.permissionQueue.append(PermissionRequest(
                    id: firstID, event: firstEvent, continuation: continuation))
            }
        }
        let second = Task { @MainActor in
            await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
                state.permissionQueue.append(PermissionRequest(
                    id: secondID, event: secondEvent, continuation: continuation))
            }
        }
        await Task.yield()
        XCTAssertTrue(state.approvePermission(id: secondID))
        let secondReply = await second.value
        XCTAssertTrue(String(decoding: secondReply, as: UTF8.self).contains("allow"))
        XCTAssertEqual(state.permissionQueue.map(\.id), [firstID])
        XCTAssertTrue(state.denyPermission(id: firstID))
        let firstReply = await first.value
        XCTAssertTrue(String(decoding: firstReply, as: UTF8.self).contains("deny"))
    }

    func testInteractiveChannelEnablesAgentStatusPromptHandling() throws {
        let suite = "ChannelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: SettingsKey.channelInteractiveOnline)
        defaults.set(["hook-session"], forKey: SettingsKey.channelRoutedHookSessions)

        XCTAssertTrue(HookServer.shouldHandlePromptsInAgentStatus(
            defaults: defaults,
            sessionID: "hook-session"
        ))
        XCTAssertFalse(HookServer.shouldHandlePromptsInAgentStatus(
            defaults: defaults,
            sessionID: "local-session"
        ))
    }

    func testChannelConversationIdentitySeparatesThreads() {
        let main = ChannelConversationID(provider: .weChat, chatID: "owner", threadID: nil)
        let thread = ChannelConversationID(
            provider: .weChat,
            chatID: "owner",
            threadID: "thread"
        )

        XCTAssertNotEqual(main, thread)
    }

    @MainActor
    func testAnswerTerminalQuestionValidatesAndDispatchesAnswers() {
        let suiteName = "ChannelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let coordinator = ChannelCoordinator(defaults: defaults)
        var capturedSource: String?
        var capturedAnswers: [ChannelTerminalQuestionAnswer]?
        coordinator.integration.answerTerminalQuestion = { _, _, _, source, _, answers in
            capturedSource = source
            capturedAnswers = answers
            return true
        }

        // Rejects unknown target safely.
        let missingOutcome = coordinator.performRemoteAction(
            "answer_terminal_question",
            payload: [
                "session_id": "missing",
                "expected_foreground_pid": 1,
                "expected_agent_pid": 2,
                "answers": [["option_indices": [0], "option_count": 2]],
            ]
        )
        if case .rejected(let code) = missingOutcome {
            XCTAssertEqual(code, "agent_target_changed")
        } else {
            XCTFail("Expected rejection for missing target")
        }
        XCTAssertNil(capturedSource)
        XCTAssertNil(capturedAnswers)

        // Verify ChannelTerminalQuestionAnswer value semantics.
        let answer = ChannelTerminalQuestionAnswer(
            optionIndices: [0, 2],
            customText: "Custom detail",
            isMultiSelect: true,
            optionCount: 3
        )
        XCTAssertEqual(answer.optionIndices, [0, 2])
        XCTAssertEqual(answer.customText, "Custom detail")
        XCTAssertTrue(answer.isMultiSelect)
        XCTAssertEqual(answer.optionCount, 3)
    }

    private func channelAgent(surfaceID: String, sessionID: String) -> ChannelAgentSnapshot {
        ChannelAgentSnapshot(
            id: sessionID,
            shortID: sessionID,
            sessionID: sessionID,
            hookSessionID: nil,
            source: "claude",
            displayName: "Claude Code",
            title: sessionID,
            cwd: "/tmp",
            status: .idle,
            surfaceID: surfaceID,
            coreSurfaceID: surfaceID,
            foregroundPID: 1,
            agentPID: 2,
            executablePath: "/usr/bin/claude",
            lastActivity: Date(),
            lastAssistantMessage: nil,
            interrupted: false
        )
    }
}
