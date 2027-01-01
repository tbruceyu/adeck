import Foundation
import Testing
@testable import Adeck

@Suite("AdeckDaemonDebugPanel")
struct AdeckDaemonDebugPanelTests {
    @Test("debugPanelEnabled defaults to false and persists changes")
    @MainActor
    func debugPanelSettingDefaultsAndPersists() {
        let suiteName = "AdeckDaemonDebugPanelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(!AdeckDaemonSettings.isDebugPanelEnabled(defaults: defaults))
        let settings = AdeckDaemonSettings(defaults: defaults)
        #expect(!settings.debugPanelEnabled)

        settings.debugPanelEnabled = true
        #expect(AdeckDaemonSettings.isDebugPanelEnabled(defaults: defaults))

        let reloaded = AdeckDaemonSettings(defaults: defaults)
        #expect(reloaded.debugPanelEnabled)
    }

    @Test("turnTimeoutMinutes defaults to 30, allows 0 for unlimited, clamps bounds, and persists")
    @MainActor
    func turnTimeoutMinutesDefaultsClampsAndPersists() {
        let suiteName = "AdeckDaemonTurnTimeoutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(AdeckDaemonSettings.configuredTurnTimeoutMinutes(defaults: defaults) == 30)
        let settings = AdeckDaemonSettings(defaults: defaults)
        #expect(settings.turnTimeoutMinutes == 30)

        settings.turnTimeoutMinutes = 0
        #expect(settings.turnTimeoutMinutes == 0)
        #expect(AdeckDaemonSettings.configuredTurnTimeoutMinutes(defaults: defaults) == 0)
        #expect(AdeckDaemonSettings(defaults: defaults).turnTimeoutMinutes == 0)

        settings.turnTimeoutMinutes = -10
        #expect(settings.turnTimeoutMinutes == 0)

        settings.turnTimeoutMinutes = 9999
        #expect(settings.turnTimeoutMinutes == AdeckDaemonSettings.maxTurnTimeoutMinutes)

        settings.turnTimeoutMinutes = 45
        #expect(AdeckDaemonSettings(defaults: defaults).turnTimeoutMinutes == 45)
    }

    @Test("makeEvent classifies event categories and extracts tool and metadata summary")
    func eventParsingAndCategorization() {
        let raw = """
        {
          "session_id": "sess-1",
          "dispatch_id": "disp-42",
          "target_id": "local",
          "payload": {
            "executor": "codex",
            "state": "running",
            "current_tool": "Bash",
            "progress_note": "Running swift test\\non macOS"
          }
        }
        """
        let event = AdeckDaemonDebugPanelLogic.makeEvent(
            seq: 17,
            eventType: "dispatch.note",
            rawJSON: raw
        )

        #expect(event.category == .dispatch)
        #expect(event.sessionID == "sess-1")
        #expect(event.dispatchID == "disp-42")
        #expect(event.targetID == "local")
        #expect(event.summary.contains("codex"))
        #expect(event.summary.contains("running"))
        #expect(event.summary.contains("tool=Bash"))
        #expect(!event.summary.contains("\n"))

        #expect(AdeckDaemonDebugPanelLogic.category(for: "turn.status") == .coordinator)
        #expect(AdeckDaemonDebugPanelLogic.category(for: "hook.event") == .hook)
        #expect(AdeckDaemonDebugPanelLogic.category(for: "attention.opened") == .attention)
        #expect(AdeckDaemonDebugPanelLogic.category(for: "cron.deliver") == .other)
    }

    @Test("appendEvent preserves newest-first order and bounds buffer size")
    func eventBufferBounding() {
        var buffer: [AdeckDaemonDebugEvent] = []
        for idx in 1...5 {
            let ev = AdeckDaemonDebugPanelLogic.makeEvent(
                seq: Int64(idx),
                eventType: "dispatch.note",
                rawJSON: "{\"payload\":{\"note\":\"item \(idx)\"}}"
            )
            buffer = AdeckDaemonDebugPanelLogic.appendEvent(ev, to: buffer, maxCount: 3)
        }
        #expect(buffer.count == 3)
        #expect(buffer.map(\.seq) == [5, 4, 3])
    }

    @Test("dispatches decode rich fields, build disambiguated titles, and sort active first")
    func dispatchDecodingAndSorting() throws {
        let json = """
        [
          {
            "id": "11111111-aaaa",
            "session_id": "sess-1",
            "target_id": "local",
            "executor": "claude",
            "model": "sonnet",
            "surface": "headless",
            "workspace_path": "/tmp/agentic-tty",
            "pid": 1234,
            "prompt": "Fix failing test",
            "attempt": 2,
            "state": "succeeded",
            "summary": "All green",
            "updated_at": "2026-12-18T12:00:00Z"
          },
          {
            "id": "22222222-bbbb",
            "session_id": "sess-1",
            "target_id": "prod-box",
            "executor": "codex",
            "workspace_path": "/srv/repo",
            "state": "running",
            "current_tool": "Edit",
            "progress_note": "Patching handler",
            "tail_output": "editing file...",
            "updated_at": "2026-12-18T11:59:00Z"
          },
          {
            "id": "33333333-cccc",
            "session_id": "sess-2",
            "target_id": "local",
            "executor": "gemini",
            "workspace_path": "/tmp/other",
            "state": "running",
            "updated_at": "2026-12-18T12:01:00Z"
          }
        ]
        """
        let decoded = try JSONDecoder().decode([AdeckDaemonDebugDispatch].self, from: Data(json.utf8))
        #expect(decoded[0].pid == 1234)
        #expect(decoded[0].attempt == 2)
        #expect(decoded[0].disambiguatedTitle == "claude (sonnet) · local · agentic-tty")
        #expect(decoded[1].disambiguatedTitle == "codex · prod-box · repo")
        #expect(decoded[1].tailOutput == "editing file...")

        let scoped = AdeckDaemonDebugPanelLogic.sortedDispatches(decoded, scopedToSessionID: "sess-1")
        #expect(scoped.map(\.id) == ["22222222-bbbb", "11111111-aaaa"])
    }

    @Test("filteredEvents applies category, session scope, and query filters")
    func eventFiltering() {
        let ev1 = AdeckDaemonDebugPanelLogic.makeEvent(
            seq: 1,
            eventType: "dispatch.launched",
            rawJSON: "{\"session_id\":\"s1\",\"dispatch_id\":\"d1\",\"payload\":{\"executor\":\"codex\",\"current_tool\":\"Bash\"}}"
        )
        let ev2 = AdeckDaemonDebugPanelLogic.makeEvent(
            seq: 2,
            eventType: "turn.status",
            rawJSON: "{\"session_id\":\"s2\",\"payload\":{\"status\":\"Thinking\"}}"
        )
        let all = [ev2, ev1]

        let onlyDispatch = AdeckDaemonDebugPanelLogic.filteredEvents(
            all,
            category: .dispatch,
            searchQuery: "",
            scopedToSessionID: nil
        )
        #expect(onlyDispatch.map(\.seq) == [1])

        let byQuery = AdeckDaemonDebugPanelLogic.filteredEvents(
            all,
            category: .all,
            searchQuery: "bash",
            scopedToSessionID: "s1"
        )
        #expect(byQuery.map(\.seq) == [1])

        let mismatchedSession = AdeckDaemonDebugPanelLogic.filteredEvents(
            all,
            category: .all,
            searchQuery: "bash",
            scopedToSessionID: "s2"
        )
        #expect(mismatchedSession.isEmpty)
    }

    @Test("shouldRecordDaemonEvent excludes passive host CLI events and retains AdeckDaemon-owned hooks")
    func daemonEventOwnershipFiltering() {
        let passiveUpdate = AdeckDaemonDebugPanelLogic.makeEvent(
            seq: 10,
            eventType: "passive_session.updated",
            rawJSON: "{\"target_id\":\"local\",\"payload\":{\"source\":\"cursor-cli\",\"status\":\"running\"}}"
        )
        #expect(!AdeckDaemonDebugPanelLogic.shouldRecordDaemonEvent(passiveUpdate))

        let hostHook = AdeckDaemonDebugPanelLogic.makeEvent(
            seq: 11,
            eventType: "hook.event",
            rawJSON: "{\"target_id\":\"local\",\"payload\":{\"source\":\"google-antigravity\",\"event\":\"PreInvocation\"}}"
        )
        #expect(!AdeckDaemonDebugPanelLogic.shouldRecordDaemonEvent(hostHook))

        let coordinatorHook = AdeckDaemonDebugPanelLogic.makeEvent(
            seq: 12,
            eventType: "hook.event",
            rawJSON: "{\"session_id\":\"sa-sess-1\",\"target_id\":\"local\",\"payload\":{\"source\":\"claude\",\"event\":\"Stop\"}}"
        )
        #expect(AdeckDaemonDebugPanelLogic.shouldRecordDaemonEvent(coordinatorHook))

        let dispatchHook = AdeckDaemonDebugPanelLogic.makeEvent(
            seq: 13,
            eventType: "hook.event",
            rawJSON: "{\"dispatch_id\":\"disp-1\",\"target_id\":\"local\",\"payload\":{\"source\":\"codex\",\"event\":\"PreToolUse\"}}"
        )
        #expect(AdeckDaemonDebugPanelLogic.shouldRecordDaemonEvent(dispatchHook))

        let delta = AdeckDaemonDebugPanelLogic.makeEvent(
            seq: 14,
            eventType: "turn.delta",
            rawJSON: "{\"session_id\":\"sa-sess-1\",\"payload\":{\"delta\":\"hi\"}}"
        )
        #expect(!AdeckDaemonDebugPanelLogic.shouldRecordDaemonEvent(delta))

        let dispatchEvent = AdeckDaemonDebugPanelLogic.makeEvent(
            seq: 15,
            eventType: "dispatch.launched",
            rawJSON: "{\"session_id\":\"sa-sess-1\",\"dispatch_id\":\"disp-1\",\"payload\":{\"executor\":\"codex\"}}"
        )
        #expect(AdeckDaemonDebugPanelLogic.shouldRecordDaemonEvent(dispatchEvent))
    }

    @Test("coordinator turns decode from Rust daemon snapshot and update live from Feishu SSE events")
    func coordinatorTurnsDecodeAndLiveUpdate() throws {
        let startedRaw = """
        {
          "seq": 100,
          "event_type": "turn.started",
          "session_id": "sess-feishu",
          "payload": {
            "run_id": "run-1",
            "session_id": "sess-feishu",
            "session_key": "feishu:bot:p2p:chat1:root:m1",
            "session_title": "hi",
            "channel_kind": "feishu_cli",
            "coordinator_cli": "agy",
            "model": "gemini-4-neon-high",
            "workspace_path": "/tmp/ws",
            "pid": 4321,
            "resumed": false,
            "phase": "running",
            "status_text": "Starting turn…",
            "prompt_preview": "hi",
            "output_char_count": 0,
            "started_at": "2026-12-18T11:16:37Z",
            "updated_at": "2026-12-18T11:16:37Z"
          }
        }
        """

        var turns = AdeckDaemonDebugPanelLogic.applyCoordinatorEvent(
            eventType: "turn.started",
            rawJSON: startedRaw,
            to: []
        )
        #expect(turns.count == 1)
        #expect(turns[0].runID == "run-1")
        #expect(turns[0].channelKind == "feishu_cli")
        #expect(turns[0].coordinatorCLI == "agy")
        #expect(turns[0].pid == 4321)
        #expect(turns[0].isActive)

        let deltaRaw = """
        {
          "session_id": "sess-feishu",
          "payload": {
            "run_id": "run-1",
            "delta": "Hello",
            "accumulated_len": 42
          }
        }
        """
        turns = AdeckDaemonDebugPanelLogic.applyCoordinatorEvent(
            eventType: "turn.delta",
            rawJSON: deltaRaw,
            to: turns
        )
        #expect(turns[0].outputCharCount == 42)

        let completedRaw = """
        {
          "seq": 101,
          "event_type": "turn.completed",
          "session_id": "sess-feishu",
          "payload": {
            "run_id": "run-1",
            "session_id": "sess-feishu",
            "session_key": "feishu:bot:p2p:chat1:root:m1",
            "session_title": "hi",
            "channel_kind": "feishu_cli",
            "coordinator_cli": "agy",
            "model": "gemini-4-neon-high",
            "workspace_path": "/tmp/ws",
            "pid": null,
            "resumed": false,
            "phase": "completed",
            "status_text": null,
            "prompt_preview": "hi",
            "output_char_count": 42,
            "exit_code": 0,
            "started_at": "2026-12-18T11:16:37Z",
            "updated_at": "2026-12-18T11:16:46Z",
            "finished_at": "2026-12-18T11:16:46Z"
          }
        }
        """
        turns = AdeckDaemonDebugPanelLogic.applyCoordinatorEvent(
            eventType: "turn.completed",
            rawJSON: completedRaw,
            to: turns
        )
        #expect(turns.count == 1)
        #expect(turns[0].phase == .completed)
        #expect(!turns[0].isActive)
        #expect(turns[0].exitCode == 0)

        let scopedOther = AdeckDaemonDebugPanelLogic.sortedCoordinatorTurns(turns, scopedToSessionID: "sess-other")
        #expect(scopedOther.isEmpty)
        let scopedHit = AdeckDaemonDebugPanelLogic.sortedCoordinatorTurns(turns, scopedToSessionID: "sess-feishu")
        #expect(scopedHit.count == 1)
    }

    @Test("mergeEvents deduplicates hydrated and live daemon events by seq")
    func eventMergingDeduplicatesBySeq() {
        let ev1 = AdeckDaemonDebugPanelLogic.makeEvent(seq: 10, eventType: "turn.started", rawJSON: "{}")
        let ev2 = AdeckDaemonDebugPanelLogic.makeEvent(seq: 11, eventType: "turn.completed", rawJSON: "{}")
        let ev1Dup = AdeckDaemonDebugPanelLogic.makeEvent(seq: 10, eventType: "turn.started", rawJSON: "{}")

        let merged = AdeckDaemonDebugPanelLogic.mergeEvents([ev2, ev1Dup], into: [ev1])
        #expect(merged.map(\.seq) == [11, 10])
    }
}
