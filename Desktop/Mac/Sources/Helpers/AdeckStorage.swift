import Foundation
import SQLite3

// MARK: - Low-level thread-safe SQLite wrapper

/// Thread-safe SQLite3 connection configured for WAL concurrency and incremental
/// page reclamation. All operations on a connection serialize through `lock`.
final class AdeckSQLiteDB: @unchecked Sendable {
    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private let lock = NSLock()
    private var handle: OpaquePointer?
    let url: URL

    private init(handle: OpaquePointer, url: URL) {
        self.handle = handle
        self.url = url
    }

    func close() {
        lock.lock()
        if let db = handle {
            sqlite3_close_v2(db)
            handle = nil
        }
        lock.unlock()
    }

    /// Returns `true` when the backing SQLite file on disk has been deleted,
    /// moved, or replaced since this connection was opened (for example when
    /// macOS or a cache cleaner purges `~/Library/Caches/<bundle_id>` while
    /// Adeck is running).
    func hasBackingFileMoved() -> Bool {
        let path = url.path(percentEncoded: false)
        if !FileManager.default.fileExists(atPath: path) {
            return true
        }
        return withConnection { db in
            var moved: Int32 = 0
            let rc = sqlite3_file_control(db, "main", SQLITE_FCNTL_HAS_MOVED, &moved)
            return rc == SQLITE_OK && moved != 0
        } ?? true
    }

    deinit {
        close()
    }

    static func open(
        url: URL,
        recreateOnCorruption: Bool = false
    ) -> AdeckSQLiteDB? {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        if let db = tryOpen(url: url) {
            return db
        }
        guard recreateOnCorruption else { return nil }
        removeDatabaseFiles(at: url)
        return tryOpen(url: url)
    }

    private static func tryOpen(url: URL) -> AdeckSQLiteDB? {
        var raw: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path(percentEncoded: false), &raw, flags, nil) == SQLITE_OK,
              let db = raw else {
            if let raw { sqlite3_close_v2(raw) }
            return nil
        }

        // Step a real schema read so header/format corruption (SQLITE_NOTADB /
        // SQLITE_CORRUPT) is detected immediately instead of on a later write.
        sqlite3_busy_timeout(db, 2000)
        var probe: OpaquePointer?
        let prepareRC = sqlite3_prepare_v2(
            db,
            "SELECT count(*) FROM sqlite_master;",
            -1,
            &probe,
            nil
        )
        let stepRC: Int32
        if prepareRC == SQLITE_OK, let probe {
            stepRC = sqlite3_step(probe)
            sqlite3_finalize(probe)
        } else {
            if let probe { sqlite3_finalize(probe) }
            stepRC = prepareRC
        }
        guard prepareRC == SQLITE_OK && (stepRC == SQLITE_ROW || stepRC == SQLITE_DONE) else {
            sqlite3_close_v2(db)
            return nil
        }

        let instance = AdeckSQLiteDB(handle: db, url: url)
        instance.configurePragmas()
        return instance
    }

    static func removeDatabaseFiles(at url: URL) {
        let fm = FileManager.default
        let base = url.path(percentEncoded: false)
        for path in [base, base + "-wal", base + "-shm"] {
            try? fm.removeItem(atPath: path)
        }
    }

    private func configurePragmas() {
        withConnection { db in
            // Enable incremental auto_vacuum; existing DBs require a one-time VACUUM.
            let autoVacuum = Self.queryInt64(db, "PRAGMA auto_vacuum;")
            if autoVacuum != 2 {
                _ = Self.exec(db, "PRAGMA auto_vacuum = INCREMENTAL;")
                if Self.queryInt64(db, "PRAGMA page_count;") > 0 {
                    _ = Self.exec(db, "VACUUM;")
                }
            }
            _ = Self.exec(db, "PRAGMA journal_mode = WAL;")
            _ = Self.exec(db, "PRAGMA synchronous = NORMAL;")
            _ = Self.exec(db, "PRAGMA foreign_keys = ON;")
            _ = Self.exec(db, "PRAGMA temp_store = MEMORY;")
        }
    }

    @discardableResult
    func withConnection<T>(_ body: (OpaquePointer) -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard let db = handle else { return nil }
        return body(db)
    }

    @discardableResult
    func inTransaction(_ body: (OpaquePointer) -> Bool) -> Bool {
        withConnection { db in
            guard Self.exec(db, "BEGIN IMMEDIATE;") else { return false }
            if body(db) {
                if Self.exec(db, "COMMIT;") {
                    return true
                }
                _ = Self.exec(db, "ROLLBACK;")
                return false
            }
            _ = Self.exec(db, "ROLLBACK;")
            return false
        } ?? false
    }

    func incrementalVacuum(pages: Int = 64) {
        withConnection { db in
            _ = Self.exec(db, "PRAGMA incremental_vacuum(\(max(1, pages)));")
        }
    }

    // MARK: - Static SQLite helpers

    @discardableResult
    static func exec(_ db: OpaquePointer, _ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    static func prepare(_ db: OpaquePointer, _ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            if let stmt { sqlite3_finalize(stmt) }
            return nil
        }
        return stmt
    }

    static func queryInt64(_ db: OpaquePointer, _ sql: String) -> Int64 {
        guard let stmt = prepare(db, sql) else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    static func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        _ = value.withCString { sqlite3_bind_text(stmt, index, $0, -1, transient) }
    }

    static func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            bindText(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    static func bindInt64(_ stmt: OpaquePointer, _ index: Int32, _ value: Int64) {
        sqlite3_bind_int64(stmt, index, value)
    }

    static func bindOptionalInt64(_ stmt: OpaquePointer, _ index: Int32, _ value: Int64?) {
        if let value {
            sqlite3_bind_int64(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    static func bindDouble(_ stmt: OpaquePointer, _ index: Int32, _ value: Double) {
        sqlite3_bind_double(stmt, index, value)
    }

    static func bindBlob(_ stmt: OpaquePointer, _ index: Int32, _ data: Data) {
        if data.isEmpty {
            sqlite3_bind_blob(stmt, index, nil, 0, transient)
            return
        }
        data.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(raw.count), transient)
        }
    }

    static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    static func columnOptionalInt64(_ stmt: OpaquePointer, _ index: Int32) -> Int64? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, index)
    }

    static func columnBlob(_ stmt: OpaquePointer, _ index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0, let ptr = sqlite3_column_blob(stmt, index) else { return Data() }
        return Data(bytes: ptr, count: count)
    }
}

// MARK: - Durable user state database (Application Support/<bundle_id>/state.sqlite)

/// Persisted launch metadata (permission mode, validated CLI arguments, and
/// wrapper executable override) captured from a live Agent session so future
/// resumes, forks, and copied resume commands preserve the terminal's original
/// permissions and flags.
struct AgentSessionLaunchProfile: Codable, Equatable, Sendable {
    let permissionMode: String?
    let launchArguments: [String]
    let executableOverride: String?

    init(
        permissionMode: String? = nil,
        launchArguments: [String] = [],
        executableOverride: String? = nil
    ) {
        let normalizedPermission = permissionMode?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedExecutable = executableOverride?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.permissionMode = (normalizedPermission?.isEmpty == false) ? normalizedPermission : nil
        self.launchArguments = launchArguments.filter { !$0.isEmpty }
        self.executableOverride = (normalizedExecutable?.isEmpty == false) ? normalizedExecutable : nil
    }

    var isEmpty: Bool {
        permissionMode == nil && launchArguments.isEmpty && executableOverride == nil
    }
}

/// Durable, backup-worthy user metadata strictly scoped by bundle identifier so
/// Debug (`dev.adeck.mac.debug`) and Release (`dev.adeck.mac`) stay completely
/// isolated with zero coupling.
final class AdeckStateDatabase: @unchecked Sendable {
    static let shared = AdeckStateDatabase()
    static let currentSchemaVersion: Int32 = 2

    struct SessionKeyParts: Equatable, Sendable {
        let sourceID: String
        let sessionID: String
        let remoteHost: String
    }

    private let db: AdeckSQLiteDB?

    static func storageDirectoryName(bundleIdentifier: String?) -> String {
        let trimmed = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "dev.adeck.mac" : trimmed
    }

    static func defaultURL(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        appSupportDirectory: URL? = nil
    ) -> URL {
        let appSupport = appSupportDirectory ?? FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent(storageDirectoryName(bundleIdentifier: bundleIdentifier), isDirectory: true)
            .appendingPathComponent("state.sqlite", isDirectory: false)
    }

    static var defaultURL: URL {
        defaultURL()
    }

    init(url: URL = AdeckStateDatabase.defaultURL) {
        self.db = AdeckSQLiteDB.open(url: url, recreateOnCorruption: false)
        migrateIfNeeded()
    }

    private func migrateIfNeeded() {
        guard let db else { return }
        db.inTransaction { conn in
            let version = Int32(AdeckSQLiteDB.queryInt64(conn, "PRAGMA user_version;"))
            if version < 1 {
                let schema = """
                    CREATE TABLE IF NOT EXISTS session_meta (
                        session_key TEXT PRIMARY KEY,
                        source_id TEXT NOT NULL,
                        session_id TEXT NOT NULL,
                        remote_host TEXT NOT NULL DEFAULT '',
                        custom_title TEXT,
                        pinned INTEGER NOT NULL DEFAULT 0,
                        archived INTEGER NOT NULL DEFAULT 0,
                        tags_json TEXT,
                        note TEXT,
                        updated_at REAL NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS idx_session_meta_source_session
                        ON session_meta(source_id, session_id);
                    CREATE TABLE IF NOT EXISTS workspace_group_prefs (
                        group_key TEXT PRIMARY KEY,
                        name TEXT,
                        color INTEGER,
                        updated_at REAL NOT NULL
                    );
                    CREATE TABLE IF NOT EXISTS kv_meta (
                        key TEXT PRIMARY KEY,
                        value TEXT NOT NULL
                    );
                    PRAGMA user_version = 1;
                    """
                guard AdeckSQLiteDB.exec(conn, schema) else { return false }
            }
            if version < 2 {
                let migrationV2 = """
                    ALTER TABLE session_meta ADD COLUMN permission_mode TEXT;
                    ALTER TABLE session_meta ADD COLUMN launch_args_json TEXT;
                    ALTER TABLE session_meta ADD COLUMN executable_override TEXT;
                    PRAGMA user_version = 2;
                    """
                guard AdeckSQLiteDB.exec(conn, migrationV2) else { return false }
            }
            if version < 3 {
                let migrationV3 = """
                    CREATE TABLE IF NOT EXISTS deleted_sessions (
                        source_id TEXT NOT NULL,
                        session_id TEXT NOT NULL,
                        deleted_at REAL NOT NULL,
                        PRIMARY KEY (source_id, session_id)
                    );
                    PRAGMA user_version = 3;
                    """
                guard AdeckSQLiteDB.exec(conn, migrationV3) else { return false }
            }
            return true
        }
    }

    // MARK: - Durable deleted session tombstones

    func loadDeletedSessions() -> [(sourceID: String, sessionID: String)] {
        guard let db else { return [] }
        return db.withConnection { conn in
            let sql = "SELECT source_id, session_id FROM deleted_sessions;"
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return [] }
            defer { sqlite3_finalize(stmt) }
            var rows: [(String, String)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let sourceID = AdeckSQLiteDB.columnText(stmt, 0),
                      let sessionID = AdeckSQLiteDB.columnText(stmt, 1) else { continue }
                rows.append((sourceID, sessionID))
            }
            return rows
        } ?? []
    }

    func recordDeletedSessions(
        _ keys: [(sourceID: String, sessionID: String)],
        deletedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        guard let db, !keys.isEmpty else { return }
        db.inTransaction { conn in
            let sql = """
                INSERT OR REPLACE INTO deleted_sessions (source_id, session_id, deleted_at)
                VALUES (?, ?, ?);
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
            defer { sqlite3_finalize(stmt) }
            for item in keys {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                AdeckSQLiteDB.bindText(stmt, 1, item.sourceID)
                AdeckSQLiteDB.bindText(stmt, 2, item.sessionID)
                AdeckSQLiteDB.bindDouble(stmt, 3, deletedAt)
                guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            }
            return true
        }
    }

    func importLegacyDeletedSessionsIfNeeded(
        from entries: [(sourceID: String, sessionID: String, deletedAt: TimeInterval)],
        bundleScope: String = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
    ) {
        guard let db else { return }
        let markerKey = "migrated_deleted_sessions:\(bundleScope)"
        if kvMetaValue(forKey: markerKey) != nil {
            return
        }
        db.inTransaction { conn in
            if !entries.isEmpty {
                let sql = """
                    INSERT OR IGNORE INTO deleted_sessions (source_id, session_id, deleted_at)
                    VALUES (?, ?, ?);
                    """
                guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
                defer { sqlite3_finalize(stmt) }
                for entry in entries {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    AdeckSQLiteDB.bindText(stmt, 1, entry.sourceID)
                    AdeckSQLiteDB.bindText(stmt, 2, entry.sessionID)
                    AdeckSQLiteDB.bindDouble(stmt, 3, entry.deletedAt)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
                }
            }
            return Self.setKVMeta(conn, key: markerKey, value: "1")
        }
    }

    // MARK: - Session metadata

    static func parseSessionKey(_ key: String) -> SessionKeyParts {
        if key.hasPrefix("remote:") {
            let remainder = String(key.dropFirst("remote:".count))
            let parts = remainder.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 3 {
                return SessionKeyParts(
                    sourceID: String(parts[1]),
                    sessionID: String(parts[2]),
                    remoteHost: String(parts[0])
                )
            }
        }
        let parts = key.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            return SessionKeyParts(
                sourceID: String(parts[0]),
                sessionID: String(parts[1]),
                remoteHost: ""
            )
        }
        return SessionKeyParts(sourceID: "", sessionID: key, remoteHost: "")
    }

    func loadAllSessionCustomTitles() -> [String: String] {
        guard let db else { return [:] }
        return db.withConnection { conn in
            let sql = "SELECT session_key, custom_title FROM session_meta WHERE custom_title IS NOT NULL AND custom_title != '';"
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return [:] }
            defer { sqlite3_finalize(stmt) }
            var result: [String: String] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let key = AdeckSQLiteDB.columnText(stmt, 0),
                      let title = AdeckSQLiteDB.columnText(stmt, 1),
                      !title.isEmpty else { continue }
                result[key] = title
            }
            return result
        } ?? [:]
    }

    func setSessionCustomTitle(_ title: String?, forKey key: String) {
        guard let db, !key.isEmpty else { return }
        let parts = Self.parseSessionKey(key)
        let now = Date().timeIntervalSince1970

        db.inTransaction { conn in
            if let title, !title.isEmpty {
                let sql = """
                    INSERT INTO session_meta (
                        session_key, source_id, session_id, remote_host, custom_title, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(session_key) DO UPDATE SET
                        custom_title = excluded.custom_title,
                        updated_at = excluded.updated_at;
                    """
                guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
                defer { sqlite3_finalize(stmt) }
                AdeckSQLiteDB.bindText(stmt, 1, key)
                AdeckSQLiteDB.bindText(stmt, 2, parts.sourceID)
                AdeckSQLiteDB.bindText(stmt, 3, parts.sessionID)
                AdeckSQLiteDB.bindText(stmt, 4, parts.remoteHost)
                AdeckSQLiteDB.bindText(stmt, 5, title)
                AdeckSQLiteDB.bindDouble(stmt, 6, now)
                return sqlite3_step(stmt) == SQLITE_DONE
            }

            // Clearing the custom title preserves any future metadata (pinned/tags/note)
            // and prunes the row only when no metadata remains.
            let clearSQL = "UPDATE session_meta SET custom_title = NULL, updated_at = ? WHERE session_key = ?;"
            guard let clearStmt = AdeckSQLiteDB.prepare(conn, clearSQL) else { return false }
            defer { sqlite3_finalize(clearStmt) }
            AdeckSQLiteDB.bindDouble(clearStmt, 1, now)
            AdeckSQLiteDB.bindText(clearStmt, 2, key)
            guard sqlite3_step(clearStmt) == SQLITE_DONE else { return false }

            let pruneSQL = """
                DELETE FROM session_meta
                WHERE session_key = ?
                  AND custom_title IS NULL
                  AND pinned = 0
                  AND archived = 0
                  AND tags_json IS NULL
                  AND note IS NULL
                  AND permission_mode IS NULL
                  AND launch_args_json IS NULL
                  AND executable_override IS NULL;
                """
            guard let pruneStmt = AdeckSQLiteDB.prepare(conn, pruneSQL) else { return false }
            defer { sqlite3_finalize(pruneStmt) }
            AdeckSQLiteDB.bindText(pruneStmt, 1, key)
            return sqlite3_step(pruneStmt) == SQLITE_DONE
        }
    }

    func loadAllSessionLaunchProfiles() -> [String: AgentSessionLaunchProfile] {
        guard let db else { return [:] }
        return db.withConnection { conn in
            let sql = """
                SELECT session_key, permission_mode, launch_args_json, executable_override
                FROM session_meta
                WHERE permission_mode IS NOT NULL
                   OR launch_args_json IS NOT NULL
                   OR executable_override IS NOT NULL;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return [:] }
            defer { sqlite3_finalize(stmt) }
            let decoder = JSONDecoder()
            var result: [String: AgentSessionLaunchProfile] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let key = AdeckSQLiteDB.columnText(stmt, 0), !key.isEmpty else { continue }
                let permissionMode = AdeckSQLiteDB.columnText(stmt, 1)
                let argsJSON = AdeckSQLiteDB.columnText(stmt, 2)
                let launchArgs: [String] = {
                    guard let argsJSON, let data = argsJSON.data(using: .utf8),
                          let decoded = try? decoder.decode([String].self, from: data) else {
                        return []
                    }
                    return decoded
                }()
                let executableOverride = AdeckSQLiteDB.columnText(stmt, 3)
                let profile = AgentSessionLaunchProfile(
                    permissionMode: permissionMode,
                    launchArguments: launchArgs,
                    executableOverride: executableOverride
                )
                if !profile.isEmpty {
                    result[key] = profile
                }
            }
            return result
        } ?? [:]
    }

    func setSessionLaunchProfile(_ profile: AgentSessionLaunchProfile?, forKey key: String) {
        guard let db, !key.isEmpty else { return }
        let parts = Self.parseSessionKey(key)
        let now = Date().timeIntervalSince1970

        db.inTransaction { conn in
            if let profile, !profile.isEmpty {
                let argsJSON: String? = {
                    guard !profile.launchArguments.isEmpty,
                          let data = try? JSONEncoder().encode(profile.launchArguments),
                          let str = String(data: data, encoding: .utf8) else {
                        return nil
                    }
                    return str
                }()
                let sql = """
                    INSERT INTO session_meta (
                        session_key, source_id, session_id, remote_host,
                        permission_mode, launch_args_json, executable_override, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(session_key) DO UPDATE SET
                        permission_mode = excluded.permission_mode,
                        launch_args_json = excluded.launch_args_json,
                        executable_override = excluded.executable_override,
                        updated_at = excluded.updated_at;
                    """
                guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
                defer { sqlite3_finalize(stmt) }
                AdeckSQLiteDB.bindText(stmt, 1, key)
                AdeckSQLiteDB.bindText(stmt, 2, parts.sourceID)
                AdeckSQLiteDB.bindText(stmt, 3, parts.sessionID)
                AdeckSQLiteDB.bindText(stmt, 4, parts.remoteHost)
                AdeckSQLiteDB.bindOptionalText(stmt, 5, profile.permissionMode)
                AdeckSQLiteDB.bindOptionalText(stmt, 6, argsJSON)
                AdeckSQLiteDB.bindOptionalText(stmt, 7, profile.executableOverride)
                AdeckSQLiteDB.bindDouble(stmt, 8, now)
                return sqlite3_step(stmt) == SQLITE_DONE
            }

            let clearSQL = """
                UPDATE session_meta
                SET permission_mode = NULL,
                    launch_args_json = NULL,
                    executable_override = NULL,
                    updated_at = ?
                WHERE session_key = ?;
                """
            guard let clearStmt = AdeckSQLiteDB.prepare(conn, clearSQL) else { return false }
            defer { sqlite3_finalize(clearStmt) }
            AdeckSQLiteDB.bindDouble(clearStmt, 1, now)
            AdeckSQLiteDB.bindText(clearStmt, 2, key)
            guard sqlite3_step(clearStmt) == SQLITE_DONE else { return false }

            let pruneSQL = """
                DELETE FROM session_meta
                WHERE session_key = ?
                  AND custom_title IS NULL
                  AND pinned = 0
                  AND archived = 0
                  AND tags_json IS NULL
                  AND note IS NULL
                  AND permission_mode IS NULL
                  AND launch_args_json IS NULL
                  AND executable_override IS NULL;
                """
            guard let pruneStmt = AdeckSQLiteDB.prepare(conn, pruneSQL) else { return false }
            defer { sqlite3_finalize(pruneStmt) }
            AdeckSQLiteDB.bindText(pruneStmt, 1, key)
            return sqlite3_step(pruneStmt) == SQLITE_DONE
        }
    }

    func importLegacySessionCustomTitlesIfNeeded(
        from defaults: UserDefaults,
        defaultsKey: String,
        bundleScope: String = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
    ) {
        guard let db else { return }
        let markerKey = "migrated_session_custom_titles:\(bundleScope)"
        if kvMetaValue(forKey: markerKey) != nil {
            return
        }

        let legacyTitles: [String: String]
        if let data = defaults.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            legacyTitles = decoded
        } else {
            legacyTitles = [:]
        }

        let now = Date().timeIntervalSince1970
        let ok = db.inTransaction { conn in
            let sql = """
                INSERT INTO session_meta (
                    session_key, source_id, session_id, remote_host, custom_title, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_key) DO UPDATE SET
                    custom_title = COALESCE(session_meta.custom_title, excluded.custom_title),
                    updated_at = CASE
                        WHEN session_meta.custom_title IS NULL THEN excluded.updated_at
                        ELSE session_meta.updated_at
                    END;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
            defer { sqlite3_finalize(stmt) }
            for (key, rawTitle) in legacyTitles {
                let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty, !trimmed.isEmpty else { continue }
                let parts = Self.parseSessionKey(key)
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                AdeckSQLiteDB.bindText(stmt, 1, key)
                AdeckSQLiteDB.bindText(stmt, 2, parts.sourceID)
                AdeckSQLiteDB.bindText(stmt, 3, parts.sessionID)
                AdeckSQLiteDB.bindText(stmt, 4, parts.remoteHost)
                AdeckSQLiteDB.bindText(stmt, 5, trimmed)
                AdeckSQLiteDB.bindDouble(stmt, 6, now)
                guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            }
            return Self.setKVMeta(conn, key: markerKey, value: "1")
        }

        if ok && !legacyTitles.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
        }
    }

    // MARK: - Workspace group preferences

    func loadAllWorkspaceGroupPrefs() -> [String: TabGroupCustomization] {
        guard let db else { return [:] }
        return db.withConnection { conn in
            let sql = "SELECT group_key, name, color FROM workspace_group_prefs;"
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return [:] }
            defer { sqlite3_finalize(stmt) }
            var result: [String: TabGroupCustomization] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let key = AdeckSQLiteDB.columnText(stmt, 0) else { continue }
                let name = AdeckSQLiteDB.columnText(stmt, 1)
                let colorRaw = AdeckSQLiteDB.columnOptionalInt64(stmt, 2)
                let color = colorRaw.flatMap { TerminalTabColor(rawValue: Int($0)) }
                let pref = TabGroupCustomization(name: name, color: color)
                if !pref.isEmpty {
                    result[key] = pref
                }
            }
            return result
        } ?? [:]
    }

    func setWorkspaceGroupPref(_ customization: TabGroupCustomization, forKey key: String) {
        guard let db, !key.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        db.inTransaction { conn in
            if customization.isEmpty {
                let sql = "DELETE FROM workspace_group_prefs WHERE group_key = ?;"
                guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
                defer { sqlite3_finalize(stmt) }
                AdeckSQLiteDB.bindText(stmt, 1, key)
                return sqlite3_step(stmt) == SQLITE_DONE
            }
            let sql = """
                INSERT INTO workspace_group_prefs (group_key, name, color, updated_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(group_key) DO UPDATE SET
                    name = excluded.name,
                    color = excluded.color,
                    updated_at = excluded.updated_at;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
            defer { sqlite3_finalize(stmt) }
            AdeckSQLiteDB.bindText(stmt, 1, key)
            AdeckSQLiteDB.bindOptionalText(stmt, 2, customization.name)
            let colorValue: Int64? = {
                guard let color = customization.color, color != .none else { return nil }
                return Int64(color.rawValue)
            }()
            AdeckSQLiteDB.bindOptionalInt64(stmt, 3, colorValue)
            AdeckSQLiteDB.bindDouble(stmt, 4, now)
            return sqlite3_step(stmt) == SQLITE_DONE
        }
    }

    func importLegacyWorkspaceGroupPrefsIfNeeded(
        from defaults: UserDefaults,
        defaultsKey: String,
        bundleScope: String = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
    ) {
        guard let db else { return }
        let markerKey = "migrated_workspace_group_prefs:\(bundleScope)"
        if kvMetaValue(forKey: markerKey) != nil {
            return
        }

        let legacy: [String: TabGroupCustomization]
        if let data = defaults.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([String: TabGroupCustomization].self, from: data) {
            legacy = decoded
        } else {
            legacy = [:]
        }

        let now = Date().timeIntervalSince1970
        let ok = db.inTransaction { conn in
            let sql = """
                INSERT OR IGNORE INTO workspace_group_prefs (group_key, name, color, updated_at)
                VALUES (?, ?, ?, ?);
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
            defer { sqlite3_finalize(stmt) }
            for (key, pref) in legacy where !key.isEmpty && !pref.isEmpty {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                AdeckSQLiteDB.bindText(stmt, 1, key)
                AdeckSQLiteDB.bindOptionalText(stmt, 2, pref.name)
                let colorValue: Int64? = {
                    guard let color = pref.color, color != .none else { return nil }
                    return Int64(color.rawValue)
                }()
                AdeckSQLiteDB.bindOptionalInt64(stmt, 3, colorValue)
                AdeckSQLiteDB.bindDouble(stmt, 4, now)
                guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            }
            return Self.setKVMeta(conn, key: markerKey, value: "1")
        }

        if ok && !legacy.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
        }
    }

    // MARK: - Internal helpers (also used by tests to verify metadata preservation)

    func kvMetaValue(forKey key: String) -> String? {
        guard let db else { return nil }
        return db.withConnection { conn in
            guard let stmt = AdeckSQLiteDB.prepare(
                conn,
                "SELECT value FROM kv_meta WHERE key = ? LIMIT 1;"
            ) else { return nil }
            defer { sqlite3_finalize(stmt) }
            AdeckSQLiteDB.bindText(stmt, 1, key)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return AdeckSQLiteDB.columnText(stmt, 0)
        } ?? nil
    }

    func executeForTesting(_ sql: String) -> Bool {
        db?.withConnection { AdeckSQLiteDB.exec($0, sql) } ?? false
    }

    func queryInt64ForTesting(_ sql: String) -> Int64 {
        db?.withConnection { AdeckSQLiteDB.queryInt64($0, sql) } ?? 0
    }

    private static func setKVMeta(_ conn: OpaquePointer, key: String, value: String) -> Bool {
        let sql = """
            INSERT INTO kv_meta (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value;
            """
        guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
        defer { sqlite3_finalize(stmt) }
        AdeckSQLiteDB.bindText(stmt, 1, key)
        AdeckSQLiteDB.bindText(stmt, 2, value)
        return sqlite3_step(stmt) == SQLITE_DONE
    }
}

// MARK: - Rebuildable cache & index database (Caches/<bundle_id>/index.sqlite)

/// Rebuildable cache and search index database under `~/Library/Caches/<bundle_id>/index.sqlite`.
/// Strictly isolated per bundle identifier (Debug vs Release), excluded from Time
/// Machine backups, and safe to recreate on schema change or corruption without
/// risking any durable user data in `state.sqlite`.
final class AdeckIndexDatabase: @unchecked Sendable {
    static let shared = AdeckIndexDatabase(url: AdeckIndexDatabase.defaultURL, stateDatabase: .shared)
    static let currentSchemaVersion: Int32 = 4

    private static let maxSessionIndexRows = 5000
    private static let maxSessionCatalogRows = 10_000
    private static let maxSearchDocRows = 2000
    private static let maxSessionTurnSpanRows = 2000

    struct SessionCatalogRow: Equatable, Sendable {
        let sourceID: String
        let sessionID: String
        let directoryPath: String
        let normalizedCwd: String
        let title: String
        let titleIsSummary: Bool
        let transcriptPath: String
        let lastModified: TimeInterval
        let subagentCount: Int?
        let turnCount: Int?
        let hasConversation: Bool?
        let previewUser: String?
        let previewAssistant: String?

        init(
            sourceID: String,
            sessionID: String,
            directoryPath: String,
            normalizedCwd: String,
            title: String,
            titleIsSummary: Bool,
            transcriptPath: String,
            lastModified: TimeInterval,
            subagentCount: Int? = nil,
            turnCount: Int? = nil,
            hasConversation: Bool? = nil,
            previewUser: String? = nil,
            previewAssistant: String? = nil
        ) {
            self.sourceID = sourceID
            self.sessionID = sessionID
            self.directoryPath = directoryPath
            self.normalizedCwd = normalizedCwd
            self.title = title
            self.titleIsSummary = titleIsSummary
            self.transcriptPath = transcriptPath
            self.lastModified = lastModified
            self.subagentCount = subagentCount
            self.turnCount = turnCount
            self.hasConversation = hasConversation
            self.previewUser = previewUser
            self.previewAssistant = previewAssistant
        }
    }

    struct SessionIndexEntry: Equatable, Sendable {
        var mtime: TimeInterval
        var fileSize: UInt64
        var cwd: String?
        var title: String?
        var titleIsSummary: Bool?
        var previewUser: String?
        var previewAssistant: String?
        var previewLoaded: Bool
        var hasConversation: Bool?
        var subagentCount: Int?
        var turnCount: Int?
        var updatedAt: TimeInterval
    }

    struct TokenUsageTurnRow: Sendable {
        let sourceID: String
        let transcriptPath: String
        let mtime: TimeInterval
        let turnsJSON: Data
    }

    struct SessionTurnSpanRow: Sendable {
        let sourceID: String
        let transcriptPath: String
        let mtime: TimeInterval
        let spansJSON: Data
    }

    struct SearchDocRow: Sendable {
        let docKey: String
        let mtime: TimeInterval
        let bodyText: String
    }

    private let url: URL
    private let stateDatabase: AdeckStateDatabase
    private let dbLock = NSLock()
    private var storedDB: AdeckSQLiteDB?
    private var lastHealthCheckAt: TimeInterval = 0
    private var lastRecoveryAttemptAt: TimeInterval = 0
    private(set) var hasFTS5: Bool = false

    private var db: AdeckSQLiteDB? {
        activeConnection(verifyBackingFile: false)
    }

    // L1 in-memory mirror of `session_index` with batched background persistence.
    private let sessionIndexLock = NSLock()
    private var sessionIndexLoaded = false
    private var sessionIndexCache: [String: SessionIndexEntry] = [:]
    private var dirtySessionPaths: Set<String> = []
    private var deletedSessionsLoaded = false
    private var deletedSessionKeys: Set<String> = []
    private var sessionFlushScheduled = false
    private let flushQueue = DispatchQueue(
        label: "dev.adeck.mac.index-db.flush",
        qos: .utility
    )

    static func defaultURL(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        cachesDirectory: URL? = nil
    ) -> URL {
        let caches = cachesDirectory ?? FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches", isDirectory: true)
        return caches
            .appendingPathComponent(
                AdeckStateDatabase.storageDirectoryName(bundleIdentifier: bundleIdentifier),
                isDirectory: true
            )
            .appendingPathComponent("index.sqlite", isDirectory: false)
    }

    static var defaultURL: URL {
        defaultURL()
    }

    init(
        url: URL = AdeckIndexDatabase.defaultURL,
        stateDatabase: AdeckStateDatabase? = nil
    ) {
        self.url = url
        self.stateDatabase = stateDatabase ?? AdeckStateDatabase(
            url: url.deletingLastPathComponent().appendingPathComponent("state.sqlite", isDirectory: false)
        )
        let opened = AdeckSQLiteDB.open(url: url, recreateOnCorruption: true)
        self.storedDB = opened
        if let opened {
            setupSchema(on: opened)
        }
    }

    /// Returns a healthy connection, automatically recreating `index.sqlite`
    /// if the cache directory or file was purged externally while running.
    private func activeConnection(verifyBackingFile: Bool) -> AdeckSQLiteDB? {
        let now = ProcessInfo.processInfo.systemUptime
        dbLock.lock()
        let current = storedDB
        let shouldVerify = verifyBackingFile && (current == nil || now - lastHealthCheckAt >= 0.5)
        if shouldVerify {
            lastHealthCheckAt = now
        }
        dbLock.unlock()

        if let current {
            if !shouldVerify || !current.hasBackingFileMoved() {
                return current
            }
            return recoverDatabase(force: true)
        }
        return recoverDatabase(force: false)
    }

    /// Closes any orphaned SQLite handle pointing at a deleted/moved cache file,
    /// clears stale L1 mirror state, and recreates `index.sqlite` with schema.
    @discardableResult
    private func recoverDatabase(force: Bool) -> AdeckSQLiteDB? {
        let now = ProcessInfo.processInfo.systemUptime
        dbLock.lock()
        if !force, let current = storedDB, !current.hasBackingFileMoved() {
            dbLock.unlock()
            return current
        }
        if !force, now - lastRecoveryAttemptAt < 1.0 {
            let current = storedDB
            dbLock.unlock()
            return current
        }
        lastRecoveryAttemptAt = now
        lastHealthCheckAt = now
        let previous = storedDB
        storedDB = nil
        dbLock.unlock()

        previous?.close()

        sessionIndexLock.lock()
        sessionIndexLoaded = false
        sessionIndexCache.removeAll(keepingCapacity: false)
        dirtySessionPaths.removeAll(keepingCapacity: false)
        sessionIndexLock.unlock()

        let reopened = AdeckSQLiteDB.open(url: url, recreateOnCorruption: true)
        if let reopened {
            setupSchema(on: reopened)
        }

        dbLock.lock()
        storedDB = reopened
        dbLock.unlock()
        return reopened
    }

    private func setupSchema(on db: AdeckSQLiteDB) {
        let version = Int32(db.withConnection { AdeckSQLiteDB.queryInt64($0, "PRAGMA user_version;") } ?? 0)
        if version > Self.currentSchemaVersion {
            // Rebuildable cache: drop stale tables cleanly on unknown future schema version.
            db.inTransaction { conn in
                let reset = """
                    DROP TABLE IF EXISTS session_catalog;
                    DROP TABLE IF EXISTS session_index;
                    DROP TABLE IF EXISTS terminal_titles;
                    DROP TABLE IF EXISTS token_usage_turns;
                    DROP TABLE IF EXISTS session_turn_spans;
                    DROP TABLE IF EXISTS session_search_docs;
                    DROP TABLE IF EXISTS session_search_fts;
                    DROP TABLE IF EXISTS cache_meta;
                    PRAGMA user_version = 0;
                    """
                return AdeckSQLiteDB.exec(conn, reset)
            }
            db.incrementalVacuum(pages: 512)
        }

        let created = db.inTransaction { conn in
            let currentVersion = Int32(AdeckSQLiteDB.queryInt64(conn, "PRAGMA user_version;"))
            if currentVersion < 1 {
                let schemaV1 = """
                    CREATE TABLE IF NOT EXISTS session_index (
                        path TEXT PRIMARY KEY,
                        mtime REAL NOT NULL,
                        file_size INTEGER NOT NULL DEFAULT 0,
                        cwd TEXT,
                        title TEXT,
                        title_is_summary INTEGER,
                        preview_user TEXT,
                        preview_assistant TEXT,
                        preview_loaded INTEGER NOT NULL DEFAULT 0,
                        has_conversation INTEGER,
                        subagent_count INTEGER,
                        updated_at REAL NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS idx_session_index_updated
                        ON session_index(updated_at DESC);

                    CREATE TABLE IF NOT EXISTS terminal_titles (
                        session_id TEXT PRIMARY KEY,
                        title TEXT NOT NULL,
                        updated_at REAL NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS idx_terminal_titles_updated
                        ON terminal_titles(updated_at DESC);

                    CREATE TABLE IF NOT EXISTS token_usage_turns (
                        source_id TEXT NOT NULL,
                        transcript_path TEXT NOT NULL,
                        mtime REAL NOT NULL,
                        turns_json BLOB NOT NULL,
                        updated_at REAL NOT NULL,
                        PRIMARY KEY (source_id, transcript_path)
                    );

                    CREATE TABLE IF NOT EXISTS session_search_docs (
                        doc_key TEXT PRIMARY KEY,
                        mtime REAL NOT NULL,
                        body_text TEXT NOT NULL,
                        updated_at REAL NOT NULL
                    );
                    CREATE INDEX IF NOT EXISTS idx_session_search_docs_updated
                        ON session_search_docs(updated_at DESC);

                    CREATE TABLE IF NOT EXISTS cache_meta (
                        key TEXT PRIMARY KEY,
                        value TEXT NOT NULL
                    );
                    """
                guard AdeckSQLiteDB.exec(conn, schemaV1) else { return false }
            }

            if currentVersion < 2 {
                // Additive v1 -> v2 upgrade: preserve all existing index/search/token caches.
                if !Self.tableHasColumn(conn, table: "session_index", column: "subagent_count") {
                    guard AdeckSQLiteDB.exec(
                        conn,
                        "ALTER TABLE session_index ADD COLUMN subagent_count INTEGER;"
                    ) else { return false }
                }

                let schemaV2 = """
                    CREATE TABLE IF NOT EXISTS session_catalog (
                        source_id TEXT NOT NULL,
                        session_id TEXT NOT NULL,
                        directory_path TEXT NOT NULL,
                        normalized_cwd TEXT NOT NULL,
                        title TEXT NOT NULL,
                        title_is_summary INTEGER NOT NULL DEFAULT 0,
                        transcript_path TEXT NOT NULL DEFAULT '',
                        last_modified REAL NOT NULL,
                        subagent_count INTEGER,
                        has_conversation INTEGER,
                        preview_user TEXT,
                        preview_assistant TEXT,
                        updated_at REAL NOT NULL,
                        PRIMARY KEY (source_id, session_id, normalized_cwd)
                    );
                    CREATE INDEX IF NOT EXISTS idx_session_catalog_cwd_modified
                        ON session_catalog(normalized_cwd, last_modified DESC);
                    CREATE INDEX IF NOT EXISTS idx_session_catalog_modified
                        ON session_catalog(last_modified DESC);
                    CREATE INDEX IF NOT EXISTS idx_session_catalog_source_session
                        ON session_catalog(source_id, session_id);
                    PRAGMA user_version = 2;
                    """
                guard AdeckSQLiteDB.exec(conn, schemaV2) else { return false }
            }

            if currentVersion < 3 {
                // Additive v2 -> v3 upgrade: cache canonical conversation-turn
                // spans per transcript so Top Sessions turn counts load cleanly.
                let schemaV3 = """
                    CREATE TABLE IF NOT EXISTS session_turn_spans (
                        source_id TEXT NOT NULL,
                        transcript_path TEXT NOT NULL,
                        mtime REAL NOT NULL,
                        spans_json BLOB NOT NULL,
                        updated_at REAL NOT NULL,
                        PRIMARY KEY (source_id, transcript_path)
                    );
                    CREATE INDEX IF NOT EXISTS idx_session_turn_spans_updated
                        ON session_turn_spans(updated_at DESC);
                    PRAGMA user_version = 3;
                    """
                guard AdeckSQLiteDB.exec(conn, schemaV3) else { return false }
            }

            if currentVersion < 4 {
                // Additive v3 -> v4 upgrade: cache canonical conversation turn
                // counts directly on session_index and session_catalog so
                // sidebar rows avoid reparsing transcripts on scroll.
                if !Self.tableHasColumn(conn, table: "session_index", column: "turn_count") {
                    guard AdeckSQLiteDB.exec(
                        conn,
                        "ALTER TABLE session_index ADD COLUMN turn_count INTEGER;"
                    ) else { return false }
                }
                if !Self.tableHasColumn(conn, table: "session_catalog", column: "turn_count") {
                    guard AdeckSQLiteDB.exec(
                        conn,
                        "ALTER TABLE session_catalog ADD COLUMN turn_count INTEGER;"
                    ) else { return false }
                }
                guard AdeckSQLiteDB.exec(conn, "PRAGMA user_version = 4;") else { return false }
            }
            return true
        }

        guard created else { return }

        // Durable tombstones for transcripts deleted by the user in Adeck so
        // external CLI databases (e.g. Antigravity's conversation_summaries.db
        // or OpenCode's opencode.db) never resurrect explicitly deleted sessions.
        _ = db.withConnection { conn in
            AdeckSQLiteDB.exec(
                conn,
                """
                CREATE TABLE IF NOT EXISTS deleted_sessions (
                    source_id TEXT NOT NULL,
                    session_id TEXT NOT NULL,
                    deleted_at REAL NOT NULL,
                    PRIMARY KEY (source_id, session_id)
                );
                """
            )
        }

        // Enable FTS5 trigram index when supported by the system SQLite build.
        let ftsOK = db.withConnection { conn in
            AdeckSQLiteDB.exec(
                conn,
                """
                CREATE VIRTUAL TABLE IF NOT EXISTS session_search_fts
                USING fts5(doc_key UNINDEXED, body_text, tokenize='trigram');
                """
            )
        } ?? false
        hasFTS5 = ftsOK

        // One-time self-heal for stale Codex/TraeCli rollout titles that were
        // cached under the old 256 KiB prefix cap, unfiltered history_mutation
        // records (# AGENTS.md / <turn_aborted>), or daemon startup races.
        _ = db.inTransaction { conn in
            let migrationKey = "codex_rollout_title_parser_v2"
            if let checkStmt = AdeckSQLiteDB.prepare(
                conn,
                "SELECT value FROM cache_meta WHERE key = ? LIMIT 1;"
            ) {
                defer { sqlite3_finalize(checkStmt) }
                AdeckSQLiteDB.bindText(checkStmt, 1, migrationKey)
                if sqlite3_step(checkStmt) == SQLITE_ROW,
                   AdeckSQLiteDB.columnText(checkStmt, 0) == "1" {
                    return true
                }
            }
            guard AdeckSQLiteDB.exec(
                conn,
                """
                UPDATE session_index
                SET title = NULL, title_is_summary = NULL
                WHERE path LIKE '%/rollout-%.jsonl';
                """
            ) else { return false }
            guard let markStmt = AdeckSQLiteDB.prepare(
                conn,
                """
                INSERT INTO cache_meta (key, value) VALUES (?, '1')
                ON CONFLICT(key) DO UPDATE SET value = excluded.value;
                """
            ) else { return false }
            defer { sqlite3_finalize(markStmt) }
            AdeckSQLiteDB.bindText(markStmt, 1, migrationKey)
            return sqlite3_step(markStmt) == SQLITE_DONE
        }
    }

    // MARK: - Session index (L1 memory + L2 SQLite batched persistence)

    private func loadSessionIndexLockedIfNeeded() {
        guard !sessionIndexLoaded else { return }
        sessionIndexLoaded = true
        guard let db else { return }
        let loaded: [String: SessionIndexEntry] = db.withConnection { conn in
            let sql = """
                SELECT path, mtime, file_size, cwd, title, title_is_summary,
                       preview_user, preview_assistant, preview_loaded,
                       has_conversation, subagent_count, turn_count, updated_at
                FROM session_index;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return [:] }
            defer { sqlite3_finalize(stmt) }
            var map: [String: SessionIndexEntry] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let path = AdeckSQLiteDB.columnText(stmt, 0) else { continue }
                let mtime = sqlite3_column_double(stmt, 1)
                let size = UInt64(max(0, sqlite3_column_int64(stmt, 2)))
                let cwd = AdeckSQLiteDB.columnText(stmt, 3)
                let title = AdeckSQLiteDB.columnText(stmt, 4)
                let titleIsSummary = AdeckSQLiteDB.columnOptionalInt64(stmt, 5).map { $0 != 0 }
                let previewUser = AdeckSQLiteDB.columnText(stmt, 6)
                let previewAssistant = AdeckSQLiteDB.columnText(stmt, 7)
                let previewLoaded = sqlite3_column_int64(stmt, 8) != 0
                let hasConversation = AdeckSQLiteDB.columnOptionalInt64(stmt, 9).map { $0 != 0 }
                let subagentCount = AdeckSQLiteDB.columnOptionalInt64(stmt, 10).map { Int($0) }
                let turnCount = AdeckSQLiteDB.columnOptionalInt64(stmt, 11).map { Int($0) }
                let updatedAt = sqlite3_column_double(stmt, 12)
                map[path] = SessionIndexEntry(
                    mtime: mtime,
                    fileSize: size,
                    cwd: cwd,
                    title: title,
                    titleIsSummary: titleIsSummary,
                    previewUser: previewUser,
                    previewAssistant: previewAssistant,
                    previewLoaded: previewLoaded,
                    hasConversation: hasConversation,
                    subagentCount: subagentCount,
                    turnCount: turnCount,
                    updatedAt: updatedAt
                )
            }
            return map
        } ?? [:]
        sessionIndexCache = loaded
    }

    func sessionCwd(forPath path: String) -> String? {
        sessionIndexLock.lock()
        defer { sessionIndexLock.unlock() }
        loadSessionIndexLockedIfNeeded()
        return sessionIndexCache[path]?.cwd
    }

    func setSessionCwd(_ cwd: String, forPath path: String) {
        guard !path.isEmpty, !cwd.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        sessionIndexLock.lock()
        loadSessionIndexLockedIfNeeded()
        if var existing = sessionIndexCache[path] {
            guard existing.cwd != cwd else {
                sessionIndexLock.unlock()
                return
            }
            existing.cwd = cwd
            existing.updatedAt = now
            sessionIndexCache[path] = existing
        } else {
            sessionIndexCache[path] = SessionIndexEntry(
                mtime: 0,
                fileSize: 0,
                cwd: cwd,
                title: nil,
                titleIsSummary: nil,
                previewUser: nil,
                previewAssistant: nil,
                previewLoaded: false,
                hasConversation: nil,
                subagentCount: nil,
                turnCount: nil,
                updatedAt: now
            )
        }
        markSessionPathDirtyLocked(path)
        sessionIndexLock.unlock()
    }

    func sessionTitle(forPath path: String, modified: Date) -> AgentTitle? {
        let mtime = modified.timeIntervalSince1970
        sessionIndexLock.lock()
        defer { sessionIndexLock.unlock() }
        loadSessionIndexLockedIfNeeded()
        guard let entry = sessionIndexCache[path],
              abs(entry.mtime - mtime) < 0.001,
              let title = entry.title else { return nil }
        return AgentTitle(text: title, isSummary: entry.titleIsSummary ?? false)
    }

    func setSessionTitle(_ title: AgentTitle, forPath path: String, modified: Date) {
        guard !path.isEmpty else { return }
        let mtime = modified.timeIntervalSince1970
        let now = Date().timeIntervalSince1970
        sessionIndexLock.lock()
        loadSessionIndexLockedIfNeeded()
        var entry = sessionIndexCache[path] ?? SessionIndexEntry(
            mtime: mtime,
            fileSize: 0,
            cwd: nil,
            title: nil,
            titleIsSummary: nil,
            previewUser: nil,
            previewAssistant: nil,
            previewLoaded: false,
            hasConversation: nil,
            subagentCount: nil,
            turnCount: nil,
            updatedAt: now
        )
        if abs(entry.mtime - mtime) >= 0.001 {
            entry.mtime = mtime
            entry.fileSize = 0
            entry.previewUser = nil
            entry.previewAssistant = nil
            entry.previewLoaded = false
            entry.hasConversation = nil
            entry.subagentCount = nil
            entry.turnCount = nil
        }
        entry.title = title.text
        entry.titleIsSummary = title.isSummary
        entry.updatedAt = now
        sessionIndexCache[path] = entry
        markSessionPathDirtyLocked(path)
        sessionIndexLock.unlock()
    }

    func sessionPreview(
        forPath path: String,
        modified: Date
    ) -> AgentSessionRowPreview? {
        let mtime = modified.timeIntervalSince1970
        sessionIndexLock.lock()
        defer { sessionIndexLock.unlock() }
        loadSessionIndexLockedIfNeeded()
        guard let entry = sessionIndexCache[path],
              entry.previewLoaded,
              abs(entry.mtime - mtime) < 0.001 else { return nil }
        return AgentSessionRowPreview(
            userPrompt: entry.previewUser,
            assistantPreview: entry.previewAssistant
        )
    }

    func sessionPreview(
        forPath path: String,
        mtime: TimeInterval,
        size: UInt64
    ) -> AgentSessionRowPreview? {
        sessionIndexLock.lock()
        defer { sessionIndexLock.unlock() }
        loadSessionIndexLockedIfNeeded()
        guard let entry = sessionIndexCache[path],
              entry.previewLoaded,
              abs(entry.mtime - mtime) < 0.001,
              entry.fileSize == size else { return nil }
        return AgentSessionRowPreview(
            userPrompt: entry.previewUser,
            assistantPreview: entry.previewAssistant
        )
    }

    func setSessionPreview(
        _ preview: AgentSessionRowPreview,
        forPath path: String,
        mtime: TimeInterval,
        size: UInt64
    ) {
        guard !path.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        sessionIndexLock.lock()
        loadSessionIndexLockedIfNeeded()
        var entry = sessionIndexCache[path] ?? SessionIndexEntry(
            mtime: mtime,
            fileSize: size,
            cwd: nil,
            title: nil,
            titleIsSummary: nil,
            previewUser: nil,
            previewAssistant: nil,
            previewLoaded: false,
            hasConversation: nil,
            subagentCount: nil,
            turnCount: nil,
            updatedAt: now
        )
        if abs(entry.mtime - mtime) >= 0.001 {
            entry.mtime = mtime
            entry.title = nil
            entry.titleIsSummary = nil
            entry.hasConversation = nil
            entry.subagentCount = nil
            entry.turnCount = nil
        }
        entry.fileSize = size
        entry.previewUser = preview.userPrompt
        entry.previewAssistant = preview.assistantPreview
        entry.previewLoaded = true
        entry.updatedAt = now
        sessionIndexCache[path] = entry
        markSessionPathDirtyLocked(path)
        sessionIndexLock.unlock()
    }

    func sessionHasConversation(forPath path: String, modified: Date) -> Bool? {
        let mtime = modified.timeIntervalSince1970
        sessionIndexLock.lock()
        defer { sessionIndexLock.unlock() }
        loadSessionIndexLockedIfNeeded()
        guard let entry = sessionIndexCache[path],
              abs(entry.mtime - mtime) < 0.001 else { return nil }
        return entry.hasConversation
    }

    func setSessionHasConversation(_ value: Bool, forPath path: String, modified: Date) {
        guard !path.isEmpty else { return }
        let mtime = modified.timeIntervalSince1970
        let now = Date().timeIntervalSince1970
        sessionIndexLock.lock()
        loadSessionIndexLockedIfNeeded()
        var entry = sessionIndexCache[path] ?? SessionIndexEntry(
            mtime: mtime,
            fileSize: 0,
            cwd: nil,
            title: nil,
            titleIsSummary: nil,
            previewUser: nil,
            previewAssistant: nil,
            previewLoaded: false,
            hasConversation: nil,
            subagentCount: nil,
            turnCount: nil,
            updatedAt: now
        )
        if abs(entry.mtime - mtime) >= 0.001 {
            entry.mtime = mtime
            entry.fileSize = 0
            entry.title = nil
            entry.titleIsSummary = nil
            entry.previewUser = nil
            entry.previewAssistant = nil
            entry.previewLoaded = false
            entry.subagentCount = nil
            entry.turnCount = nil
        }
        entry.hasConversation = value
        entry.updatedAt = now
        sessionIndexCache[path] = entry
        markSessionPathDirtyLocked(path)
        sessionIndexLock.unlock()
    }

    func sessionSubagentCount(forPath path: String, modified: Date) -> Int? {
        let mtime = modified.timeIntervalSince1970
        sessionIndexLock.lock()
        defer { sessionIndexLock.unlock() }
        loadSessionIndexLockedIfNeeded()
        guard let entry = sessionIndexCache[path],
              abs(entry.mtime - mtime) < 0.001 else { return nil }
        return entry.subagentCount
    }

    func setSessionSubagentCount(_ count: Int, forPath path: String, modified: Date) {
        guard !path.isEmpty else { return }
        let mtime = modified.timeIntervalSince1970
        let now = Date().timeIntervalSince1970
        sessionIndexLock.lock()
        loadSessionIndexLockedIfNeeded()
        var entry = sessionIndexCache[path] ?? SessionIndexEntry(
            mtime: mtime,
            fileSize: 0,
            cwd: nil,
            title: nil,
            titleIsSummary: nil,
            previewUser: nil,
            previewAssistant: nil,
            previewLoaded: false,
            hasConversation: nil,
            subagentCount: nil,
            turnCount: nil,
            updatedAt: now
        )
        if abs(entry.mtime - mtime) >= 0.001 {
            entry.mtime = mtime
            entry.fileSize = 0
            entry.title = nil
            entry.titleIsSummary = nil
            entry.previewUser = nil
            entry.previewAssistant = nil
            entry.previewLoaded = false
            entry.hasConversation = nil
            entry.turnCount = nil
        }
        entry.subagentCount = count
        entry.updatedAt = now
        sessionIndexCache[path] = entry
        markSessionPathDirtyLocked(path)
        sessionIndexLock.unlock()
    }

    func sessionTurnCount(forPath path: String, modified: Date) -> Int? {
        let mtime = modified.timeIntervalSince1970
        sessionIndexLock.lock()
        defer { sessionIndexLock.unlock() }
        loadSessionIndexLockedIfNeeded()
        guard let entry = sessionIndexCache[path],
              abs(entry.mtime - mtime) < 0.001 else { return nil }
        return entry.turnCount
    }

    func setSessionTurnCount(_ count: Int, forPath path: String, modified: Date) {
        guard !path.isEmpty else { return }
        let mtime = modified.timeIntervalSince1970
        let now = Date().timeIntervalSince1970
        sessionIndexLock.lock()
        loadSessionIndexLockedIfNeeded()
        var entry = sessionIndexCache[path] ?? SessionIndexEntry(
            mtime: mtime,
            fileSize: 0,
            cwd: nil,
            title: nil,
            titleIsSummary: nil,
            previewUser: nil,
            previewAssistant: nil,
            previewLoaded: false,
            hasConversation: nil,
            subagentCount: nil,
            turnCount: nil,
            updatedAt: now
        )
        if abs(entry.mtime - mtime) >= 0.001 {
            entry.mtime = mtime
            entry.fileSize = 0
            entry.title = nil
            entry.titleIsSummary = nil
            entry.previewUser = nil
            entry.previewAssistant = nil
            entry.previewLoaded = false
            entry.hasConversation = nil
            entry.subagentCount = nil
        }
        entry.turnCount = count
        entry.updatedAt = now
        sessionIndexCache[path] = entry
        markSessionPathDirtyLocked(path)
        sessionIndexLock.unlock()
    }

    private func markSessionPathDirtyLocked(_ path: String) {
        dirtySessionPaths.insert(path)
        guard !sessionFlushScheduled else { return }
        sessionFlushScheduled = true
        flushQueue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
            self?.flushSessionIndex()
        }
    }

    /// Synchronously flushes any buffered `session_index` writes in a single transaction.
    func flushSessionIndex() {
        let batch: [(String, SessionIndexEntry)]
        sessionIndexLock.lock()
        sessionFlushScheduled = false
        if dirtySessionPaths.isEmpty {
            sessionIndexLock.unlock()
            return
        }
        let paths = dirtySessionPaths
        dirtySessionPaths.removeAll(keepingCapacity: true)
        batch = paths.compactMap { path in
            sessionIndexCache[path].map { (path, $0) }
        }
        sessionIndexLock.unlock()

        guard let db, !batch.isEmpty else { return }
        var pruned = false
        db.inTransaction { conn in
            let sql = """
                INSERT INTO session_index (
                    path, mtime, file_size, cwd, title, title_is_summary,
                    preview_user, preview_assistant, preview_loaded,
                    has_conversation, subagent_count, turn_count, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(path) DO UPDATE SET
                    mtime = excluded.mtime,
                    file_size = excluded.file_size,
                    cwd = COALESCE(excluded.cwd, session_index.cwd),
                    title = excluded.title,
                    title_is_summary = excluded.title_is_summary,
                    preview_user = excluded.preview_user,
                    preview_assistant = excluded.preview_assistant,
                    preview_loaded = excluded.preview_loaded,
                    has_conversation = excluded.has_conversation,
                    subagent_count = excluded.subagent_count,
                    turn_count = excluded.turn_count,
                    updated_at = excluded.updated_at;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
            defer { sqlite3_finalize(stmt) }
            for (path, entry) in batch {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                AdeckSQLiteDB.bindText(stmt, 1, path)
                AdeckSQLiteDB.bindDouble(stmt, 2, entry.mtime)
                AdeckSQLiteDB.bindInt64(stmt, 3, Int64(bitPattern: entry.fileSize))
                AdeckSQLiteDB.bindOptionalText(stmt, 4, entry.cwd)
                AdeckSQLiteDB.bindOptionalText(stmt, 5, entry.title)
                AdeckSQLiteDB.bindOptionalInt64(
                    stmt, 6, entry.titleIsSummary.map { $0 ? 1 : 0 }
                )
                AdeckSQLiteDB.bindOptionalText(stmt, 7, entry.previewUser)
                AdeckSQLiteDB.bindOptionalText(stmt, 8, entry.previewAssistant)
                AdeckSQLiteDB.bindInt64(stmt, 9, entry.previewLoaded ? 1 : 0)
                AdeckSQLiteDB.bindOptionalInt64(
                    stmt, 10, entry.hasConversation.map { $0 ? 1 : 0 }
                )
                AdeckSQLiteDB.bindOptionalInt64(
                    stmt, 11, entry.subagentCount.map { Int64($0) }
                )
                AdeckSQLiteDB.bindOptionalInt64(
                    stmt, 12, entry.turnCount.map { Int64($0) }
                )
                AdeckSQLiteDB.bindDouble(stmt, 13, entry.updatedAt)
                guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            }

            let count = AdeckSQLiteDB.queryInt64(conn, "SELECT COUNT(*) FROM session_index;")
            if count > Self.maxSessionIndexRows {
                let pruneSQL = """
                    DELETE FROM session_index WHERE path NOT IN (
                        SELECT path FROM session_index
                        ORDER BY updated_at DESC
                        LIMIT \(Self.maxSessionIndexRows)
                    );
                    """
                if AdeckSQLiteDB.exec(conn, pruneSQL) {
                    pruned = true
                }
            }
            return true
        }
        if pruned {
            db.incrementalVacuum(pages: 64)
        }
    }

    // MARK: - Ephemeral terminal pty titles (formerly 29KB in UserDefaults)

    func loadTerminalTitles(limit: Int = 400) -> [(sessionID: String, title: String)] {
        guard let db else { return [] }
        return db.withConnection { conn in
            let sql = """
                SELECT session_id, title FROM (
                    SELECT session_id, title, updated_at
                    FROM terminal_titles
                    ORDER BY updated_at DESC
                    LIMIT ?
                ) ORDER BY updated_at ASC;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return [] }
            defer { sqlite3_finalize(stmt) }
            AdeckSQLiteDB.bindInt64(stmt, 1, Int64(limit))
            var result: [(String, String)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let sid = AdeckSQLiteDB.columnText(stmt, 0),
                      let title = AdeckSQLiteDB.columnText(stmt, 1) else { continue }
                result.append((sid, title))
            }
            return result
        } ?? []
    }

    func upsertTerminalTitles(
        _ entries: [(sessionID: String, title: String)],
        maxEntries: Int = 400
    ) {
        guard let db, !entries.isEmpty else { return }
        let baseNow = Date().timeIntervalSince1970
        var pruned = false
        db.inTransaction { conn in
            let sql = """
                INSERT INTO terminal_titles (session_id, title, updated_at)
                VALUES (?, ?, ?)
                ON CONFLICT(session_id) DO UPDATE SET
                    title = excluded.title,
                    updated_at = excluded.updated_at;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
            defer { sqlite3_finalize(stmt) }
            for (index, item) in entries.enumerated() {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                AdeckSQLiteDB.bindText(stmt, 1, item.sessionID)
                AdeckSQLiteDB.bindText(stmt, 2, item.title)
                AdeckSQLiteDB.bindDouble(stmt, 3, baseNow + Double(index) * 0.0001)
                guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            }
            let count = AdeckSQLiteDB.queryInt64(conn, "SELECT COUNT(*) FROM terminal_titles;")
            if count > maxEntries {
                let pruneSQL = """
                    DELETE FROM terminal_titles WHERE session_id NOT IN (
                        SELECT session_id FROM terminal_titles
                        ORDER BY updated_at DESC
                        LIMIT \(maxEntries)
                    );
                    """
                if AdeckSQLiteDB.exec(conn, pruneSQL) {
                    pruned = true
                }
            }
            return true
        }
        if pruned {
            db.incrementalVacuum(pages: 32)
        }
    }

    func importLegacyTerminalTitlesIfNeeded(
        from defaults: UserDefaults,
        defaultsKey: String,
        maxEntries: Int = 400,
        bundleScope: String = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
    ) {
        guard let db else { return }
        let markerKey = "migrated_terminal_titles:\(bundleScope)"
        if cacheMetaValue(forKey: markerKey) != nil {
            return
        }

        let stored = defaults.array(forKey: defaultsKey) as? [[String: String]] ?? []
        let parsed: [(String, String)] = stored.compactMap { entry in
            guard let sid = entry["session"], let title = entry["title"],
                  !sid.isEmpty, !title.isEmpty else { return nil }
            return (sid, title)
        }

        let baseNow = Date().timeIntervalSince1970 - Double(parsed.count)
        let ok = db.inTransaction { conn in
            let sql = """
                INSERT OR IGNORE INTO terminal_titles (session_id, title, updated_at)
                VALUES (?, ?, ?);
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
            defer { sqlite3_finalize(stmt) }
            for (index, item) in parsed.suffix(maxEntries).enumerated() {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                AdeckSQLiteDB.bindText(stmt, 1, item.0)
                AdeckSQLiteDB.bindText(stmt, 2, item.1)
                AdeckSQLiteDB.bindDouble(stmt, 3, baseNow + Double(index))
                guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            }
            return Self.setCacheMeta(conn, key: markerKey, value: "1")
        }

        if ok && !stored.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
        }
    }

    // MARK: - Token usage turn cache (replaces 3.4MB monolithic JSON)

    func loadAllTokenUsageTurns() -> [String: (mtime: TimeInterval, turnsJSON: Data)] {
        guard let db else { return [:] }
        return db.withConnection { conn in
            let sql = "SELECT source_id, transcript_path, mtime, turns_json FROM token_usage_turns;"
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return [:] }
            defer { sqlite3_finalize(stmt) }
            var map: [String: (TimeInterval, Data)] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let sourceID = AdeckSQLiteDB.columnText(stmt, 0),
                      let path = AdeckSQLiteDB.columnText(stmt, 1),
                      let blob = AdeckSQLiteDB.columnBlob(stmt, 3) else { continue }
                let mtime = sqlite3_column_double(stmt, 2)
                map["\(sourceID)\n\(path)"] = (mtime, blob)
            }
            return map
        } ?? [:]
    }

    func upsertTokenUsageTurns(_ rows: [TokenUsageTurnRow]) {
        guard let db, !rows.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        db.inTransaction { conn in
            let sql = """
                INSERT INTO token_usage_turns (
                    source_id, transcript_path, mtime, turns_json, updated_at
                ) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(source_id, transcript_path) DO UPDATE SET
                    mtime = excluded.mtime,
                    turns_json = excluded.turns_json,
                    updated_at = excluded.updated_at;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
            defer { sqlite3_finalize(stmt) }
            for row in rows {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                AdeckSQLiteDB.bindText(stmt, 1, row.sourceID)
                AdeckSQLiteDB.bindText(stmt, 2, row.transcriptPath)
                AdeckSQLiteDB.bindDouble(stmt, 3, row.mtime)
                AdeckSQLiteDB.bindBlob(stmt, 4, row.turnsJSON)
                AdeckSQLiteDB.bindDouble(stmt, 5, now)
                guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            }
            return true
        }
    }

    // MARK: - Canonical conversation-turn span cache

    func loadAllSessionTurnSpans() -> [String: (mtime: TimeInterval, spansJSON: Data)] {
        guard let db else { return [:] }
        return db.withConnection { conn in
            let sql = "SELECT source_id, transcript_path, mtime, spans_json FROM session_turn_spans;"
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return [:] }
            defer { sqlite3_finalize(stmt) }
            var map: [String: (TimeInterval, Data)] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let sourceID = AdeckSQLiteDB.columnText(stmt, 0),
                      let path = AdeckSQLiteDB.columnText(stmt, 1),
                      let blob = AdeckSQLiteDB.columnBlob(stmt, 3) else { continue }
                let mtime = sqlite3_column_double(stmt, 2)
                map["\(sourceID)\n\(path)"] = (mtime, blob)
            }
            return map
        } ?? [:]
    }

    func upsertSessionTurnSpans(_ rows: [SessionTurnSpanRow]) {
        guard let db, !rows.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        db.inTransaction { conn in
            let sql = """
                INSERT INTO session_turn_spans (
                    source_id, transcript_path, mtime, spans_json, updated_at
                ) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(source_id, transcript_path) DO UPDATE SET
                    mtime = excluded.mtime,
                    spans_json = excluded.spans_json,
                    updated_at = excluded.updated_at;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
            defer { sqlite3_finalize(stmt) }
            for row in rows {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                AdeckSQLiteDB.bindText(stmt, 1, row.sourceID)
                AdeckSQLiteDB.bindText(stmt, 2, row.transcriptPath)
                AdeckSQLiteDB.bindDouble(stmt, 3, row.mtime)
                AdeckSQLiteDB.bindBlob(stmt, 4, row.spansJSON)
                AdeckSQLiteDB.bindDouble(stmt, 5, now)
                guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            }
            let count = AdeckSQLiteDB.queryInt64(conn, "SELECT COUNT(*) FROM session_turn_spans;")
            if count > Self.maxSessionTurnSpanRows {
                _ = AdeckSQLiteDB.exec(
                    conn,
                    """
                    DELETE FROM session_turn_spans
                    WHERE rowid NOT IN (
                        SELECT rowid FROM session_turn_spans
                        ORDER BY updated_at DESC
                        LIMIT \(Self.maxSessionTurnSpanRows)
                    );
                    """
                )
            }
            return true
        }
    }

    // MARK: - Persistent search documents + FTS5 trigram search

    func loadSearchDoc(docKey: String, mtime: TimeInterval) -> String? {
        guard let db else { return nil }
        return db.withConnection { conn in
            let sql = "SELECT mtime, body_text FROM session_search_docs WHERE doc_key = ? LIMIT 1;"
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return nil }
            defer { sqlite3_finalize(stmt) }
            AdeckSQLiteDB.bindText(stmt, 1, docKey)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            let storedMtime = sqlite3_column_double(stmt, 0)
            guard abs(storedMtime - mtime) < 0.001 else { return nil }
            return AdeckSQLiteDB.columnText(stmt, 1)
        } ?? nil
    }

    /// Returns stored mtimes for all `doc_key`s currently in `session_search_docs`.
    func loadSearchDocMtimes() -> [String: TimeInterval] {
        guard let db else { return [:] }
        return db.withConnection { conn in
            let sql = "SELECT doc_key, mtime FROM session_search_docs;"
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return [:] }
            defer { sqlite3_finalize(stmt) }
            var map: [String: TimeInterval] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let key = AdeckSQLiteDB.columnText(stmt, 0) else { continue }
                map[key] = sqlite3_column_double(stmt, 1)
            }
            return map
        } ?? [:]
    }

    func upsertSearchDocs(_ rows: [SearchDocRow]) {
        guard let db, !rows.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let ftsEnabled = hasFTS5
        var pruned = false
        db.inTransaction { conn in
            let docSQL = """
                INSERT INTO session_search_docs (doc_key, mtime, body_text, updated_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(doc_key) DO UPDATE SET
                    mtime = excluded.mtime,
                    body_text = excluded.body_text,
                    updated_at = excluded.updated_at;
                """
            guard let docStmt = AdeckSQLiteDB.prepare(conn, docSQL) else { return false }
            defer { sqlite3_finalize(docStmt) }

            let delFtsStmt = ftsEnabled
                ? AdeckSQLiteDB.prepare(conn, "DELETE FROM session_search_fts WHERE doc_key = ?;")
                : nil
            defer { if let delFtsStmt { sqlite3_finalize(delFtsStmt) } }

            let insFtsStmt = ftsEnabled
                ? AdeckSQLiteDB.prepare(conn, "INSERT INTO session_search_fts (doc_key, body_text) VALUES (?, ?);")
                : nil
            defer { if let insFtsStmt { sqlite3_finalize(insFtsStmt) } }

            for row in rows {
                sqlite3_reset(docStmt)
                sqlite3_clear_bindings(docStmt)
                AdeckSQLiteDB.bindText(docStmt, 1, row.docKey)
                AdeckSQLiteDB.bindDouble(docStmt, 2, row.mtime)
                AdeckSQLiteDB.bindText(docStmt, 3, row.bodyText)
                AdeckSQLiteDB.bindDouble(docStmt, 4, now)
                guard sqlite3_step(docStmt) == SQLITE_DONE else { return false }

                if let delFtsStmt, let insFtsStmt {
                    sqlite3_reset(delFtsStmt)
                    sqlite3_clear_bindings(delFtsStmt)
                    AdeckSQLiteDB.bindText(delFtsStmt, 1, row.docKey)
                    _ = sqlite3_step(delFtsStmt)

                    sqlite3_reset(insFtsStmt)
                    sqlite3_clear_bindings(insFtsStmt)
                    AdeckSQLiteDB.bindText(insFtsStmt, 1, row.docKey)
                    AdeckSQLiteDB.bindText(insFtsStmt, 2, row.bodyText)
                    _ = sqlite3_step(insFtsStmt)
                }
            }

            let count = AdeckSQLiteDB.queryInt64(conn, "SELECT COUNT(*) FROM session_search_docs;")
            if count > Self.maxSearchDocRows {
                let staleSQL = """
                    SELECT doc_key FROM session_search_docs
                    WHERE doc_key NOT IN (
                        SELECT doc_key FROM session_search_docs
                        ORDER BY updated_at DESC
                        LIMIT \(Self.maxSearchDocRows)
                    );
                    """
                var staleKeys: [String] = []
                if let staleStmt = AdeckSQLiteDB.prepare(conn, staleSQL) {
                    defer { sqlite3_finalize(staleStmt) }
                    while sqlite3_step(staleStmt) == SQLITE_ROW {
                        if let k = AdeckSQLiteDB.columnText(staleStmt, 0) {
                            staleKeys.append(k)
                        }
                    }
                }
                if !staleKeys.isEmpty {
                    let delDocStmt = AdeckSQLiteDB.prepare(
                        conn,
                        "DELETE FROM session_search_docs WHERE doc_key = ?;"
                    )
                    defer { if let delDocStmt { sqlite3_finalize(delDocStmt) } }
                    for key in staleKeys {
                        if let delDocStmt {
                            sqlite3_reset(delDocStmt)
                            sqlite3_clear_bindings(delDocStmt)
                            AdeckSQLiteDB.bindText(delDocStmt, 1, key)
                            _ = sqlite3_step(delDocStmt)
                        }
                        if let delFtsStmt {
                            sqlite3_reset(delFtsStmt)
                            sqlite3_clear_bindings(delFtsStmt)
                            AdeckSQLiteDB.bindText(delFtsStmt, 1, key)
                            _ = sqlite3_step(delFtsStmt)
                        }
                    }
                    pruned = true
                }
            }
            return true
        }
        if pruned {
            db.incrementalVacuum(pages: 64)
        }
    }

    /// Runs an FTS5 trigram substring query against `session_search_fts`.
    /// Returns `nil` when FTS5 cannot answer the query (e.g. < 3 Unicode scalars
    /// or FTS5 unavailable), signaling callers to use the standard text matcher.
    func ftsMatchDocKeys(query: String, among candidates: Set<String>) -> Set<String>? {
        guard hasFTS5,
              let db,
              !candidates.isEmpty,
              !query.contains("\0"),
              query.unicodeScalars.count >= 3 else {
            return nil
        }

        let escaped = "\"" + query.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        return db.withConnection { conn in
            let sql = "SELECT doc_key FROM session_search_fts WHERE session_search_fts MATCH ?;"
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return nil }
            defer { sqlite3_finalize(stmt) }
            AdeckSQLiteDB.bindText(stmt, 1, escaped)
            var matched = Set<String>()
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let key = AdeckSQLiteDB.columnText(stmt, 0),
                   candidates.contains(key) {
                    matched.insert(key)
                }
            }
            return matched
        } ?? nil
    }

    // MARK: - Session catalog (DB-first session list across all providers)

    func loadCatalogSessions(
        normalizedCwd: String,
        sourceID: String? = nil,
        limit: Int = 100,
        filterEmptySessions: Bool = false
    ) -> [SessionCatalogRow] {
        guard let db = activeConnection(verifyBackingFile: true),
              !normalizedCwd.isEmpty, limit > 0 else { return [] }
        return db.withConnection { conn in
            var clauses = ["normalized_cwd = ?"]
            if sourceID != nil {
                clauses.append("source_id = ?")
            }
            if filterEmptySessions {
                clauses.append("(has_conversation IS NULL OR has_conversation != 0)")
            }
            let sql = """
                SELECT source_id, session_id, directory_path, normalized_cwd,
                       title, title_is_summary, transcript_path, last_modified,
                       subagent_count, turn_count, has_conversation, preview_user, preview_assistant
                FROM session_catalog
                WHERE \(clauses.joined(separator: " AND "))
                ORDER BY last_modified DESC
                LIMIT ?;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return [] }
            defer { sqlite3_finalize(stmt) }
            var paramIndex: Int32 = 1
            AdeckSQLiteDB.bindText(stmt, paramIndex, normalizedCwd)
            paramIndex += 1
            if let sourceID {
                AdeckSQLiteDB.bindText(stmt, paramIndex, sourceID)
                paramIndex += 1
            }
            AdeckSQLiteDB.bindInt64(stmt, paramIndex, Int64(limit))
            var rows: [SessionCatalogRow] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let row = Self.decodeCatalogRow(stmt) {
                    rows.append(row)
                }
            }
            return rows
        } ?? []
    }

    func loadCatalogSession(sourceID: String, sessionID: String) -> SessionCatalogRow? {
        guard let db = activeConnection(verifyBackingFile: true),
              !sourceID.isEmpty, !sessionID.isEmpty else { return nil }
        return db.withConnection { conn in
            let sql = """
                SELECT source_id, session_id, directory_path, normalized_cwd,
                       title, title_is_summary, transcript_path, last_modified,
                       subagent_count, turn_count, has_conversation, preview_user, preview_assistant
                FROM session_catalog
                WHERE source_id = ? AND session_id = ?
                ORDER BY last_modified DESC
                LIMIT 1;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return nil }
            defer { sqlite3_finalize(stmt) }
            AdeckSQLiteDB.bindText(stmt, 1, sourceID)
            AdeckSQLiteDB.bindText(stmt, 2, sessionID)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return Self.decodeCatalogRow(stmt)
        } ?? nil
    }

    func loadAllCatalogHistory(limit: Int = 5000) -> [SessionCatalogRow] {
        guard let db = activeConnection(verifyBackingFile: true),
              limit > 0 else { return [] }
        return db.withConnection { conn in
            let sql = """
                SELECT source_id, session_id, directory_path, normalized_cwd,
                       title, title_is_summary, transcript_path, last_modified,
                       subagent_count, turn_count, has_conversation, preview_user, preview_assistant
                FROM session_catalog
                ORDER BY last_modified DESC
                LIMIT ?;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return [] }
            defer { sqlite3_finalize(stmt) }
            AdeckSQLiteDB.bindInt64(stmt, 1, Int64(limit))
            var rows: [SessionCatalogRow] = []
            var seen = Set<String>()
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let row = Self.decodeCatalogRow(stmt) else { continue }
                let dedupeKey = "\(row.sourceID)\n\(row.sessionID)"
                if seen.insert(dedupeKey).inserted {
                    rows.append(row)
                }
            }
            return rows
        } ?? []
    }

    @discardableResult
    func reconcileCatalogSessions(
        normalizedCwd: String,
        sourceID: String,
        rows: [SessionCatalogRow],
        pruneMissing: Bool
    ) -> Bool {
        guard !normalizedCwd.isEmpty, !sourceID.isEmpty else { return false }
        let now = Date().timeIntervalSince1970

        func run(on db: AdeckSQLiteDB) -> Bool {
            var pruned = false
            let ok = db.inTransaction { conn in
                guard Self.upsertCatalogRows(conn, rows: rows, now: now) else { return false }

                let incomingIDs = Set(rows.map(\.sessionID))
                let oldestIncoming = rows.map(\.lastModified).min()
                if pruneMissing || oldestIncoming != nil {
                    let existingSQL = """
                        SELECT session_id, last_modified
                        FROM session_catalog
                        WHERE source_id = ? AND normalized_cwd = ?;
                        """
                    var staleIDs: [String] = []
                    if let existingStmt = AdeckSQLiteDB.prepare(conn, existingSQL) {
                        defer { sqlite3_finalize(existingStmt) }
                        AdeckSQLiteDB.bindText(existingStmt, 1, sourceID)
                        AdeckSQLiteDB.bindText(existingStmt, 2, normalizedCwd)
                        while sqlite3_step(existingStmt) == SQLITE_ROW {
                            guard let existingID = AdeckSQLiteDB.columnText(existingStmt, 0) else {
                                continue
                            }
                            if incomingIDs.contains(existingID) { continue }
                            if pruneMissing {
                                staleIDs.append(existingID)
                            } else if let oldestIncoming,
                                      sqlite3_column_double(existingStmt, 1) >= oldestIncoming {
                                staleIDs.append(existingID)
                            }
                        }
                    }
                    if !staleIDs.isEmpty {
                        let delSQL = """
                            DELETE FROM session_catalog
                            WHERE source_id = ? AND normalized_cwd = ? AND session_id = ?;
                            """
                        guard let delStmt = AdeckSQLiteDB.prepare(conn, delSQL) else { return false }
                        defer { sqlite3_finalize(delStmt) }
                        for staleID in staleIDs {
                            sqlite3_reset(delStmt)
                            sqlite3_clear_bindings(delStmt)
                            AdeckSQLiteDB.bindText(delStmt, 1, sourceID)
                            AdeckSQLiteDB.bindText(delStmt, 2, normalizedCwd)
                            AdeckSQLiteDB.bindText(delStmt, 3, staleID)
                            guard sqlite3_step(delStmt) == SQLITE_DONE else { return false }
                        }
                        pruned = true
                    }
                }

                if Self.pruneCatalogIfNeeded(conn) {
                    pruned = true
                }
                return true
            }
            if ok && pruned {
                db.incrementalVacuum(pages: 64)
            }
            return ok
        }

        if let db = activeConnection(verifyBackingFile: true), run(on: db) {
            return true
        }
        guard let recovered = recoverDatabase(force: true) else { return false }
        return run(on: recovered)
    }

    @discardableResult
    func reconcileGlobalCatalog(sourceID: String, rows: [SessionCatalogRow]) -> Bool {
        guard !sourceID.isEmpty else { return false }
        let now = Date().timeIntervalSince1970

        func run(on db: AdeckSQLiteDB) -> Bool {
            var pruned = false
            let ok = db.inTransaction { conn in
                guard Self.upsertCatalogRows(conn, rows: rows, now: now) else { return false }

                let incomingKeys = Set(rows.map { "\($0.sessionID)\n\($0.normalizedCwd)" })
                let existingSQL = """
                    SELECT session_id, normalized_cwd
                    FROM session_catalog
                    WHERE source_id = ?;
                    """
                var stalePairs: [(String, String)] = []
                if let existingStmt = AdeckSQLiteDB.prepare(conn, existingSQL) {
                    defer { sqlite3_finalize(existingStmt) }
                    AdeckSQLiteDB.bindText(existingStmt, 1, sourceID)
                    while sqlite3_step(existingStmt) == SQLITE_ROW {
                        guard let sid = AdeckSQLiteDB.columnText(existingStmt, 0),
                              let normCwd = AdeckSQLiteDB.columnText(existingStmt, 1) else {
                            continue
                        }
                        if !incomingKeys.contains("\(sid)\n\(normCwd)") {
                            stalePairs.append((sid, normCwd))
                        }
                    }
                }
                if !stalePairs.isEmpty {
                    let delSQL = """
                        DELETE FROM session_catalog
                        WHERE source_id = ? AND session_id = ? AND normalized_cwd = ?;
                        """
                    guard let delStmt = AdeckSQLiteDB.prepare(conn, delSQL) else { return false }
                    defer { sqlite3_finalize(delStmt) }
                    for (sid, normCwd) in stalePairs {
                        sqlite3_reset(delStmt)
                        sqlite3_clear_bindings(delStmt)
                        AdeckSQLiteDB.bindText(delStmt, 1, sourceID)
                        AdeckSQLiteDB.bindText(delStmt, 2, sid)
                        AdeckSQLiteDB.bindText(delStmt, 3, normCwd)
                        guard sqlite3_step(delStmt) == SQLITE_DONE else { return false }
                    }
                    pruned = true
                }

                if Self.pruneCatalogIfNeeded(conn) {
                    pruned = true
                }
                return true
            }
            if ok && pruned {
                db.incrementalVacuum(pages: 64)
            }
            return ok
        }

        if let db = activeConnection(verifyBackingFile: true), run(on: db) {
            return true
        }
        guard let recovered = recoverDatabase(force: true) else { return false }
        return run(on: recovered)
    }

    func updateCatalogMetadata(
        sourceID: String,
        sessionID: String,
        lastModified: TimeInterval,
        subagentCount: Int? = nil,
        turnCount: Int? = nil,
        hasConversation: Bool? = nil,
        previewUser: String? = nil,
        previewAssistant: String? = nil
    ) {
        guard let db, !sourceID.isEmpty, !sessionID.isEmpty else { return }
        guard subagentCount != nil
            || turnCount != nil
            || hasConversation != nil
            || previewUser != nil
            || previewAssistant != nil else { return }
        let now = Date().timeIntervalSince1970
        db.inTransaction { conn in
            let sql = """
                UPDATE session_catalog
                SET subagent_count = COALESCE(?, subagent_count),
                    turn_count = COALESCE(?, turn_count),
                    has_conversation = COALESCE(?, has_conversation),
                    preview_user = COALESCE(?, preview_user),
                    preview_assistant = COALESCE(?, preview_assistant),
                    updated_at = ?
                WHERE source_id = ?
                  AND session_id = ?
                  AND ABS(last_modified - ?) < 0.001;
                """
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
            defer { sqlite3_finalize(stmt) }
            AdeckSQLiteDB.bindOptionalInt64(stmt, 1, subagentCount.map { Int64($0) })
            AdeckSQLiteDB.bindOptionalInt64(stmt, 2, turnCount.map { Int64($0) })
            AdeckSQLiteDB.bindOptionalInt64(stmt, 3, hasConversation.map { $0 ? 1 : 0 })
            AdeckSQLiteDB.bindOptionalText(stmt, 4, previewUser)
            AdeckSQLiteDB.bindOptionalText(stmt, 5, previewAssistant)
            AdeckSQLiteDB.bindDouble(stmt, 6, now)
            AdeckSQLiteDB.bindText(stmt, 7, sourceID)
            AdeckSQLiteDB.bindText(stmt, 8, sessionID)
            AdeckSQLiteDB.bindDouble(stmt, 9, lastModified)
            return sqlite3_step(stmt) == SQLITE_DONE
        }
    }

    private static func deletedSessionKey(sourceID: String, sessionID: String) -> String {
        "\(sourceID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())\n\(sessionID.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    private func loadLegacyDeletedSessionsFromIndex() -> [(sourceID: String, sessionID: String, deletedAt: TimeInterval)] {
        guard let db else { return [] }
        return db.withConnection { conn in
            let sql = "SELECT source_id, session_id, deleted_at FROM deleted_sessions;"
            guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return [] }
            defer { sqlite3_finalize(stmt) }
            var entries: [(String, String, TimeInterval)] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let sourceID = AdeckSQLiteDB.columnText(stmt, 0),
                      let sessionID = AdeckSQLiteDB.columnText(stmt, 1) else { continue }
                entries.append((sourceID, sessionID, sqlite3_column_double(stmt, 2)))
            }
            return entries
        } ?? []
    }

    private func loadDeletedSessionsLockedIfNeeded() {
        guard !deletedSessionsLoaded else { return }
        deletedSessionsLoaded = true
        let legacyEntries = loadLegacyDeletedSessionsFromIndex()
        stateDatabase.importLegacyDeletedSessionsIfNeeded(from: legacyEntries)
        let rows = stateDatabase.loadDeletedSessions()
        var keys = Set<String>()
        keys.reserveCapacity(rows.count)
        for row in rows {
            keys.insert(Self.deletedSessionKey(sourceID: row.sourceID, sessionID: row.sessionID))
        }
        deletedSessionKeys = keys
    }

    /// Returns true when `(sourceID, sessionID)` was explicitly deleted in Adeck.
    func isSessionDeleted(sourceID: String, sessionID: String) -> Bool {
        let key = Self.deletedSessionKey(sourceID: sourceID, sessionID: sessionID)
        sessionIndexLock.lock()
        defer { sessionIndexLock.unlock() }
        loadDeletedSessionsLockedIfNeeded()
        return deletedSessionKeys.contains(key)
    }

    func deleteCatalogSessions(
        _ keys: [(sourceID: String, sessionID: String)],
        transcriptPaths: [String] = []
    ) {
        let now = Date().timeIntervalSince1970
        if !transcriptPaths.isEmpty || !keys.isEmpty {
            sessionIndexLock.lock()
            loadDeletedSessionsLockedIfNeeded()
            for item in keys {
                deletedSessionKeys.insert(
                    Self.deletedSessionKey(sourceID: item.sourceID, sessionID: item.sessionID)
                )
            }
            for path in transcriptPaths {
                sessionIndexCache.removeValue(forKey: path)
                dirtySessionPaths.remove(path)
            }
            sessionIndexLock.unlock()
        }
        if !keys.isEmpty {
            stateDatabase.recordDeletedSessions(keys, deletedAt: now)
        }
        guard let db, !keys.isEmpty || !transcriptPaths.isEmpty else { return }
        let ftsEnabled = hasFTS5
        db.inTransaction { conn in
            if !keys.isEmpty {
                let delCatalogSQL = "DELETE FROM session_catalog WHERE source_id = ? AND session_id = ?;"
                guard let delCatalogStmt = AdeckSQLiteDB.prepare(conn, delCatalogSQL) else { return false }
                defer { sqlite3_finalize(delCatalogStmt) }
                for item in keys {
                    sqlite3_reset(delCatalogStmt)
                    sqlite3_clear_bindings(delCatalogStmt)
                    AdeckSQLiteDB.bindText(delCatalogStmt, 1, item.sourceID)
                    AdeckSQLiteDB.bindText(delCatalogStmt, 2, item.sessionID)
                    guard sqlite3_step(delCatalogStmt) == SQLITE_DONE else { return false }
                }
            }
            if !transcriptPaths.isEmpty {
                let delIndexSQL = "DELETE FROM session_index WHERE path = ?;"
                let delSearchSQL = "DELETE FROM session_search_docs WHERE doc_key = ?;"
                let delFtsSQL = "DELETE FROM session_search_fts WHERE doc_key = ?;"
                let delIndexStmt = AdeckSQLiteDB.prepare(conn, delIndexSQL)
                defer { if let delIndexStmt { sqlite3_finalize(delIndexStmt) } }
                let delSearchStmt = AdeckSQLiteDB.prepare(conn, delSearchSQL)
                defer { if let delSearchStmt { sqlite3_finalize(delSearchStmt) } }
                let delFtsStmt = ftsEnabled ? AdeckSQLiteDB.prepare(conn, delFtsSQL) : nil
                defer { if let delFtsStmt { sqlite3_finalize(delFtsStmt) } }
                for path in transcriptPaths where !path.isEmpty {
                    if let delIndexStmt {
                        sqlite3_reset(delIndexStmt)
                        sqlite3_clear_bindings(delIndexStmt)
                        AdeckSQLiteDB.bindText(delIndexStmt, 1, path)
                        _ = sqlite3_step(delIndexStmt)
                    }
                    if let delSearchStmt {
                        sqlite3_reset(delSearchStmt)
                        sqlite3_clear_bindings(delSearchStmt)
                        AdeckSQLiteDB.bindText(delSearchStmt, 1, path)
                        _ = sqlite3_step(delSearchStmt)
                    }
                    if let delFtsStmt {
                        sqlite3_reset(delFtsStmt)
                        sqlite3_clear_bindings(delFtsStmt)
                        AdeckSQLiteDB.bindText(delFtsStmt, 1, path)
                        _ = sqlite3_step(delFtsStmt)
                    }
                }
            }
            return true
        }
    }

    private static func decodeCatalogRow(_ stmt: OpaquePointer) -> SessionCatalogRow? {
        guard let sourceID = AdeckSQLiteDB.columnText(stmt, 0),
              let sessionID = AdeckSQLiteDB.columnText(stmt, 1),
              let directoryPath = AdeckSQLiteDB.columnText(stmt, 2),
              let normalizedCwd = AdeckSQLiteDB.columnText(stmt, 3),
              let title = AdeckSQLiteDB.columnText(stmt, 4) else { return nil }
        let titleIsSummary = sqlite3_column_int64(stmt, 5) != 0
        let transcriptPath = AdeckSQLiteDB.columnText(stmt, 6) ?? ""
        let lastModified = sqlite3_column_double(stmt, 7)
        let subagentCount = AdeckSQLiteDB.columnOptionalInt64(stmt, 8).map { Int($0) }
        let turnCount = AdeckSQLiteDB.columnOptionalInt64(stmt, 9).map { Int($0) }
        let hasConversation = AdeckSQLiteDB.columnOptionalInt64(stmt, 10).map { $0 != 0 }
        let previewUser = AdeckSQLiteDB.columnText(stmt, 11)
        let previewAssistant = AdeckSQLiteDB.columnText(stmt, 12)
        return SessionCatalogRow(
            sourceID: sourceID,
            sessionID: sessionID,
            directoryPath: directoryPath,
            normalizedCwd: normalizedCwd,
            title: title,
            titleIsSummary: titleIsSummary,
            transcriptPath: transcriptPath,
            lastModified: lastModified,
            subagentCount: subagentCount,
            turnCount: turnCount,
            hasConversation: hasConversation,
            previewUser: previewUser,
            previewAssistant: previewAssistant
        )
    }

    private static func upsertCatalogRows(
        _ conn: OpaquePointer,
        rows: [SessionCatalogRow],
        now: TimeInterval
    ) -> Bool {
        guard !rows.isEmpty else { return true }
        let sql = """
            INSERT INTO session_catalog (
                source_id, session_id, directory_path, normalized_cwd,
                title, title_is_summary, transcript_path, last_modified,
                subagent_count, turn_count, has_conversation, preview_user, preview_assistant,
                updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(source_id, session_id, normalized_cwd) DO UPDATE SET
                directory_path = excluded.directory_path,
                title = excluded.title,
                title_is_summary = excluded.title_is_summary,
                transcript_path = CASE
                    WHEN excluded.transcript_path != '' THEN excluded.transcript_path
                    ELSE session_catalog.transcript_path
                END,
                last_modified = excluded.last_modified,
                subagent_count = CASE
                    WHEN excluded.subagent_count IS NOT NULL THEN excluded.subagent_count
                    WHEN ABS(session_catalog.last_modified - excluded.last_modified) < 0.001
                        THEN session_catalog.subagent_count
                    ELSE NULL
                END,
                turn_count = CASE
                    WHEN excluded.turn_count IS NOT NULL THEN excluded.turn_count
                    WHEN ABS(session_catalog.last_modified - excluded.last_modified) < 0.001
                        THEN session_catalog.turn_count
                    ELSE NULL
                END,
                has_conversation = CASE
                    WHEN excluded.has_conversation IS NOT NULL THEN excluded.has_conversation
                    WHEN ABS(session_catalog.last_modified - excluded.last_modified) < 0.001
                        THEN session_catalog.has_conversation
                    ELSE NULL
                END,
                preview_user = CASE
                    WHEN excluded.preview_user IS NOT NULL THEN excluded.preview_user
                    WHEN ABS(session_catalog.last_modified - excluded.last_modified) < 0.001
                        THEN session_catalog.preview_user
                    ELSE NULL
                END,
                preview_assistant = CASE
                    WHEN excluded.preview_assistant IS NOT NULL THEN excluded.preview_assistant
                    WHEN ABS(session_catalog.last_modified - excluded.last_modified) < 0.001
                        THEN session_catalog.preview_assistant
                    ELSE NULL
                END,
                updated_at = excluded.updated_at;
            """
        guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
        defer { sqlite3_finalize(stmt) }
        for row in rows {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            AdeckSQLiteDB.bindText(stmt, 1, row.sourceID)
            AdeckSQLiteDB.bindText(stmt, 2, row.sessionID)
            AdeckSQLiteDB.bindText(stmt, 3, row.directoryPath)
            AdeckSQLiteDB.bindText(stmt, 4, row.normalizedCwd)
            AdeckSQLiteDB.bindText(stmt, 5, row.title)
            AdeckSQLiteDB.bindInt64(stmt, 6, row.titleIsSummary ? 1 : 0)
            AdeckSQLiteDB.bindText(stmt, 7, row.transcriptPath)
            AdeckSQLiteDB.bindDouble(stmt, 8, row.lastModified)
            AdeckSQLiteDB.bindOptionalInt64(stmt, 9, row.subagentCount.map { Int64($0) })
            AdeckSQLiteDB.bindOptionalInt64(stmt, 10, row.turnCount.map { Int64($0) })
            AdeckSQLiteDB.bindOptionalInt64(stmt, 11, row.hasConversation.map { $0 ? 1 : 0 })
            AdeckSQLiteDB.bindOptionalText(stmt, 12, row.previewUser)
            AdeckSQLiteDB.bindOptionalText(stmt, 13, row.previewAssistant)
            AdeckSQLiteDB.bindDouble(stmt, 14, now)
            guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
        }
        return true
    }

    private static func pruneCatalogIfNeeded(_ conn: OpaquePointer) -> Bool {
        let count = AdeckSQLiteDB.queryInt64(conn, "SELECT COUNT(*) FROM session_catalog;")
        guard count > Self.maxSessionCatalogRows else { return false }
        let pruneSQL = """
            DELETE FROM session_catalog WHERE rowid NOT IN (
                SELECT rowid FROM session_catalog
                ORDER BY last_modified DESC
                LIMIT \(Self.maxSessionCatalogRows)
            );
            """
        return AdeckSQLiteDB.exec(conn, pruneSQL)
    }

    private static func tableHasColumn(_ conn: OpaquePointer, table: String, column: String) -> Bool {
        guard let stmt = AdeckSQLiteDB.prepare(conn, "PRAGMA table_info(\(table));") else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if AdeckSQLiteDB.columnText(stmt, 1) == column {
                return true
            }
        }
        return false
    }

    // MARK: - Cache metadata helpers

    func cacheMetaValue(forKey key: String) -> String? {
        guard let db else { return nil }
        return db.withConnection { conn in
            guard let stmt = AdeckSQLiteDB.prepare(
                conn,
                "SELECT value FROM cache_meta WHERE key = ? LIMIT 1;"
            ) else { return nil }
            defer { sqlite3_finalize(stmt) }
            AdeckSQLiteDB.bindText(stmt, 1, key)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return AdeckSQLiteDB.columnText(stmt, 0)
        } ?? nil
    }

    func setCacheMetaValue(_ value: String, forKey key: String) {
        guard let db else { return }
        db.inTransaction { conn in
            Self.setCacheMeta(conn, key: key, value: value)
        }
    }

    func queryInt64ForTesting(_ sql: String) -> Int64 {
        db?.withConnection { AdeckSQLiteDB.queryInt64($0, sql) } ?? 0
    }

    private static func setCacheMeta(_ conn: OpaquePointer, key: String, value: String) -> Bool {
        let sql = """
            INSERT INTO cache_meta (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value;
            """
        guard let stmt = AdeckSQLiteDB.prepare(conn, sql) else { return false }
        defer { sqlite3_finalize(stmt) }
        AdeckSQLiteDB.bindText(stmt, 1, key)
        AdeckSQLiteDB.bindText(stmt, 2, value)
        return sqlite3_step(stmt) == SQLITE_DONE
    }
}
