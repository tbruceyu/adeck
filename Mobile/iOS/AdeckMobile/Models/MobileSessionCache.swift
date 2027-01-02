import CryptoKit
import Darwin
import Foundation
import os
import SQLite3

struct MobileSessionCacheStats: Equatable, Sendable {
    let totalBytes: Int64
    let savedAgentSessionCount: Int
    let cachedAgentDetailCount: Int
    let cachedBotConversationCount: Int

    static let empty = MobileSessionCacheStats(
        totalBytes: 0,
        savedAgentSessionCount: 0,
        cachedAgentDetailCount: 0,
        cachedBotConversationCount: 0
    )

    var totalCachedConversationCount: Int {
        savedAgentSessionCount + cachedBotConversationCount
    }
}

struct CachedAgentDetailRecord: Equatable, Sendable {
    let detail: RemoteAgentExecutionDetail
    let lastActivity: String
    let cachedAt: Date
}

struct CachedBotSnapshotRecord: Equatable, Sendable {
    let snapshot: BotConversationSnapshot
    let cachedAt: Date
}

/// Per-account SQLite (WAL mode) + LZFSE compressed local session persistence store.
///
/// Strictly stores only typed AdeckDaemon / Adeck wire models (never parses CLI
/// provider transcript formats on iOS), enforces bounded disk & row budgets with
/// automatic LRU + TTL eviction, and isolates each user account into its own
/// non-backed-up `Caches` directory purged atomically on logout.
actor MobileSessionCache {
    struct Limits: Equatable, Sendable {
        var maxTotalBytes: Int64 = 80 * 1024 * 1024 // 80 MB per account
        var maxAgentDetails: Int = 200
        var maxSavedSessions: Int = 300
        var maxBotSnapshots: Int = 80
        var maxAgeSeconds: TimeInterval = 60 * 24 * 3600 // 60 days

        static let `default` = Limits()
    }

    private static let logger = Logger(subsystem: "dev.adeck.ios", category: "SessionCache")
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static let schemaVersion = "1"
    private static let rootFolderName = "AdeckSessionCache"

    private let directoryURL: URL
    private let dbURL: URL
    private let limits: Limits
    private nonisolated(unsafe) var db: OpaquePointer?
    private var writesSinceLastPrune = 0
    private var knownSavedSessionIDsByDevice: [String: Set<String>] = [:]
    private var lastSavedAgentDigestByKey: [String: String] = [:]

    init(accountID: String, baseDirectoryURL: URL? = nil, limits: Limits = .default) {
        let root = baseDirectoryURL ?? Self.defaultRootDirectoryURL()
        let folder = root.appendingPathComponent(Self.accountNamespace(for: accountID), isDirectory: true)
        self.directoryURL = folder
        self.dbURL = folder.appendingPathComponent("sessions.sqlite", isDirectory: false)
        self.limits = limits
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    static func defaultRootDirectoryURL() -> URL {
        let fm = FileManager.default
        let caches = (try? fm.url(
            for: .cachesDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? fm.temporaryDirectory
        return caches.appendingPathComponent(rootFolderName, isDirectory: true)
    }

    static func accountNamespace(for accountID: String) -> String {
        let digest = SHA256.hash(data: Data(accountID.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Atomically removes all cached sessions & SQLite files for an account on logout.
    static func purgeAccount(accountID: String, baseDirectoryURL: URL? = nil) {
        let root = baseDirectoryURL ?? defaultRootDirectoryURL()
        let folder = root.appendingPathComponent(accountNamespace(for: accountID), isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - Meta / Navigation Continuity

    func loadLastSelectedAgentID(deviceID: String) -> String? {
        guard ensureOpen() else { return nil }
        return readMeta(key: "last_agent::\(deviceID)")
    }

    func saveLastSelectedAgentID(_ agentID: String?, deviceID: String) {
        guard ensureOpen() else { return }
        let key = "last_agent::\(deviceID)"
        if let agentID, !agentID.isEmpty {
            writeMeta(key: key, value: agentID)
        } else {
            deleteMeta(key: key)
        }
    }

    // MARK: - Devices Cache

    func loadDevices() -> [RemoteDevice]? {
        guard ensureOpen(), let db else { return nil }
        let sql = "SELECT payload FROM cached_devices WHERE id = 'devices' LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let blob = readBlob(stmt, col: 0) else { return nil }
        return decodeCompressed([RemoteDevice].self, from: blob)
    }

    func saveDevices(_ devices: [RemoteDevice]) {
        guard ensureOpen(), let db, let blob = encodeCompressed(devices) else { return }
        let sql = "INSERT OR REPLACE INTO cached_devices (id, payload, updated_at) VALUES ('devices', ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindBlob(stmt, index: 1, data: blob)
        sqlite3_bind_double(stmt, 2, Date().timeIntervalSince1970)
        _ = sqlite3_step(stmt)
    }

    // MARK: - Agent Device Snapshots & Persistent Saved Sessions Archive

    func loadAgentSnapshot(deviceID: String) -> RemoteAgentDeviceSnapshot? {
        guard ensureOpen(), let db else { return nil }
        let sql = "SELECT payload FROM cached_agent_snapshots WHERE device_id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: deviceID)
        guard sqlite3_step(stmt) == SQLITE_ROW, let blob = readBlob(stmt, col: 0) else { return nil }
        return decodeCompressed(RemoteAgentDeviceSnapshot.self, from: blob)
    }

    // MARK: - Lightweight Machine-Wide History Index Cache

    func loadHistoryIndex(deviceID: String) -> CachedHistoryIndexRecord? {
        guard ensureOpen(), let db else { return nil }
        let sql = "SELECT payload FROM cached_agent_history_index WHERE device_id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: deviceID)
        guard sqlite3_step(stmt) == SQLITE_ROW, let blob = readBlob(stmt, col: 0) else { return nil }
        return decodeCompressed(CachedHistoryIndexRecord.self, from: blob)
    }

    func saveHistoryIndex(_ record: CachedHistoryIndexRecord, deviceID: String) {
        guard ensureOpen(), let db, let blob = encodeCompressed(record) else { return }
        let sql = """
            INSERT OR REPLACE INTO cached_agent_history_index
            (device_id, signature, total, payload, updated_at, byte_size)
            VALUES (?, ?, ?, ?, ?, ?);
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: deviceID)
        sqlite3_bind_int64(stmt, 2, record.signature)
        sqlite3_bind_int64(stmt, 3, Int64(record.total))
        bindBlob(stmt, index: 4, data: blob)
        sqlite3_bind_double(stmt, 5, record.syncedAt.timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 6, Int64(blob.count))
        _ = sqlite3_step(stmt)
        noteWriteAndMaybePrune()
    }

    func loadCachedAgentDetailSessionIDs(deviceID: String) -> Set<String> {
        guard ensureOpen(), let db else { return [] }
        let sql = "SELECT session_id FROM cached_agent_details WHERE device_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: deviceID)
        var ids = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let sid = readText(stmt, col: 0), !sid.isEmpty {
                ids.insert(sid)
            }
        }
        return ids
    }

    @discardableResult
    func saveAgentSnapshot(_ snapshot: RemoteAgentDeviceSnapshot, deviceName: String) -> Bool {
        guard ensureOpen(), let db, let blob = encodeCompressed(snapshot) else { return false }
        let now = Date().timeIntervalSince1970
        var savedArchiveChanged = false

        execute("BEGIN IMMEDIATE;")
        let snapSQL = """
            INSERT OR REPLACE INTO cached_agent_snapshots
            (device_id, revision, payload, updated_at, byte_size)
            VALUES (?, ?, ?, ?, ?);
            """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, snapSQL, -1, &stmt, nil) == SQLITE_OK, let stmt {
            bindText(stmt, index: 1, value: snapshot.device_id)
            sqlite3_bind_int64(stmt, 2, Int64(snapshot.revision))
            bindBlob(stmt, index: 3, data: blob)
            sqlite3_bind_double(stmt, 4, now)
            sqlite3_bind_int64(stmt, 5, Int64(blob.count))
            _ = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
        }

        // Load lightweight set of known saved session IDs once per device (no BLOB reads)
        // so streaming ticks with already-known sessions skip decompressing all 300 saved rows.
        var knownIDs = loadKnownSavedSessionIDs(deviceID: snapshot.device_id, db: db)
        let incomingSessionIDs = Set(snapshot.agents.map(\.session_id))
        let hasNewSessionID = snapshot.agents.contains { !knownIDs.contains($0.session_id) }

        if hasNewSessionID && !knownIDs.isEmpty {
            // Only decompress existing saved rows when an unseen `session_id` arrives,
            // reconciling superseded ephemeral UUIDs (e.g. after a macOS restart).
            let existingSaved = loadSavedAgentSessionsUnchecked(deviceID: snapshot.device_id, db: db)
            var reconciledOldSessionIDs = Set<String>()
            let lastSelectedKey = "last_agent::\(snapshot.device_id)"
            var currentLastSelected = readMeta(key: lastSelectedKey)

            for agent in snapshot.agents where !knownIDs.contains(agent.session_id) {
                let newCacheKey = Self.sessionKey(deviceID: agent.device_id, sessionID: agent.session_id)
                for existing in existingSaved where !incomingSessionIDs.contains(existing.sessionID) {
                    guard !reconciledOldSessionIDs.contains(existing.sessionID),
                          existing.sessionID != agent.session_id,
                          agent.representsSameLogicalSession(as: existing.agent) else {
                        continue
                    }
                    reconciledOldSessionIDs.insert(existing.sessionID)
                    knownIDs.remove(existing.sessionID)
                    let oldCacheKey = Self.sessionKey(deviceID: existing.deviceID, sessionID: existing.sessionID)
                    lastSavedAgentDigestByKey.removeValue(forKey: oldCacheKey)
                    savedArchiveChanged = true

                    // Preserve any cached offline transcript by migrating it to the new session key
                    // when the new key does not already have cached detail.
                    let migrateDetailSQL = """
                        UPDATE OR IGNORE cached_agent_details
                        SET cache_key = ?, session_id = ?
                        WHERE cache_key = ?;
                        """
                    var migrateStmt: OpaquePointer?
                    if sqlite3_prepare_v2(db, migrateDetailSQL, -1, &migrateStmt, nil) == SQLITE_OK, let migrateStmt {
                        bindText(migrateStmt, index: 1, value: newCacheKey)
                        bindText(migrateStmt, index: 2, value: agent.session_id)
                        bindText(migrateStmt, index: 3, value: oldCacheKey)
                        _ = sqlite3_step(migrateStmt)
                        sqlite3_finalize(migrateStmt)
                    }

                    for table in ["cached_agent_details", "saved_agent_sessions"] {
                        let deleteSQL = "DELETE FROM \(table) WHERE cache_key = ?;"
                        var deleteStmt: OpaquePointer?
                        if sqlite3_prepare_v2(db, deleteSQL, -1, &deleteStmt, nil) == SQLITE_OK, let deleteStmt {
                            bindText(deleteStmt, index: 1, value: oldCacheKey)
                            _ = sqlite3_step(deleteStmt)
                            sqlite3_finalize(deleteStmt)
                        }
                    }

                    if currentLastSelected == existing.agent.id {
                        currentLastSelected = agent.id
                        writeMeta(key: lastSelectedKey, value: agent.id)
                    }
                }
            }
        }

        // Persist changed Agents into the per-user saved session archive, skipping
        // LZFSE re-compression for unchanged rows.
        let upsertSQL = """
            INSERT OR REPLACE INTO saved_agent_sessions
            (cache_key, device_id, session_id, agent_id, device_name, title, cwd, source, display_name, last_activity, last_seen_live_at, payload, byte_size)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        var upsertStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, upsertSQL, -1, &upsertStmt, nil) == SQLITE_OK, let upsertStmt {
            for agent in snapshot.agents {
                let cacheKey = Self.sessionKey(deviceID: agent.device_id, sessionID: agent.session_id)
                let digest = "\(deviceName)|\(agent.id)|\(agent.title)|\(agent.cwd ?? "")|\(agent.last_activity)|\(agent.status.rawValue)|\(agent.resumableSessionID ?? "")|\(agent.transcript_path ?? "")|\(agent.last_assistant_message?.utf8.count ?? 0)"
                if knownIDs.contains(agent.session_id) && lastSavedAgentDigestByKey[cacheKey] == digest {
                    continue
                }
                guard let agentBlob = encodeCompressed(agent) else { continue }
                sqlite3_reset(upsertStmt)
                sqlite3_clear_bindings(upsertStmt)
                bindText(upsertStmt, index: 1, value: cacheKey)
                bindText(upsertStmt, index: 2, value: agent.device_id)
                bindText(upsertStmt, index: 3, value: agent.session_id)
                bindText(upsertStmt, index: 4, value: agent.id)
                bindText(upsertStmt, index: 5, value: deviceName)
                bindText(upsertStmt, index: 6, value: agent.title)
                bindOptionalText(upsertStmt, index: 7, value: agent.cwd)
                bindText(upsertStmt, index: 8, value: agent.source)
                bindText(upsertStmt, index: 9, value: agent.display_name)
                bindText(upsertStmt, index: 10, value: agent.last_activity)
                sqlite3_bind_double(upsertStmt, 11, now)
                bindBlob(upsertStmt, index: 12, data: agentBlob)
                sqlite3_bind_int64(upsertStmt, 13, Int64(agentBlob.count))
                _ = sqlite3_step(upsertStmt)
                knownIDs.insert(agent.session_id)
                lastSavedAgentDigestByKey[cacheKey] = digest
                savedArchiveChanged = true
            }
            sqlite3_finalize(upsertStmt)
        }
        knownSavedSessionIDsByDevice[snapshot.device_id] = knownIDs
        execute("COMMIT;")
        noteWriteAndMaybePrune()
        return savedArchiveChanged
    }

    private func loadKnownSavedSessionIDs(
        deviceID: String,
        db: OpaquePointer
    ) -> Set<String> {
        if let cached = knownSavedSessionIDsByDevice[deviceID] {
            return cached
        }
        let sql = "SELECT session_id FROM saved_agent_sessions WHERE device_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: deviceID)
        var ids = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let sid = readText(stmt, col: 0), !sid.isEmpty {
                ids.insert(sid)
            }
        }
        knownSavedSessionIDsByDevice[deviceID] = ids
        return ids
    }

    private func loadSavedAgentSessionsUnchecked(
        deviceID: String,
        db: OpaquePointer
    ) -> [SavedAgentSessionRecord] {
        let sql = """
            SELECT s.device_id, s.session_id, s.device_name, s.last_seen_live_at, s.payload,
                   EXISTS(SELECT 1 FROM cached_agent_details d WHERE d.cache_key = s.cache_key)
            FROM saved_agent_sessions s
            WHERE s.device_id = ?
            ORDER BY s.last_activity DESC, s.last_seen_live_at DESC;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: deviceID)

        var results: [SavedAgentSessionRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let devID = readText(stmt, col: 0),
                  let sessID = readText(stmt, col: 1),
                  let devName = readText(stmt, col: 2),
                  let blob = readBlob(stmt, col: 4),
                  let agent = decodeCompressed(RemoteAgent.self, from: blob) else { continue }
            let seenAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            let hasDetail = sqlite3_column_int(stmt, 5) != 0
            results.append(SavedAgentSessionRecord(
                deviceID: devID,
                sessionID: sessID,
                deviceName: devName,
                agent: agent,
                lastSeenLiveAt: seenAt,
                hasCachedDetail: hasDetail
            ))
        }
        return results
    }

    /// Loads saved sessions for `deviceID` (or across all devices when `deviceID == nil`),
    /// ordered most-recently-active first, annotated with whether full cached detail exists.
    func loadSavedAgentSessions(deviceID: String? = nil, limit: Int = 200) -> [SavedAgentSessionRecord] {
        guard ensureOpen(), let db else { return [] }
        let sql: String
        if deviceID != nil {
            sql = """
                SELECT s.device_id, s.session_id, s.device_name, s.last_seen_live_at, s.payload,
                       EXISTS(SELECT 1 FROM cached_agent_details d WHERE d.cache_key = s.cache_key)
                FROM saved_agent_sessions s
                WHERE s.device_id = ?
                ORDER BY s.last_activity DESC, s.last_seen_live_at DESC
                LIMIT ?;
                """
        } else {
            sql = """
                SELECT s.device_id, s.session_id, s.device_name, s.last_seen_live_at, s.payload,
                       EXISTS(SELECT 1 FROM cached_agent_details d WHERE d.cache_key = s.cache_key)
                FROM saved_agent_sessions s
                ORDER BY s.last_activity DESC, s.last_seen_live_at DESC
                LIMIT ?;
                """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        if let deviceID {
            bindText(stmt, index: 1, value: deviceID)
            sqlite3_bind_int(stmt, 2, Int32(max(1, limit)))
        } else {
            sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))
        }

        var results: [SavedAgentSessionRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let devID = readText(stmt, col: 0),
                  let sessID = readText(stmt, col: 1),
                  let devName = readText(stmt, col: 2),
                  let blob = readBlob(stmt, col: 4),
                  let agent = decodeCompressed(RemoteAgent.self, from: blob) else { continue }
            let seenAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            let hasDetail = sqlite3_column_int(stmt, 5) != 0
            results.append(SavedAgentSessionRecord(
                deviceID: devID,
                sessionID: sessID,
                deviceName: devName,
                agent: agent,
                lastSeenLiveAt: seenAt,
                hasCachedDetail: hasDetail
            ))
        }
        return results
    }

    func deleteSavedAgentSession(deviceID: String, sessionID: String) {
        guard ensureOpen(), let db else { return }
        let key = Self.sessionKey(deviceID: deviceID, sessionID: sessionID)
        execute("BEGIN IMMEDIATE;")
        for table in ["saved_agent_sessions", "cached_agent_details"] {
            let sql = "DELETE FROM \(table) WHERE cache_key = ?;"
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                bindText(stmt, index: 1, value: key)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
        execute("COMMIT;")
        knownSavedSessionIDsByDevice[deviceID]?.remove(sessionID)
        lastSavedAgentDigestByKey.removeValue(forKey: key)
        execute("PRAGMA incremental_vacuum(32);")
        execute("PRAGMA wal_checkpoint(TRUNCATE);")
    }

    // MARK: - Agent Execution Detail Cache

    func loadAgentDetail(deviceID: String, sessionID: String) -> CachedAgentDetailRecord? {
        guard ensureOpen(), let db else { return nil }
        let key = Self.sessionKey(deviceID: deviceID, sessionID: sessionID)
        let sql = """
            SELECT last_activity, cached_at, payload
            FROM cached_agent_details
            WHERE cache_key = ?
            LIMIT 1;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: key)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let lastActivity = readText(stmt, col: 0),
              let blob = readBlob(stmt, col: 2),
              let detail = decodeCompressed(RemoteAgentExecutionDetail.self, from: blob) else {
            return nil
        }
        let cachedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
        touchAgentDetailAccess(cacheKey: key)
        return CachedAgentDetailRecord(detail: detail, lastActivity: lastActivity, cachedAt: cachedAt)
    }

    func saveAgentDetail(
        _ detail: RemoteAgentExecutionDetail,
        deviceID: String,
        sessionID: String,
        lastActivity: String
    ) {
        guard ensureOpen(), let db, let blob = encodeCompressed(detail) else { return }
        let key = Self.sessionKey(deviceID: deviceID, sessionID: sessionID)
        let now = Date().timeIntervalSince1970
        let startTurn = detail.start_turn_index ?? max(0, detail.total_turns - detail.turns.count)
        let sql = """
            INSERT OR REPLACE INTO cached_agent_details
            (cache_key, device_id, session_id, last_activity, snapshot_revision, content_signature, total_turns, start_turn_index, payload, byte_size, cached_at, last_accessed_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: key)
        bindText(stmt, index: 2, value: deviceID)
        bindText(stmt, index: 3, value: sessionID)
        bindText(stmt, index: 4, value: lastActivity)
        if let rev = detail.snapshot_revision {
            sqlite3_bind_int64(stmt, 5, Int64(rev))
        } else {
            sqlite3_bind_null(stmt, 5)
        }
        if let sig = detail.content_signature {
            sqlite3_bind_int64(stmt, 6, Int64(sig))
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        sqlite3_bind_int64(stmt, 7, Int64(detail.total_turns))
        sqlite3_bind_int64(stmt, 8, Int64(startTurn))
        bindBlob(stmt, index: 9, data: blob)
        sqlite3_bind_int64(stmt, 10, Int64(blob.count))
        sqlite3_bind_double(stmt, 11, now)
        sqlite3_bind_double(stmt, 12, now)
        _ = sqlite3_step(stmt)
        noteWriteAndMaybePrune()
    }

    func deleteAgentDetail(deviceID: String, sessionID: String) {
        guard ensureOpen(), let db else { return }
        let key = Self.sessionKey(deviceID: deviceID, sessionID: sessionID)
        let sql = "DELETE FROM cached_agent_details WHERE cache_key = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: key)
        _ = sqlite3_step(stmt)
    }

    /// Updates cached timestamp & last_activity metadata when conditional fetch returns `unchanged: true`.
    func markAgentDetailValidated(
        deviceID: String,
        sessionID: String,
        lastActivity: String,
        snapshotRevision: Int?
    ) {
        guard ensureOpen(), let db else { return }
        let key = Self.sessionKey(deviceID: deviceID, sessionID: sessionID)
        let now = Date().timeIntervalSince1970
        let sql = """
            UPDATE cached_agent_details
            SET last_activity = ?, snapshot_revision = COALESCE(?, snapshot_revision), cached_at = ?, last_accessed_at = ?
            WHERE cache_key = ?;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: lastActivity)
        if let snapshotRevision {
            sqlite3_bind_int64(stmt, 2, Int64(snapshotRevision))
        } else {
            sqlite3_bind_null(stmt, 2)
        }
        sqlite3_bind_double(stmt, 3, now)
        sqlite3_bind_double(stmt, 4, now)
        bindText(stmt, index: 5, value: key)
        _ = sqlite3_step(stmt)
    }

    // MARK: - Bot Conversations Cache

    func loadBotSessions(deviceID: String) -> [BotConversationSummary]? {
        guard ensureOpen(), let db else { return nil }
        let sql = "SELECT payload FROM cached_bot_lists WHERE device_id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: deviceID)
        guard sqlite3_step(stmt) == SQLITE_ROW, let blob = readBlob(stmt, col: 0) else { return nil }
        return decodeCompressed([BotConversationSummary].self, from: blob)
    }

    func saveBotSessions(_ items: [BotConversationSummary], deviceID: String) {
        guard ensureOpen(), let db, let blob = encodeCompressed(items) else { return }
        let sql = """
            INSERT OR REPLACE INTO cached_bot_lists
            (device_id, payload, updated_at, byte_size)
            VALUES (?, ?, ?, ?);
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: deviceID)
        bindBlob(stmt, index: 2, data: blob)
        sqlite3_bind_double(stmt, 3, Date().timeIntervalSince1970)
        sqlite3_bind_int64(stmt, 4, Int64(blob.count))
        _ = sqlite3_step(stmt)
    }

    func loadBotSnapshot(deviceID: String, conversationID: String?) -> CachedBotSnapshotRecord? {
        guard ensureOpen(), let db else { return nil }
        let sql: String
        if conversationID != nil {
            sql = """
                SELECT cached_at, payload, cache_key
                FROM cached_bot_snapshots
                WHERE cache_key = ?
                LIMIT 1;
                """
        } else {
            sql = """
                SELECT cached_at, payload, cache_key
                FROM cached_bot_snapshots
                WHERE device_id = ?
                ORDER BY last_accessed_at DESC
                LIMIT 1;
                """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        if let conversationID {
            bindText(stmt, index: 1, value: Self.sessionKey(deviceID: deviceID, sessionID: conversationID))
        } else {
            bindText(stmt, index: 1, value: deviceID)
        }
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let blob = readBlob(stmt, col: 1),
              let cacheKey = readText(stmt, col: 2),
              let snapshot = decodeCompressed(BotConversationSnapshot.self, from: blob) else {
            return nil
        }
        let cachedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 0))
        touchBotSnapshotAccess(cacheKey: cacheKey)
        return CachedBotSnapshotRecord(snapshot: snapshot, cachedAt: cachedAt)
    }

    func saveBotSnapshot(_ snapshot: BotConversationSnapshot, deviceID: String) {
        guard ensureOpen(), let db, let blob = encodeCompressed(snapshot) else { return }
        let convID = snapshot.conversation.id
        let key = Self.sessionKey(deviceID: deviceID, sessionID: convID)
        let now = Date().timeIntervalSince1970
        let sql = """
            INSERT OR REPLACE INTO cached_bot_snapshots
            (cache_key, device_id, conversation_id, version, event_cursor, payload, byte_size, cached_at, last_accessed_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: key)
        bindText(stmt, index: 2, value: deviceID)
        bindText(stmt, index: 3, value: convID)
        sqlite3_bind_int64(stmt, 4, Int64(snapshot.conversation.version))
        sqlite3_bind_int64(stmt, 5, Int64(snapshot.eventCursor))
        bindBlob(stmt, index: 6, data: blob)
        sqlite3_bind_int64(stmt, 7, Int64(blob.count))
        sqlite3_bind_double(stmt, 8, now)
        sqlite3_bind_double(stmt, 9, now)
        _ = sqlite3_step(stmt)
        noteWriteAndMaybePrune()
    }

    func deleteBotSnapshot(deviceID: String, conversationID: String) {
        guard ensureOpen(), let db else { return }
        let key = Self.sessionKey(deviceID: deviceID, sessionID: conversationID)
        let sql = "DELETE FROM cached_bot_snapshots WHERE cache_key = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: key)
        _ = sqlite3_step(stmt)
    }

    // MARK: - Stats, Pruning & Clear

    func usageStats() -> MobileSessionCacheStats {
        guard ensureOpen() else { return .empty }
        let savedAgents = queryInt("SELECT COUNT(*) FROM saved_agent_sessions;")
        let details = queryInt("SELECT COUNT(*) FROM cached_agent_details;")
        let bots = queryInt("SELECT COUNT(*) FROM cached_bot_snapshots;")
        let diskBytes = computeDirectoryBytes()
        return MobileSessionCacheStats(
            totalBytes: diskBytes,
            savedAgentSessionCount: savedAgents,
            cachedAgentDetailCount: details,
            cachedBotConversationCount: bots
        )
    }

    func clearAll() {
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
        try? FileManager.default.removeItem(at: directoryURL)
        writesSinceLastPrune = 0
        knownSavedSessionIDsByDevice.removeAll()
        lastSavedAgentDigestByKey.removeAll()
    }

    func enforceBudgetsNow(now: Date = Date()) {
        guard ensureOpen(), let db else { return }
        let cutoff = now.timeIntervalSince1970 - limits.maxAgeSeconds
        execute("BEGIN IMMEDIATE;")

        // 1. TTL expiry for untouched details and bot snapshots.
        deleteOlderThan(table: "cached_agent_details", column: "last_accessed_at", cutoff: cutoff, db: db)
        deleteOlderThan(table: "cached_bot_snapshots", column: "last_accessed_at", cutoff: cutoff, db: db)
        deleteOlderThan(table: "saved_agent_sessions", column: "last_seen_live_at", cutoff: cutoff, db: db)

        // 2. Row-count LRU caps.
        trimTableToCap(table: "cached_agent_details", orderColumn: "last_accessed_at", cap: limits.maxAgentDetails, db: db)
        trimTableToCap(table: "saved_agent_sessions", orderColumn: "last_seen_live_at", cap: limits.maxSavedSessions, db: db)
        trimTableToCap(table: "cached_bot_snapshots", orderColumn: "last_accessed_at", cap: limits.maxBotSnapshots, db: db)

        // 3. Total byte budget LRU eviction on largest tables (details & bot snapshots).
        var payloadBytes = totalStoredPayloadBytes()
        while payloadBytes > limits.maxTotalBytes {
            let deletedDetails = deleteOldestRows(table: "cached_agent_details", orderColumn: "last_accessed_at", count: 5, db: db)
            let deletedBots = deletedDetails == 0
                ? deleteOldestRows(table: "cached_bot_snapshots", orderColumn: "last_accessed_at", count: 5, db: db)
                : 0
            if deletedDetails == 0 && deletedBots == 0 { break }
            payloadBytes = totalStoredPayloadBytes()
        }

        execute("COMMIT;")
        knownSavedSessionIDsByDevice.removeAll(keepingCapacity: true)
        lastSavedAgentDigestByKey.removeAll(keepingCapacity: true)
        execute("PRAGMA incremental_vacuum(64);")
        execute("PRAGMA wal_checkpoint(TRUNCATE);")
    }

    // MARK: - SQLite Lifecycle & Helpers

    private func ensureOpen() -> Bool {
        if let existing = db {
            // Fast POSIX access(F_OK) syscall (~1 us) detects external iOS Caches
            // directory purges immediately without FileManager overhead.
            if Darwin.access(dbURL.path, F_OK) == 0 {
                return true
            }
            // iOS or an external cache cleaner purged the Caches directory while open;
            // close the unlinked handle and recreate cleanly instead of writing to an orphan inode.
            sqlite3_close(existing)
            self.db = nil
            writesSinceLastPrune = 0
            knownSavedSessionIDsByDevice.removeAll()
            lastSavedAgentDigestByKey.removeAll()
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableDir = directoryURL
            try? mutableDir.setResourceValues(values)
            try? fm.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: directoryURL.path
            )
        } catch {
            Self.logger.error("Failed to create session cache directory: \(error.localizedDescription, privacy: .public)")
            return false
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(dbURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            Self.logger.error("Failed to open session cache SQLite db (rc=\(rc))")
            return false
        }
        self.db = handle
        try? fm.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: dbURL.path
        )

        execute("PRAGMA journal_mode = WAL;")
        execute("PRAGMA synchronous = NORMAL;")
        execute("PRAGMA auto_vacuum = INCREMENTAL;")
        execute("PRAGMA journal_size_limit = 4194304;")
        execute("PRAGMA busy_timeout = 3000;")

        let schema = """
            CREATE TABLE IF NOT EXISTS cache_meta (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS cached_devices (
                id TEXT PRIMARY KEY,
                payload BLOB NOT NULL,
                updated_at REAL NOT NULL
            );
            CREATE TABLE IF NOT EXISTS cached_agent_snapshots (
                device_id TEXT PRIMARY KEY,
                revision INTEGER NOT NULL,
                payload BLOB NOT NULL,
                updated_at REAL NOT NULL,
                byte_size INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS cached_agent_history_index (
                device_id TEXT PRIMARY KEY,
                signature INTEGER NOT NULL,
                total INTEGER NOT NULL,
                payload BLOB NOT NULL,
                updated_at REAL NOT NULL,
                byte_size INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS saved_agent_sessions (
                cache_key TEXT PRIMARY KEY,
                device_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                agent_id TEXT NOT NULL,
                device_name TEXT NOT NULL,
                title TEXT NOT NULL,
                cwd TEXT,
                source TEXT NOT NULL,
                display_name TEXT NOT NULL,
                last_activity TEXT NOT NULL,
                last_seen_live_at REAL NOT NULL,
                payload BLOB NOT NULL,
                byte_size INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_saved_agent_sessions_device_activity
                ON saved_agent_sessions(device_id, last_activity DESC);
            CREATE TABLE IF NOT EXISTS cached_agent_details (
                cache_key TEXT PRIMARY KEY,
                device_id TEXT NOT NULL,
                session_id TEXT NOT NULL,
                last_activity TEXT NOT NULL,
                snapshot_revision INTEGER,
                content_signature INTEGER,
                total_turns INTEGER NOT NULL,
                start_turn_index INTEGER NOT NULL,
                payload BLOB NOT NULL,
                byte_size INTEGER NOT NULL,
                cached_at REAL NOT NULL,
                last_accessed_at REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_cached_agent_details_lru
                ON cached_agent_details(last_accessed_at ASC);
            CREATE TABLE IF NOT EXISTS cached_bot_lists (
                device_id TEXT PRIMARY KEY,
                payload BLOB NOT NULL,
                updated_at REAL NOT NULL,
                byte_size INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS cached_bot_snapshots (
                cache_key TEXT PRIMARY KEY,
                device_id TEXT NOT NULL,
                conversation_id TEXT NOT NULL,
                version INTEGER NOT NULL,
                event_cursor INTEGER NOT NULL,
                payload BLOB NOT NULL,
                byte_size INTEGER NOT NULL,
                cached_at REAL NOT NULL,
                last_accessed_at REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_cached_bot_snapshots_device_lru
                ON cached_bot_snapshots(device_id, last_accessed_at DESC);
            """
        execute(schema)
        writeMeta(key: "schema_version", value: Self.schemaVersion)
        return true
    }

    private func noteWriteAndMaybePrune() {
        writesSinceLastPrune += 1
        // Avoid running 5 full-table SUM scans on every single write; only evaluate
        // budget enforcement once every 16 writes.
        guard writesSinceLastPrune >= 16 else { return }
        writesSinceLastPrune = 0
        enforceBudgetsNow()
    }

    private func touchAgentDetailAccess(cacheKey: String) {
        guard let db else { return }
        let sql = "UPDATE cached_agent_details SET last_accessed_at = ? WHERE cache_key = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
        bindText(stmt, index: 2, value: cacheKey)
        _ = sqlite3_step(stmt)
    }

    private func touchBotSnapshotAccess(cacheKey: String) {
        guard let db else { return }
        let sql = "UPDATE cached_bot_snapshots SET last_accessed_at = ? WHERE cache_key = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
        bindText(stmt, index: 2, value: cacheKey)
        _ = sqlite3_step(stmt)
    }

    private func readMeta(key: String) -> String? {
        guard let db else { return nil }
        let sql = "SELECT value FROM cache_meta WHERE key = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return readText(stmt, col: 0)
    }

    private func writeMeta(key: String, value: String) {
        guard let db else { return }
        let sql = "INSERT OR REPLACE INTO cache_meta (key, value) VALUES (?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: key)
        bindText(stmt, index: 2, value: value)
        _ = sqlite3_step(stmt)
    }

    private func deleteMeta(key: String) {
        guard let db else { return }
        let sql = "DELETE FROM cache_meta WHERE key = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: key)
        _ = sqlite3_step(stmt)
    }

    private func execute(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func queryInt(_ sql: String) -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    private func queryInt64(_ sql: String) -> Int64 {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : 0
    }

    private func totalStoredPayloadBytes() -> Int64 {
        queryInt64("""
            SELECT COALESCE((SELECT SUM(byte_size) FROM cached_agent_snapshots), 0)
                 + COALESCE((SELECT SUM(byte_size) FROM cached_agent_history_index), 0)
                 + COALESCE((SELECT SUM(byte_size) FROM saved_agent_sessions), 0)
                 + COALESCE((SELECT SUM(byte_size) FROM cached_agent_details), 0)
                 + COALESCE((SELECT SUM(byte_size) FROM cached_bot_lists), 0)
                 + COALESCE((SELECT SUM(byte_size) FROM cached_bot_snapshots), 0);
            """)
    }

    private func deleteOlderThan(table: String, column: String, cutoff: TimeInterval, db: OpaquePointer) {
        let sql = "DELETE FROM \(table) WHERE \(column) < ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, cutoff)
        _ = sqlite3_step(stmt)
    }

    private func trimTableToCap(table: String, orderColumn: String, cap: Int, db: OpaquePointer) {
        let sql = """
            DELETE FROM \(table)
            WHERE rowid IN (
                SELECT rowid FROM \(table)
                ORDER BY \(orderColumn) DESC
                LIMIT -1 OFFSET ?
            );
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(0, cap)))
        _ = sqlite3_step(stmt)
    }

    private func deleteOldestRows(table: String, orderColumn: String, count: Int, db: OpaquePointer) -> Int {
        let sql = """
            DELETE FROM \(table)
            WHERE rowid IN (
                SELECT rowid FROM \(table)
                ORDER BY \(orderColumn) ASC
                LIMIT ?
            );
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, count)))
        _ = sqlite3_step(stmt)
        return Int(sqlite3_changes(db))
    }

    private func computeDirectoryBytes() -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    private static func sessionKey(deviceID: String, sessionID: String) -> String {
        "\(deviceID)::\(sessionID)"
    }

    private func encodeCompressed<T: Encodable>(_ value: T) -> Data? {
        guard let raw = try? JSONEncoder().encode(value) else { return nil }
        if raw.count >= 256,
           let compressed = try? (raw as NSData).compressed(using: .lzfse) as Data,
           compressed.count + 1 < raw.count {
            var framed = Data(capacity: 1 + compressed.count)
            framed.append(0x01) // LZFSE compressed
            framed.append(compressed)
            return framed
        }
        var framed = Data(capacity: 1 + raw.count)
        framed.append(0x00) // Uncompressed
        framed.append(raw)
        return framed
    }

    private func decodeCompressed<T: Decodable>(_ type: T.Type, from framed: Data) -> T? {
        guard let header = framed.first else { return nil }
        let body = framed.dropFirst()
        let raw: Data
        if header == 0x01 {
            guard let decompressed = try? (Data(body) as NSData).decompressed(using: .lzfse) as Data else {
                return nil
            }
            raw = decompressed
        } else if header == 0x00 {
            raw = Data(body)
        } else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: raw)
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
        _ = value.withCString { cStr in
            sqlite3_bind_text(stmt, index, cStr, -1, Self.sqliteTransient)
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) {
        if let value {
            bindText(stmt, index: index, value: value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindBlob(_ stmt: OpaquePointer, index: Int32, data: Data) {
        _ = data.withUnsafeBytes { rawBuf in
            sqlite3_bind_blob(stmt, index, rawBuf.baseAddress, Int32(data.count), Self.sqliteTransient)
        }
    }

    private func readText(_ stmt: OpaquePointer, col: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, col) else { return nil }
        return String(cString: ptr)
    }

    private func readBlob(_ stmt: OpaquePointer, col: Int32) -> Data? {
        guard let ptr = sqlite3_column_blob(stmt, col) else { return nil }
        let len = Int(sqlite3_column_bytes(stmt, col))
        guard len >= 0 else { return nil }
        return Data(bytes: ptr, count: len)
    }
}
