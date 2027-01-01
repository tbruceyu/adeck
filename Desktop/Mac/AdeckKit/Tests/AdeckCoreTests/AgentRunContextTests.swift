import Foundation
import XCTest
@testable import AdeckCore

final class AgentRunContextTests: XCTestCase {
    func testDecodesNestedWireContext() throws {
        let context = try XCTUnwrap(AgentRunContext.decode(from: [
            "adeck_run_context": [
                "run_id": "worker-1",
                "parent_run_id": "ticket-1",
                "root_run_id": "objective-1",
                "definition_id": "ios-worker",
                "role": "worker",
                "notification_policy": "root_only",
            ],
        ]))

        XCTAssertEqual(context.runID, "worker-1")
        XCTAssertEqual(context.parentRunID, "ticket-1")
        XCTAssertEqual(context.rootRunID, "objective-1")
        XCTAssertEqual(context.definitionID, "ios-worker")
        XCTAssertEqual(context.role, .worker)
        XCTAssertEqual(context.notificationPolicy, .rootOnly)
    }

    func testRootOnlyWorkerSuppressesChildPresentation() {
        let context = AgentRunContext(
            runID: "worker-1",
            parentRunID: "ticket-1",
            rootRunID: "objective-1",
            definitionID: "backend-worker",
            role: .worker,
            notificationPolicy: .rootOnly
        )

        XCTAssertEqual(
            AgentNotificationAggregationPolicy.presentation(for: context),
            .suppressChild
        )
    }

    func testRootOnlyAdeckDaemonPresentsRootNotification() {
        let context = AgentRunContext(
            runID: "objective-1",
            parentRunID: nil,
            rootRunID: "objective-1",
            definitionID: nil,
            role: .adeckDaemon,
            notificationPolicy: .rootOnly
        )

        XCTAssertEqual(
            AgentNotificationAggregationPolicy.presentation(for: context),
            .presentRoot(rootRunID: "objective-1")
        )
    }

    func testStandaloneSessionKeepsExistingNotificationBehavior() {
        XCTAssertEqual(
            AgentNotificationAggregationPolicy.presentation(for: nil),
            .presentStandalone
        )
    }

    func testReducerPersistsRunContext() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "hook_event_name": "SessionStart",
            "session_id": "session-1",
            "adeck_run_context": [
                "run_id": "worker-1",
                "parent_run_id": "ticket-1",
                "root_run_id": "objective-1",
                "definition_id": "backend-worker",
                "role": "worker",
                "notification_policy": "root_only",
            ],
        ])
        let event = try XCTUnwrap(HookEvent(from: data))
        var sessions: [String: SessionSnapshot] = [:]

        _ = reduceEvent(sessions: &sessions, event: event, maxHistory: 20)

        XCTAssertEqual(sessions["session-1"]?.runContext?.rootRunID, "objective-1")
        XCTAssertEqual(sessions["session-1"]?.runContext?.definitionID, "backend-worker")
    }
}
