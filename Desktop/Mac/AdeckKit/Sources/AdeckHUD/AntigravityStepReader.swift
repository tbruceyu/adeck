import Foundation
import AdeckCore

/// Read-only reader for the `steps` table of a Google Antigravity conversation
/// SQLite database (`AntigravityToolCallStore`), routed through the unified
/// AdeckDaemon store (`/v1/agent-core/store/antigravity/steps`).
enum AntigravityStepReader {
    /// File metadata snapshot for the database and its write-ahead log.
    /// Antigravity commits step updates to one of the two and a read-only
    /// reader writes to neither, so an unchanged stamp means an unchanged store.
    struct Stamp: Equatable, Sendable {
        var database: FileStamp
        var writeAheadLog: FileStamp?

        var latestModifiedDate: Date {
            let maxNs = max(database.modifiedNanoseconds, writeAheadLog?.modifiedNanoseconds ?? 0)
            return Date(timeIntervalSince1970: TimeInterval(maxNs) / 1_000_000_000.0)
        }
    }

    struct FileStamp: Equatable, Sendable {
        var inode: UInt64
        var size: Int64
        var modifiedNanoseconds: Int64
    }

    /// Returns `nil` when no database exists at `databasePath`.
    static func stamp(databasePath: String) -> Stamp? {
        guard let database = fileStamp(atPath: databasePath) else { return nil }
        return Stamp(database: database, writeAheadLog: fileStamp(atPath: databasePath + "-wal"))
    }

    /// Read the statuses of `steps` (or the latest trajectory step when `steps`
    /// is empty) and canonical reconciled state through the unified AdeckDaemon
    /// store (`/v1/agent-core/store/antigravity/steps`).
    static func read(databasePath: String, steps: Set<Int>) -> AntigravityToolCallStore.Steps? {
        guard FileManager.default.fileExists(atPath: databasePath) else {
            return nil
        }
        guard let snapshot = AdeckDaemonStoreClient.antigravitySteps(
            databasePath: databasePath,
            steps: steps
        ) else {
            return nil
        }
        let reconciled: AntigravityToolCallStore.State?
        switch snapshot.reconciledState {
        case "waiting_for_user":
            reconciled = snapshot.waitingStep.map { .waitingForUser(step: $0) }
        case "turn_cut":
            reconciled = .turnCut
        case "running":
            reconciled = .running
        case "unknown":
            reconciled = .unknown
        default:
            reconciled = nil
        }
        return AntigravityToolCallStore.Steps(
            statuses: snapshot.intStatuses,
            lastStepIndex: snapshot.lastStepIndex,
            lastStepStatus: snapshot.lastStepStatus,
            reconciledState: reconciled
        )
    }

    private static func fileStamp(atPath path: String) -> FileStamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        let modified = info.st_mtimespec
        return FileStamp(
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            modifiedNanoseconds: Int64(modified.tv_sec) * 1_000_000_000 + Int64(modified.tv_nsec)
        )
    }
}
