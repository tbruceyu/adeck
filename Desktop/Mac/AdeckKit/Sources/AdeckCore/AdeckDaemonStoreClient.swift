import Darwin
import Foundation

/// Loopback TCP/IP endpoint discovered from `<adeck-daemon-data-dir>/http.endpoint`.
public struct AdeckDaemonHTTPEndpoint: Codable, Equatable, Sendable {
    public let url: String
    public let host: String
    public let port: Int
    public let token: String
    public let pid: Int32
    public let dataDir: String

    enum CodingKeys: String, CodingKey {
        case url, host, port, token, pid
        case dataDir = "data_dir"
    }

    public init(
        url: String,
        host: String,
        port: Int,
        token: String,
        pid: Int32,
        dataDir: String
    ) {
        self.url = url
        self.host = host
        self.port = port
        self.token = token
        self.pid = pid
        self.dataDir = dataDir
    }

    public var isLoopback: Bool {
        host == "127.0.0.1" || host == "::1" || host.lowercased() == "localhost"
    }

    public var isProcessAlive: Bool {
        pid > 0 && Darwin.kill(pid, 0) == 0
    }

    public func endpointURL(for path: String) -> URL? {
        let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
        return URL(string: url + normalizedPath)
    }

    /// Reads and validates a live loopback TCP endpoint from disk.
    /// Rejects non-loopback hosts, stale PIDs, or mismatched data directories.
    public static func loadLive(
        fromFile path: String = SocketPath.adeckDaemonHTTPEndpointFilePath(),
        expectedDataDir: String? = SocketPath.adeckDaemonDataDirectoryPath()
    ) -> AdeckDaemonHTTPEndpoint? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let endpoint = try? JSONDecoder().decode(AdeckDaemonHTTPEndpoint.self, from: data),
              endpoint.isLoopback,
              endpoint.port > 0,
              !endpoint.token.isEmpty,
              endpoint.isProcessAlive else {
            return nil
        }
        if let expectedDataDir, !expectedDataDir.isEmpty {
            let normExpected = URL(fileURLWithPath: expectedDataDir).standardizedFileURL.path
            let normActual = URL(fileURLWithPath: endpoint.dataDir).standardizedFileURL.path
            guard normExpected == normActual else { return nil }
        }
        return endpoint
    }
}

/// Spawns a single isolated ephemeral `adeck-daemon serve` bound to `127.0.0.1:0`
/// with a private temporary `ADECK_DAEMON_DATA_DIR` when running under `XCTest`,
/// so every unit test in `AdeckKit` and the macOS app exercises the real Rust
/// AdeckDaemon TCP/IP server without ever touching Release or Debug daemon state.
public final class AdeckDaemonTestDaemonHost: @unchecked Sendable {
    public static let shared = AdeckDaemonTestDaemonHost()

    private let lock = NSLock()
    private var process: Process?
    private var tempDir: URL?
    private var endpoint: AdeckDaemonHTTPEndpoint?

    private init() {}

    public func ensureRunning(binaryPathOverride: String? = nil) -> AdeckDaemonHTTPEndpoint? {
        lock.lock()
        defer { lock.unlock() }

        if let existing = endpoint, existing.isProcessAlive {
            return existing
        }
        guard let binary = binaryPathOverride ?? Self.locateAdeckDaemonBinary() else {
            return nil
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-daemon-test-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let endpointPath = dir.appendingPathComponent("http.endpoint").path
        let controlSock = dir.appendingPathComponent("control.sock").path
        let hookSock = "/tmp/adeck-daemon-test-hook-\(ProcessInfo.processInfo.processIdentifier).sock"
        try? FileManager.default.removeItem(atPath: endpointPath)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = ["serve"]
        var env = ProcessInfo.processInfo.environment
        env["ADECK_DAEMON_DATA_DIR"] = dir.path
        env["ADECK_DAEMON_CONTROL_SOCKET"] = controlSock
        env["ADECK_DAEMON_HOOK_SOCKET_PATH"] = hookSock
        env["ADECK_DAEMON_HTTP_BIND"] = "127.0.0.1:0"
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        self.process = proc
        self.tempDir = dir
        atexit {
            AdeckDaemonTestDaemonHost.shared.shutdown()
        }

        let deadline = Date().addingTimeInterval(6.0)
        while Date() < deadline {
            if let live = AdeckDaemonHTTPEndpoint.loadLive(
                fromFile: endpointPath,
                expectedDataDir: dir.path
            ) {
                self.endpoint = live
                return live
            }
            if !proc.isRunning {
                break
            }
            Thread.sleep(forTimeInterval: 0.03)
        }
        return nil
    }

    public func shutdown() {
        lock.lock()
        let proc = process
        let dir = tempDir
        process = nil
        endpoint = nil
        tempDir = nil
        lock.unlock()

        if let proc, proc.isRunning {
            proc.terminate()
        }
        if let dir {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// Locate a runnable `adeck-daemon` binary for isolated test execution.
    public static func locateAdeckDaemonBinary(
        fileManager: FileManager = .default,
        bundle: Bundle = .main
    ) -> String? {
        var candidates: [String] = []
        if let envPath = ProcessInfo.processInfo.environment["ADECK_DAEMON_BIN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envPath.isEmpty {
            candidates.append(envPath)
        }

        #if DEBUG
        // Prefer freshly compiled local checkout binaries during debug/test runs
        // over potentially stale bundled copies inside an existing .app container.
        let sourceURL = URL(fileURLWithPath: #filePath)
        var ancestor = sourceURL.deletingLastPathComponent()
        for _ in 0..<10 {
            let releaseBin = ancestor.appendingPathComponent("AdeckDaemon/target/release/adeck-daemon").path
            let debugBin = ancestor.appendingPathComponent("AdeckDaemon/target/debug/adeck-daemon").path
            let releaseMtime = (try? fileManager.attributesOfItem(atPath: releaseBin))?[.modificationDate] as? Date
            let debugMtime = (try? fileManager.attributesOfItem(atPath: debugBin))?[.modificationDate] as? Date
            if let debugMtime, let releaseMtime, debugMtime > releaseMtime {
                candidates.append(debugBin)
                candidates.append(releaseBin)
            } else {
                candidates.append(releaseBin)
                candidates.append(debugBin)
            }
            let parent = ancestor.deletingLastPathComponent()
            if parent.path == ancestor.path { break }
            ancestor = parent
        }
        #endif

        if let macOSDir = bundle.executableURL?.deletingLastPathComponent() {
            candidates.append(macOSDir.appendingPathComponent("adeck-daemon").path)
        }
        if let resourceURL = bundle.resourceURL {
            candidates.append(resourceURL.appendingPathComponent("adeck-daemon").path)
            candidates.append(resourceURL.appendingPathComponent("bin/adeck-daemon").path)
        }

        let home = fileManager.homeDirectoryForCurrentUser.path
        candidates.append("\(home)/.adeck/bin/adeck-daemon")
        candidates.append("\(home)/.local/bin/adeck-daemon")
        candidates.append("/opt/homebrew/bin/adeck-daemon")
        candidates.append("/usr/local/bin/adeck-daemon")

        var seen = Set<String>()
        for rawPath in candidates {
            let expanded = (rawPath as NSString).expandingTildeInPath
            guard seen.insert(expanded).inserted else { continue }
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: expanded, isDirectory: &isDir),
               !isDir.boolValue,
               fileManager.isExecutableFile(atPath: expanded) {
                return expanded
            }
        }
        return nil
    }
}

// MARK: - Unified Agent Session Store Wire Models

public struct AdeckDaemonResolvedSessionTitle: Decodable, Equatable, Sendable {
    public let title: String
    public let source: String
    public let isSummary: Bool

    enum CodingKeys: String, CodingKey {
        case title
        case source
        case isSummary = "is_summary"
    }
}

public struct AdeckDaemonAntigravitySummaryRow: Decodable, Equatable, Sendable {
    public let conversationId: String
    public let title: String?
    public let preview: String?
    public let resolvedTitle: String?
    public let titleSource: String?
    public let titleIsSummary: Bool
    public let status: String?
    public let notFullyIdle: Bool?
    public let hasWaitingSteps: Bool
    public let killed: Bool
    public let isFullyIdle: Bool
    public let agentName: String
    public let parentConversationId: String
    public let nestingDepth: Int
    public let isSubagent: Bool
    public let directChildCount: Int
    public let workspacePaths: [String]
    public let lastModifiedSecs: Double?

    enum CodingKeys: String, CodingKey {
        case conversationId = "conversation_id"
        case title
        case preview
        case resolvedTitle = "resolved_title"
        case titleSource = "title_source"
        case titleIsSummary = "title_is_summary"
        case status
        case notFullyIdle = "not_fully_idle"
        case hasWaitingSteps = "has_waiting_steps"
        case killed
        case isFullyIdle = "is_fully_idle"
        case agentName = "agent_name"
        case parentConversationId = "parent_conversation_id"
        case nestingDepth = "nesting_depth"
        case isSubagent = "is_subagent"
        case directChildCount = "direct_child_count"
        case workspacePaths = "workspace_paths"
        case lastModifiedSecs = "last_modified_secs"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversationId = try c.decode(String.self, forKey: .conversationId)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        preview = try c.decodeIfPresent(String.self, forKey: .preview)
        resolvedTitle = try c.decodeIfPresent(String.self, forKey: .resolvedTitle)
        titleSource = try c.decodeIfPresent(String.self, forKey: .titleSource)
        titleIsSummary = try c.decodeIfPresent(Bool.self, forKey: .titleIsSummary) ?? false
        status = try c.decodeIfPresent(String.self, forKey: .status)
        notFullyIdle = try c.decodeIfPresent(Bool.self, forKey: .notFullyIdle)
        hasWaitingSteps = try c.decodeIfPresent(Bool.self, forKey: .hasWaitingSteps) ?? false
        killed = try c.decodeIfPresent(Bool.self, forKey: .killed) ?? false
        isFullyIdle = try c.decodeIfPresent(Bool.self, forKey: .isFullyIdle) ?? false
        agentName = try c.decodeIfPresent(String.self, forKey: .agentName) ?? ""
        parentConversationId = try c.decodeIfPresent(String.self, forKey: .parentConversationId) ?? ""
        nestingDepth = try c.decodeIfPresent(Int.self, forKey: .nestingDepth) ?? 0
        isSubagent = try c.decodeIfPresent(Bool.self, forKey: .isSubagent) ?? false
        directChildCount = try c.decodeIfPresent(Int.self, forKey: .directChildCount) ?? 0
        workspacePaths = try c.decodeIfPresent([String].self, forKey: .workspacePaths) ?? []
        lastModifiedSecs = try c.decodeIfPresent(Double.self, forKey: .lastModifiedSecs)
    }
}

public struct AdeckDaemonAntigravityStepsSnapshot: Decodable, Equatable, Sendable {
    public let statuses: [String: Int]
    public let lastStepIndex: Int?
    public let lastStepType: Int?
    public let lastStepStatus: Int?
    public let reconciledState: String?
    public let waitingStep: Int?

    enum CodingKeys: String, CodingKey {
        case statuses
        case lastStepIndex = "last_step_index"
        case lastStepType = "last_step_type"
        case lastStepStatus = "last_step_status"
        case reconciledState = "reconciled_state"
        case waitingStep = "waiting_step"
    }

    public var intStatuses: [Int: Int] {
        var out: [Int: Int] = [:]
        out.reserveCapacity(statuses.count)
        for (key, value) in statuses {
            if let idx = Int(key) {
                out[idx] = value
            }
        }
        return out
    }
}

public struct AdeckDaemonTurnEvent: Decodable, Equatable, Sendable {
    public let kind: String
    public let timestampSecs: Double
    public let interrupted: Bool

    enum CodingKeys: String, CodingKey {
        case kind
        case timestampSecs = "timestamp_secs"
        case interrupted
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.kind = try c.decode(String.self, forKey: .kind)
        self.timestampSecs = try c.decode(Double.self, forKey: .timestampSecs)
        self.interrupted = try c.decodeIfPresent(Bool.self, forKey: .interrupted) ?? false
    }

    public func asTranscriptTurnEvent() -> TranscriptTurnEvent? {
        let parsedKind: TranscriptTurnEvent.Kind
        switch kind {
        case "started": parsedKind = .started
        case "completed": parsedKind = .completed
        default: return nil
        }
        return TranscriptTurnEvent(
            kind: parsedKind,
            timestamp: Date(timeIntervalSince1970: timestampSecs),
            interrupted: interrupted
        )
    }
}

public struct AdeckDaemonTurnCompletionResult: Decodable, Equatable, Sendable {
    public let completion: AdeckDaemonTurnEvent?
    public let activitySecs: Double?

    enum CodingKeys: String, CodingKey {
        case completion
        case activitySecs = "activity_secs"
    }
}

public struct AdeckDaemonSubagentDiskState: Decodable, Equatable, Sendable {
    public let state: String
    public let lastModifiedSecs: Double?

    enum CodingKeys: String, CodingKey {
        case state
        case lastModifiedSecs = "last_modified_secs"
    }
}

public struct AdeckDaemonTailMessage: Decodable, Equatable, Sendable {
    public let isUser: Bool
    public let text: String
    public let timestampSecs: Double?

    enum CodingKeys: String, CodingKey {
        case isUser = "is_user"
        case text
        case timestampSecs = "timestamp_secs"
    }
}

public struct AdeckDaemonTranscriptTailDelta: Decodable, Equatable, Sendable {
    public let lastUserPrompt: String?
    public let lastAssistantMessage: String?
    public let messages: [AdeckDaemonTailMessage]
    public let latestTurnEvent: AdeckDaemonTurnEvent?
    public let sessionTitle: String?
    public let sessionTitleSource: String?
    public let titleUpdatedAfterLastPrompt: Bool

    enum CodingKeys: String, CodingKey {
        case lastUserPrompt = "last_user_prompt"
        case lastAssistantMessage = "last_assistant_message"
        case messages
        case latestTurnEvent = "latest_turn_event"
        case sessionTitle = "session_title"
        case sessionTitleSource = "session_title_source"
        case titleUpdatedAfterLastPrompt = "title_updated_after_last_prompt"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.lastUserPrompt = try c.decodeIfPresent(String.self, forKey: .lastUserPrompt)
        self.lastAssistantMessage = try c.decodeIfPresent(String.self, forKey: .lastAssistantMessage)
        self.messages = try c.decodeIfPresent([AdeckDaemonTailMessage].self, forKey: .messages) ?? []
        self.latestTurnEvent = try c.decodeIfPresent(AdeckDaemonTurnEvent.self, forKey: .latestTurnEvent)
        self.sessionTitle = try c.decodeIfPresent(String.self, forKey: .sessionTitle)
        self.sessionTitleSource = try c.decodeIfPresent(String.self, forKey: .sessionTitleSource)
        self.titleUpdatedAfterLastPrompt = try c.decodeIfPresent(Bool.self, forKey: .titleUpdatedAfterLastPrompt) ?? false
    }
}

public struct AdeckDaemonTailScanResult: Decodable, Equatable, Sendable {
    public let delta: AdeckDaemonTranscriptTailDelta
    public let trailingFragmentBase64: String

    enum CodingKeys: String, CodingKey {
        case delta
        case trailingFragmentBase64 = "trailing_fragment_base64"
    }
}

public struct AdeckDaemonCodexSubagentMeta: Decodable, Equatable, Sendable {
    public let parentThreadId: String
    public let agentRole: String?
    public let agentNickname: String?

    enum CodingKeys: String, CodingKey {
        case parentThreadId = "parent_thread_id"
        case agentRole = "agent_role"
        case agentNickname = "agent_nickname"
    }
}

public struct AdeckDaemonOpenCodeSessionRow: Decodable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let directory: String
    public let timeUpdatedMs: Int64
    public let transcriptPath: String

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case directory
        case timeUpdatedMs = "time_updated_ms"
        case transcriptPath = "transcript_path"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.directory = try c.decodeIfPresent(String.self, forKey: .directory) ?? ""
        self.timeUpdatedMs = try c.decodeIfPresent(Int64.self, forKey: .timeUpdatedMs) ?? 0
        self.transcriptPath = try c.decodeIfPresent(String.self, forKey: .transcriptPath) ?? ""
    }
}

public struct AdeckDaemonOpenCodeRecentMessage: Decodable, Equatable, Sendable {
    public let isUser: Bool
    public let text: String

    enum CodingKeys: String, CodingKey {
        case isUser = "is_user"
        case text
    }
}

public struct AdeckDaemonOpenCodeActiveSession: Decodable, Equatable, Sendable {
    public let sessionId: String
    public let transcriptPath: String
    public let modifiedAtSecs: Double
    public let model: String?
    public let recentMessages: [AdeckDaemonOpenCodeRecentMessage]

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case transcriptPath = "transcript_path"
        case modifiedAtSecs = "modified_at_secs"
        case model
        case recentMessages = "recent_messages"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.sessionId = try c.decode(String.self, forKey: .sessionId)
        self.transcriptPath = try c.decodeIfPresent(String.self, forKey: .transcriptPath) ?? ""
        self.modifiedAtSecs = try c.decodeIfPresent(Double.self, forKey: .modifiedAtSecs) ?? 0
        self.model = try c.decodeIfPresent(String.self, forKey: .model)
        self.recentMessages = try c.decodeIfPresent([AdeckDaemonOpenCodeRecentMessage].self, forKey: .recentMessages) ?? []
    }
}

public struct AdeckDaemonWatchRoot: Decodable, Equatable, Sendable {
    public let source: String
    public let path: String
}

public struct AdeckDaemonCanonicalStorePaths: Decodable, Equatable, Sendable {
    public let codexIndexPath: String
    public let codexStatePath: String
    public let traecliIndexPath: String
    public let traecliStatePath: String
    public let opencodeDbPath: String
    public let antigravityDbPath: String

    enum CodingKeys: String, CodingKey {
        case codexIndexPath = "codex_index_path"
        case codexStatePath = "codex_state_path"
        case traecliIndexPath = "traecli_index_path"
        case traecliStatePath = "traecli_state_path"
        case opencodeDbPath = "opencode_db_path"
        case antigravityDbPath = "antigravity_db_path"
    }
}

public struct AdeckDaemonCatalogSession: Decodable, Equatable, Sendable {
    public let provider: String
    public let sessionId: String
    public let title: String
    public let titleIsSummary: Bool
    public let transcriptPath: String
    public let workspacePath: String
    public let lastModifiedSecs: Double

    enum CodingKeys: String, CodingKey {
        case provider
        case sessionId = "session_id"
        case title
        case titleIsSummary = "title_is_summary"
        case transcriptPath = "transcript_path"
        case workspacePath = "workspace_path"
        case lastModifiedSecs = "last_modified_secs"
    }
}

// MARK: - Client-Side Hot Cache Primitives

/// Fast POSIX `stat()` fingerprint covering both a primary store file and its
/// optional SQLite `-wal` sidecar. Checking this costs ~1-2 microseconds with
/// zero file opens or IPC and invalidates immediately on any write.
private struct StoreFileStamp: Equatable, Hashable, Sendable {
    let inode: UInt64
    let size: Int64
    let mtimeNsec: Int64
    let walInode: UInt64
    let walSize: Int64
    let walMtimeNsec: Int64

    static func forPath(_ path: String, checkWal: Bool = true) -> StoreFileStamp? {
        var primary = stat()
        guard stat(path, &primary) == 0 else { return nil }
        let mtime = Int64(primary.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(primary.st_mtimespec.tv_nsec)

        var walInode: UInt64 = 0
        var walSize: Int64 = 0
        var walMtime: Int64 = 0
        if checkWal {
            var wal = stat()
            if stat(path + "-wal", &wal) == 0 {
                walInode = UInt64(wal.st_ino)
                walSize = Int64(wal.st_size)
                walMtime = Int64(wal.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(wal.st_mtimespec.tv_nsec)
            }
        }
        return StoreFileStamp(
            inode: UInt64(primary.st_ino),
            size: Int64(primary.st_size),
            mtimeNsec: mtime,
            walInode: walInode,
            walSize: walSize,
            walMtimeNsec: walMtime
        )
    }
}

/// Bounded FIFO/LRU cache keeping client-side memory usage strictly capped.
private struct BoundedHotCache<Key: Hashable, Value> {
    private let maxEntries: Int
    private var order: [Key] = []
    private var entries: [Key: Value] = [:]

    init(maxEntries: Int) {
        self.maxEntries = maxEntries
    }

    func get(_ key: Key) -> Value? {
        entries[key]
    }

    mutating func set(_ key: Key, value: Value) {
        if entries[key] != nil {
            entries[key] = value
            return
        }
        while entries.count >= maxEntries, !order.isEmpty {
            let evicted = order.removeFirst()
            entries.removeValue(forKey: evicted)
        }
        order.append(key)
        entries[key] = value
    }

    mutating func removeAll() {
        order.removeAll(keepingCapacity: false)
        entries.removeAll(keepingCapacity: false)
    }
}

private struct AntigravityHotSnapshot: Sendable {
    let stamp: StoreFileStamp
    let rows: [AdeckDaemonAntigravitySummaryRow]
    let byId: [String: AdeckDaemonAntigravitySummaryRow]
}

private struct CodexNamesHotSnapshot: Sendable {
    let stamp: StoreFileStamp
    let names: [String: String]
}

private struct ThreadTitlesStamp: Equatable, Sendable {
    let indexStamp: StoreFileStamp?
    let stateDBStamp: StoreFileStamp?
}

private struct ThreadTitlesHotSnapshot: Sendable {
    let stamp: ThreadTitlesStamp
    let titles: [String: AdeckDaemonResolvedSessionTitle]
}

private struct ResolvedTitleCacheKey: Hashable, Sendable {
    let provider: String
    let sessionId: String
    let backingPath: String
}

private struct ResolvedTitleHotEntry: Sendable {
    let stamp: StoreFileStamp
    let value: AdeckDaemonResolvedSessionTitle?
}

private struct OpenCodeSessionsCacheKey: Hashable, Sendable {
    let dbPath: String
    let cwdNormalized: String?
    let limit: Int?
}

private struct OpenCodeSessionsHotEntry: Sendable {
    let stamp: StoreFileStamp
    let rows: [AdeckDaemonOpenCodeSessionRow]
}

private struct OpenCodeHasPartCacheKey: Hashable, Sendable {
    let dbPath: String
    let sessionId: String
}

private struct OpenCodeHasPartHotEntry: Sendable {
    let stamp: StoreFileStamp
    let hasParts: Bool
}

private struct CodexStateCacheKey: Hashable, Sendable {
    let action: String
    let sessionId: String
    let statePath: String
}

private struct CodexStateHotEntry: Sendable {
    let stamp: StoreFileStamp
    let stringValue: String?
    let subagentMeta: AdeckDaemonCodexSubagentMeta?
}

private struct AntigravityStepsCacheKey: Hashable, Sendable {
    let dbPath: String
    let sortedSteps: [Int]
}

private struct AntigravityStepsHotEntry: Sendable {
    let stamp: StoreFileStamp
    let snapshot: AdeckDaemonAntigravityStepsSnapshot?
}

private struct TurnCompletionCacheKey: Hashable, Sendable {
    let normalizedSource: String
    let path: String
    let includeActivity: Bool
}

private struct TurnCompletionHotEntry: Sendable {
    let stamp: StoreFileStamp
    let result: AdeckDaemonTurnCompletionResult?
}

private struct CodexLatestTurnCacheKey: Hashable, Sendable {
    let path: String
    let maxLineBytes: Int
}

private struct CodexLatestTurnHotEntry: Sendable {
    let stamp: StoreFileStamp
    let event: AdeckDaemonTurnEvent?
}

/// Thread-safe client-side hot cache with in-flight coalescing for full
/// Antigravity DB snapshots so concurrent callers (left tab rail, right
/// session sidebar, subagents, lineage checks) share a single network fetch
/// and serve all subsequent unchanged reads in-memory with zero HTTP traffic.
private final class StoreHotCache: @unchecked Sendable {
    static let shared = StoreHotCache()

    private let condition = NSCondition()
    private var antigravitySnapshots = BoundedHotCache<String, AntigravityHotSnapshot>(maxEntries: 8)
    private var antigravityInFlight = Set<String>()
    private var codexNames = BoundedHotCache<String, CodexNamesHotSnapshot>(maxEntries: 4)
    private var codexNamesInFlight = Set<String>()
    private var threadTitles = BoundedHotCache<String, ThreadTitlesHotSnapshot>(maxEntries: 8)
    private var threadTitlesInFlight = Set<String>()
    private var resolvedTitles = BoundedHotCache<ResolvedTitleCacheKey, ResolvedTitleHotEntry>(maxEntries: 512)
    private var openCodeSessions = BoundedHotCache<OpenCodeSessionsCacheKey, OpenCodeSessionsHotEntry>(maxEntries: 32)
    private var openCodeHasParts = BoundedHotCache<OpenCodeHasPartCacheKey, OpenCodeHasPartHotEntry>(maxEntries: 512)
    private var codexStates = BoundedHotCache<CodexStateCacheKey, CodexStateHotEntry>(maxEntries: 256)
    private var antigravitySteps = BoundedHotCache<AntigravityStepsCacheKey, AntigravityStepsHotEntry>(maxEntries: 64)
    private var turnCompletions = BoundedHotCache<TurnCompletionCacheKey, TurnCompletionHotEntry>(maxEntries: 256)
    private var codexLatestTurnEvents = BoundedHotCache<CodexLatestTurnCacheKey, CodexLatestTurnHotEntry>(maxEntries: 128)
    private var networkRequestCounter: Int = 0

    func recordNetworkRequest() {
        condition.lock()
        networkRequestCounter += 1
        condition.unlock()
    }

    func networkRequestCount() -> Int {
        condition.lock()
        defer { condition.unlock() }
        return networkRequestCounter
    }

    func resetForTests() {
        condition.lock()
        antigravitySnapshots.removeAll()
        codexNames.removeAll()
        threadTitles.removeAll()
        resolvedTitles.removeAll()
        openCodeSessions.removeAll()
        openCodeHasParts.removeAll()
        codexStates.removeAll()
        antigravitySteps.removeAll()
        turnCompletions.removeAll()
        codexLatestTurnEvents.removeAll()
        networkRequestCounter = 0
        condition.unlock()
    }

    func clearAll() {
        condition.lock()
        antigravitySnapshots.removeAll()
        codexNames.removeAll()
        threadTitles.removeAll()
        resolvedTitles.removeAll()
        openCodeSessions.removeAll()
        openCodeHasParts.removeAll()
        codexStates.removeAll()
        antigravitySteps.removeAll()
        turnCompletions.removeAll()
        codexLatestTurnEvents.removeAll()
        condition.unlock()
    }

    func antigravitySnapshot(
        databasePath: String,
        stamp: StoreFileStamp,
        loader: () -> [AdeckDaemonAntigravitySummaryRow]?
    ) -> AntigravityHotSnapshot? {
        condition.lock()
        while true {
            if let cached = antigravitySnapshots.get(databasePath), cached.stamp == stamp {
                condition.unlock()
                return cached
            }
            if !antigravityInFlight.contains(databasePath) {
                antigravityInFlight.insert(databasePath)
                condition.unlock()
                break
            }
            condition.wait()
        }

        let loadedRows = loader()

        condition.lock()
        antigravityInFlight.remove(databasePath)
        let result: AntigravityHotSnapshot?
        if let loadedRows {
            var byId: [String: AdeckDaemonAntigravitySummaryRow] = [:]
            byId.reserveCapacity(loadedRows.count)
            for row in loadedRows {
                byId[row.conversationId] = row
            }
            let snapshot = AntigravityHotSnapshot(stamp: stamp, rows: loadedRows, byId: byId)
            antigravitySnapshots.set(databasePath, value: snapshot)
            result = snapshot
        } else {
            result = nil
        }
        condition.broadcast()
        condition.unlock()
        return result
    }

    func codexThreadNames(
        indexPath: String,
        stamp: StoreFileStamp,
        loader: () -> [String: String]?
    ) -> [String: String] {
        condition.lock()
        while true {
            if let cached = codexNames.get(indexPath), cached.stamp == stamp {
                condition.unlock()
                return cached.names
            }
            if !codexNamesInFlight.contains(indexPath) {
                codexNamesInFlight.insert(indexPath)
                condition.unlock()
                break
            }
            condition.wait()
        }

        let loaded = loader()

        condition.lock()
        codexNamesInFlight.remove(indexPath)
        let result: [String: String]
        if let loaded {
            codexNames.set(indexPath, value: CodexNamesHotSnapshot(stamp: stamp, names: loaded))
            result = loaded
        } else {
            result = [:]
        }
        condition.broadcast()
        condition.unlock()
        return result
    }

    func threadTitles(
        cacheKey: String,
        stamp: ThreadTitlesStamp,
        loader: () -> [String: AdeckDaemonResolvedSessionTitle]?
    ) -> (ok: Bool, titles: [String: AdeckDaemonResolvedSessionTitle]) {
        condition.lock()
        while true {
            if let cached = threadTitles.get(cacheKey), cached.stamp == stamp {
                condition.unlock()
                return (true, cached.titles)
            }
            if !threadTitlesInFlight.contains(cacheKey) {
                threadTitlesInFlight.insert(cacheKey)
                condition.unlock()
                break
            }
            condition.wait()
        }

        let loaded = loader()

        condition.lock()
        threadTitlesInFlight.remove(cacheKey)
        let result: (ok: Bool, titles: [String: AdeckDaemonResolvedSessionTitle])
        if let loaded {
            threadTitles.set(cacheKey, value: ThreadTitlesHotSnapshot(stamp: stamp, titles: loaded))
            result = (true, loaded)
        } else {
            // Never cache a transient transport failure as an empty title map.
            result = (false, [:])
        }
        condition.broadcast()
        condition.unlock()
        return result
    }

    func resolvedTitle(
        key: ResolvedTitleCacheKey,
        stamp: StoreFileStamp,
        loader: () -> (ok: Bool, value: AdeckDaemonResolvedSessionTitle?)
    ) -> AdeckDaemonResolvedSessionTitle? {
        condition.lock()
        if let cached = resolvedTitles.get(key), cached.stamp == stamp {
            condition.unlock()
            return cached.value
        }
        condition.unlock()

        let fetched = loader()
        if fetched.ok {
            condition.lock()
            resolvedTitles.set(key, value: ResolvedTitleHotEntry(stamp: stamp, value: fetched.value))
            condition.unlock()
        }
        return fetched.value
    }

    func openCodeSessions(
        key: OpenCodeSessionsCacheKey,
        stamp: StoreFileStamp,
        loader: () -> [AdeckDaemonOpenCodeSessionRow]?
    ) -> [AdeckDaemonOpenCodeSessionRow]? {
        condition.lock()
        if let cached = openCodeSessions.get(key), cached.stamp == stamp {
            condition.unlock()
            return cached.rows
        }
        condition.unlock()

        let loaded = loader()
        if let loaded {
            condition.lock()
            openCodeSessions.set(key, value: OpenCodeSessionsHotEntry(stamp: stamp, rows: loaded))
            condition.unlock()
        }
        return loaded
    }

    func openCodeHasAnyPart(
        key: OpenCodeHasPartCacheKey,
        stamp: StoreFileStamp,
        loader: () -> Bool?
    ) -> Bool? {
        condition.lock()
        if let cached = openCodeHasParts.get(key) {
            if cached.hasParts || cached.stamp == stamp {
                condition.unlock()
                return cached.hasParts
            }
        }
        condition.unlock()

        let loaded = loader()
        if let loaded {
            condition.lock()
            openCodeHasParts.set(key, value: OpenCodeHasPartHotEntry(stamp: stamp, hasParts: loaded))
            condition.unlock()
        }
        return loaded
    }

    func codexState(
        key: CodexStateCacheKey,
        stamp: StoreFileStamp,
        loader: () -> (ok: Bool, stringValue: String?, subagentMeta: AdeckDaemonCodexSubagentMeta?)
    ) -> (stringValue: String?, subagentMeta: AdeckDaemonCodexSubagentMeta?) {
        condition.lock()
        if let cached = codexStates.get(key), cached.stamp == stamp {
            condition.unlock()
            return (cached.stringValue, cached.subagentMeta)
        }
        condition.unlock()

        let loaded = loader()
        if loaded.ok {
            condition.lock()
            codexStates.set(
                key,
                value: CodexStateHotEntry(
                    stamp: stamp,
                    stringValue: loaded.stringValue,
                    subagentMeta: loaded.subagentMeta
                )
            )
            condition.unlock()
        }
        return (loaded.stringValue, loaded.subagentMeta)
    }

    func antigravitySteps(
        key: AntigravityStepsCacheKey,
        stamp: StoreFileStamp,
        loader: () -> (ok: Bool, snapshot: AdeckDaemonAntigravityStepsSnapshot?)
    ) -> AdeckDaemonAntigravityStepsSnapshot? {
        condition.lock()
        if let cached = antigravitySteps.get(key), cached.stamp == stamp {
            condition.unlock()
            return cached.snapshot
        }
        condition.unlock()

        let loaded = loader()
        if loaded.ok {
            condition.lock()
            antigravitySteps.set(
                key,
                value: AntigravityStepsHotEntry(stamp: stamp, snapshot: loaded.snapshot)
            )
            condition.unlock()
        }
        return loaded.snapshot
    }

    func turnCompletion(
        key: TurnCompletionCacheKey,
        stamp: StoreFileStamp,
        loader: () -> (ok: Bool, result: AdeckDaemonTurnCompletionResult?)
    ) -> AdeckDaemonTurnCompletionResult? {
        condition.lock()
        if let cached = turnCompletions.get(key), cached.stamp == stamp {
            condition.unlock()
            return cached.result
        }
        condition.unlock()

        let loaded = loader()
        if loaded.ok {
            condition.lock()
            turnCompletions.set(
                key,
                value: TurnCompletionHotEntry(stamp: stamp, result: loaded.result)
            )
            condition.unlock()
        }
        return loaded.result
    }

    func codexLatestTurnEvent(
        key: CodexLatestTurnCacheKey,
        stamp: StoreFileStamp,
        loader: () -> (ok: Bool, event: AdeckDaemonTurnEvent?)
    ) -> AdeckDaemonTurnEvent? {
        condition.lock()
        if let cached = codexLatestTurnEvents.get(key), cached.stamp == stamp {
            condition.unlock()
            return cached.event
        }
        condition.unlock()

        let loaded = loader()
        if loaded.ok {
            condition.lock()
            codexLatestTurnEvents.set(
                key,
                value: CodexLatestTurnHotEntry(stamp: stamp, event: loaded.event)
            )
            condition.unlock()
        }
        return loaded.event
    }
}

// MARK: - Unified AdeckDaemon Session Store Client

/// Shared loopback HTTP client + fingerprint-validated hot cache for
/// AdeckDaemon's `/v1/agent-core/store/*` endpoints.
///
/// Consumed by both `AdeckHUD` (left tab rail / HUD live state) and the macOS
/// app (right session sidebar / subagents) so all surfaces query one canonical
/// Rust store while serving repeated unchanged reads directly from a bounded
/// in-memory hot cache (~1-2µs `stat()` check, zero HTTP round-trips).
public enum AdeckDaemonStoreClient {
    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 8
        config.httpShouldUsePipelining = false
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config)
    }()

    private static let endpointCacheLock = NSLock()
    private static var cachedEndpoint: AdeckDaemonHTTPEndpoint?
    private static var cachedEndpointAt: Date = .distantPast
    private static let endpointCacheTTL: TimeInterval = 1.0

    public static var isRunningTests: Bool {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || (env["DYLD_INSERT_LIBRARIES"]?.contains("XCTest") == true) {
            return true
        }
        return NSClassFromString("XCTestCase") != nil
    }

    public static func invalidateEndpointCache() {
        endpointCacheLock.lock()
        cachedEndpoint = nil
        cachedEndpointAt = .distantPast
        endpointCacheLock.unlock()
    }

    /// Reclaims all client-side hot cache entries (e.g. under memory pressure).
    public static func clearHotCaches() {
        StoreHotCache.shared.clearAll()
    }

    /// Test-only helper exposing the count of AdeckDaemon HTTP requests issued
    /// since the last reset.
    public static func _testNetworkRequestCount() -> Int {
        StoreHotCache.shared.networkRequestCount()
    }

    /// Test-only helper resetting hot caches and request metrics.
    public static func _testResetHotCachesAndMetrics() {
        StoreHotCache.shared.resetForTests()
    }

    public static func resolveLiveEndpoint() -> AdeckDaemonHTTPEndpoint? {
        if isRunningTests {
            if let isolated = AdeckDaemonTestDaemonHost.shared.ensureRunning() {
                return isolated
            }
        }

        let now = Date()
        endpointCacheLock.lock()
        if let cached = cachedEndpoint,
           now.timeIntervalSince(cachedEndpointAt) < endpointCacheTTL,
           kill(pid_t(cached.pid), 0) == 0 {
            endpointCacheLock.unlock()
            return cached
        }
        endpointCacheLock.unlock()

        let resolved = AdeckDaemonHTTPEndpoint.loadLive()
        if let resolved {
            endpointCacheLock.lock()
            cachedEndpoint = resolved
            cachedEndpointAt = now
            endpointCacheLock.unlock()
        }
        return resolved
    }

    public static func resolveTitle(
        provider: String,
        sessionId: String,
        cwd: String? = nil,
        transcriptPath: String? = nil,
        databasePath: String? = nil
    ) -> AdeckDaemonResolvedSessionTitle? {
        let trimmedId = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedId.isEmpty else { return nil }
        let normalized = SessionSnapshot.normalizedSupportedSource(provider) ?? provider.lowercased()

        // Antigravity: serve directly out of the unified full-DB hot snapshot so
        // left rail, right sidebar, and lineage queries share a single fetch.
        if normalized == "google-antigravity" || normalized == "agy" || normalized == "antigravity-cli" {
            let dbPath = resolvedAntigravityDatabasePath(
                databasePath: databasePath,
                transcriptPath: transcriptPath
            )
            guard let row = antigravitySummaries(
                sessionIds: [trimmedId],
                databasePath: dbPath
            )[trimmedId],
                  let resolvedTitle = row.resolvedTitle else {
                return nil
            }
            return AdeckDaemonResolvedSessionTitle(
                title: resolvedTitle,
                source: row.titleSource ?? "antigravityTitle",
                isSummary: row.titleIsSummary
            )
        }

        // Codex: serve directly out of the unified thread-title hot cache when
        // using default paths, or the explicit override index when provided.
        if normalized == "codex" {
            if let databasePath, !databasePath.isEmpty {
                let names = codexThreadNames(indexPath: databasePath)
                guard let title = names[trimmedId] else { return nil }
                return AdeckDaemonResolvedSessionTitle(
                    title: title,
                    source: "codexThreadName",
                    isSummary: true
                )
            }
            let result = threadTitles(provider: "codex")
            return result.titles[trimmedId]
        }

        // TraeCLI: serve out of the unified thread-title hot cache (merging
        // session_index.jsonl and state_5.sqlite) when using default paths.
        if normalized == "traecli", databasePath == nil || databasePath?.isEmpty == true {
            let result = threadTitles(provider: "traecli")
            return result.titles[trimmedId]
        }

        // Claude & TraeCLI: serve from the file-stamp-validated title hot cache.
        let backingPath: String?
        let checkWal: Bool
        switch normalized {
        case "claude":
            if let transcriptPath, !transcriptPath.isEmpty {
                backingPath = transcriptPath
            } else {
                backingPath = nil
            }
            checkWal = false
        case "traecli":
            backingPath = resolvedTraeCliDatabasePath(databasePath: databasePath)
            checkWal = true
        default:
            backingPath = nil
            checkWal = false
        }

        if let backingPath {
            guard let stamp = StoreFileStamp.forPath(backingPath, checkWal: checkWal) else {
                return nil
            }
            let key = ResolvedTitleCacheKey(
                provider: normalized,
                sessionId: trimmedId,
                backingPath: backingPath
            )
            return StoreHotCache.shared.resolvedTitle(key: key, stamp: stamp) {
                fetchResolvedTitleFromDaemon(
                    provider: normalized,
                    sessionId: trimmedId,
                    cwd: cwd,
                    transcriptPath: transcriptPath,
                    databasePath: databasePath
                )
            }
        }

        return fetchResolvedTitleFromDaemon(
            provider: normalized,
            sessionId: trimmedId,
            cwd: cwd,
            transcriptPath: transcriptPath,
            databasePath: databasePath
        ).value
    }

    /// Reads canonical thread titles for Codex or TraeCli from AdeckDaemon's
    /// unified store (merging `session_index.jsonl` and `state_5.sqlite`).
    /// Returns `ok == false` when AdeckDaemon is transiently unreachable so
    /// callers never poison caches with fallback IDs.
    public static func threadTitles(
        provider: String,
        indexPath: String? = nil,
        stateDBPath: String? = nil
    ) -> (ok: Bool, titles: [String: AdeckDaemonResolvedSessionTitle]) {
        let normalized = SessionSnapshot.normalizedSupportedSource(provider) ?? provider.lowercased()
        let isTraeCli = normalized == "traecli"
        let canonical = canonicalStorePaths()
        let resolvedIndex: String?
        let resolvedDB: String?
        if isTraeCli {
            resolvedIndex = indexPath?.isEmpty == false ? indexPath : canonical?.traecliIndexPath
            resolvedDB = stateDBPath?.isEmpty == false ? stateDBPath : canonical?.traecliStatePath
        } else {
            resolvedIndex = indexPath?.isEmpty == false ? indexPath : canonical?.codexIndexPath
            resolvedDB = stateDBPath?.isEmpty == false ? stateDBPath : canonical?.codexStatePath
        }

        let loader: () -> [String: AdeckDaemonResolvedSessionTitle]? = {
            struct Envelope: Decodable {
                let titles: [String: AdeckDaemonResolvedSessionTitle]?
            }
            var body: [String: Any] = [
                "provider": isTraeCli ? "traecli" : "codex",
            ]
            if let indexPath, !indexPath.isEmpty {
                body["index_path"] = indexPath
            }
            if let stateDBPath, !stateDBPath.isEmpty {
                body["state_db_path"] = stateDBPath
            }
            return decodeSync(
                Envelope.self,
                path: "/v1/agent-core/store/thread-titles",
                bodyObject: body
            )?.titles
        }

        guard let resolvedIndex, let resolvedDB else {
            if let fetched = loader() {
                return (true, fetched)
            }
            return (false, [:])
        }

        let indexStamp = StoreFileStamp.forPath(resolvedIndex, checkWal: false)
        let dbStamp = StoreFileStamp.forPath(resolvedDB, checkWal: true)
        if indexStamp == nil && dbStamp == nil {
            return (true, [:])
        }

        let stamp = ThreadTitlesStamp(indexStamp: indexStamp, stateDBStamp: dbStamp)
        let cacheKey = "\(isTraeCli ? "traecli" : "codex")|\(resolvedIndex)|\(resolvedDB)"
        return StoreHotCache.shared.threadTitles(cacheKey: cacheKey, stamp: stamp, loader: loader)
    }

    public static func codexThreadNames(indexPath: String? = nil) -> [String: String] {
        let loader: () -> [String: String]? = {
            struct Envelope: Decodable {
                let names: [String: String]?
            }
            var body: [String: Any] = [:]
            if let indexPath, !indexPath.isEmpty {
                body["index_path"] = indexPath
            }
            return decodeSync(
                Envelope.self,
                path: "/v1/agent-core/store/codex/thread-names",
                bodyObject: body
            )?.names
        }
        let resolvedPath = indexPath?.isEmpty == false
            ? indexPath
            : canonicalStorePaths()?.codexIndexPath
        guard let resolvedPath else {
            return loader() ?? [:]
        }
        guard let stamp = StoreFileStamp.forPath(resolvedPath, checkWal: false) else {
            return [:]
        }
        return StoreHotCache.shared.codexThreadNames(indexPath: resolvedPath, stamp: stamp, loader: loader)
    }

    public static func antigravitySummaries(
        sessionIds: [String],
        databasePath: String? = nil,
        transcriptPath: String? = nil
    ) -> [String: AdeckDaemonAntigravitySummaryRow] {
        let uniqueIds = Array(Set(sessionIds.filter { !$0.isEmpty }))
        guard !uniqueIds.isEmpty else { return [:] }
        let dbPath = resolvedAntigravityDatabasePath(
            databasePath: databasePath,
            transcriptPath: transcriptPath
        )
        guard let stamp = StoreFileStamp.forPath(dbPath, checkWal: true) else {
            return [:]
        }
        guard let snapshot = StoreHotCache.shared.antigravitySnapshot(
            databasePath: dbPath,
            stamp: stamp,
            loader: { fetchAntigravityAllSummariesFromDaemon(databasePath: dbPath) }
        ) else {
            return [:]
        }
        var results: [String: AdeckDaemonAntigravitySummaryRow] = [:]
        results.reserveCapacity(uniqueIds.count)
        for id in uniqueIds {
            if let row = snapshot.byId[id] {
                results[id] = row
            }
        }
        return results
    }

    /// Reads all Antigravity summary rows from the unified AdeckDaemon store
    /// backed by the shared client-side hot snapshot.
    /// Returns `nil` when the AdeckDaemon endpoint is unreachable or the DB
    /// failed to open/query; returns `[]` when the DB does not exist or has no rows.
    public static func antigravityAllSummaries(
        databasePath: String
    ) -> [AdeckDaemonAntigravitySummaryRow]? {
        guard let stamp = StoreFileStamp.forPath(databasePath, checkWal: true) else {
            return []
        }
        return StoreHotCache.shared.antigravitySnapshot(
            databasePath: databasePath,
            stamp: stamp,
            loader: { fetchAntigravityAllSummariesFromDaemon(databasePath: databasePath) }
        )?.rows
    }

    public static func antigravitySteps(
        databasePath: String,
        steps: Set<Int>
    ) -> AdeckDaemonAntigravityStepsSnapshot? {
        guard let stamp = StoreFileStamp.forPath(databasePath, checkWal: true) else {
            return nil
        }
        let sortedSteps = steps.sorted()
        let key = AntigravityStepsCacheKey(dbPath: databasePath, sortedSteps: sortedSteps)
        return StoreHotCache.shared.antigravitySteps(key: key, stamp: stamp) {
            struct Envelope: Decodable {
                let snapshot: AdeckDaemonAntigravityStepsSnapshot?
            }
            guard let env = decodeSync(
                Envelope.self,
                path: "/v1/agent-core/store/antigravity/steps",
                bodyObject: [
                    "database_path": databasePath,
                    "steps": sortedSteps,
                ]
            ) else {
                return (false, nil)
            }
            return (true, env.snapshot)
        }
    }

    public static func turnCompletion(
        source: String,
        sessionId: String = "",
        transcriptPath: String? = nil,
        tail: String? = nil,
        includeActivity: Bool = false
    ) -> AdeckDaemonTurnCompletionResult? {
        let normalized = SessionSnapshot.normalizedSupportedSource(source)
            ?? source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if tail == nil, let path = transcriptPath, !path.isEmpty {
            guard let stamp = StoreFileStamp.forPath(path, checkWal: false) else {
                return nil
            }
            let key = TurnCompletionCacheKey(
                normalizedSource: normalized,
                path: path,
                includeActivity: includeActivity
            )
            return StoreHotCache.shared.turnCompletion(key: key, stamp: stamp) {
                var body: [String: Any] = [
                    "source": normalized,
                    "transcript_path": path,
                    "include_activity": includeActivity,
                ]
                if !sessionId.isEmpty { body["session_id"] = sessionId }
                guard let res = decodeSync(
                    AdeckDaemonTurnCompletionResult.self,
                    path: "/v1/agent-core/turn/completion",
                    bodyObject: body
                ) else {
                    return (false, nil)
                }
                return (true, res)
            }
        }

        var body: [String: Any] = [
            "source": normalized,
            "include_activity": includeActivity,
        ]
        if !sessionId.isEmpty { body["session_id"] = sessionId }
        if let transcriptPath, !transcriptPath.isEmpty { body["transcript_path"] = transcriptPath }
        if let tail { body["tail"] = tail }
        return decodeSync(
            AdeckDaemonTurnCompletionResult.self,
            path: "/v1/agent-core/turn/completion",
            bodyObject: body
        )
    }

    public static func codexLatestTurnEvent(
        path: String,
        maxLineBytes: Int = 1024 * 1024
    ) -> AdeckDaemonTurnEvent? {
        guard !path.isEmpty,
              let stamp = StoreFileStamp.forPath(path, checkWal: false) else {
            return nil
        }
        let key = CodexLatestTurnCacheKey(path: path, maxLineBytes: maxLineBytes)
        return StoreHotCache.shared.codexLatestTurnEvent(key: key, stamp: stamp) {
            struct Envelope: Decodable {
                let event: AdeckDaemonTurnEvent?
            }
            guard let env = decodeSync(
                Envelope.self,
                path: "/v1/agent-core/turn/codex-latest",
                bodyObject: [
                    "path": path,
                    "max_line_bytes": maxLineBytes,
                ]
            ) else {
                return (false, nil)
            }
            return (true, env.event)
        }
    }

    public static func claudeSubagentDiskState(
        transcriptPath: String,
        agentId: String
    ) -> AdeckDaemonSubagentDiskState? {
        guard !transcriptPath.isEmpty, !agentId.isEmpty else { return nil }
        return decodeSync(
            AdeckDaemonSubagentDiskState.self,
            path: "/v1/agent-core/turn/claude-subagent-state",
            bodyObject: [
                "transcript_path": transcriptPath,
                "agent_id": agentId,
            ]
        )
    }

    public static func scanTranscriptTail(
        data: Data,
        maxLineBytes: Int = JSONLTailer.defaultMaxLineBytes
    ) -> AdeckDaemonTailScanResult? {
        decodeSync(
            AdeckDaemonTailScanResult.self,
            path: "/v1/agent-core/transcript/tail-scan",
            bodyObject: [
                "content_base64": data.base64EncodedString(),
                "max_line_bytes": maxLineBytes,
            ]
        )
    }

    public static func scanTranscriptFileTail(
        path: String,
        tailBytes: Int = 65_536,
        maxLineBytes: Int = JSONLTailer.defaultMaxLineBytes
    ) -> AdeckDaemonTailScanResult? {
        guard !path.isEmpty else { return nil }
        return decodeSync(
            AdeckDaemonTailScanResult.self,
            path: "/v1/agent-core/transcript/tail-scan",
            bodyObject: [
                "path": path,
                "tail_bytes": tailBytes,
                "max_line_bytes": maxLineBytes,
            ]
        )
    }

    private struct LocateTranscriptEnvelope: Decodable {
        let ok: Bool
        let path: String?
    }

    /// Locates an underlying CLI Agent transcript path through `adeck-daemon`'s
    /// canonical `POST /v1/agent-core/transcript/locate` endpoint.
    public static func locateTranscript(
        executorID: String,
        sessionID: String,
        workspacePath: String? = nil
    ) -> String? {
        let trimmedExecutor = executorID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSession = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedExecutor.isEmpty,
              !trimmedSession.isEmpty,
              !trimmedSession.contains("/"),
              !trimmedSession.contains("\\"),
              !trimmedSession.contains("..") else {
            return nil
        }
        var body: [String: Any] = [
            "executor_id": trimmedExecutor,
            "cli_session_id": trimmedSession,
        ]
        if let workspacePath, !workspacePath.isEmpty {
            body["workspace_path"] = workspacePath
        }
        guard let envelope = decodeSync(
            LocateTranscriptEnvelope.self,
            path: "/v1/agent-core/transcript/locate",
            bodyObject: body
        ), envelope.ok,
              let path = envelope.path,
              !path.isEmpty else {
            return nil
        }
        return path
    }

    public static func transcriptTailStreamRequest(
        sessionId: String,
        path: String,
        source: String?,
        detectsExistingTurnEvent: Bool,
        maxLineBytes: Int
    ) -> URLRequest? {
        guard let endpoint = resolveLiveEndpoint(),
              var components = URLComponents(string: endpoint.url + "/v1/agent-core/transcript/tail-stream") else {
            return nil
        }
        var items: [URLQueryItem] = [
            URLQueryItem(name: "session_id", value: sessionId),
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "detects_existing_turn_event", value: detectsExistingTurnEvent ? "true" : "false"),
            URLQueryItem(name: "max_line_bytes", value: String(maxLineBytes)),
        ]
        if let source, !source.isEmpty {
            items.append(URLQueryItem(name: "source", value: source))
        }
        components.queryItems = items
        guard let url = components.url else { return nil }
        var req = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 86_400
        )
        req.httpMethod = "GET"
        req.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        return req
    }

    public static func codexRolloutPath(
        sessionId: String,
        statePath: String? = nil
    ) -> String? {
        let loader: () -> (ok: Bool, stringValue: String?, subagentMeta: AdeckDaemonCodexSubagentMeta?) = {
            struct Envelope: Decodable {
                let rolloutPath: String?
                enum CodingKeys: String, CodingKey { case rolloutPath = "rollout_path" }
            }
            var body: [String: Any] = [
                "action": "rollout_path",
                "session_id": sessionId,
            ]
            if let statePath, !statePath.isEmpty { body["state_path"] = statePath }
            guard let env = decodeSync(
                Envelope.self,
                path: "/v1/agent-core/store/codex/state",
                bodyObject: body
            ) else {
                return (false, nil, nil)
            }
            return (true, env.rolloutPath, nil)
        }
        let resolvedStatePath = statePath?.isEmpty == false
            ? statePath
            : canonicalStorePaths()?.codexStatePath
        guard let resolvedStatePath else { return loader().stringValue }
        guard let stamp = StoreFileStamp.forPath(resolvedStatePath, checkWal: true) else {
            return nil
        }
        let key = CodexStateCacheKey(
            action: "rollout_path",
            sessionId: sessionId,
            statePath: resolvedStatePath
        )
        return StoreHotCache.shared.codexState(key: key, stamp: stamp, loader: loader).stringValue
    }

    public static func codexSubagentMetadata(
        threadId: String,
        statePath: String? = nil
    ) -> AdeckDaemonCodexSubagentMeta? {
        let loader: () -> (ok: Bool, stringValue: String?, subagentMeta: AdeckDaemonCodexSubagentMeta?) = {
            struct Envelope: Decodable {
                let metadata: AdeckDaemonCodexSubagentMeta?
            }
            var body: [String: Any] = [
                "action": "subagent_metadata",
                "session_id": threadId,
            ]
            if let statePath, !statePath.isEmpty { body["state_path"] = statePath }
            guard let env = decodeSync(
                Envelope.self,
                path: "/v1/agent-core/store/codex/state",
                bodyObject: body
            ) else {
                return (false, nil, nil)
            }
            return (true, nil, env.metadata)
        }
        let resolvedStatePath = statePath?.isEmpty == false
            ? statePath
            : canonicalStorePaths()?.codexStatePath
        guard let resolvedStatePath else { return loader().subagentMeta }
        guard let stamp = StoreFileStamp.forPath(resolvedStatePath, checkWal: true) else {
            return nil
        }
        let key = CodexStateCacheKey(
            action: "subagent_metadata",
            sessionId: threadId,
            statePath: resolvedStatePath
        )
        return StoreHotCache.shared.codexState(key: key, stamp: stamp, loader: loader).subagentMeta
    }

    public static func codexThreadSpawnStatus(
        childThreadId: String,
        statePath: String? = nil
    ) -> String? {
        let loader: () -> (ok: Bool, stringValue: String?, subagentMeta: AdeckDaemonCodexSubagentMeta?) = {
            struct Envelope: Decodable {
                let status: String?
            }
            var body: [String: Any] = [
                "action": "spawn_status",
                "session_id": childThreadId,
            ]
            if let statePath, !statePath.isEmpty { body["state_path"] = statePath }
            guard let env = decodeSync(
                Envelope.self,
                path: "/v1/agent-core/store/codex/state",
                bodyObject: body
            ) else {
                return (false, nil, nil)
            }
            return (true, env.status, nil)
        }
        let resolvedStatePath = statePath?.isEmpty == false
            ? statePath
            : canonicalStorePaths()?.codexStatePath
        guard let resolvedStatePath else { return loader().stringValue }
        guard let stamp = StoreFileStamp.forPath(resolvedStatePath, checkWal: true) else {
            return nil
        }
        let key = CodexStateCacheKey(
            action: "spawn_status",
            sessionId: childThreadId,
            statePath: resolvedStatePath
        )
        return StoreHotCache.shared.codexState(key: key, stamp: stamp, loader: loader).stringValue
    }

    public static func openCodeSessions(
        databasePath: String? = nil,
        cwdNormalized: String? = nil,
        limit: Int? = nil
    ) -> [AdeckDaemonOpenCodeSessionRow]? {
        let loader: (String?) -> [AdeckDaemonOpenCodeSessionRow]? = { dbPath in
            struct Envelope: Decodable {
                let loaded: Bool
                let rows: [AdeckDaemonOpenCodeSessionRow]
            }
            var body: [String: Any] = [:]
            if let dbPath, !dbPath.isEmpty { body["database_path"] = dbPath }
            if let cwdNormalized { body["cwd_normalized"] = cwdNormalized }
            if let limit { body["limit"] = limit }
            guard let envelope = decodeSync(
                Envelope.self,
                path: "/v1/agent-core/store/opencode/sessions",
                bodyObject: body
            ) else {
                return nil
            }
            return envelope.loaded ? envelope.rows : nil
        }
        let resolvedPath = databasePath?.isEmpty == false
            ? databasePath
            : canonicalStorePaths()?.opencodeDbPath
        guard let resolvedPath else { return loader(databasePath) }
        guard let stamp = StoreFileStamp.forPath(resolvedPath, checkWal: true) else {
            return []
        }
        let key = OpenCodeSessionsCacheKey(
            dbPath: resolvedPath,
            cwdNormalized: cwdNormalized,
            limit: limit
        )
        return StoreHotCache.shared.openCodeSessions(key: key, stamp: stamp) {
            loader(resolvedPath)
        }
    }

    public static func openCodeHasAnyPart(
        databasePath: String? = nil,
        sessionId: String
    ) -> Bool? {
        if let databasePath, !databasePath.isEmpty {
            guard let stamp = StoreFileStamp.forPath(databasePath, checkWal: true) else {
                return false
            }
            let key = OpenCodeHasPartCacheKey(dbPath: databasePath, sessionId: sessionId)
            return StoreHotCache.shared.openCodeHasAnyPart(key: key, stamp: stamp) {
                struct Envelope: Decodable {
                    let hasParts: Bool?
                    enum CodingKeys: String, CodingKey { case hasParts = "has_parts" }
                }
                return decodeSync(
                    Envelope.self,
                    path: "/v1/agent-core/store/opencode/has-parts",
                    bodyObject: [
                        "database_path": databasePath,
                        "session_id": sessionId,
                    ]
                )?.hasParts
            }
        }
        struct Envelope: Decodable {
            let hasParts: Bool?
            enum CodingKeys: String, CodingKey { case hasParts = "has_parts" }
        }
        return decodeSync(
            Envelope.self,
            path: "/v1/agent-core/store/opencode/has-parts",
            bodyObject: ["session_id": sessionId]
        )?.hasParts
    }

    public static func openCodeActiveLookup(
        cwd: String,
        afterEpochMs: Int64? = nil,
        databasePath: String? = nil,
        messageLimit: Int = 200
    ) -> AdeckDaemonOpenCodeActiveSession? {
        struct Envelope: Decodable {
            let session: AdeckDaemonOpenCodeActiveSession?
        }
        var body: [String: Any] = [
            "cwd": cwd,
            "message_limit": messageLimit,
        ]
        if let afterEpochMs { body["after_epoch_ms"] = afterEpochMs }
        if let databasePath, !databasePath.isEmpty { body["database_path"] = databasePath }
        return decodeSync(
            Envelope.self,
            path: "/v1/agent-core/store/opencode/active-lookup",
            bodyObject: body
        )?.session
    }

    public static func watchRoots() -> [AdeckDaemonWatchRoot]? {
        struct Envelope: Decodable {
            let roots: [AdeckDaemonWatchRoot]
        }
        return decodeSync(
            Envelope.self,
            path: "/v1/agent-core/store/watch-roots",
            bodyObject: [String: Any]()
        )?.roots
    }

    public static func sessionsCatalog(
        provider: String? = nil,
        cwd: String? = nil,
        limit: Int? = nil,
        afterEpochSecs: Double? = nil
    ) -> [AdeckDaemonCatalogSession]? {
        struct Envelope: Decodable {
            let sessions: [AdeckDaemonCatalogSession]
        }
        var body: [String: Any] = [:]
        if let provider, !provider.isEmpty { body["provider"] = provider }
        if let cwd, !cwd.isEmpty { body["cwd"] = cwd }
        if let limit { body["limit"] = limit }
        if let afterEpochSecs { body["after_epoch_secs"] = afterEpochSecs }
        return decodeSync(
            Envelope.self,
            path: "/v1/agent-core/sessions/catalog",
            bodyObject: body
        )?.sessions
    }

    public static func locateTranscript(
        executorId: String,
        sessionId: String,
        workspacePath: String? = nil
    ) -> String? {
        struct Envelope: Decodable {
            let path: String?
        }
        var body: [String: Any] = [
            "executor_id": executorId,
            "cli_session_id": sessionId,
            "adeck_daemon_data_dir": SocketPath.adeckDaemonDataDirectoryPath(),
            "home_dir": NSHomeDirectory(),
        ]
        if let workspacePath, !workspacePath.isEmpty {
            body["workspace_path"] = workspacePath
        }
        return decodeSync(
            Envelope.self,
            path: "/v1/agent-core/transcript/locate",
            bodyObject: body
        )?.path
    }

    // MARK: - Private Transport & Path Helpers

    private static func fetchResolvedTitleFromDaemon(
        provider: String,
        sessionId: String,
        cwd: String?,
        transcriptPath: String?,
        databasePath: String?
    ) -> (ok: Bool, value: AdeckDaemonResolvedSessionTitle?) {
        struct Envelope: Decodable {
            let resolved: AdeckDaemonResolvedSessionTitle?
        }
        var body: [String: Any] = [
            "provider": provider,
            "session_id": sessionId,
        ]
        if let cwd { body["cwd"] = cwd }
        if let transcriptPath { body["transcript_path"] = transcriptPath }
        if let databasePath { body["database_path"] = databasePath }
        guard let envelope = decodeSync(
            Envelope.self,
            path: "/v1/agent-core/store/title",
            bodyObject: body
        ) else {
            return (false, nil)
        }
        return (true, envelope.resolved)
    }

    private static func fetchAntigravityAllSummariesFromDaemon(
        databasePath: String
    ) -> [AdeckDaemonAntigravitySummaryRow]? {
        struct Envelope: Decodable {
            let loaded: Bool
            let rows: [AdeckDaemonAntigravitySummaryRow]
        }
        guard let envelope = decodeSync(
            Envelope.self,
            path: "/v1/agent-core/store/antigravity/summaries",
            bodyObject: [
                "database_path": databasePath,
                "include_all": true,
            ]
        ) else {
            return nil
        }
        return envelope.loaded ? envelope.rows : nil
    }

    private static let canonicalPathsLock = NSLock()
    private static var cachedCanonicalPaths: AdeckDaemonCanonicalStorePaths?

    public static func canonicalStorePaths() -> AdeckDaemonCanonicalStorePaths? {
        canonicalPathsLock.lock()
        if let cached = cachedCanonicalPaths {
            canonicalPathsLock.unlock()
            return cached
        }
        canonicalPathsLock.unlock()

        struct Envelope: Decodable {
            let paths: AdeckDaemonCanonicalStorePaths
        }
        guard let env = decodeSync(
            Envelope.self,
            path: "/v1/agent-core/store/paths",
            bodyObject: [String: Any]()
        ) else {
            return nil
        }
        canonicalPathsLock.lock()
        cachedCanonicalPaths = env.paths
        canonicalPathsLock.unlock()
        return env.paths
    }

    public static func antigravityDatabasePath(
        transcriptPath: String? = nil,
        homeDirectory: String? = nil,
        dataDirectory: String? = nil
    ) -> String {
        if (transcriptPath == nil || transcriptPath?.isEmpty == true),
           (homeDirectory == nil || homeDirectory == NSHomeDirectory()),
           (dataDirectory == nil || dataDirectory?.isEmpty == true),
           let cached = canonicalStorePaths()?.antigravityDbPath,
           !cached.isEmpty {
            return cached
        }
        struct Envelope: Decodable {
            let path: String
        }
        var body: [String: Any] = [:]
        if let transcriptPath, !transcriptPath.isEmpty { body["transcript_path"] = transcriptPath }
        if let homeDirectory, !homeDirectory.isEmpty { body["home_directory"] = homeDirectory }
        if let dataDirectory, !dataDirectory.isEmpty { body["data_directory"] = dataDirectory }
        if let env = decodeSync(
            Envelope.self,
            path: "/v1/agent-core/store/antigravity/db-path",
            bodyObject: body
        ), !env.path.isEmpty {
            return env.path
        }
        return ""
    }

    private static func resolvedAntigravityDatabasePath(
        databasePath: String?,
        transcriptPath: String?
    ) -> String {
        if let databasePath, !databasePath.isEmpty {
            return databasePath
        }
        return antigravityDatabasePath(transcriptPath: transcriptPath)
    }

    private static func resolvedTraeCliDatabasePath(databasePath: String?) -> String? {
        if let databasePath, !databasePath.isEmpty {
            return databasePath
        }
        return canonicalStorePaths()?.traecliStatePath
    }

    private final class ResponseBox: @unchecked Sendable {
        var data: Data?
        var statusCode: Int?
        var error: Error?
    }

    /// Optional synchronous HTTP POST backend registered by the host desktop
    /// app so all store queries execute through the unified Rust
    /// `Desktop/AdeckDeskCore` client (zero `DispatchSemaphore` at runtime).
    public typealias SyncPostBackend = @Sendable (
        _ endpoint: AdeckDaemonHTTPEndpoint,
        _ path: String,
        _ bodyData: Data,
        _ timeout: TimeInterval
    ) -> (data: Data?, statusCode: Int?, transportFailed: Bool)

    private static let syncBackendLock = NSLock()
    private static var installedSyncPostBackend: SyncPostBackend?

    public static func registerSyncPostBackend(_ backend: SyncPostBackend?) {
        syncBackendLock.lock()
        installedSyncPostBackend = backend
        syncBackendLock.unlock()
    }

    private static func currentSyncPostBackend() -> SyncPostBackend? {
        syncBackendLock.lock()
        defer { syncBackendLock.unlock() }
        return installedSyncPostBackend
    }

    private static func decodeSync<T: Decodable>(
        _ type: T.Type,
        path: String,
        bodyObject: Any,
        timeout: TimeInterval = 8
    ) -> T? {
        guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyObject) else {
            return nil
        }
        let rustBackend = currentSyncPostBackend()
        for attempt in 0..<2 {
            guard let endpoint = resolveLiveEndpoint() else {
                return nil
            }
            StoreHotCache.shared.recordNetworkRequest()

            if let rustBackend {
                let res = rustBackend(endpoint, path, bodyData, timeout)
                if let data = res.data {
                    return try? JSONDecoder().decode(type, from: data)
                }
                if attempt == 0 && res.statusCode == nil && res.transportFailed {
                    invalidateEndpointCache()
                    continue
                }
                return nil
            }

            guard let url = endpoint.endpointURL(for: path) else {
                return nil
            }
            var req = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: timeout
            )
            req.httpMethod = "POST"
            req.httpBody = bodyData
            req.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let box = ResponseBox()
            let sem = DispatchSemaphore(value: 0)
            let task = sharedSession.dataTask(with: req) { data, response, error in
                box.error = error
                if let http = response as? HTTPURLResponse {
                    box.statusCode = http.statusCode
                    if (200..<300).contains(http.statusCode) {
                        box.data = data
                    }
                }
                sem.signal()
            }
            task.resume()
            _ = sem.wait(timeout: .now() + timeout + 1.0)
            if let data = box.data {
                return try? JSONDecoder().decode(type, from: data)
            }
            if attempt == 0 && box.statusCode == nil && box.error != nil {
                invalidateEndpointCache()
                continue
            }
            return nil
        }
        return nil
    }
}
