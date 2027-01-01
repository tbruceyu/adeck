import Foundation

/// Defines which providers may use heuristic process and transcript discovery.
/// Claude and Cursor supply exact session, transcript, process, and surface identity
/// through hooks, so cwd/recency fallbacks must never be used to bind their
/// conversation content.
public enum SessionOwnershipPolicy {
    public static func allowsHeuristicBinding(source: String?) -> Bool {
        switch SessionSnapshot.normalizedSupportedSource(source) {
        case "claude", "cursor", "cursor-cli":
            return false
        default:
            return true
        }
    }

    public static func shouldRestorePersistedMessages(source: String?) -> Bool {
        switch SessionSnapshot.normalizedSupportedSource(source) {
        case "claude", "cursor", "cursor-cli":
            return false
        default:
            return true
        }
    }
}
