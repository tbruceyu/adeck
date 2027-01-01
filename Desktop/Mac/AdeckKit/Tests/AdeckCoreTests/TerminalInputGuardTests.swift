import AdeckCore
import AdeckHUD
import XCTest

final class TerminalInputGuardTests: XCTestCase {

    // MARK: - Per-Agent Interactive Input Policy

    func testDefaultPoliciesMatchCLICapabilities() {
        let agy = AgentInteractiveInputPolicy.defaultPolicy(for: "agy")
        XCTAssertEqual(agy.busyQueue, .enter)
        XCTAssertEqual(agy.busySteer, .altM)
        XCTAssertTrue(agy.supportsNativeSteer)
        XCTAssertTrue(agy.supportsTerminalBusyQueue)
        XCTAssertTrue(agy.supportsTerminalQueuePromote)
        XCTAssertEqual(agy.terminalQueuePromoteKey, .altM)
        XCTAssertEqual(agy.submitKey(isBusy: false, mode: .normal), .enter)
        XCTAssertEqual(agy.submitKey(isBusy: true, mode: .queue), .enter)
        XCTAssertEqual(agy.submitKey(isBusy: true, mode: .steer), .altM)

        let codex = AgentInteractiveInputPolicy.defaultPolicy(for: "codex")
        XCTAssertEqual(codex.busyQueue, .tab)
        XCTAssertEqual(codex.busySteer, .enter)
        XCTAssertTrue(codex.supportsNativeSteer)
        XCTAssertFalse(codex.supportsTerminalQueuePromote)
        XCTAssertNil(codex.terminalQueuePromoteKey)
        XCTAssertEqual(codex.submitKey(isBusy: true, mode: .queue), .tab)
        XCTAssertEqual(codex.submitKey(isBusy: true, mode: .steer), .enter)

        let trae = AgentInteractiveInputPolicy.defaultPolicy(for: "traecli")
        XCTAssertEqual(trae.busyQueue, .tab)
        XCTAssertEqual(trae.busySteer, .enter)
        XCTAssertTrue(trae.supportsNativeSteer)
        XCTAssertFalse(trae.supportsTerminalQueuePromote)
        XCTAssertEqual(trae.submitKey(isBusy: true, mode: .queue), .tab)
        XCTAssertEqual(trae.submitKey(isBusy: true, mode: .steer), .enter)

        let claude = AgentInteractiveInputPolicy.defaultPolicy(for: "claude")
        XCTAssertEqual(claude.busyQueue, .enter)
        XCTAssertEqual(claude.busySteer, .none)
        XCTAssertFalse(claude.supportsNativeSteer)
        XCTAssertTrue(claude.supportsTerminalBusyQueue)
        XCTAssertFalse(claude.supportsTerminalQueuePromote)
        XCTAssertEqual(claude.submitKey(isBusy: true, mode: .queue), .enter)

        let cursor = AgentInteractiveInputPolicy.defaultPolicy(for: "cursor")
        XCTAssertEqual(cursor.busyQueue, .hostQueue)
        XCTAssertEqual(cursor.busySteer, .none)
        XCTAssertFalse(cursor.supportsNativeSteer)
        XCTAssertFalse(cursor.supportsTerminalBusyQueue)
        XCTAssertNil(cursor.submitKey(isBusy: true, mode: .queue))
        XCTAssertEqual(cursor.submitKey(isBusy: false, mode: .normal), .enter)
    }

    // MARK: - Layer 1 & Layer 2 Viewport Readiness Gate

    func testBlocksWhenTasksOverlayIsOpen() {
        let agyPolicy = AgentInteractiveInputPolicy.defaultPolicy(for: "agy")
        let tasksViewport = """
        Background Tasks (2)
        1. npm run test    running   12s
        2. cargo build     done      4s
        ↑↓ to navigate · Enter to inspect · Esc to close
        """

        let readiness = TerminalInputGuard.assessReadiness(
            viewportText: tasksViewport,
            policy: agyPolicy,
            agentStatus: .running,
            hasActiveHookPrompt: false
        )

        guard case .blocked(let reason, _) = readiness else {
            return XCTFail("Expected overlayOpen block, got \(readiness)")
        }
        XCTAssertEqual(reason, .overlayOpen)
        XCTAssertTrue(reason.canDismissWithEscape)
    }

    func testBlocksWhenUnknownScreenHidesMainComposer() {
        let agyPolicy = AgentInteractiveInputPolicy.defaultPolicy(for: "agy")
        let unknownViewport = """
        diff --git a/src/main.rs b/src/main.rs
        +fn hello() {}
        -fn old() {}
        (END)
        """

        let readiness = TerminalInputGuard.assessReadiness(
            viewportText: unknownViewport,
            policy: agyPolicy,
            agentStatus: .idle,
            hasActiveHookPrompt: false
        )

        guard case .blocked(let reason, _) = readiness else {
            return XCTFail("Expected notAtMainComposer block, got \(readiness)")
        }
        XCTAssertEqual(reason, .notAtMainComposer)
        XCTAssertTrue(reason.canDismissWithEscape)
    }

    func testBlocksWhenInteractiveHookPromptIsActive() {
        let agyPolicy = AgentInteractiveInputPolicy.defaultPolicy(for: "agy")
        let normalViewport = """
        ❯
        ? for shortcuts   auto · Gemini
        """

        let readiness = TerminalInputGuard.assessReadiness(
            viewportText: normalViewport,
            policy: agyPolicy,
            agentStatus: .waitingApproval,
            hasActiveHookPrompt: true
        )

        guard case .blocked(let reason, _) = readiness else {
            return XCTFail("Expected interactivePrompt block, got \(readiness)")
        }
        XCTAssertEqual(reason, .interactivePrompt)
        XCTAssertFalse(reason.canDismissWithEscape)
    }

    func testBlocksWhenUserHasTypedUnsentDraftInTerminal() {
        let claudePolicy = AgentInteractiveInputPolicy.defaultPolicy(for: "claude")
        let draftViewport = """
        Thinking...
        ────────────────────────────────────────
        ❯ please refactor the authentication module
        ────────────────────────────────────────
        ? for shortcuts · esc to interrupt
        """

        let readiness = TerminalInputGuard.assessReadiness(
            viewportText: draftViewport,
            policy: claudePolicy,
            agentStatus: .running,
            hasActiveHookPrompt: false
        )

        guard case .blocked(let reason, _) = readiness else {
            return XCTFail("Expected userDraftPresent block, got \(readiness)")
        }
        XCTAssertEqual(reason, .userDraftPresent)
        XCTAssertFalse(reason.canDismissWithEscape)
    }

    func testAllowsMainComposerWithEmptyOrPlaceholderPromptWhileBusy() {
        let agyPolicy = AgentInteractiveInputPolicy.defaultPolicy(for: "agy")
        let busyAgyViewport = """
        Running tool read_file...
        ────────────────────────────────────────
        ❯ Type a message...
        ────────────────────────────────────────
        esc to interrupt · ? for shortcuts   auto · Gemini
        """
        XCTAssertEqual(
            TerminalInputGuard.assessReadiness(
                viewportText: busyAgyViewport,
                policy: agyPolicy,
                agentStatus: .running,
                hasActiveHookPrompt: false
            ),
            .ready
        )

        let codexPolicy = AgentInteractiveInputPolicy.defaultPolicy(for: "codex")
        let busyCodexViewport = """
        Working (4s · esc to interrupt)
        › Try "fix typecheck errors"
        tab to queue message · 92% context left
        """
        XCTAssertEqual(
            TerminalInputGuard.assessReadiness(
                viewportText: busyCodexViewport,
                policy: codexPolicy,
                agentStatus: .running,
                hasActiveHookPrompt: false
            ),
            .ready
        )
    }

    // MARK: - Layer 4 Post-Send Consumption Check

    func testPostSendConsumptionDetectsStuckUnconsumedDraft() {
        let stuckViewport = """
        ────────────────────────────────────────
        ❯ add unit tests for the new queue
        ────────────────────────────────────────
        ? for shortcuts · esc to interrupt
        """
        XCTAssertFalse(
            TerminalInputGuard.didSubmitConsumeText(
                afterViewport: stuckViewport,
                submittedText: "add unit tests for the new queue"
            )
        )

        let consumedViewport = """
        Queued (1): add unit tests for the new queue
        ────────────────────────────────────────
        ❯
        ────────────────────────────────────────
        ? for shortcuts · esc to interrupt
        """
        XCTAssertTrue(
            TerminalInputGuard.didSubmitConsumeText(
                afterViewport: consumedViewport,
                submittedText: "add unit tests for the new queue"
            )
        )
    }

    // MARK: - HostAgentInputQueueStore

    @MainActor
    func testHostQueueStorePrioritizesSteerAndPrunesDeadSurfaces() {
        let store = HostAgentInputQueueStore()
        let first = store.enqueue(
            surfaceID: "s1",
            text: "first queued",
            mode: .queue,
            blockReason: .overlayOpen,
            blockDetail: "Tasks open"
        )
        let steer = store.enqueue(
            surfaceID: "s1",
            text: "urgent steer",
            mode: .steer,
            blockReason: .overlayOpen,
            blockDetail: "Tasks open",
            prioritizeFront: true
        )
        XCTAssertNotNil(first)
        XCTAssertNotNil(steer)

        let snapshot = store.snapshot(forSurfaceID: "s1")
        XCTAssertEqual(snapshot?.items.map(\.text), ["urgent steer", "first queued"])
        XCTAssertEqual(snapshot?.canDismissOverlay, true)

        let popped = store.popNext(surfaceID: "s1")
        XCTAssertEqual(popped?.text, "urgent steer")
        XCTAssertEqual(store.snapshot(forSurfaceID: "s1")?.items.count, 1)

        store.pruneDeadSurfaces(activeSurfaceIDs: ["other"])
        XCTAssertNil(store.snapshot(forSurfaceID: "s1"))
    }
}
