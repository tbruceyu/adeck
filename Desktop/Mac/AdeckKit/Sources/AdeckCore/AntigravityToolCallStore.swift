import Foundation

/// What Google Antigravity's own conversation store says about tool calls its
/// hooks left open (#423).
///
/// Antigravity's hooks report a tool call that runs to completion (`PreToolUse`
/// then `PostToolUse`), but stay silent when:
/// - Antigravity raises its native permission prompt after `PreToolUse`;
/// - the user declines that prompt or presses Esc on it (no `PostToolUse`, no `Stop`);
/// - the user presses Esc while an approved tool is still running.
///
/// Each conversation is a SQLite database at
/// `<data dir>/conversations/<conversationId>.db`, whose `steps` table stores
/// one row per trajectory step with an integer `status`; a hook's `stepIdx`
/// matches `steps.idx`. Only observed status codes are interpreted; unknown
/// values are treated as still running, and an unreadable store changes nothing.
public enum AntigravityToolCallStore {
    /// Rows read for one check: the status of each queried step present in the
    /// store, the index of the trajectory's last step, and the canonical state
    /// classified by `adeck-daemon` (`adeck-agent-core::session_store`).
    public struct Steps: Equatable, Sendable {
        public var statuses: [Int: Int]
        public var lastStepIndex: Int?
        public var lastStepStatus: Int?
        public var reconciledState: State?

        public init(
            statuses: [Int: Int],
            lastStepIndex: Int?,
            lastStepStatus: Int? = nil,
            reconciledState: State? = nil
        ) {
            self.statuses = statuses
            self.lastStepIndex = lastStepIndex
            self.lastStepStatus = lastStepStatus
            self.reconciledState = reconciledState
        }
    }

    /// Reconciled state of open Antigravity tool calls.
    public enum State: Equatable, Sendable {
        /// Antigravity is asking the user about `step`.
        case waitingForUser(step: Int)
        /// The open calls ended without a hook and nothing followed them: the
        /// turn was declined or cancelled.
        case turnCut
        /// At least one open call is still executing.
        case running
        /// Store data does not conclusively settle the open calls.
        case unknown
    }

    /// Resolve `<data dir>/conversations/<conversationId>.db` from the
    /// conversation's transcript path
    /// `<data dir>/brain/<conversationId>/.system_generated/logs/transcript.jsonl`.
    ///
    /// Returns `nil` if `transcriptPath` does not belong to `conversationId`.
    public static func databasePath(transcriptPath: String?, conversationId: String) -> String? {
        guard let transcriptPath, !transcriptPath.isEmpty, !conversationId.isEmpty else {
            return nil
        }
        let components = (transcriptPath as NSString).pathComponents
        guard let brain = components.lastIndex(of: "brain"),
              brain > 0, brain + 2 < components.count,
              components[brain + 1] == conversationId,
              components[brain + 2] == ".system_generated" else {
            return nil
        }
        let dataDirectory = NSString.path(withComponents: Array(components[..<brain]))
        return (dataDirectory as NSString)
            .appendingPathComponent("conversations")
            .appending("/\(conversationId).db")
    }

    /// Return the canonical reconciled state classified by `adeck-daemon`
    /// (`adeck-agent-core::session_store::classify_antigravity_steps_state`).
    public static func state(openSteps: Set<Int>, steps: Steps) -> State {
        _ = openSteps
        return steps.reconciledState ?? .unknown
    }
}
