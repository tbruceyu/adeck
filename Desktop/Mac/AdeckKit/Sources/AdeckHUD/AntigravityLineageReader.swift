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
    static let summariesDatabaseName = "conversation_summaries.db"

    /// Resolve the summaries database from a transcript path shaped like
    /// `<dataDir>/brain/<conversationId>/.system_generated/logs/transcript.jsonl`,
    /// falling back to the default `~/.gemini/antigravity-cli` data directory.
    static func summariesDatabasePath(transcriptPath: String?, homeDirectory: String = NSHomeDirectory()) -> String {
        if let transcriptPath, !transcriptPath.isEmpty {
            let components = (transcriptPath as NSString).pathComponents
            if let brain = components.lastIndex(of: "brain"), brain > 0 {
                let dataDirectory = NSString.path(withComponents: Array(components[..<brain]))
                return (dataDirectory as NSString).appendingPathComponent(summariesDatabaseName)
            }
        }
        return (homeDirectory as NSString)
            .appendingPathComponent(".gemini/antigravity-cli/\(summariesDatabaseName)")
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
