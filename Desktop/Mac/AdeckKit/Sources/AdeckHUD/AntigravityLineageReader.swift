import Foundation
import AdeckCore

/// Where a Google Antigravity (`agy`) conversation sits in its invocation tree.
enum AntigravityConversationLineage: Equatable, Sendable {
    /// A user-facing conversation that owns its own status card.
    case root
    /// A subagent conversation spawned by `parentConversationId`.
    case child(parentConversationId: String)

    var isChild: Bool {
        if case .child = self { return true }
        return false
    }
}

/// Thin facade resolving Antigravity conversation lineage through the unified
/// AdeckDaemon `AgentSessionStore` (`/v1/agent-core/store/antigravity/summaries`).
enum AntigravityLineageReader {
    /// Resolve the summaries database path via AdeckDaemon from a transcript path
    /// or default Antigravity data directory, with zero hardcoded CLI paths in Swift.
    static func summariesDatabasePath(transcriptPath: String?, homeDirectory: String = NSHomeDirectory()) -> String {
        AdeckDaemonStoreClient.antigravityDatabasePath(
            transcriptPath: transcriptPath,
            homeDirectory: homeDirectory
        )
    }

    /// Returns `nil` while the conversation has no summary row yet (Antigravity
    /// writes it a moment after the conversation starts) or the store is unreadable.
    static func lineage(conversationId: String, databasePath: String) -> AntigravityConversationLineage? {
        guard !conversationId.isEmpty, FileManager.default.fileExists(atPath: databasePath) else {
            return nil
        }
        guard let row = AdeckDaemonStoreClient.antigravitySummaries(
            sessionIds: [conversationId],
            databasePath: databasePath
        )[conversationId] else {
            return nil
        }
        if row.isSubagent {
            let parent = row.parentConversationId == conversationId ? "" : row.parentConversationId
            return .child(parentConversationId: parent)
        }
        return .root
    }
}
