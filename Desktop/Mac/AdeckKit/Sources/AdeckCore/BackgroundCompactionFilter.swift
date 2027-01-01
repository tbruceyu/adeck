import Foundation

/// Absorbs hooks fired when Claude Code compacts a finished session in the
/// background (`isIdleBackgroundCompaction(_:session:)`) so an idle or removed
/// card is never woken back into `.processing` or resurrected (#388).
///
/// A background compaction fires `PreCompact` (trigger `"auto"`), optionally a
/// `SubagentStop` from the summary writer, and sometimes `SessionStart` with
/// `source == "compact"`. Once started on an idle/absent card, all of those
/// follow-up hooks are dropped until the session starts real work again or
/// `window` elapses.
public struct BackgroundCompactionFilter: Sendable {
    public let window: TimeInterval
    private var began: [String: Date] = [:]

    public init(window: TimeInterval = 10 * 60) {
        self.window = window
    }

    public mutating func absorbs(_ event: HookEvent, session: SessionSnapshot?, now: Date) -> Bool {
        let cardId = event.sessionId ?? "default"
        let eventName = EventNormalizer.normalize(event.eventName)
        began = began.filter { now.timeIntervalSince($0.value) < window }

        if isIdleBackgroundCompaction(event, session: session) {
            if eventName == "PreCompact" {
                began[cardId] = now
            }
            return true
        }
        guard began[cardId] != nil else { return false }
        guard session == nil || session?.status == .idle else {
            began[cardId] = nil
            return false
        }
        if let agentId = event.agentId {
            return session?.subagents[agentId] == nil
        }
        began[cardId] = nil
        return eventName == "SessionStart"
            && (event.rawJSON["source"] as? String)?.lowercased() == "compact"
    }
}
