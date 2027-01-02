import Foundation
import Testing
@testable import Adeck

@Suite("Mobile Unified Session Search")
struct MobileSessionSearchTests {
    @Test("Decodes AdeckDaemon sessions.search JSON payload accurately")
    func decodesDaemonUnifiedSearchPayload() throws {
        let json = """
        {
          "query": "WebRTC",
          "scope": "all",
          "total_count": 2,
          "items": [
            {
              "id": "sess-live-1",
              "bucket": "running",
              "kind": "agent",
              "source": "claude",
              "surface_mode": "terminal",
              "live_status": "working",
              "title": "Fix iOS WebRTC reconnect race",
              "directory_path": "/Users/dev/adeck1",
              "short_directory": "adeck1",
              "terminal_id": "term-9",
              "last_modified_ms": 1735689600000,
              "total_hits": 3,
              "title_matched": true,
              "snippets": [
                {
                  "turn_index": 2,
                  "role": "tool",
                  "excerpt": "rg WebRTC Mobile/iOS/AdeckMobile",
                  "match_count": 2,
                  "timestamp_ms": 1735689600000
                }
              ]
            },
            {
              "id": "bot-sess-1",
              "bucket": "bot",
              "kind": "bot",
              "source": "bot",
              "surface_mode": "bot",
              "live_status": "idle",
              "title": "Gateway WebRTC alert review",
              "directory_path": "",
              "short_directory": "OnCall Bot",
              "bot_id": "oncall",
              "bot_name": "OnCall Bot",
              "last_modified_ms": 1735686000000,
              "total_hits": 1,
              "title_matched": true,
              "snippets": []
            }
          ]
        }
        """
        let data = try #require(json.data(using: .utf8))
        let decoded = try JSONDecoder().decode(RemoteUnifiedSessionSearchResponse.self, from: data)
        #expect(decoded.query == "WebRTC")
        #expect(decoded.total_count == 2)
        #expect(decoded.bucketCounts == (2, 1, 1, 0))
        #expect(decoded.items[0].isWorking)
        #expect(decoded.items[0].isTerminalMode)
        #expect(decoded.items[0].inlineTagLabel == "adeck1")
        #expect(decoded.items[0].snippets.first?.isMonospacedCode == true)
        #expect(decoded.items[1].inlineTagLabel == "OnCall Bot")
        #expect(decoded.items(for: .bot).count == 1)
        #expect(decoded.items(for: .running).count == 1)
    }

    @Test("Local fallback search merges running agents, bots, and history in bucket priority order")
    func localFallbackSearchMergesAndRanksBuckets() {
        let liveAgent = RemoteAgent(
            id: "dev-1::live::1",
            session_id: "live-1",
            device_id: "dev-1",
            source: "codex",
            display_name: "Codex",
            title: "Investigate WebRTC reconnect",
            cwd: "/Users/dev/adeck1",
            status: .running,
            terminal_id: "term-1",
            foreground_pid: 100,
            agent_pid: 101,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: "Check WebRTC state transitions",
            last_assistant_message: "Tracing ICE state machine",
            messages: nil,
            last_activity: "2026-12-31T10:00:00Z",
            prompt_submitted_at: "2026-12-31T10:00:00Z",
            interrupted: false
        )
        let botSession = BotConversationSummary(
            id: "bot-1",
            device_id: "dev-1",
            agentID: "architect",
            title: "Daily WebRTC health report",
            preview: "All WebRTC checks green",
            message_count: 4,
            has_active_run: false,
            active_run_state: nil,
            pinned: false,
            pinned_at: nil,
            created_at: "2026-12-31T08:00:00Z",
            updated_at: "2026-12-31T09:00:00Z"
        )
        let archivedAgent = RemoteHistorySessionSummary(
            session_id: "hist-1",
            source: "claude",
            display_name: "Claude Code",
            title: "Refactor WebRTC transport",
            cwd: "/Users/dev/adeck1",
            last_modified_secs: 1_735_600_000,
            transcript_path: "/tmp/hist-1.jsonl",
            supports_resume: true
        ).toRemoteAgent(deviceID: "dev-1")
        let archivedRecord = SavedAgentSessionRecord(
            deviceID: "dev-1",
            sessionID: "hist-1",
            deviceName: "Dev Mac",
            agent: archivedAgent,
            lastSeenLiveAt: Date(timeIntervalSince1970: 1_735_600_000),
            hasCachedDetail: false
        )

        let res = MobileSearchHighlighter.localFallbackSearch(
            query: "webrtc",
            deviceID: "dev-1",
            liveAgents: [liveAgent],
            botSessions: [botSession],
            botProfiles: [RemoteBotProfile(id: "architect", name: "architect", title: "Architect")],
            archivedSessions: [archivedRecord]
        )

        #expect(res.items.count == 3)
        #expect(res.items.map(\.bucket) == ["running", "bot", "history"])
        #expect(res.items[0].total_hits >= 2)
        #expect(res.items[1].inlineTagLabel == "Architect")
        #expect(res.items[2].short_directory == "adeck1")
    }

    @Test("In-thread matchingEntryIDs locates matches across user, assistant, and diff entries")
    func matchingEntryIDsAcrossKinds() {
        let entries: [RenderedThreadEntry] = [
            RenderedThreadEntry(id: "e1", turnID: "t1", kind: .userPrompt(text: "Please check WebRTC fallback")),
            RenderedThreadEntry(id: "e2", turnID: "t1", kind: .assistantMessage(text: "Unrelated prose", isLastInTurn: true, duration: nil, isProvisional: false)),
            RenderedThreadEntry(id: "e3", turnID: "t2", kind: .assistantMessage(text: "Patched webrtc ICE retry", isLastInTurn: true, duration: nil, isProvisional: false)),
        ]
        let matched = MobileSearchHighlighter.matchingEntryIDs(in: entries, query: "WebRTC")
        #expect(matched == ["e1", "e3"])
    }
}
