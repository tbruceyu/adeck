import Foundation

/// Live working directory for each Adeck terminal surface, keyed by
/// `ADECK_SURFACE_ID`. The hook bridge and process discovery prefer this
/// over an agent process's own cwd: Cursor Task helpers and other children
/// often inherit a stale directory such as `~/.claude`.
///
/// Updated from the terminal pathway (surface create + OSC 7 pwd changes).
/// The store is lock-protected so discovery can read it off the main actor.
public enum TerminalWorkingDirectoryStore {
    private static let lock = NSLock()
    private static var directories: [String: String] = [:]

    public static func update(_ cwd: String?, forSurfaceId surfaceId: String) {
        let id = surfaceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if let cwd {
            let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                directories.removeValue(forKey: id)
            } else {
                directories[id] = trimmed
            }
        } else {
            directories.removeValue(forKey: id)
        }
    }

    public static func directory(forSurfaceId surfaceId: String) -> String? {
        let id = surfaceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return directories[id]
    }

    public static func remove(surfaceId: String) {
        let id = surfaceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else { return }
        lock.lock()
        directories.removeValue(forKey: id)
        lock.unlock()
    }
}
