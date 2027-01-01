import AppKit
import CryptoKit
import SQLite3
import SwiftUI
import AdeckHUD
import AdeckCore

// MARK: - Model types

/// An AI-agent CLI we can surface session history for. This is now a value
/// type resolved from `AgentRegistry` (config-driven) rather than a hardcoded
/// enum, so new agents can be added by editing `AgentCapabilities.json` (for
/// identity + process-detection tokens) and, when their sessions live on disk,
/// registering a session provider in `AgentRegistry`.
struct AgentSource: Equatable, Identifiable, Sendable {
    /// Stable id matching the agent's `AgentCapabilities.json` id
    /// (e.g. "claude", "codex", "cursor", "gemini", "opencode", "traecli").
    let id: String
    let displayName: String
    /// Hex color (from the capability config) used for the agent's accent.
    let colorHex: String?

    var color: Color { AgentColor.parse(colorHex, fallbackID: id) }

    static func == (lhs: AgentSource, rhs: AgentSource) -> Bool { lhs.id == rhs.id }
}

/// Parses `#RRGGBB` colors from the capability config, with per-agent fallbacks
/// for the two agents that predate the config-driven colors.
enum AgentColor {
    static func parse(_ hex: String?, fallbackID: String) -> Color {
        if let hex, let color = fromHex(hex) { return color }
        switch fallbackID {
        case "claude": return Color(red: 0.85, green: 0.50, blue: 0.30)
        case "codex": return Color(red: 0.30, green: 0.80, blue: 0.60)
        default: return .secondary
        }
    }

    private static func fromHex(_ hex: String) -> Color? {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let value = UInt32(s, radix: 16) else { return nil }
        return Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}

/// One recorded session (a JSONL transcript) for the detected agent + directory.
struct AgentSessionRecord: Identifiable, Equatable, Sendable {
    let id: String
    let source: AgentSource
    let title: String
    let transcriptPath: String
    let lastModified: Date
    let isRunning: Bool
    /// True when `title` is the agent's own summary of the session (Claude's
    /// `ai-title`, Codex's thread name, OpenCode's stored title) rather than a
    /// stand-in derived from the first prompt. Summaries are authoritative, so
    /// a recorded terminal title must never replace one.
    let titleIsSummary: Bool
    /// True when the session lives on a remote SSH host; `transcriptPath` is a
    /// remote filesystem path and must never be accessed locally on macOS.
    let isRemote: Bool
    /// Active SSH workspace endpoint used to materialize remote transcripts and
    /// resume remote sessions over ControlMaster.
    let remoteEndpoint: RemoteWorkspaceEndpoint?
    /// Underlying title before an Adeck local custom rename was applied, so
    /// clearing the custom title can immediately restore the original label.
    let defaultTitle: String?
    /// Underlying `titleIsSummary` flag before a local custom rename was applied.
    let defaultTitleIsSummary: Bool?
    /// Terminal surface UUID currently hosting this live Agent process, enabling
    /// visual composer binding before the CLI emits its first hook or transcript.
    let liveSurfaceID: String?

    /// Synthetic ID prefix for a freshly launched, empty live Agent pane that
    /// does not have a provider session ID yet.
    static let livePendingIDPrefix = SessionSnapshot.syntheticLiveSurfacePrefix

    /// Synthetic ID prefix for an OSC 7501 Program Status live Agent pane that
    /// has not emitted a provider session ID yet.
    static let osc7501IDPrefix = SessionSnapshot.syntheticOSC7501Prefix

    /// True when this record represents a directly-launched live Agent pane that
    /// has not yet emitted a real provider session ID.
    var isPendingLiveSurface: Bool {
        id.hasPrefix(Self.livePendingIDPrefix)
    }

    /// True when this record represents a synthetic OSC 7501 Program Status
    /// live session without a real provider session ID yet.
    var isSyntheticOSC7501: Bool {
        id.hasPrefix(Self.osc7501IDPrefix)
    }

    /// True when this record carries an internal placeholder ID (`live-surface:`,
    /// `osc7501:`, `live:`, or `codexapp:`) rather than a real provider session ID.
    var isSyntheticSessionID: Bool {
        SessionSnapshot.isSyntheticSessionId(id)
    }

    /// Surface UUID associated with this live Agent, whether from `liveSurfaceID`
    /// or encoded in a synthetic live surface ID.
    var boundLiveSurfaceID: String? {
        if let liveSurfaceID, !liveSurfaceID.isEmpty {
            return liveSurfaceID
        }
        if isPendingLiveSurface {
            let suffix = String(id.dropFirst(Self.livePendingIDPrefix.count))
            return suffix.isEmpty ? nil : suffix
        }
        if isSyntheticOSC7501 {
            let suffix = String(id.dropFirst(Self.osc7501IDPrefix.count))
            return suffix.isEmpty ? nil : suffix
        }
        return nil
    }

    /// Short, stable id fragment for display (Claude/Codex ids are UUIDs).
    var shortID: String {
        isSyntheticSessionID ? "" : String(id.prefix(8))
    }

    static func == (lhs: AgentSessionRecord, rhs: AgentSessionRecord) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.titleIsSummary == rhs.titleIsSummary
            && lhs.transcriptPath == rhs.transcriptPath
            && lhs.isRunning == rhs.isRunning
            && lhs.lastModified == rhs.lastModified
            && lhs.isRemote == rhs.isRemote
            && lhs.remoteEndpoint == rhs.remoteEndpoint
            && lhs.liveSurfaceID == rhs.liveSurfaceID
    }

    /// Memberwise initializer — used by the on-disk session providers when
    /// listing history. Declared explicitly because the hook/probed
    /// convenience inits below would otherwise suppress the synthesized one.
    init(
        id: String,
        source: AgentSource,
        title: String,
        transcriptPath: String,
        lastModified: Date,
        isRunning: Bool,
        titleIsSummary: Bool = false,
        isRemote: Bool? = nil,
        remoteEndpoint: RemoteWorkspaceEndpoint? = nil,
        defaultTitle: String? = nil,
        defaultTitleIsSummary: Bool? = nil,
        liveSurfaceID: String? = nil
    ) {
        self.id = id
        self.source = source
        self.title = title
        self.transcriptPath = transcriptPath
        self.lastModified = lastModified
        self.isRunning = isRunning
        self.titleIsSummary = titleIsSummary
        self.remoteEndpoint = remoteEndpoint
        self.isRemote = isRemote ?? (remoteEndpoint != nil)
        self.defaultTitle = defaultTitle
        self.defaultTitleIsSummary = defaultTitleIsSummary
        self.liveSurfaceID = liveSurfaceID
    }

    /// Builds a clickable live record for a freshly launched Agent pane that has
    /// not produced a provider session ID or transcript yet.
    static func pendingLiveSurface(
        source: AgentSource,
        surfaceID: String,
        lastModified: Date = Date()
    ) -> AgentSessionRecord {
        AgentSessionRecord(
            id: "\(livePendingIDPrefix)\(surfaceID)",
            source: source,
            title: String(localized: "New Session"),
            transcriptPath: "",
            lastModified: lastModified,
            isRunning: false,
            titleIsSummary: false,
            liveSurfaceID: surfaceID
        )
    }

    func withLiveSurfaceID(_ surfaceID: String?, isRunning: Bool? = nil) -> AgentSessionRecord {
        AgentSessionRecord(
            id: id,
            source: source,
            title: title,
            transcriptPath: transcriptPath,
            lastModified: lastModified,
            isRunning: isRunning ?? self.isRunning,
            titleIsSummary: titleIsSummary,
            isRemote: isRemote,
            remoteEndpoint: remoteEndpoint,
            defaultTitle: defaultTitle,
            defaultTitleIsSummary: defaultTitleIsSummary,
            liveSurfaceID: surfaceID ?? liveSurfaceID
        )
    }

    /// Build a record from a hook-tracked `SessionSnapshot` — i.e. the session
    /// the agent in *this* terminal surface is currently producing. The id and
    /// transcript path come straight from hook events (exact, not a cwd guess);
    /// running state from the session's status, not a file mtime heuristic.
    init(
        hookSession session: SessionSnapshot,
        sessionId: String,
        remoteEndpoint: RemoteWorkspaceEndpoint? = nil,
        liveSurfaceID: String? = nil
    ) {
        // AppState may use an internal routing key while the transcript store uses
        // the provider's real session id. History and detail loading are keyed by
        // the latter, so keep the live record on that same identity.
        self.id = session.displaySessionId(sessionId: sessionId)
        self.source = AgentSessionRecord.source(forSessionSource: session.source)
        let title = session.sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasTitle = title?.isEmpty == false
        let hasSummary = hasTitle && (session.sessionTitleSource?.isSummaryTitle ?? true)
        let prompt = session.lastUserPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPrompt = prompt?.isEmpty == false
        let isSynthetic = SessionSnapshot.isSyntheticSessionId(self.id)
        let fallbackTitle = isSynthetic ? String(localized: "New Session") : String(self.id.prefix(8))
        self.title = hasTitle ? title! : (hasPrompt ? prompt! : fallbackTitle)
        self.transcriptPath = session.transcriptPath ?? ""
        self.lastModified = session.lastActivity
        self.isRunning = session.status != .idle
        self.titleIsSummary = hasSummary
        self.remoteEndpoint = session.isRemote ? remoteEndpoint : nil
        self.isRemote = session.isRemote || remoteEndpoint != nil
        self.defaultTitle = nil
        self.defaultTitleIsSummary = nil
        self.liveSurfaceID = liveSurfaceID
    }

    /// Build a record for a session discovered by probing a process's open
    /// files (launch-time fallback before any hook event has arrived).
    init(probedPath path: String, sessionId: String, source: AgentSource, modified: Date) {
        self.id = sessionId
        self.source = source
        self.title = String(sessionId.prefix(8))
        self.transcriptPath = path
        self.lastModified = modified
        self.isRunning = true
        self.titleIsSummary = false
        self.isRemote = false
        self.remoteEndpoint = nil
        self.defaultTitle = nil
        self.defaultTitleIsSummary = nil
        self.liveSurfaceID = nil
    }

    /// Map a `SessionSnapshot.source` value to the `AgentSource` registered in
    /// `AgentRegistry`. SessionSnapshot stores CLI-normalized ids (e.g.
    /// "cursor-cli" for cursor-agent), which don't always match a registry id
    /// ("cursor"); collapse the known aliases, then fall back to a generic
    /// `AgentSource` labeled with the session's own source label.
    static func source(forSessionSource raw: String) -> AgentSource {
        let aliasMap: [String: String] = [
            "cursor-cli": "cursor",
            "traecn": "traecli",
            "trae": "traecli",
            "qoder-cli": "qoder",
            "google-antigravity": "agy",
            "antigravity-cli": "agy",
        ]
        let registryId = aliasMap[raw] ?? raw
        if let registered = AgentRegistry.shared.source(id: registryId) {
            return registered
        }
        return AgentSource(
            id: raw,
            displayName: raw.capitalized,
            colorHex: nil
        )
    }
}

struct AgentSessionHistoryRecord: Identifiable, Equatable, Sendable {
    let record: AgentSessionRecord
    let directoryPath: String

    var id: String {
        "\(record.source.id):\(record.id):\(record.transcriptPath)"
    }

    var directoryURL: URL? {
        guard directoryPath.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: directoryPath, isDirectory: true)
    }

    var directoryExists: Bool {
        guard let directoryURL else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(
            atPath: directoryURL.path,
            isDirectory: &isDirectory
        ) && isDirectory.boolValue
    }
}

struct AgentCommonProjectDirectory: Equatable, Sendable {
    let path: String
    let runCount: Int
}

enum AgentCommonProjectDirectories {
    private struct Aggregate {
        let path: String
        var runCount: Int
        var lastModified: Date
    }

    static func ranked(
        from records: [AgentSessionHistoryRecord],
        limit: Int = 5
    ) -> [AgentCommonProjectDirectory] {
        guard limit > 0 else { return [] }
        let fileManager = FileManager.default
        var aggregates: [String: Aggregate] = [:]
        // Cache symlink resolution and directory existence per raw path so large
        // histories (thousands of sessions across dozens of workspaces) only stat
        // each unique raw path once.
        var resolvedCache: [String: (path: String, normalized: String)?] = [:]

        for item in records {
            guard !Task.isCancelled else { return [] }
            let rawPath = item.directoryPath
            let resolved: (path: String, normalized: String)?
            if let cached = resolvedCache[rawPath] {
                resolved = cached
            } else {
                guard rawPath.hasPrefix("/"),
                      !rawPath.contains("\0"),
                      rawPath.utf8.count <= 4_096 else {
                    resolvedCache[rawPath] = .some(nil)
                    continue
                }
                let url = URL(fileURLWithPath: rawPath, isDirectory: true)
                    .standardizedFileURL
                    .resolvingSymlinksInPath()
                var isDirectory: ObjCBool = false
                if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
                   isDirectory.boolValue {
                    let entry = (path: url.path, normalized: CwdMatch.normalize(url.path))
                    resolvedCache[rawPath] = entry
                    resolved = entry
                } else {
                    resolvedCache[rawPath] = .some(nil)
                    resolved = nil
                }
            }
            guard let resolved else { continue }

            if var aggregate = aggregates[resolved.normalized] {
                aggregate.runCount += 1
                aggregate.lastModified = max(aggregate.lastModified, item.record.lastModified)
                aggregates[resolved.normalized] = aggregate
            } else {
                aggregates[resolved.normalized] = Aggregate(
                    path: resolved.path,
                    runCount: 1,
                    lastModified: item.record.lastModified
                )
            }
        }

        return aggregates.values
            .map { aggregate in
                (directory: AgentCommonProjectDirectory(
                    path: aggregate.path,
                    runCount: aggregate.runCount
                ), lastModified: aggregate.lastModified)
            }
            .sorted { lhs, rhs in
                if lhs.directory.runCount != rhs.directory.runCount {
                    return lhs.directory.runCount > rhs.directory.runCount
                }
                if lhs.lastModified != rhs.lastModified {
                    return lhs.lastModified > rhs.lastModified
                }
                return lhs.directory.path < rhs.directory.path
            }
            .prefix(limit)
            .map(\.directory)
    }
}

/// One conversation turn parsed from a transcript.
struct AgentTurnTiming: Equatable, Hashable, Sendable {
    let turnID: String
    let startedAt: Date?
    let endedAt: Date?
    let duration: TimeInterval?
}

struct AgentConversationData: Sendable {
    let messages: [ConversationMessage]
    let turnTimings: [AgentTurnTiming]
}

enum ConversationImageAttachmentSource: Sendable {
    case file(URL)
    case embedded(data: Data, mediaType: String, digest: String)
}

extension ConversationImageAttachmentSource: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.file(let lhsURL), .file(let rhsURL)):
            return lhsURL.standardizedFileURL == rhsURL.standardizedFileURL
        case (.embedded(let lhsData, let lhsType, let lhsDigest),
              .embedded(let rhsData, let rhsType, let rhsDigest)):
            return lhsType == rhsType && lhsDigest == rhsDigest && lhsData.count == rhsData.count
        default:
            return false
        }
    }
}

extension ConversationImageAttachmentSource: Hashable {
    func hash(into hasher: inout Hasher) {
        switch self {
        case .file(let url):
            hasher.combine(0)
            hasher.combine(url.standardizedFileURL)
        case .embedded(let data, let mediaType, let digest):
            hasher.combine(1)
            hasher.combine(mediaType)
            hasher.combine(digest)
            hasher.combine(data.count)
        }
    }
}

enum ConversationAttachmentMediaKind: String, Equatable, Hashable, Sendable {
    case image
    case video

    static func infer(from source: ConversationImageAttachmentSource, mimeType: String? = nil) -> Self {
        if let mime = mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           mime.hasPrefix("video/") {
            return .video
        }
        if case .file(let url) = source, FilePreviewKind.isVideoURL(url) {
            return .video
        }
        return .image
    }
}

struct ConversationImageAttachment: Identifiable, Equatable, Hashable, Sendable {
    let ordinal: Int
    let source: ConversationImageAttachmentSource
    let mediaKind: ConversationAttachmentMediaKind

    init(
        ordinal: Int,
        source: ConversationImageAttachmentSource,
        mediaKind: ConversationAttachmentMediaKind? = nil
    ) {
        self.ordinal = ordinal
        self.source = source
        self.mediaKind = mediaKind ?? ConversationAttachmentMediaKind.infer(from: source)
    }

    var isVideo: Bool { mediaKind == .video }

    var id: String { "\(ordinal):\(stableIdentity)" }

    var stableIdentity: String {
        switch source {
        case .file(let url):
            return "file:\(url.standardizedFileURL.path(percentEncoded: false))"
        case .embedded(_, let mediaType, let digest):
            return "embedded:\(mediaType):\(digest)"
        }
    }

    var fileURL: URL? {
        guard case .file(let url) = source else { return nil }
        return url.standardizedFileURL
    }

    var embeddedFileExtension: String? {
        guard case .embedded(_, let mediaType, _) = source else { return nil }
        switch mediaType {
        case "image/png": return "png"
        case "image/jpeg": return "jpg"
        case "image/gif": return "gif"
        case "image/webp": return "webp"
        default: return nil
        }
    }
}

struct ConversationMessage: Identifiable, Equatable, Sendable {
    let id: UUID
    let isUser: Bool
    let text: String
    let turnID: String?
    let timestamp: Date?
    let imageAttachments: [ConversationImageAttachment]
    /// `text.count` walks every grapheme cluster, so it is resolved once here —
    /// transcripts are parsed off the main thread, while the SwiftUI bodies that
    /// need the length re-evaluate on every scroll frame.
    let characterCount: Int

    init(
        id: UUID = UUID(),
        isUser: Bool,
        text: String,
        turnID: String? = nil,
        timestamp: Date? = nil,
        imageAttachments: [ConversationImageAttachment] = []
    ) {
        var nativeText = text
        nativeText.makeContiguousUTF8()
        var nativeTurnID = turnID
        nativeTurnID?.makeContiguousUTF8()
        let resolvedAttachments = isUser
            ? AgentComposerPromptAttachmentExtractor.mergingAttachments(
                in: nativeText,
                existing: imageAttachments
            )
            : imageAttachments
        self.id = id
        self.isUser = isUser
        self.text = nativeText
        self.turnID = nativeTurnID
        self.timestamp = timestamp
        self.imageAttachments = resolvedAttachments
        self.characterCount = nativeText.count
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.id == rhs.id,
              lhs.isUser == rhs.isUser,
              lhs.characterCount == rhs.characterCount,
              lhs.timestamp == rhs.timestamp,
              lhs.turnID == rhs.turnID,
              lhs.imageAttachments == rhs.imageAttachments,
              lhs.text.utf8.count == rhs.text.utf8.count else {
            return false
        }
        return lhs.text == rhs.text
    }
}

extension ConversationMessage {
    /// Re-key `messages` so that parsing an unchanged transcript twice produces
    /// equal values.
    ///
    /// Parsers mint a fresh random `id` per message, which makes every reload
    /// compare unequal — that defeats the change check in the session detail
    /// view's poll and forces a full re-render of every realised card every
    /// 1.5s. Ids are derived from content instead, with an occurrence counter so
    /// genuinely repeated messages still get distinct identities for `ForEach`.
    static func withStableIDs(_ messages: [ConversationMessage]) -> [ConversationMessage] {
        var occurrences: [UUID: Int] = [:]
        return messages.map { message in
            let content = message.contentDigest
            let occurrence = occurrences[content, default: 0]
            occurrences[content] = occurrence + 1
            return ConversationMessage(
                id: occurrence == 0 ? content : derive(content, occurrence: occurrence),
                isUser: message.isUser,
                text: message.text,
                turnID: message.turnID,
                timestamp: message.timestamp,
                imageAttachments: message.imageAttachments
            )
        }
    }

    /// SHA-256 over the fields that define a message. Deliberately not `Hasher`,
    /// whose seed is randomised per process.
    private var contentDigest: UUID {
        var hasher = SHA256()
        // NUL separators so the text cannot forge a field boundary.
        hasher.update(data: Data(text.utf8))
        hasher.update(data: Data([0]))
        hasher.update(data: Data((turnID ?? "").utf8))
        hasher.update(data: Data([0, isUser ? 1 : 0]))
        for attachment in imageAttachments {
            hasher.update(data: Data([0]))
            var ordinal = Int64(attachment.ordinal).bigEndian
            withUnsafeBytes(of: &ordinal) { hasher.update(bufferPointer: $0) }
            hasher.update(data: Data(attachment.stableIdentity.utf8))
        }
        let stamp = (timestamp?.timeIntervalSince1970 ?? .nan).bitPattern
        withUnsafeBytes(of: stamp) { hasher.update(bufferPointer: $0) }
        return Self.uuid(from: hasher.finalize())
    }

    /// Identity for a message whose content already appeared earlier in the same
    /// transcript, keeping `ForEach` free of duplicate ids.
    private static func derive(_ content: UUID, occurrence: Int) -> UUID {
        var hasher = SHA256()
        withUnsafeBytes(of: content.uuid) { hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: occurrence)) { hasher.update(bufferPointer: $0) }
        return uuid(from: hasher.finalize())
    }

    private static func uuid(from digest: SHA256Digest) -> UUID {
        var bytes: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &bytes) { target in
            digest.withUnsafeBytes { source in
                target.copyMemory(from: UnsafeRawBufferPointer(rebasing: source.prefix(target.count)))
            }
        }
        return UUID(uuid: bytes)
    }
}

enum CursorChatStoreReader {
    struct Message {
        let role: String
        let id: String?
        let content: Any
    }

    struct ContextUsage: Equatable, Sendable {
        let usedTokens: UInt64
        let windowLimit: UInt64
        let lastUsedModel: String?
    }

    struct StoreFreshness: Equatable, Sendable {
        let latestModified: Date
        let totalBytes: UInt64
    }

    struct ExtractedUserPrompt {
        let cleaned: String
        let attachments: [ConversationImageAttachment]
    }

    /// Resolves Cursor CLI's canonical SQLite chat store via `adeck-daemon`'s
    /// `/v1/agent-core/cursor-store/query` endpoint (no `~/.cursor/chats` walk in Swift).
    static func storeDBPath(forTranscriptPath path: String, sessionID: String? = nil) -> String? {
        AdeckDaemonAgentClient.cursorStorePathSync(
            forTranscriptPath: path,
            sessionID: sessionID
        )
    }

    /// Returns a lightweight modification stamp across `store.db` and its active
    /// `-wal` journal via `adeck-daemon` so caches notice live mid-turn updates.
    static func storeFreshness(forTranscriptPath path: String, sessionID: String? = nil) -> StoreFreshness? {
        guard let raw = AdeckDaemonAgentClient.cursorStoreFreshnessSync(
            forTranscriptPath: path,
            sessionID: sessionID
        ) else {
            return nil
        }
        return StoreFreshness(
            latestModified: Date(timeIntervalSince1970: raw.latestModifiedSecs),
            totalBytes: raw.totalBytes
        )
    }

    /// Loads live single-step context occupancy and the active context window
    /// limit from Cursor's `store.db` root protobuf (field 5).
    static func loadContextUsage(
        forTranscriptPath path: String,
        sessionID: String? = nil
    ) -> ContextUsage? {
        guard let dbPath = storeDBPath(forTranscriptPath: path, sessionID: sessionID) else {
            return nil
        }
        return loadContextUsage(fromStoreDB: dbPath)
    }

    static func loadContextUsage(fromStoreDB dbPath: String) -> ContextUsage? {
        guard let raw = AdeckDaemonAgentClient.cursorStoreContextUsageSync(fromStoreDB: dbPath) else {
            return nil
        }
        return ContextUsage(
            usedTokens: raw.usedTokens,
            windowLimit: raw.windowLimit,
            lastUsedModel: raw.lastUsedModel
        )
    }

    /// Parses Cursor's root protobuf field 5 (context usage summary):
    /// - field 1 (varint): current context occupancy in tokens
    /// - field 2 (varint): active model context window limit in tokens
    static func parseRootBlobContextUsage(_ data: Data) -> (usedTokens: UInt64, windowLimit: UInt64)? {
        AdeckDaemonAgentClient.cursorRootBlobContextUsageSync(data)
    }

    /// Loads the ordered canonical messages referenced by `latestRootBlobId` in Cursor's `store.db`.
    static func loadMessages(forTranscriptPath path: String) -> [Message]? {
        guard let dbPath = storeDBPath(forTranscriptPath: path) else { return nil }
        return loadMessages(fromStoreDB: dbPath)
    }

    static func loadMessages(fromStoreDB dbPath: String) -> [Message]? {
        guard let rows = AdeckDaemonAgentClient.cursorStoreMessagesJSONSync(fromStoreDB: dbPath) else {
            return nil
        }
        let messages = rows.compactMap { row -> Message? in
            guard let role = row["role"] as? String,
                  let content = row["content"] else {
                return nil
            }
            return Message(role: role, id: row["id"] as? String, content: content)
        }
        return messages.isEmpty ? nil : messages
    }

    /// Extracts a real user turn prompt from a `store.db` `role == "user"` message,
    /// filtering out Cursor's synthetic `<user_info>` and `<system_reminder>` harness injections.
    static func extractUserPrompt(from content: Any) -> ExtractedUserPrompt? {
        let rawPrompt: String
        if let text = content as? String {
            rawPrompt = text
        } else if let blocks = content as? [[String: Any]] {
            let texts = blocks.compactMap { block -> String? in
                guard (block["type"] as? String) == "text",
                      let text = block["text"] as? String,
                      !text.isEmpty else { return nil }
                return text
            }
            guard !texts.isEmpty else { return nil }
            rawPrompt = texts.joined(separator: "\n")
        } else {
            return nil
        }

        if !rawPrompt.contains("<user_query>") {
            let trimmedLeading = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLeading.hasPrefix("<user_info>") || trimmedLeading.hasPrefix("<system_reminder>") {
                return nil
            }
        }

        let cleaned = JSONLTailer.stripPromptWrappers(rawPrompt)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = CursorPromptAttachmentParser.attachments(in: rawPrompt)
        guard !cleaned.isEmpty || !attachments.isEmpty else { return nil }
        return ExtractedUserPrompt(cleaned: cleaned, attachments: attachments)
    }

    /// Extracts only visible assistant reply text (`type == "text"`), excluding `type == "reasoning"`
    /// thinking blocks so thoughts render collapsed inside the work timeline.
    static func extractAssistantText(from content: Any) -> String? {
        if let text = content as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let blocks = content as? [[String: Any]] else { return nil }
        let parts = blocks.compactMap { block -> String? in
            guard (block["type"] as? String) == "text",
                  let text = block["text"] as? String else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "\n\n")
    }
}

enum CursorPromptAttachmentParser {
    static let maxAttachments = 32

    /// Extracts Cursor's numbered absolute media paths from complete
    /// `<image_files>`, `<video_files>`, or `<media_files>` envelopes without
    /// touching the filesystem.
    static func attachments(in rawPrompt: String) -> [ConversationImageAttachment] {
        var result: [ConversationImageAttachment] = []
        var seenPaths: Set<String> = []
        var seenOrdinals: Set<Int> = []

        for tag in ["image_files", "video_files", "media_files"] {
            let openTag = "<\(tag)>"
            let closeTag = "</\(tag)>"
            var searchStart = rawPrompt.startIndex

            while result.count < maxAttachments,
                  let opening = rawPrompt.range(
                      of: openTag,
                      range: searchStart..<rawPrompt.endIndex
                  ),
                  let closing = rawPrompt.range(
                      of: closeTag,
                      range: opening.upperBound..<rawPrompt.endIndex
                  ) {
                let body = rawPrompt[opening.upperBound..<closing.lowerBound]
                for rawLine in body.split(whereSeparator: \Character.isNewline) {
                    guard result.count < maxAttachments else { break }
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let period = line.firstIndex(of: "."), period > line.startIndex,
                          let ordinal = Int(line[..<period]), ordinal > 0,
                          seenOrdinals.insert(ordinal).inserted else { continue }

                    let afterPeriod = line.index(after: period)
                    guard afterPeriod < line.endIndex, line[afterPeriod].isWhitespace else {
                        seenOrdinals.remove(ordinal)
                        continue
                    }
                    let path = line[afterPeriod...]
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard path.hasPrefix("/") else {
                        seenOrdinals.remove(ordinal)
                        continue
                    }

                    let url = URL(fileURLWithPath: path).standardizedFileURL
                    let canonicalPath = url.path(percentEncoded: false)
                    guard seenPaths.insert(canonicalPath).inserted else {
                        seenOrdinals.remove(ordinal)
                        continue
                    }

                    let inferredKind: ConversationAttachmentMediaKind = tag == "video_files"
                        ? .video
                        : ConversationAttachmentMediaKind.infer(from: .file(url))
                    result.append(ConversationImageAttachment(
                        ordinal: ordinal,
                        source: .file(url),
                        mediaKind: inferredKind
                    ))
                }
                searchStart = closing.upperBound
            }
        }

        return result
    }
}

// MARK: - Agent registry

/// One registered agent: its identity/color/detection tokens (from
/// `AgentCapabilities.json`) plus an optional on-disk session provider. Agents
/// without a provider (e.g. ones that only stream via hooks) are still
/// detectable but contribute no session history.
struct AgentDescriptor {
    let source: AgentSource
    let detectionTokens: [String]
    let provider: SessionProvider?
}

/// Config-driven catalog of the agents the sidebar understands. Identity and
/// process-detection tokens come from `AgentCapabilities.json`; session
/// providers are wired here by id since parsing each agent's on-disk transcript
/// store is code, not data.
final class AgentRegistry: @unchecked Sendable {
    static let shared = AgentRegistry()

    let agents: [AgentDescriptor]

    private init() {
        // Providers keyed by capability id. traecli reads rollout transcripts
        // under `$TRAE_CLI_HOME/sessions` (default `~/.trae/cli/sessions`).
        let providerFactories: [String: (AgentSource) -> SessionProvider] = [
            "claude": { ClaudeSessionProvider(source: $0) },
            "codex": { CodexSessionProvider(source: $0) },
            "traecli": { TraeCliSessionProvider(source: $0) },
            "cursor": { CursorSessionProvider(source: $0) },
            "gemini": { GeminiSessionProvider(source: $0) },
            "agy": { AgySessionProvider(source: $0) },
            "opencode": { OpenCodeSessionProvider(source: $0) },
        ]

        var descriptors: [AgentDescriptor] = []
        var seen = Set<String>()
        for cap in AgentCapabilityStore.shared {
            guard !seen.contains(cap.id) else { continue }
            seen.insert(cap.id)
            let source = AgentSource(id: cap.id, displayName: cap.displayName, colorHex: cap.color)
            let tokens = cap.detection?.tokens ?? [cap.id]
            descriptors.append(AgentDescriptor(
                source: source,
                detectionTokens: tokens.isEmpty ? [cap.id] : tokens,
                provider: providerFactories[cap.id]?(source)
            ))
        }

        agents = descriptors
    }

    func agent(id: String) -> AgentDescriptor? { agents.first { $0.source.id == id } }
    func source(id: String) -> AgentSource? { agent(id: id)?.source }
}

// MARK: - Session providers

/// Reads an agent's recorded sessions off disk and, on demand, the full
/// conversation for one session. Each implementation knows one store layout
/// (Claude/Codex JSONL, Cursor JSONL, Gemini JSON, or a SQLite database).
protocol SessionProvider {
    var source: AgentSource { get }
    /// Recent sessions scoped to `cwd`, newest first.
    func sessions(cwd: String, limit: Int) -> [AgentSessionRecord]
    /// All sessions across every recorded working directory, newest first.
    func sessionHistory() -> [AgentSessionHistoryRecord]
    /// Full conversation for a previously-listed session.
    func conversation(path: String) -> [ConversationMessage]
    /// Failure-aware scan returning `nil` when an external backing store is
    /// transiently unreadable (e.g. SQLite lock/WAL contention) so catalog
    /// reconciliation preserves existing DB rows instead of dropping them.
    func scanSessions(cwd: String, limit: Int) -> [AgentSessionRecord]?
    /// Failure-aware global history scan returning `nil` on transient error.
    func scanSessionHistory() -> [AgentSessionHistoryRecord]?
}

extension SessionProvider {
    func scanSessions(cwd: String, limit: Int) -> [AgentSessionRecord]? {
        sessions(cwd: cwd, limit: limit)
    }

    func scanSessionHistory() -> [AgentSessionHistoryRecord]? {
        sessionHistory()
    }
}

/// Freshness window: a transcript modified this recently *may* be treated as
/// "running" — but only for hook-sparse agents (Traecli/Codex) when AdeckHUD
/// has no live status for the session. Claude post-turn system lines keep mtime
/// fresh after Stop; never treat that alone as running.
let agentRunningThreshold: TimeInterval = 8

/// Resolves history-row "执行中" from live AdeckHUD status, then
/// transcript turn-complete markers, then (for hook-sparse agents only) mtime.
/// Never treat "process still alive / file still open" as mid-turn by itself —
/// Codex keeps the rollout open between prompts.
enum AgentSessionRunning {
    @MainActor
    static func resolve(_ record: AgentSessionRecord) -> Bool {
        guard AgentHooksSettings.shared.isEnabled else { return false }
        let policy = AgentLifecyclePolicy.policy(for: record.source.id)

        if let status = AdeckHUDManager.shared.status(forSessionId: record.id) {
            guard status != .idle else { return false }
            // Transcript turn-complete wins over a stale .processing status only
            // when the transcript completion actually occurred during/after the
            // currently active turn (not from an earlier turn on disk).
            if let finishedAt = latestTurnFinishedAt(record, policy: policy) {
                let turnStartedAt = AdeckHUDManager.shared.turnStartedAt(forSessionId: record.id)
                if turnStartedAt.map({ finishedAt >= $0 }) ?? true {
                    return false
                }
            }
            return status != .idle
        }

        // No live session and transcript doesn't prove finished: mtime is only
        // a weak mid-turn signal for hook-sparse CLIs (Traecli/Codex).
        guard policy.allowDiskRevive,
              record.lastModified.timeIntervalSinceNow > -agentRunningThreshold else { return false }
        return latestTurnFinishedAt(record, policy: policy) == nil
    }

    private static func latestTurnFinishedAt(
        _ record: AgentSessionRecord,
        policy: AgentLifecyclePolicy
    ) -> Date? {
        guard policy.turnCompleteFromTranscript,
              !record.transcriptPath.isEmpty else {
            return nil
        }
        return TurnCompletion.finishedAt(
            source: record.source.id,
            sessionId: record.id,
            transcriptPath: record.transcriptPath
        )
    }

    @MainActor
    static func withResolvedRunning(
        _ record: AgentSessionRecord,
        customTitleStore: AgentSessionCustomTitleStore = .shared
    ) -> AgentSessionRecord {
        let baseRecord = AgentSessionRecord(
            id: record.id,
            source: record.source,
            title: resolvedTitle(record),
            transcriptPath: record.transcriptPath,
            lastModified: record.lastModified,
            isRunning: resolve(record),
            titleIsSummary: record.titleIsSummary,
            isRemote: record.isRemote,
            remoteEndpoint: record.remoteEndpoint,
            defaultTitle: record.defaultTitle,
            defaultTitleIsSummary: record.defaultTitleIsSummary
        )
        return customTitleStore.applyingCustomTitle(to: baseRecord)
    }

    /// The agent's own summary wins. Otherwise use whatever the terminal was
    /// titled while the session ran — agents that record no summary still set
    /// one there — and only fall back to the first prompt when neither exists.
    @MainActor
    private static func resolvedTitle(_ record: AgentSessionRecord) -> String {
        guard !record.titleIsSummary,
              let terminalTitle = AgentSessionTitleStore.shared.title(forSessionID: record.id)
        else { return record.title }
        return terminalTitle
    }

    @MainActor
    static func applyingLiveFlags(
        _ records: [AgentSessionRecord],
        customTitleStore: AgentSessionCustomTitleStore = .shared
    ) -> [AgentSessionRecord] {
        // Hooks often land after the agent set its title, so pick up any
        // surface whose session only became known since the last scan.
        AgentSessionTitleStore.shared.refreshBindings()
        return records.map { withResolvedRunning($0, customTitleStore: customTitleStore) }
    }

    /// Snapshots lightweight in-memory AdeckHUD and title metadata on the main
    /// actor, then evaluates transcript turn-completion markers off the main thread
    /// so scanning multi-megabyte JSONL logs never stalls UI scrolling.
    @MainActor
    static func applyingLiveFlagsAsync(
        _ records: [AgentSessionRecord],
        customTitleStore: AgentSessionCustomTitleStore = .shared
    ) async -> [AgentSessionRecord] {
        AgentSessionTitleStore.shared.refreshBindings()
        struct SnapshotInput: Sendable {
            let record: AgentSessionRecord
            let resolvedTitle: String
            let liveStatus: AgentStatus?
            let turnStartedAt: Date?
        }
        let hooksEnabled = AgentHooksSettings.shared.isEnabled
        let inputs: [SnapshotInput] = records.map { record in
            SnapshotInput(
                record: record,
                resolvedTitle: resolvedTitle(record),
                liveStatus: hooksEnabled ? AdeckHUDManager.shared.status(forSessionId: record.id) : nil,
                turnStartedAt: hooksEnabled ? AdeckHUDManager.shared.turnStartedAt(forSessionId: record.id) : nil
            )
        }
        let resolvedBase: [AgentSessionRecord] = await Task.detached(priority: .utility) {
            inputs.map { input -> AgentSessionRecord in
                let record = input.record
                let policy = AgentLifecyclePolicy.policy(for: record.source.id)
                let running: Bool
                if !hooksEnabled {
                    running = false
                } else if let status = input.liveStatus {
                    if status == .idle {
                        running = false
                    } else if let finishedAt = latestTurnFinishedAt(record, policy: policy),
                              input.turnStartedAt.map({ finishedAt >= $0 }) ?? true {
                        running = false
                    } else {
                        running = true
                    }
                } else if policy.allowDiskRevive,
                          record.lastModified.timeIntervalSinceNow > -agentRunningThreshold {
                    running = latestTurnFinishedAt(record, policy: policy) == nil
                } else {
                    running = false
                }
                return AgentSessionRecord(
                    id: record.id,
                    source: record.source,
                    title: input.resolvedTitle,
                    transcriptPath: record.transcriptPath,
                    lastModified: record.lastModified,
                    isRunning: running,
                    titleIsSummary: record.titleIsSummary,
                    isRemote: record.isRemote,
                    remoteEndpoint: record.remoteEndpoint,
                    defaultTitle: record.defaultTitle,
                    defaultTitleIsSummary: record.defaultTitleIsSummary
                )
            }
        }.value
        return resolvedBase.map { customTitleStore.applyingCustomTitle(to: $0) }
    }
}

// MARK: - Agent session discovery

enum AgentSessionScanner {
    /// Instant DB-first read of cached sessions for `cwd` from Adeck's own
    /// `index.sqlite` catalog. Performs zero external agent filesystem or DB I/O.
    static func cachedSessions(
        cwd: String,
        source: AgentSource? = nil,
        limit: Int = 100,
        filterEmptySessions: Bool = false,
        indexDatabase: AdeckIndexDatabase = .shared
    ) -> [AgentSessionRecord] {
        let keys = CwdMatch.equivalentNormalizedKeys(for: cwd)
        guard !keys.isEmpty else { return [] }
        if keys.count == 1, let only = keys.first {
            return indexDatabase.loadCatalogSessions(
                normalizedCwd: only,
                sourceID: source?.id,
                limit: limit,
                filterEmptySessions: filterEmptySessions
            ).map(record(from:))
        }
        var mergedByID: [String: AgentSessionRecord] = [:]
        for key in keys {
            let rows = indexDatabase.loadCatalogSessions(
                normalizedCwd: key,
                sourceID: source?.id,
                limit: limit,
                filterEmptySessions: filterEmptySessions
            ).map(record(from:))
            for item in rows {
                let dedupKey = "\(item.source.id):\(item.id)"
                if let existing = mergedByID[dedupKey] {
                    if item.lastModified > existing.lastModified {
                        mergedByID[dedupKey] = item
                    }
                } else {
                    mergedByID[dedupKey] = item
                }
            }
        }
        return Array(mergedByID.values.sorted { $0.lastModified > $1.lastModified }.prefix(limit))
    }

    /// Instant DB-first lookup of one cached session by `(source, sessionID)`.
    static func cachedSession(
        source: AgentSource,
        sessionID: String,
        indexDatabase: AdeckIndexDatabase = .shared
    ) -> AgentSessionRecord? {
        guard let row = indexDatabase.loadCatalogSession(
            sourceID: source.id,
            sessionID: sessionID
        ) else { return nil }
        return record(from: row)
    }

    /// Instant DB-first read of all cached session history across directories.
    static func cachedSessionHistory(
        limit: Int = 5000,
        indexDatabase: AdeckIndexDatabase = .shared
    ) -> [AgentSessionHistoryRecord] {
        indexDatabase.loadAllCatalogHistory(limit: limit).map { row in
            AgentSessionHistoryRecord(
                record: record(from: row),
                directoryPath: row.directoryPath
            )
        }
    }

    /// Recent sessions for `source` scoped to `cwd`, newest first.
    /// Syncs from the provider into Adeck's `index.sqlite` catalog when the
    /// external store is readable, and falls back to Adeck's catalog on
    /// transient external read failures.
    static func sessions(
        source: AgentSource,
        cwd: String,
        limit: Int = 40,
        indexDatabase: AdeckIndexDatabase = .shared
    ) -> [AgentSessionRecord] {
        let normalized = CwdMatch.normalize(cwd)
        if let provider = AgentRegistry.shared.agent(id: source.id)?.provider {
            if let rawScanned = provider.scanSessions(cwd: cwd, limit: limit) {
                guard !Task.isCancelled else { return [] }
                let scanned = rawScanned.filter {
                    !indexDatabase.isSessionDeleted(sourceID: $0.source.id, sessionID: $0.id)
                }
                if !normalized.isEmpty {
                    let catalogRows = scanned.map {
                        catalogRow(
                            from: $0,
                            directoryPath: cwd,
                            normalizedCwd: normalized,
                            indexDatabase: indexDatabase
                        )
                    }
                    indexDatabase.reconcileCatalogSessions(
                        normalizedCwd: normalized,
                        sourceID: source.id,
                        rows: catalogRows,
                        pruneMissing: scanned.count < limit
                    )
                }
                return scanned
            }
        }
        guard !Task.isCancelled else { return [] }
        return cachedSessions(
            cwd: cwd,
            source: source,
            limit: limit,
            indexDatabase: indexDatabase
        )
    }

    /// Invalidates the short-lived cross-tab scan cache so subsequent scans
    /// immediately observe external transcript mutations (e.g. deletions).
    static func invalidateScanCache(cwd: String? = nil) {
        let normalized = cwd.map(CwdMatch.normalize)
        AgentSessionScanCoordinator.shared.invalidate(normalizedCwd: normalized)
    }

    /// Reconciles every known agent's lightweight session list for `cwd` into
    /// Adeck's own `index.sqlite` catalog, preserving previously indexed rows
    /// for any provider whose external store transiently fails to read, and
    /// returns the merged newest-first slice from Adeck's DB.
    static func allSessions(
        cwd: String,
        limit: Int = 100,
        filterEmptySessions: Bool = false,
        providers: [SessionProvider]? = nil,
        indexDatabase: AdeckIndexDatabase = .shared,
        bypassCache: Bool = false
    ) -> [AgentSessionRecord] {
        let normalized = CwdMatch.normalize(cwd)
        let usesSharedPipeline = providers == nil
            && indexDatabase === AdeckIndexDatabase.shared
            && !normalized.isEmpty

        let performFullScan = { () -> [AgentSessionRecord] in
            let activeProviders = providers ?? AgentRegistry.shared.agents.compactMap(\.provider)
            var liveScannedBySource: [String: [AgentSessionRecord]] = [:]
            var anyReconcileFailed = false

            for provider in activeProviders {
                guard !Task.isCancelled else { return [] }
                guard let rawScanned = provider.scanSessions(cwd: cwd, limit: limit) else {
                    // Provider transiently unreadable (e.g. SQLite lock/WAL contention):
                    // preserve its previously synced rows in Adeck's DB.
                    continue
                }
                guard !Task.isCancelled else { return [] }
                let scanned = rawScanned.filter {
                    !indexDatabase.isSessionDeleted(sourceID: $0.source.id, sessionID: $0.id)
                }

                var liveEligible: [AgentSessionRecord] = []
                liveEligible.reserveCapacity(scanned.count)
                let catalogRows: [AdeckIndexDatabase.SessionCatalogRow] = scanned.compactMap { record in
                    let hasConversation: Bool?
                    if filterEmptySessions {
                        hasConversation = AgentSessionContentCache.shared.hasConversation(
                            for: record,
                            indexDatabase: indexDatabase
                        )
                    } else {
                        hasConversation = record.transcriptPath.isEmpty
                            ? nil
                            : indexDatabase.sessionHasConversation(
                                forPath: record.transcriptPath,
                                modified: record.lastModified
                            )
                    }
                    if !filterEmptySessions || hasConversation != false {
                        liveEligible.append(record)
                    }
                    guard !normalized.isEmpty else { return nil }
                    return catalogRow(
                        from: record,
                        directoryPath: cwd,
                        normalizedCwd: normalized,
                        hasConversationOverride: hasConversation,
                        indexDatabase: indexDatabase
                    )
                }
                liveScannedBySource[provider.source.id] = liveEligible
                guard !Task.isCancelled else { return [] }
                if !normalized.isEmpty {
                    let ok = indexDatabase.reconcileCatalogSessions(
                        normalizedCwd: normalized,
                        sourceID: provider.source.id,
                        rows: catalogRows,
                        pruneMissing: scanned.count < limit
                    )
                    if !ok {
                        anyReconcileFailed = true
                    }
                }
            }

            guard !Task.isCancelled else { return [] }
            let cached = cachedSessions(
                cwd: cwd,
                limit: limit,
                filterEmptySessions: filterEmptySessions,
                indexDatabase: indexDatabase
            )
            let hasLiveRecords = liveScannedBySource.values.contains { !$0.isEmpty }
            if !anyReconcileFailed && (!cached.isEmpty || !hasLiveRecords) {
                return cached
            }

            // Fallback to the freshly scanned in-memory sessions whenever the
            // cache database could not persist or unexpectedly returned empty,
            // merging any cached rows for providers that transiently returned nil.
            var mergedByKey: [String: AgentSessionRecord] = [:]
            for record in cached where liveScannedBySource[record.source.id] == nil {
                mergedByKey["\(record.source.id)\n\(record.id)"] = record
            }
            for records in liveScannedBySource.values {
                for record in records {
                    mergedByKey["\(record.source.id)\n\(record.id)"] = record
                }
            }
            return Array(
                mergedByKey.values
                    .sorted { $0.lastModified > $1.lastModified }
                    .prefix(limit)
            )
        }

        guard usesSharedPipeline else {
            return performFullScan()
        }

        let key = AgentSessionScanCoordinator.Key(
            normalizedCwd: normalized,
            limit: limit,
            filterEmptySessions: filterEmptySessions
        )
        return AgentSessionScanCoordinator.shared.run(
            key: key,
            bypassCache: bypassCache,
            work: performFullScan
        )
    }

    static func sessionHistory(
        providers: [SessionProvider]? = nil,
        indexDatabase: AdeckIndexDatabase = .shared
    ) -> [AgentSessionHistoryRecord] {
        let activeProviders = providers ?? AgentRegistry.shared.agents.compactMap(\.provider)
        var liveScannedBySource: [String: [AgentSessionHistoryRecord]] = [:]
        var anyReconcileFailed = false

        for provider in activeProviders {
            guard !Task.isCancelled else { return [] }
            guard let rawScanned = provider.scanSessionHistory() else {
                // Preserve cached history for this provider on transient read failure.
                continue
            }
            guard !Task.isCancelled else { return [] }
            let scanned = rawScanned.filter {
                !indexDatabase.isSessionDeleted(
                    sourceID: $0.record.source.id,
                    sessionID: $0.record.id
                )
            }
            liveScannedBySource[provider.source.id] = scanned
            let catalogRows = scanned.compactMap { item -> AdeckIndexDatabase.SessionCatalogRow? in
                let normalized = CwdMatch.normalize(item.directoryPath)
                guard !normalized.isEmpty else { return nil }
                return catalogRow(
                    from: item.record,
                    directoryPath: item.directoryPath,
                    normalizedCwd: normalized,
                    indexDatabase: indexDatabase
                )
            }
            guard !Task.isCancelled else { return [] }
            let ok = indexDatabase.reconcileGlobalCatalog(
                sourceID: provider.source.id,
                rows: catalogRows
            )
            if !ok {
                anyReconcileFailed = true
            }
        }
        guard !Task.isCancelled else { return [] }
        let cached = cachedSessionHistory(indexDatabase: indexDatabase)
        let hasLiveRecords = liveScannedBySource.values.contains { !$0.isEmpty }
        if !anyReconcileFailed && (!cached.isEmpty || !hasLiveRecords) {
            return cached
        }

        var mergedByKey: [String: AgentSessionHistoryRecord] = [:]
        for item in cached where liveScannedBySource[item.record.source.id] == nil {
            mergedByKey["\(item.record.source.id)\n\(item.record.id)"] = item
        }
        for items in liveScannedBySource.values {
            for item in items {
                let key = "\(item.record.source.id)\n\(item.record.id)"
                if let existing = mergedByKey[key],
                   existing.record.lastModified >= item.record.lastModified {
                    continue
                }
                mergedByKey[key] = item
            }
        }
        return mergedByKey.values.sorted { $0.record.lastModified > $1.record.lastModified }
    }

    private static func catalogRow(
        from record: AgentSessionRecord,
        directoryPath: String,
        normalizedCwd: String,
        hasConversationOverride: Bool? = nil,
        indexDatabase: AdeckIndexDatabase
    ) -> AdeckIndexDatabase.SessionCatalogRow {
        let cachedSubagentCount: Int?
        if !record.transcriptPath.isEmpty {
            cachedSubagentCount = indexDatabase.sessionSubagentCount(
                forPath: record.transcriptPath,
                modified: record.lastModified
            )
        } else {
            cachedSubagentCount = nil
        }

        let cachedPreview = record.transcriptPath.isEmpty
            ? nil
            : indexDatabase.sessionPreview(
                forPath: record.transcriptPath,
                modified: record.lastModified
            )
        let resolvedHasConversation = hasConversationOverride
            ?? (record.transcriptPath.isEmpty
                ? nil
                : indexDatabase.sessionHasConversation(
                    forPath: record.transcriptPath,
                    modified: record.lastModified
                ))

        return AdeckIndexDatabase.SessionCatalogRow(
            sourceID: record.source.id,
            sessionID: record.id,
            directoryPath: directoryPath,
            normalizedCwd: normalizedCwd,
            title: record.defaultTitle ?? record.title,
            titleIsSummary: record.defaultTitleIsSummary ?? record.titleIsSummary,
            transcriptPath: record.transcriptPath,
            lastModified: record.lastModified.timeIntervalSince1970,
            subagentCount: cachedSubagentCount,
            hasConversation: resolvedHasConversation,
            previewUser: cachedPreview?.userPrompt,
            previewAssistant: cachedPreview?.assistantPreview
        )
    }

    private static func record(
        from row: AdeckIndexDatabase.SessionCatalogRow
    ) -> AgentSessionRecord {
        let modified = Date(timeIntervalSince1970: row.lastModified)
        let source = AgentSessionRecord.source(forSessionSource: row.sourceID)
        return AgentSessionRecord(
            id: row.sessionID,
            source: source,
            title: row.title,
            transcriptPath: row.transcriptPath,
            lastModified: modified,
            isRunning: modified.timeIntervalSinceNow > -agentRunningThreshold,
            titleIsSummary: row.titleIsSummary
        )
    }

    /// Full transcript, parsed into user/assistant turns (called on tap).
    static func conversation(for record: AgentSessionRecord) -> [ConversationMessage] {
        conversationData(for: record).messages
    }

    static func conversationData(for record: AgentSessionRecord) -> AgentConversationData {
        if record.source.id == "codex"
            || (record.source.id == "traecli" && record.transcriptPath.hasSuffix(".jsonl")) {
            let transcript = TranscriptParser.codexTranscript(path: record.transcriptPath)
            return AgentConversationData(
                messages: ConversationMessage.withStableIDs(transcript.messages),
                turnTimings: transcript.turnTimings
            )
        }
        let parsed = AgentRegistry.shared.agent(id: record.source.id)?
            .provider?.conversation(path: record.transcriptPath) ?? []
        return AgentConversationData(
            messages: ConversationMessage.withStableIDs(parsed),
            turnTimings: []
        )
    }
}

enum AgentSessionContent {
    static func hasConversation(_ messages: [ConversationMessage]) -> Bool {
        messages.contains {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !$0.imageAttachments.isEmpty
        }
    }
}

final class AgentSessionContentCache: @unchecked Sendable {
    static let shared = AgentSessionContentCache()

    /// Maximum transcript file size allowed for exact empty-session parsing
    /// during lightweight list scanning. Larger files are never fully parsed
    /// just to populate the sidebar; heavy transcript reads are deferred to
    /// Session Detail or Search.
    private static let lightweightExactParseLimitBytes: UInt64 = 256 * 1024

    private var entries: [String: (lastModified: Date, hasConversation: Bool)] = [:]
    private let lock = NSLock()

    func record(
        hasConversation value: Bool,
        for record: AgentSessionRecord,
        indexDatabase: AdeckIndexDatabase = .shared
    ) {
        let key = cacheKey(for: record)
        lock.lock()
        entries[key] = (lastModified: record.lastModified, hasConversation: value)
        lock.unlock()
        if !record.transcriptPath.isEmpty {
            indexDatabase.setSessionHasConversation(
                value,
                forPath: record.transcriptPath,
                modified: record.lastModified
            )
        }
        indexDatabase.updateCatalogMetadata(
            sourceID: record.source.id,
            sessionID: record.id,
            lastModified: record.lastModified.timeIntervalSince1970,
            hasConversation: value
        )
    }

    func hasConversation(
        for record: AgentSessionRecord,
        indexDatabase: AdeckIndexDatabase = .shared
    ) -> Bool {
        let key = cacheKey(for: record)
        lock.lock()
        if let entry = entries[key],
           abs(entry.lastModified.timeIntervalSince(record.lastModified)) < 0.001 {
            lock.unlock()
            return entry.hasConversation
        }
        lock.unlock()

        if !record.transcriptPath.isEmpty,
           let persisted = indexDatabase.sessionHasConversation(
               forPath: record.transcriptPath,
               modified: record.lastModified
           ) {
            storeInMemory(key: key, modified: record.lastModified, value: persisted)
            return persisted
        }

        if let catalog = indexDatabase.loadCatalogSession(
            sourceID: record.source.id,
            sessionID: record.id
        ),
           abs(catalog.lastModified - record.lastModified.timeIntervalSince1970) < 0.001,
           let persisted = catalog.hasConversation {
            storeInMemory(key: key, modified: record.lastModified, value: persisted)
            return persisted
        }

        let value = lightweightHasConversation(for: record, indexDatabase: indexDatabase)
        guard !Task.isCancelled else { return false }

        self.record(hasConversation: value, for: record, indexDatabase: indexDatabase)
        return value
    }

    private func lightweightHasConversation(
        for record: AgentSessionRecord,
        indexDatabase: AdeckIndexDatabase
    ) -> Bool {
        // Sessions with an agent-generated summary title already have content.
        if record.titleIsSummary {
            return true
        }

        // OpenCode stores parts in SQLite; run an O(1) existence check instead
        // of joining and JSON-decoding up to 400 rows during sidebar listing.
        if record.source.id == "opencode" {
            let parts = record.transcriptPath.components(separatedBy: "#")
            if parts.count == 2 {
                if let exists = OpenCodeSessionProvider.hasAnyPart(
                    dbPath: parts[0],
                    sessionID: parts[1]
                ) {
                    return exists
                }
                return true
            }
            return false
        }

        guard !record.transcriptPath.isEmpty else {
            return !record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        // Bounded tail preview probe (<= 192KB) checks index.sqlite first and
        // avoids full transcript parsing while simultaneously warming row previews.
        let preview = AgentSessionPreviewCache.shared.preview(
            for: record,
            indexDatabase: indexDatabase
        )
        if !preview.isEmpty {
            return true
        }

        // Only parse the full transcript during listing when the file is small
        // so empty-session filtering stays accurate without heavy I/O on large logs.
        let resolvedPath = AgentSessionPreviewCache.resolvedFilePath(for: record.transcriptPath)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolvedPath),
              let size = (attrs[.size] as? NSNumber)?.uint64Value else {
            return false
        }
        guard size > 0 else { return false }
        if size > Self.lightweightExactParseLimitBytes {
            return true
        }
        return AgentSessionContent.hasConversation(
            AgentSessionScanner.conversation(for: record)
        )
    }

    private func cacheKey(for record: AgentSessionRecord) -> String {
        record.transcriptPath.isEmpty
            ? "\(record.source.id):\(record.id)"
            : record.transcriptPath
    }

    private func storeInMemory(key: String, modified: Date, value: Bool) {
        lock.lock()
        entries[key] = (lastModified: modified, hasConversation: value)
        lock.unlock()
    }
}

/// Claude Code: one JSONL transcript per session under
/// `~/.claude/projects/<encoded-cwd>/<sessionId>.jsonl`.
struct ClaudeSessionProvider: SessionProvider {
    let source: AgentSource
    private let projectsBase: URL
    private let currentHome: URL

    init(source: AgentSource) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        self.init(
            source: source,
            projectsBase: home.appendingPathComponent(".claude/projects"),
            currentHome: home
        )
    }

    init(source: AgentSource, projectsBase: URL, currentHome: URL) {
        self.source = source
        self.projectsBase = projectsBase
        self.currentHome = currentHome
    }

    func sessions(cwd: String, limit: Int) -> [AgentSessionRecord] {
        let fm = FileManager.default
        let directories = projectDirectories(cwd: cwd, fm: fm)
        var recordsByID: [String: AgentSessionRecord] = [:]

        for directory in directories {
            guard !Task.isCancelled else { return [] }
            guard let files = try? fm.contentsOfDirectory(atPath: directory.url.path) else { continue }

            for file in files where file.hasSuffix(".jsonl") {
                guard !Task.isCancelled else { return [] }
                let path = directory.url.appendingPathComponent(file).path
                if directory.requiresCwdMatch {
                    guard let recordedCwd = Self.transcriptCwd(path: path),
                          CwdMatch.matches(
                            recorded: recordedCwd,
                            target: cwd,
                            currentHome: currentHome.path
                          ) else { continue }
                }
                guard let attrs = try? fm.attributesOfItem(atPath: path) else { continue }
                let modified = attrs[.modificationDate] as? Date ?? .distantPast
                let sessionId = String(file.dropLast(".jsonl".count))
                guard recordsByID[sessionId] == nil else { continue }
                let title = TitleCache.shared.title(path: path, modified: modified) {
                    if let summary = SessionTitleStore.claudeTitle(transcriptPath: path)?.title {
                        return .summary(TranscriptParser.titleize(summary))
                    }
                    return .derived(TranscriptParser.claudeTitle(path: path) ?? String(sessionId.prefix(8)))
                }
                recordsByID[sessionId] = AgentSessionRecord(
                    id: sessionId,
                    source: source,
                    title: title.text,
                    transcriptPath: path,
                    lastModified: modified,
                    isRunning: modified.timeIntervalSinceNow > -agentRunningThreshold,
                    titleIsSummary: title.isSummary
                )
            }
        }
        return Array(recordsByID.values.sorted { $0.lastModified > $1.lastModified }.prefix(limit))
    }

    func conversation(path: String) -> [ConversationMessage] {
        TranscriptParser.claudeConversation(path: path)
    }

    func sessionHistory() -> [AgentSessionHistoryRecord] {
        let fm = FileManager.default
        guard let directories = try? fm.contentsOfDirectory(
            at: projectsBase,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var records: [AgentSessionHistoryRecord] = []
        for directory in directories {
            guard !Task.isCancelled else { return [] }
            guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let files = try? fm.contentsOfDirectory(atPath: directory.path) else { continue }
            for file in files where file.hasSuffix(".jsonl") {
                let path = directory.appendingPathComponent(file).path
                guard let cwd = Self.transcriptCwd(path: path),
                      let attributes = try? fm.attributesOfItem(atPath: path) else { continue }
                let modified = attributes[.modificationDate] as? Date ?? .distantPast
                let sessionID = String(file.dropLast(".jsonl".count))
                let title = TitleCache.shared.title(path: path, modified: modified) {
                    if let summary = SessionTitleStore.claudeTitle(transcriptPath: path)?.title {
                        return .summary(TranscriptParser.titleize(summary))
                    }
                    return .derived(TranscriptParser.claudeTitle(path: path) ?? String(sessionID.prefix(8)))
                }
                records.append(AgentSessionHistoryRecord(
                    record: AgentSessionRecord(
                        id: sessionID,
                        source: source,
                        title: title.text,
                        transcriptPath: path,
                        lastModified: modified,
                        isRunning: modified.timeIntervalSinceNow > -agentRunningThreshold,
                        titleIsSummary: title.isSummary
                    ),
                    directoryPath: cwd
                ))
            }
        }
        return records.sorted { $0.record.lastModified > $1.record.lastModified }
    }

    private final class ProjectDirectoryListCache: @unchecked Sendable {
        struct Entry {
            let mtime: TimeInterval
            let subdirectories: [(url: URL, lowercasedName: String)]
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]

        func subdirectories(at base: URL, fm: FileManager) -> [(url: URL, lowercasedName: String)] {
            let basePath = base.path
            guard let attrs = try? fm.attributesOfItem(atPath: basePath),
                  let modDate = attrs[.modificationDate] as? Date else {
                return []
            }
            let mtime = modDate.timeIntervalSince1970
            if let cached = lock.withLock({ entries[basePath] }),
               abs(cached.mtime - mtime) < 0.001 {
                return cached.subdirectories
            }

            guard let candidates = try? fm.contentsOfDirectory(
                at: base,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                return []
            }
            let dirs: [(url: URL, lowercasedName: String)] = candidates.compactMap { candidate in
                guard (try? candidate.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    return nil
                }
                return (candidate, candidate.lastPathComponent.lowercased())
            }
            lock.withLock {
                entries[basePath] = Entry(mtime: mtime, subdirectories: dirs)
            }
            return dirs
        }
    }

    private static let projectDirListCache = ProjectDirectoryListCache()

    private func projectDirectories(
        cwd: String,
        fm: FileManager
    ) -> [(url: URL, requiresCwdMatch: Bool)] {
        let equivalentPaths = CwdMatch.equivalentPaths(for: cwd)
        var directories: [(url: URL, requiresCwdMatch: Bool)] = []
        var seenPaths = Set<String>()

        for candidateCwd in equivalentPaths {
            let exact = projectsBase.appendingPathComponent(
                AgentPathEncoding.claudeProjectDir(candidateCwd),
                isDirectory: true
            )
            let exactPath = exact.standardizedFileURL.path
            if fm.fileExists(atPath: exact.path), seenPaths.insert(exactPath).inserted {
                directories.append((exact, false))
            }
        }

        let suffixes: [String] = equivalentPaths.compactMap { candidateCwd in
            guard let relativePath = CwdMatch.userHomeRelativePath(
                candidateCwd,
                currentHome: currentHome.path
            ), !relativePath.isEmpty else { return nil }
            return "-" + AgentPathEncoding.claudeProjectDir(relativePath).lowercased()
        }
        guard !suffixes.isEmpty else { return directories }
        let candidates = Self.projectDirListCache.subdirectories(at: projectsBase, fm: fm)

        for candidate in candidates {
            let candidatePath = candidate.url.standardizedFileURL.path
            guard !seenPaths.contains(candidatePath),
                  suffixes.contains(where: { candidate.lowercasedName.hasSuffix($0) }) else {
                continue
            }
            seenPaths.insert(candidatePath)
            directories.append((candidate.url, true))
        }
        return directories
    }

    private static func transcriptCwd(path: String) -> String? {
        if let cached = cwdCache.get(path) { return cached }
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { handle.closeFile() }
        let data = handle.readData(ofLength: 1024 * 1024)
        guard let text = String(data: data, encoding: .utf8) else { return nil }

        for line in text.components(separatedBy: "\n") where !line.isEmpty {
            guard let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let cwd = json["cwd"] as? String,
                  !cwd.isEmpty else { continue }
            cwdCache.set(path, cwd)
            return cwd
        }
        return nil
    }

    private static let cwdCache = PathStringCache(indexDatabase: .shared)
}

/// Codex-format rollout store: `<base>/YYYY/MM/DD/rollout-*.jsonl`, one dir per
/// day, cwd read from the first line. Also used verbatim for TraeCli, whose CLI
/// is a Codex fork writing identical rollout JSONL under `~/.trae/cli/sessions`.
struct CodexSessionProvider: SessionProvider {
    let source: AgentSource
    let bases: [String]
    /// How many days of date-partitioned folders to scan back. Sessions are
    /// stored under YYYY/MM/DD, so this bounds how far back history is surfaced.
    var lookbackDays = 120

    init(source: AgentSource, bases: [String] = []) {
        self.source = source
        self.bases = bases
    }

    init(source: AgentSource, base: String) {
        self.source = source
        self.bases = [base]
    }

    func sessions(cwd: String, limit: Int) -> [AgentSessionRecord] {
        scanSessions(cwd: cwd, limit: limit) ?? []
    }

    /// Delegates Codex / TraeCli rollout session discovery to `adeck-daemon`'s
    /// canonical `POST /v1/agent-core/sessions/scan-rollouts` endpoint.
    /// Returns `nil` when AdeckDaemon is transiently unreachable so the caller
    /// preserves previously indexed catalog rows.
    func scanSessions(cwd: String, limit: Int) -> [AgentSessionRecord]? {
        let normalizedTarget = CwdMatch.normalize(cwd)
        guard !normalizedTarget.isEmpty else { return [] }
        guard !Task.isCancelled else { return nil }
        let result = AdeckDaemonAgentClient.scanRolloutSessionsResultSync(
            provider: source.id,
            bases: bases,
            cwd: cwd,
            limit: limit,
            lookbackDays: lookbackDays
        )
        guard result.ok else { return nil }
        return result.sessions.map { item in
            let modified = Date(timeIntervalSince1970: item.lastModifiedSecs)
            return AgentSessionRecord(
                id: item.sessionID,
                source: source,
                title: item.title,
                transcriptPath: item.transcriptPath,
                lastModified: modified,
                isRunning: modified.timeIntervalSinceNow > -agentRunningThreshold,
                titleIsSummary: item.titleIsSummary
            )
        }
    }

    func conversation(path: String) -> [ConversationMessage] {
        TranscriptParser.codexConversation(path: path)
    }

    func sessionHistory() -> [AgentSessionHistoryRecord] {
        scanSessionHistory() ?? []
    }

    func scanSessionHistory() -> [AgentSessionHistoryRecord]? {
        guard !Task.isCancelled else { return nil }
        let result = AdeckDaemonAgentClient.scanRolloutSessionsResultSync(
            provider: source.id,
            bases: bases,
            cwd: nil,
            limit: nil,
            lookbackDays: nil
        )
        guard result.ok else { return nil }
        return result.sessions.map { item in
            let modified = Date(timeIntervalSince1970: item.lastModifiedSecs)
            return AgentSessionHistoryRecord(
                record: AgentSessionRecord(
                    id: item.sessionID,
                    source: source,
                    title: item.title,
                    transcriptPath: item.transcriptPath,
                    lastModified: modified,
                    isRunning: modified.timeIntervalSinceNow > -agentRunningThreshold,
                    titleIsSummary: item.titleIsSummary
                ),
                directoryPath: item.workspacePath
            )
        }
    }

    static func sessionMatchesCwd(path: String, cwd: String) -> Bool {
        guard let recorded = firstLineCwd(path: path) else { return false }
        return CwdMatch.matches(recorded: recorded, target: cwd)
    }

    /// Pre-warms `cwdCache` for a batch of rollout JSONL paths using AdeckDaemon's
    /// parallel `/v1/agent-core/cwd/scan-batch` endpoint to avoid N+1 requests.
    static func prefetchFirstLineCwds(paths: [String]) {
        var uncached: [(path: String, version: PathFileVersion)] = []
        for path in paths {
            if cwdCache.get(path) != nil { continue }
            guard let version = PathFileVersion.read(path) else { continue }
            if cwdFailureCache.contains(path, version: version) { continue }
            uncached.append((path, version))
        }
        guard uncached.count >= 2 else { return }
        let batch = AdeckDaemonAgentClient.scanCodexFirstLineCwdBatchResultSync(
            paths: uncached.map(\.path)
        )
        for item in uncached {
            if let cwd = batch.results[item.path], !cwd.isEmpty {
                cwdCache.set(item.path, cwd)
                cwdFailureCache.remove(item.path)
            } else if batch.ok, let after = PathFileVersion.read(item.path), after == item.version {
                cwdFailureCache.set(item.path, version: after)
            }
        }
    }

    /// The `cwd` recorded in a rollout's first line. Cached by path since the
    /// first line (session_meta) never changes.
    static func firstLineCwd(path: String) -> String? {
        if let cached = cwdCache.get(path) { return cached }
        guard let versionBeforeRead = PathFileVersion.read(path) else { return nil }
        if cwdFailureCache.contains(path, version: versionBeforeRead) { return nil }
        let fetched = AdeckDaemonAgentClient.extractCodexFirstLineCwdResultSync(path: path)
        if let cwd = fetched.cwd {
            cwdCache.set(path, cwd)
            cwdFailureCache.remove(path)
            return cwd
        }
        guard fetched.ok else { return nil }

        if let versionAfterRead = PathFileVersion.read(path),
           versionAfterRead == versionBeforeRead {
            cwdFailureCache.set(path, version: versionAfterRead)
        } else {
            cwdFailureCache.remove(path)
        }
        return nil
    }

    /// Locate `payload.cwd` (or legacy top-level `cwd`) without decoding the
    /// complete session_meta object.
    static func scanFirstLineCwd(readChunk: (Int) -> Data) -> String? {
        let chunkSize = 4 * 1024
        let maxBytes = 16 * 1024 * 1024
        let scanner = AdeckDaemonCodexCwdScannerClient()
        var bytesRead = 0

        while bytesRead < maxBytes, !scanner.isFinished {
            let requestedBytes = min(chunkSize, maxBytes - bytesRead)
            let chunk = readChunk(requestedBytes)
            if chunk.isEmpty { break }
            let boundedChunk = chunk.prefix(requestedBytes)
            bytesRead += boundedChunk.count
            if let cwd = scanner.consume(boundedChunk) { return cwd }
        }
        return nil
    }

    private static let cwdCache = PathStringCache(indexDatabase: .shared)
    private static let cwdFailureCache = PathFileVersionCache()

    static func extractSessionId(from filename: String) -> String {
        let name = filename.replacingOccurrences(of: ".jsonl", with: "")
        let parts = name.split(separator: "-")
        // rollout-YYYY-MM-DDThh-mm-ss-{8}-{4}-{4}-{4}-{12}
        if parts.count >= 11 {
            return parts.suffix(5).joined(separator: "-")
        }
        return name
    }
}

/// TraeCli (`traex`) stores rollout transcripts under
/// `$TRAE_CLI_HOME/sessions/YYYY/MM/DD/rollout-*.jsonl` (default
/// `~/.trae/cli/sessions`), scanned via `adeck-daemon`.
struct TraeCliSessionProvider: SessionProvider {
    let source: AgentSource
    private let rollout: CodexSessionProvider

    init(source: AgentSource) {
        self.source = source
        self.rollout = CodexSessionProvider(source: source)
    }

    func sessions(cwd: String, limit: Int) -> [AgentSessionRecord] {
        rollout.sessions(cwd: cwd, limit: limit)
    }

    func scanSessions(cwd: String, limit: Int) -> [AgentSessionRecord]? {
        rollout.scanSessions(cwd: cwd, limit: limit)
    }

    func conversation(path: String) -> [ConversationMessage] {
        rollout.conversation(path: path)
    }

    func sessionHistory() -> [AgentSessionHistoryRecord] {
        rollout.sessionHistory()
    }

    func scanSessionHistory() -> [AgentSessionHistoryRecord]? {
        rollout.scanSessionHistory()
    }
}

/// Google Antigravity CLI (`agy`): conversation summaries live in
/// `~/.gemini/antigravity-cli/conversation_summaries.db` and full JSONL
/// transcripts live at
/// `~/.gemini/antigravity-cli/brain/<conversation_id>/.system_generated/logs/transcript.jsonl`.
struct AgySessionProvider: SessionProvider {
    let source: AgentSource
    let baseDirectory: String

    init(
        source: AgentSource,
        baseDirectory: String = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli").path
    ) {
        self.source = source
        self.baseDirectory = baseDirectory
    }

    private var dbPath: String {
        (baseDirectory as NSString).appendingPathComponent("conversation_summaries.db")
    }

    func transcriptPath(for conversationId: String) -> String {
        "\(baseDirectory)/brain/\(conversationId)/.system_generated/logs/transcript.jsonl"
    }

    func sessions(cwd: String, limit: Int) -> [AgentSessionRecord] {
        scanSessions(cwd: cwd, limit: limit) ?? []
    }

    func scanSessions(cwd: String, limit: Int) -> [AgentSessionRecord]? {
        let targetKeys = CwdMatch.equivalentNormalizedKeys(for: cwd)
        let targetPaths = CwdMatch.equivalentPaths(for: cwd)
        let currentHome = FileManager.default.homeDirectoryForCurrentUser.path
        guard let rows = loadSummaryRowsResult() else { return nil }
        let childCounts = Self.directChildCounts(from: rows)
        var records: [AgentSessionRecord] = []

        for row in rows {
            guard !Task.isCancelled else { return nil }
            guard row.nestingDepth == 0 && row.parentConversationId.isEmpty else { continue }
            let matchesCwd = row.workspacePaths.contains { path in
                CwdMatch.matchesPrecomputed(
                    recorded: path,
                    targetKeys: targetKeys,
                    targetPaths: targetPaths,
                    currentHome: currentHome
                )
            }
            guard matchesCwd else { continue }
            guard let record = makeRecord(
                from: row,
                subagentCount: childCounts[row.conversationId] ?? 0
            ) else { continue }
            records.append(record)
        }

        return Array(records.sorted { $0.lastModified > $1.lastModified }.prefix(limit))
    }

    func sessionHistory() -> [AgentSessionHistoryRecord] {
        scanSessionHistory() ?? []
    }

    func scanSessionHistory() -> [AgentSessionHistoryRecord]? {
        guard let rows = loadSummaryRowsResult() else { return nil }
        let childCounts = Self.directChildCounts(from: rows)
        var records: [AgentSessionHistoryRecord] = []

        for row in rows {
            guard !Task.isCancelled else { return nil }
            guard row.nestingDepth == 0 && row.parentConversationId.isEmpty else { continue }
            guard let directory = row.workspacePaths.first, !directory.isEmpty else { continue }
            guard let record = makeRecord(
                from: row,
                subagentCount: childCounts[row.conversationId] ?? 0
            ) else { continue }
            records.append(AgentSessionHistoryRecord(record: record, directoryPath: directory))
        }

        return records.sorted { $0.record.lastModified > $1.record.lastModified }
    }

    func conversation(path: String) -> [ConversationMessage] {
        TranscriptParser.agyConversation(path: path)
    }

    struct SummaryRow {
        let conversationId: String
        let title: String
        let preview: String
        let lastModified: Date?
        let workspacePaths: [String]
        let status: String
        let agentName: String
        let parentConversationId: String
        let nestingDepth: Int
        let notFullyIdle: Bool
    }

    private static func directChildCounts(from rows: [SummaryRow]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for row in rows where !row.parentConversationId.isEmpty {
            counts[row.parentConversationId, default: 0] += 1
        }
        return counts
    }

    private func makeRecord(from row: SummaryRow, subagentCount: Int) -> AgentSessionRecord? {
        let path = transcriptPath(for: row.conversationId)
        let fm = FileManager.default
        let fileModified = (try? fm.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        guard fileModified != nil || row.lastModified != nil else { return nil }
        let modified = fileModified ?? row.lastModified ?? .distantPast

        let cleanedSummary = Self.cleanedSummaryTitle(row.title)
        let resolvedTitle: String
        let titleIsSummary: Bool
        if let cleanedSummary {
            resolvedTitle = cleanedSummary
            titleIsSummary = true
        } else if fileModified != nil {
            let cached = TitleCache.shared.title(path: path, modified: modified) {
                .derived(
                    TranscriptParser.agyTitle(path: path)
                        ?? Self.cleanedSummaryTitle(row.preview)
                        ?? String(row.conversationId.prefix(8))
                )
            }
            resolvedTitle = cached.text
            titleIsSummary = cached.isSummary
        } else {
            resolvedTitle = Self.cleanedSummaryTitle(row.preview) ?? String(row.conversationId.prefix(8))
            titleIsSummary = false
        }

        if fileModified != nil {
            // Seed subagent count into Adeck's own index DB from this single batch
            // query so sidebar rows never reopen conversation_summaries.db while scrolling.
            AdeckIndexDatabase.shared.setSessionSubagentCount(
                subagentCount,
                forPath: path,
                modified: modified
            )
        }

        let isRunning = (row.status == "CASCADE_RUN_STATUS_RUNNING" || row.notFullyIdle)
            && modified.timeIntervalSinceNow > -agentRunningThreshold
        return AgentSessionRecord(
            id: row.conversationId,
            source: source,
            title: resolvedTitle,
            transcriptPath: fileModified != nil ? path : "",
            lastModified: modified,
            isRunning: isRunning,
            titleIsSummary: titleIsSummary
        )
    }

    func loadSummaryRows() -> [SummaryRow] {
        loadSummaryRowsResult() ?? []
    }

    /// Reads all summary rows from Antigravity's SQLite database through the
    /// unified AdeckDaemon `AgentSessionStore` (`/v1/agent-core/store/antigravity/summaries`).
    /// Returns `[]` when the database does not exist or is genuinely empty, and
    /// returns `nil` when the database exists but failed to open/query.
    func loadSummaryRowsResult() -> [SummaryRow]? {
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
        guard let storeRows = AdeckDaemonStoreClient.antigravityAllSummaries(databasePath: dbPath) else {
            return nil
        }
        return storeRows.map { row in
            SummaryRow(
                conversationId: row.conversationId,
                title: row.title ?? "",
                preview: row.preview ?? "",
                lastModified: row.lastModifiedSecs.map { Date(timeIntervalSince1970: $0) },
                workspacePaths: row.workspacePaths,
                status: row.status ?? "",
                agentName: row.agentName,
                parentConversationId: row.parentConversationId,
                nestingDepth: row.nestingDepth,
                notFullyIdle: row.notFullyIdle ?? false
            )
        }
    }

    private static func cleanedSummaryTitle(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "(untitled)" else { return nil }
        return trimmed
    }
}

/// Cursor: one JSONL transcript per session under
/// `~/.cursor/projects/<encoded-cwd>/agent-transcripts/<sessionId>/<sessionId>.jsonl`.
struct CursorSessionProvider: SessionProvider {
    let source: AgentSource

    func sessions(cwd: String, limit: Int) -> [AgentSessionRecord] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fm = FileManager.default
        var recordsByID: [String: AgentSessionRecord] = [:]
        var seenBases = Set<String>()

        for candidateCwd in CwdMatch.equivalentPaths(for: cwd) {
            let transcriptsBase = "\(home)/.cursor/projects/\(AgentPathEncoding.appProjectDir(candidateCwd))/agent-transcripts"
            guard seenBases.insert(transcriptsBase).inserted else { continue }
            guard let sessionDirs = try? fm.contentsOfDirectory(atPath: transcriptsBase) else { continue }

            for sessionDir in sessionDirs {
                guard !Task.isCancelled else { return [] }
                let dirPath = "\(transcriptsBase)/\(sessionDir)"
                let canonicalPath = "\(dirPath)/\(sessionDir).jsonl"
                if let attrs = try? fm.attributesOfItem(atPath: canonicalPath) {
                    let modified = attrs[.modificationDate] as? Date ?? .distantPast
                    if let existing = recordsByID[sessionDir], existing.lastModified >= modified {
                        continue
                    }
                    let title = TitleCache.shared.title(path: canonicalPath, modified: modified) {
                        .derived(TranscriptParser.cursorTitle(path: canonicalPath) ?? String(sessionDir.prefix(8)))
                    }
                    recordsByID[sessionDir] = AgentSessionRecord(
                        id: sessionDir,
                        source: source,
                        title: title.text,
                        transcriptPath: canonicalPath,
                        lastModified: modified,
                        isRunning: modified.timeIntervalSinceNow > -agentRunningThreshold
                    )
                    continue
                }
                guard let files = try? fm.contentsOfDirectory(atPath: dirPath) else { continue }
                for file in files where file.hasSuffix(".jsonl") {
                    guard !Task.isCancelled else { return [] }
                    let path = "\(dirPath)/\(file)"
                    guard let attrs = try? fm.attributesOfItem(atPath: path) else { continue }
                    let modified = attrs[.modificationDate] as? Date ?? .distantPast
                    let sessionId = String(file.dropLast(".jsonl".count))
                    if let existing = recordsByID[sessionId], existing.lastModified >= modified {
                        continue
                    }
                    let title = TitleCache.shared.title(path: path, modified: modified) {
                        .derived(TranscriptParser.cursorTitle(path: path) ?? String(sessionId.prefix(8)))
                    }
                    recordsByID[sessionId] = AgentSessionRecord(
                        id: sessionId,
                        source: source,
                        title: title.text,
                        transcriptPath: path,
                        lastModified: modified,
                        isRunning: modified.timeIntervalSinceNow > -agentRunningThreshold
                    )
                }
            }
        }
        return Array(recordsByID.values.sorted { $0.lastModified > $1.lastModified }.prefix(limit))
    }

    func conversation(path: String) -> [ConversationMessage] {
        TranscriptParser.cursorConversation(path: path)
    }

    func sessionHistory() -> [AgentSessionHistoryRecord] {
        let fm = FileManager.default
        let projectsBase = fm.homeDirectoryForCurrentUser.appendingPathComponent(".cursor/projects")
        guard let projects = try? fm.contentsOfDirectory(
            at: projectsBase,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var records: [AgentSessionHistoryRecord] = []
        for project in projects {
            guard !Task.isCancelled else { return [] }
            let transcripts = project.appendingPathComponent("agent-transcripts")
            guard let sessions = try? fm.contentsOfDirectory(
                at: transcripts,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            let cwd = Self.workspacePath(projectDirectory: project)
                ?? project.lastPathComponent
            for session in sessions {
                let path = session.appendingPathComponent("\(session.lastPathComponent).jsonl").path
                guard let attributes = try? fm.attributesOfItem(atPath: path) else { continue }
                let modified = attributes[.modificationDate] as? Date ?? .distantPast
                let sessionID = session.lastPathComponent
                let title = TitleCache.shared.title(path: path, modified: modified) {
                    .derived(TranscriptParser.cursorTitle(path: path) ?? String(sessionID.prefix(8)))
                }
                records.append(AgentSessionHistoryRecord(
                    record: AgentSessionRecord(
                        id: sessionID,
                        source: source,
                        title: title.text,
                        transcriptPath: path,
                        lastModified: modified,
                        isRunning: modified.timeIntervalSinceNow > -agentRunningThreshold
                    ),
                    directoryPath: cwd
                ))
            }
        }
        return records.sorted { $0.record.lastModified > $1.record.lastModified }
    }

    private static func workspacePath(projectDirectory: URL) -> String? {
        let trustFile = projectDirectory.appendingPathComponent(".workspace-trusted")
        guard let data = try? Data(contentsOf: trustFile),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = json["workspacePath"] as? String,
              !path.isEmpty else { return nil }
        return path
    }
}

/// Gemini: one JSON file per session under
/// `~/.gemini/tmp/<projectDir>/chats/session-*.json`. The project dir is matched
/// to `cwd` via a `.project_root` sidecar (or `~/.gemini/projects.json`).
struct GeminiSessionProvider: SessionProvider {
    let source: AgentSource

    func sessions(cwd: String, limit: Int) -> [AgentSessionRecord] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fm = FileManager.default
        let tmpBase = "\(home)/.gemini/tmp"
        let projectDirs = Self.projectDirs(for: cwd, tmpBase: tmpBase, home: home, fm: fm)
        guard !projectDirs.isEmpty else { return [] }

        var recordsByID: [String: AgentSessionRecord] = [:]
        for projectDir in projectDirs {
            let chatsBase = "\(tmpBase)/\(projectDir)/chats"
            guard let files = try? fm.contentsOfDirectory(atPath: chatsBase) else { continue }

            for file in files where file.hasPrefix("session-") && file.hasSuffix(".json") {
                guard !Task.isCancelled else { return [] }
                let path = "\(chatsBase)/\(file)"
                guard let attrs = try? fm.attributesOfItem(atPath: path) else { continue }
                let modified = attrs[.modificationDate] as? Date ?? .distantPast
                let sessionId = String(file.dropFirst("session-".count).dropLast(".json".count))
                if let existing = recordsByID[sessionId], existing.lastModified >= modified {
                    continue
                }
                let title = TitleCache.shared.title(path: path, modified: modified) {
                    .derived(TranscriptParser.geminiTitle(path: path) ?? String(sessionId.prefix(8)))
                }
                recordsByID[sessionId] = AgentSessionRecord(
                    id: sessionId,
                    source: source,
                    title: title.text,
                    transcriptPath: path,
                    lastModified: modified,
                    isRunning: modified.timeIntervalSinceNow > -agentRunningThreshold
                )
            }
        }
        return Array(recordsByID.values.sorted { $0.lastModified > $1.lastModified }.prefix(limit))
    }

    func conversation(path: String) -> [ConversationMessage] {
        TranscriptParser.geminiConversation(path: path)
    }

    func sessionHistory() -> [AgentSessionHistoryRecord] {
        let fm = FileManager.default
        let base = fm.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/tmp")
        guard let projects = try? fm.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var records: [AgentSessionHistoryRecord] = []
        for project in projects {
            guard !Task.isCancelled else { return [] }
            let rootFile = project.appendingPathComponent(".project_root")
            guard let data = try? Data(contentsOf: rootFile),
                  let cwd = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !cwd.isEmpty else { continue }
            let chats = project.appendingPathComponent("chats")
            guard let files = try? fm.contentsOfDirectory(
                at: chats,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files where file.lastPathComponent.hasPrefix("session-")
                && file.pathExtension == "json" {
                let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let sessionID = String(file.deletingPathExtension().lastPathComponent.dropFirst("session-".count))
                let title = TitleCache.shared.title(path: file.path, modified: modified) {
                    .derived(TranscriptParser.geminiTitle(path: file.path) ?? String(sessionID.prefix(8)))
                }
                records.append(AgentSessionHistoryRecord(
                    record: AgentSessionRecord(
                        id: sessionID,
                        source: source,
                        title: title.text,
                        transcriptPath: file.path,
                        lastModified: modified,
                        isRunning: modified.timeIntervalSinceNow > -agentRunningThreshold
                    ),
                    directoryPath: cwd
                ))
            }
        }
        return records.sorted { $0.record.lastModified > $1.record.lastModified }
    }

    private static func projectDirs(for cwd: String, tmpBase: String, home: String, fm: FileManager) -> [String] {
        let targetKeys = CwdMatch.equivalentNormalizedKeys(for: cwd)
        let targetPaths = CwdMatch.equivalentPaths(for: cwd)
        var matched: [String] = []
        var seen = Set<String>()

        // Prefer the explicit map, then scan .project_root files so symlinked and
        // canonical workspace registrations are both discovered.
        if let data = fm.contents(atPath: "\(home)/.gemini/projects.json"),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            for (key, mapped) in json
            where CwdMatch.matchesPrecomputed(recorded: key, targetKeys: targetKeys, targetPaths: targetPaths, currentHome: nil)
                && fm.fileExists(atPath: "\(tmpBase)/\(mapped)")
                && seen.insert(mapped).inserted {
                matched.append(mapped)
            }
        }
        if let dirs = try? fm.contentsOfDirectory(atPath: tmpBase) {
            for dir in dirs where !seen.contains(dir) {
                guard !Task.isCancelled else { return matched }
                guard let data = fm.contents(atPath: "\(tmpBase)/\(dir)/.project_root"),
                      let root = String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                      CwdMatch.matchesPrecomputed(recorded: root, targetKeys: targetKeys, targetPaths: targetPaths, currentHome: nil) else { continue }
                seen.insert(dir)
                matched.append(dir)
            }
        }
        return matched
    }
}

/// OpenCode: sessions live in a SQLite database at
/// `~/.local/share/opencode/opencode.db`, scoped to `cwd` via `session.directory`.
struct OpenCodeSessionProvider: SessionProvider {
    let source: AgentSource

    private var dbPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opencode/opencode.db").path
    }

    func sessions(cwd: String, limit: Int) -> [AgentSessionRecord] {
        scanSessions(cwd: cwd, limit: limit) ?? []
    }

    func scanSessions(cwd: String, limit: Int) -> [AgentSessionRecord]? {
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
        let normalizedKeys = Array(CwdMatch.equivalentNormalizedKeys(for: cwd))
        guard !normalizedKeys.isEmpty else { return [] }
        var recordsByID: [String: AgentSessionRecord] = [:]
        var anySucceeded = false
        for key in normalizedKeys {
            guard let rows = AdeckDaemonStoreClient.openCodeSessions(
                databasePath: dbPath,
                cwdNormalized: key,
                limit: limit
            ) else {
                continue
            }
            anySucceeded = true
            for row in rows {
                let modified = Date(timeIntervalSince1970: TimeInterval(row.timeUpdatedMs) / 1000)
                if let existing = recordsByID[row.id], existing.lastModified >= modified {
                    continue
                }
                recordsByID[row.id] = AgentSessionRecord(
                    id: row.id,
                    source: source,
                    title: row.title.isEmpty ? String(row.id.prefix(8)) : row.title,
                    transcriptPath: "\(dbPath)#\(row.id)",
                    lastModified: modified,
                    isRunning: modified.timeIntervalSinceNow > -agentRunningThreshold,
                    titleIsSummary: !row.title.isEmpty
                )
            }
        }
        guard anySucceeded else { return nil }
        return Array(recordsByID.values.sorted { $0.lastModified > $1.lastModified }.prefix(limit))
    }

    static func hasAnyPart(dbPath: String, sessionID: String) -> Bool? {
        guard FileManager.default.fileExists(atPath: dbPath) else { return false }
        return AdeckDaemonStoreClient.openCodeHasAnyPart(
            databasePath: dbPath,
            sessionId: sessionID
        )
    }

    func conversation(path: String) -> [ConversationMessage] {
        // transcriptPath is "<dbPath>#<sessionId>".
        let parts = path.components(separatedBy: "#")
        guard parts.count == 2 else { return [] }
        let dbPath = parts[0]
        let sessionId = parts[1]
        return AgentSQLite.read(dbPath) { db in
            let sql = """
                SELECT p.message_id, json_extract(m.data, '$.role'), p.time_created, p.data
                FROM part p
                JOIN message m ON m.id = p.message_id
                WHERE p.session_id = ?
                ORDER BY p.time_created ASC
                LIMIT 600;
                """
            guard let stmt = AgentSQLite.prepare(db, sql) else { return [] }
            defer { AgentSQLite.finalize(stmt) }
            AgentSQLite.bindText(sessionId, stmt, 1)

            struct OpenCodeDraft {
                let messageID: String
                let isUser: Bool
                let timestamp: Date
                var textParts: [String] = []
                var attachments: [ConversationImageAttachment] = []
                var seenAttachmentKeys: Set<String> = []
            }

            var drafts: [OpenCodeDraft] = []
            var draftIndexByMessageID: [String: Int] = [:]

            while AgentSQLite.step(stmt) {
                guard let messageID = AgentSQLite.text(stmt, 0),
                      let role = AgentSQLite.text(stmt, 1),
                      let data = AgentSQLite.text(stmt, 3),
                      let jsonData = data.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else { continue }
                let isUser = role == "user"
                guard isUser || role == "assistant" else { continue }
                let partType = (json["type"] as? String)?.lowercased() ?? ""
                let timestamp = Date(
                    timeIntervalSince1970: TimeInterval(AgentSQLite.int(stmt, 2)) / 1000
                )

                func ensureDraftIndex() -> Int {
                    if let existing = draftIndexByMessageID[messageID] { return existing }
                    let idx = drafts.count
                    drafts.append(OpenCodeDraft(messageID: messageID, isUser: isUser, timestamp: timestamp))
                    draftIndexByMessageID[messageID] = idx
                    return idx
                }

                if partType == "text",
                   let text = (json["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !text.isEmpty {
                    let idx = ensureDraftIndex()
                    drafts[idx].textParts.append(text)
                } else if isUser && (partType == "file" || partType == "image" || partType == "video") {
                    let mime = ((json["mime"] as? String) ?? (json["mimeType"] as? String) ?? (json["media_type"] as? String))?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                    let rawRef = (json["url"] as? String) ?? (json["path"] as? String) ?? (json["uri"] as? String)
                    guard let rawRef, !rawRef.isEmpty else { continue }
                    if let attachment = Self.openCodeFileAttachment(
                        rawRef: rawRef,
                        mimeType: mime,
                        ordinal: 0
                    ) {
                        let idx = ensureDraftIndex()
                        guard drafts[idx].attachments.count < CursorPromptAttachmentParser.maxAttachments,
                              drafts[idx].seenAttachmentKeys.insert(attachment.stableIdentity).inserted else { continue }
                        drafts[idx].attachments.append(ConversationImageAttachment(
                            ordinal: drafts[idx].attachments.count + 1,
                            source: attachment.source,
                            mediaKind: attachment.mediaKind
                        ))
                    }
                }
            }

            var messages: [ConversationMessage] = []
            for draft in drafts {
                let text = draft.textParts.joined(separator: "\n")
                guard !text.isEmpty || !draft.attachments.isEmpty else { continue }
                messages.append(ConversationMessage(
                    isUser: draft.isUser,
                    text: text,
                    turnID: draft.messageID,
                    timestamp: draft.timestamp,
                    imageAttachments: draft.attachments
                ))
            }
            return messages
        } ?? []
    }

    private static func openCodeFileAttachment(
        rawRef: String,
        mimeType: String?,
        ordinal: Int
    ) -> ConversationImageAttachment? {
        let trimmed = rawRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        if trimmed.hasPrefix("data:"),
           let comma = trimmed.firstIndex(of: ",") {
            let header = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 5)..<comma]
            let headerParts = header.split(separator: ";")
            let dataMime = headerParts.first.map(String.init)?.lowercased() ?? mimeType ?? ""
            guard headerParts.contains(where: { $0.caseInsensitiveCompare("base64") == .orderedSame }),
                  dataMime.hasPrefix("image/") else { return nil }
            let encoded = String(trimmed[trimmed.index(after: comma)...])
            guard let source = AgentPromptEmbeddedImageValidator.decodeSource(
                encoded: encoded,
                mediaType: dataMime
            ) else { return nil }
            return ConversationImageAttachment(ordinal: ordinal, source: source, mediaKind: .image)
        }
        let url: URL
        if trimmed.hasPrefix("file://") {
            guard let parsed = URL(string: trimmed), parsed.isFileURL else { return nil }
            url = parsed.standardizedFileURL
        } else if trimmed.hasPrefix("/") {
            url = URL(fileURLWithPath: trimmed).standardizedFileURL
        } else {
            return nil
        }
        let isVideo = (mimeType?.hasPrefix("video/") == true) || FilePreviewKind.isVideoURL(url)
        let isImage = (mimeType?.hasPrefix("image/") == true)
            || (!isVideo && FilePreviewKind.wincNativeImageExtensions.contains(url.pathExtension.lowercased()))
            || (!isVideo && ["heic", "heif", "tif", "tiff", "avif", "svg"].contains(url.pathExtension.lowercased()))
        guard isVideo || isImage else { return nil }
        return ConversationImageAttachment(
            ordinal: ordinal,
            source: .file(url),
            mediaKind: isVideo ? .video : .image
        )
    }

    func sessionHistory() -> [AgentSessionHistoryRecord] {
        scanSessionHistory() ?? []
    }

    func scanSessionHistory() -> [AgentSessionHistoryRecord]? {
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
        guard let rows = AdeckDaemonStoreClient.openCodeSessions(databasePath: dbPath) else {
            return nil
        }
        return rows.map { row in
            let modified = Date(timeIntervalSince1970: TimeInterval(row.timeUpdatedMs) / 1000)
            return AgentSessionHistoryRecord(
                record: AgentSessionRecord(
                    id: row.id,
                    source: source,
                    title: row.title.isEmpty ? String(row.id.prefix(8)) : row.title,
                    transcriptPath: "\(dbPath)#\(row.id)",
                    lastModified: modified,
                    isRunning: modified.timeIntervalSinceNow > -agentRunningThreshold,
                    titleIsSummary: !row.title.isEmpty
                ),
                directoryPath: row.directory
            )
        }
    }
}

// MARK: - Path encoding

/// Normalizes a working directory for cross-agent cwd matching. macOS's default
/// filesystem is case-insensitive, so a terminal reporting `.../works/...` and a
/// session recording `.../Works/...` point at the same directory; normalize both
/// sides (lowercase + trim trailing slash) before comparing. For SQLite-backed
/// providers, feed `normalize(cwd)` to a `WHERE LOWER(col) = ?` query.
enum CwdMatch {
    static func normalize(_ path: String) -> String {
        var p = path
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p.lowercased()
    }

    private static func stripTrailingSlashes(_ path: String) -> String {
        var p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Returns all equivalent paths for `path`: the lexically cleaned path plus
    /// its symlink-resolved physical path(s) when they differ. Non-symlink paths
    /// return a single element (zero extra work for callers).
    static func equivalentPaths(for path: String) -> [String] {
        let logical = stripTrailingSlashes(path)
        guard !logical.isEmpty else { return [] }
        var out: [String] = [logical]
        var seen: Set<String> = [normalize(logical)]

        func appendIfNew(_ raw: String) {
            let cleaned = stripTrailingSlashes(raw)
            guard !cleaned.isEmpty else { return }
            let key = normalize(cleaned)
            if seen.insert(key).inserted {
                out.append(cleaned)
            }
        }

        if let cResolved = Darwin.realpath(logical, nil) {
            defer { free(cResolved) }
            appendIfNew(String(cString: cResolved))
        }
        appendIfNew(URL(fileURLWithPath: logical).resolvingSymlinksInPath().path)
        return out
    }

    /// Normalized comparison keys for both the logical path and its resolved
    /// symlink target (when different).
    static func equivalentNormalizedKeys(for path: String) -> Set<String> {
        Set(equivalentPaths(for: path).map(normalize))
    }

    /// Matches `recorded` against `target`, accounting for symlink <-> realpath
    /// equivalence in either direction and optional cross-user home-relative
    /// matching.
    static func matches(
        recorded: String,
        target: String,
        currentHome: String? = nil
    ) -> Bool {
        let targetKeys = equivalentNormalizedKeys(for: target)
        let targetPaths = equivalentPaths(for: target)
        return matchesPrecomputed(
            recorded: recorded,
            targetKeys: targetKeys,
            targetPaths: targetPaths,
            currentHome: currentHome
        )
    }

    static func matchesPrecomputed(
        recorded: String,
        targetKeys: Set<String>,
        targetPaths: [String],
        currentHome: String?
    ) -> Bool {
        let recordedNorm = normalize(recorded)
        if targetKeys.contains(recordedNorm) {
            return true
        }
        if !targetKeys.isDisjoint(with: equivalentNormalizedKeys(for: recorded)) {
            return true
        }
        if let currentHome {
            for targetPath in targetPaths {
                if matchesUserHomeRelativePath(
                    recorded: recorded,
                    current: targetPath,
                    currentHome: currentHome
                ) {
                    return true
                }
            }
        }
        return false
    }

    static func userHomeRelativePath(_ path: String, currentHome: String) -> String? {
        let normalizedPath = normalize(path)
        let normalizedHome = normalize(currentHome)
        guard normalizedPath.hasPrefix(normalizedHome + "/") else { return nil }
        return String(normalizedPath.dropFirst(normalizedHome.count + 1))
    }

    static func matchesUserHomeRelativePath(
        recorded: String,
        current: String,
        currentHome: String
    ) -> Bool {
        guard let currentRelative = userHomeRelativePath(current, currentHome: currentHome) else {
            return false
        }
        let components = URL(fileURLWithPath: normalize(recorded)).pathComponents
        guard components.count >= 4,
              components[0] == "/",
              components[1] == "users" else { return false }
        return components.dropFirst(3).joined(separator: "/") == currentRelative
    }
}

enum AgentPathEncoding {
    /// Claude's project-dir encoding: every non-ASCII-alphanumeric character
    /// → "-". Trailing slashes must be stripped first — otherwise
    /// `/path/to/proj/` encodes as `…-proj-` and misses
    /// `~/.claude/projects/…-proj` (Claude never writes the trailing dash).
    ///
    /// Claude applies `[^a-zA-Z0-9]`, so punctuation such as "." and "_" must
    /// map to "-" too. Otherwise a username such as `jane.doe` never matches
    /// the real `-Users-yao-tong-…` directory.
    static func claudeProjectDir(_ path: String) -> String {
        AgentProjectPathEncoding.claudeProjectDirectory(path)
    }

    /// Cursor/CodeBuddy encoding: same as Claude but with any leading "-" dropped.
    static func appProjectDir(_ path: String) -> String {
        let encoded = claudeProjectDir(path)
        return encoded.hasPrefix("-") ? String(encoded.dropFirst()) : encoded
    }
}

/// Resolves TraeX's CLI home. `traex`/`traecli` writes rollout transcripts
/// under `<CLI home>/sessions/YYYY/MM/DD/rollout-*.jsonl` (the Codex rollout
/// format). The home is `$TRAE_CLI_HOME` when set, otherwise `~/.trae/cli`.
enum TraeCliHome {
    static var path: String {
        if let override = ProcessInfo.processInfo.environment["TRAE_CLI_HOME"],
           !override.trimmingCharacters(in: .whitespaces).isEmpty {
            return (override as NSString).expandingTildeInPath
        }
        return "\(NSHomeDirectory())/.trae/cli"
    }

    static var sessionPaths: [String] {
        ["\(path)/sessions"]
    }
}

// MARK: - SQLite helpers

/// Thin, query-only SQLite wrapper for external database-backed providers
/// (Antigravity, OpenCode). Handles WAL-mode databases safely even after the
/// last writer exits cleanly and deletes its `-shm` file.
enum AgentSQLite {
    static func read<T>(_ path: String, _ body: (OpaquePointer) -> T?) -> T? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }

        // Open existing DBs with READWRITE (never CREATE) + PRAGMA query_only = ON
        // so WAL databases without an existing -shm file can initialize shared-memory
        // index structures without mutating any table data.
        if let db = openReadWriteQueryOnly(path: path) {
            defer { sqlite3_close_v2(db) }
            return body(db)
        }

        // Fallback when file/directory permissions forbid READWRITE: try standard
        // READONLY first (works when -shm exists or DB is non-WAL), then immutable
        // URI mode when no active -wal file exists.
        if let db = openReadOnlyFallback(path: path) {
            defer { sqlite3_close_v2(db) }
            return body(db)
        }

        return nil
    }

    private static func openReadWriteQueryOnly(path: String) -> OpaquePointer? {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close_v2(db) }
            return nil
        }
        sqlite3_busy_timeout(db, 1000)
        guard sqlite3_exec(db, "PRAGMA query_only = ON;", nil, nil, nil) == SQLITE_OK,
              probeReadable(db) else {
            sqlite3_close_v2(db)
            return nil
        }
        return db
    }

    private static func openReadOnlyFallback(path: String) -> OpaquePointer? {
        var db: OpaquePointer?
        let roFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        if sqlite3_open_v2(path, &db, roFlags, nil) == SQLITE_OK, let db {
            sqlite3_busy_timeout(db, 1000)
            if probeReadable(db) {
                return db
            }
            sqlite3_close_v2(db)
        } else if let db {
            sqlite3_close_v2(db)
        }

        // Only use immutable=1 when no -wal file exists, because immutable mode
        // ignores any uncommitted WAL frames.
        guard !FileManager.default.fileExists(atPath: "\(path)-wal") else { return nil }
        let encodedPath = URL(fileURLWithPath: path).path
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let uri = "file:\(encodedPath)?immutable=1"
        var immutableDB: OpaquePointer?
        let uriFlags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(uri, &immutableDB, uriFlags, nil) == SQLITE_OK,
              let immutableDB else {
            if let immutableDB { sqlite3_close_v2(immutableDB) }
            return nil
        }
        sqlite3_busy_timeout(immutableDB, 1000)
        guard probeReadable(immutableDB) else {
            sqlite3_close_v2(immutableDB)
            return nil
        }
        return immutableDB
    }

    private static func probeReadable(_ db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master LIMIT 1;", -1, &stmt, nil) == SQLITE_OK,
              let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            return false
        }
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        return rc == SQLITE_ROW || rc == SQLITE_DONE
    }

    static func prepare(_ db: OpaquePointer, _ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            if let stmt { sqlite3_finalize(stmt) }
            return nil
        }
        return stmt
    }

    static func finalize(_ stmt: OpaquePointer) { sqlite3_finalize(stmt) }
    static func step(_ stmt: OpaquePointer) -> Bool { sqlite3_step(stmt) == SQLITE_ROW }
    static func stepCode(_ stmt: OpaquePointer) -> Int32 { sqlite3_step(stmt) }

    static func bindText(_ text: String, _ stmt: OpaquePointer, _ index: Int32) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = text.withCString { sqlite3_bind_text(stmt, index, $0, -1, transient) }
    }

    static func bindInt(_ value: Int64, _ stmt: OpaquePointer, _ index: Int32) {
        sqlite3_bind_int64(stmt, index, value)
    }

    static func text(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let value = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: UnsafeRawPointer(value).assumingMemoryBound(to: CChar.self))
    }

    static func int(_ stmt: OpaquePointer, _ index: Int32) -> Int64 {
        sqlite3_column_int64(stmt, index)
    }

    static func blob(_ stmt: OpaquePointer, _ index: Int32) -> Data? {
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0, let bytes = sqlite3_column_blob(stmt, index) else { return nil }
        return Data(bytes: bytes, count: count)
    }

    private static let rfc3339Formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func rfc3339(_ text: String?) -> Date? {
        guard let text else { return nil }
        if let d = rfc3339Formatter.date(from: text) { return d }
        // Fall back to no-fractional-seconds form.
        let f = ISO8601DateFormatter()
        return f.date(from: text)
    }
}

// MARK: - Transcript parsing

struct ClaudePromptRecord: Sendable {
    let text: String
    let imageAttachments: [ConversationImageAttachment]
    let turnID: String
}

enum ClaudePromptRecordParser {
    private struct Envelope {
        let content: Any
        let imagePasteIDs: [Int]?
        let turnID: String
        let isExplicitHuman: Bool
    }

    static func turnID(
        from json: [String: Any],
        includeSidechain: Bool
    ) -> String? {
        record(from: json, includeSidechain: includeSidechain)?.turnID
    }

    static func record(
        from json: [String: Any],
        includeSidechain: Bool
    ) -> ClaudePromptRecord? {
        guard let envelope = envelope(from: json, includeSidechain: includeSidechain) else { return nil }
        let blocks = directBlocks(from: envelope.content)
        let rawText = blocks.compactMap { block -> String? in
            guard block["type"] as? String == "text" else { return nil }
            return block["text"] as? String
        }.joined(separator: "\n")
        let text = visibleText(
            rawText,
            json: json,
            isExplicitHuman: envelope.isExplicitHuman
        )
        let imageBlocks = blocks.filter { $0["type"] as? String == "image" }
        let attachments = imageAttachments(
            from: imageBlocks,
            pasteIDs: envelope.imagePasteIDs
        )
        guard !text.isEmpty || !attachments.isEmpty else { return nil }
        return ClaudePromptRecord(
            text: text,
            imageAttachments: attachments,
            turnID: envelope.turnID
        )
    }

    private static func envelope(
        from json: [String: Any],
        includeSidechain: Bool
    ) -> Envelope? {
        if json["type"] as? String == "attachment",
           json["renderedRole"] as? String == "system",
           let attachment = json["attachment"] as? [String: Any],
           attachment["type"] as? String == "queued_command",
           attachment["commandMode"] as? String == "prompt",
           attachment["humanTurn"] as? Bool == true,
           let origin = attachment["origin"] as? [String: Any],
           origin["kind"] as? String == "human",
           let prompt = attachment["prompt"],
           let turnID = nonEmptyString(json["uuid"]) {
            return Envelope(
                content: prompt,
                imagePasteIDs: positiveIntegerArray(attachment["imagePasteIds"]),
                turnID: turnID,
                isExplicitHuman: true
            )
        }

        if json["isMeta"] as? Bool == true
            || (!includeSidechain && (json["isSidechain"] as? Bool == true
                || json["is_sidechain"] as? Bool == true))
            || json["renderedRole"] as? String == "system"
            || json["toolUseResult"] != nil
            || json["sourceToolAssistantUUID"] != nil {
            return nil
        }
        guard let kind = json["type"] as? String,
              kind == "user" || kind == "USER_INPUT",
              JSONLTailer.userPromptProvenance(from: json) != .nonHuman || includeSidechain,
              let message = json["message"] as? [String: Any],
              let content = message["content"],
              let turnID = nonEmptyString(json["promptId"])
                ?? nonEmptyString(json["uuid"]) else { return nil }
        return Envelope(
            content: content,
            imagePasteIDs: positiveIntegerArray(json["imagePasteIds"]),
            turnID: turnID,
            isExplicitHuman: JSONLTailer.userPromptProvenance(from: json) == .human
        )
    }

    private static func directBlocks(from content: Any) -> [[String: Any]] {
        if let blocks = content as? [[String: Any]] { return blocks }
        if let text = content as? String { return [["type": "text", "text": text]] }
        return []
    }

    private static func visibleText(
        _ rawText: String,
        json: [String: Any],
        isExplicitHuman: Bool
    ) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !JSONLTailer.isClaudeLocalCommandText(trimmed) else { return "" }
        if let formatted = JSONLTailer.formattedClaudeSlashCommandPrompt(trimmed) {
            return formatted
        }
        let text = JSONLTailer.stripPromptWrappers(trimmed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !JSONLTailer.isClaudeLocalCommandText(text) else { return "" }
        guard isExplicitHuman || !JSONLTailer.isInternalUserText(text) else { return "" }
        return text
    }

    private static func imageAttachments(
        from blocks: [[String: Any]],
        pasteIDs: [Int]?
    ) -> [ConversationImageAttachment] {
        guard !blocks.isEmpty,
              blocks.count <= AgentPromptEmbeddedImageValidator.maximumImageCount,
              let pasteIDs,
              pasteIDs.count == blocks.count,
              Set(pasteIDs).count == pasteIDs.count else { return [] }

        var attachments: [ConversationImageAttachment] = []
        var retainedBytes = 0
        for (index, block) in blocks.enumerated() {
            guard let source = block["source"] as? [String: Any],
                  source["type"] as? String == "base64",
                  let mediaType = source["media_type"] as? String,
                  let encoded = source["data"] as? String,
                  let attachmentSource = AgentPromptEmbeddedImageValidator.decodeSource(
                      encoded: encoded,
                      mediaType: mediaType
                  ) else { continue }
            guard case .embedded(let data, _, _) = attachmentSource,
                  retainedBytes + data.count
                    <= AgentPromptEmbeddedImageValidator.maximumDecodedBytesPerMessage else { continue }
            retainedBytes += data.count
            attachments.append(ConversationImageAttachment(
                ordinal: pasteIDs[index],
                source: attachmentSource
            ))
        }
        return attachments
    }

    private static func positiveIntegerArray(_ value: Any?) -> [Int]? {
        guard let raw = value as? [Any] else { return nil }
        var result: [Int] = []
        for item in raw {
            guard let number = item as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.rounded() == number.doubleValue,
                  number.doubleValue <= Double(Int.max),
                  number.intValue > 0 else { return nil }
            result.append(number.intValue)
        }
        return result
    }

    private static func nonEmptyString(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

enum TranscriptParser {
    private static let maxReadBytes = 8 * 1024 * 1024

    // MARK: Titles (cheap — only the first user turn, delegated to AdeckDaemon TCP/IP API)

    static func claudeTitle(path: String) -> String? {
        AdeckDaemonAgentClient.extractTranscriptTitleSync(agentID: "claude", path: path)
    }

    static func codexTitle(path: String) -> String? {
        codexTitleResult(path: path).title
    }

    static func codexTitleResult(path: String) -> (ok: Bool, title: String?) {
        AdeckDaemonAgentClient.extractTranscriptTitleResultSync(agentID: "codex", path: path)
    }

    static func cursorTitle(path: String) -> String? {
        AdeckDaemonAgentClient.extractTranscriptTitleSync(agentID: "cursor", path: path)
    }

    static func geminiTitle(path: String) -> String? {
        AdeckDaemonAgentClient.extractTranscriptTitleSync(agentID: "gemini", path: path)
    }

    static func agyTitle(path: String) -> String? {
        AdeckDaemonAgentClient.extractTranscriptTitleSync(agentID: "agy", path: path)
    }

    // MARK: Full conversations

    /// Claude Code writes every entry inside standalone subagent files
    /// (`<session>/subagents/agent-<id>.jsonl`) with `"isSidechain": true`.
    static func isClaudeSubagentTranscriptPath(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let parentName = url.deletingLastPathComponent().lastPathComponent
        let fileName = url.lastPathComponent
        return parentName == "subagents" || (fileName.hasPrefix("agent-") && fileName.hasSuffix(".jsonl"))
    }

    static func claudeConversation(path: String) -> [ConversationMessage] {
        let includeSidechain = isClaudeSubagentTranscriptPath(path)
        var messages: [ConversationMessage] = []
        var activePromptID: String?
        var pendingLocalCommandCaveat = false

        forEachCompleteJSONLine(path: path) { json in
            let message = (json["message"] as? [String: Any]) ?? json
            if json["type"] as? String == "user",
               let rawUserContent = firstUserText(from: message["content"]) {
                let trimmedRaw = rawUserContent.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedRaw.hasPrefix("<local-command-caveat>") {
                    pendingLocalCommandCaveat = true
                    return
                }
                if trimmedRaw.hasPrefix("<local-command-stdout>")
                    || trimmedRaw.hasPrefix("<local-command-stderr>") {
                    pendingLocalCommandCaveat = false
                    return
                }
                if pendingLocalCommandCaveat,
                   trimmedRaw.hasPrefix("<command-name>") || trimmedRaw.hasPrefix("<command-message>"),
                   !JSONLTailer.isClaudePromptCapableCommandWithArgs(trimmedRaw) {
                    // Even unknown future built-in local commands are preceded by
                    // `<local-command-caveat>`; keep them hidden while letting
                    // real skill invocations (which have no caveat) and
                    // `/plan <prompt>` turns through.
                    pendingLocalCommandCaveat = false
                    return
                }
            }

            if let prompt = ClaudePromptRecordParser.record(
                from: json,
                includeSidechain: includeSidechain
            ) {
                pendingLocalCommandCaveat = false
                activePromptID = prompt.turnID
                messages.append(ConversationMessage(
                    isUser: true,
                    text: prompt.text,
                    turnID: prompt.turnID,
                    timestamp: transcriptDate(
                        json["timestamp"]
                            ?? (json["attachment"] as? [String: Any])?["timestamp"]
                    ),
                    imageAttachments: prompt.imageAttachments
                ))
                return
            }

            guard let visibleMessage = JSONLTailer.visibleMessage(
                from: json,
                includeSidechain: includeSidechain
            ), visibleMessage.role == .assistant,
            let text = allText(from: message["content"]) else { return }
            pendingLocalCommandCaveat = false
            messages.append(ConversationMessage(
                isUser: false,
                text: text,
                turnID: activePromptID,
                timestamp: transcriptDate(json["timestamp"])
            ))
        }
        return messages
    }

    struct CodexTranscript: Sendable {
        let messages: [ConversationMessage]
        let turnTimings: [AgentTurnTiming]
    }

    private struct CodexTimingDraft {
        var startedAt: Date?
        var endedAt: Date?
        var duration: TimeInterval?
    }

    private struct CodexParserState {
        var legacyMessages: [ConversationMessage] = []
        var mutationMessages: [ConversationMessage] = []
        var itemMessages: [ConversationMessage] = []
        var responseMessages: [ConversationMessage] = []
        var timingOrder: [String] = []
        var timingByTurnID: [String: CodexTimingDraft] = [:]
        var activeTurnID: String?
        var sessionCwd: String?
        var cwdByTurnID: [String: String] = [:]

        mutating func consume(_ json: [String: Any]) {
            if json["type"] as? String == "session_meta" {
                let payload = json["payload"] as? [String: Any]
                if let cwd = TranscriptParser.nonEmptyTranscriptID(payload?["cwd"])
                    ?? TranscriptParser.nonEmptyTranscriptID(json["cwd"]) {
                    sessionCwd = cwd
                }
                return
            }
            if json["type"] as? String == "turn_context",
               let payload = json["payload"] as? [String: Any],
               let turnID = payload["turn_id"] as? String {
                activeTurnID = turnID
                if let cwd = TranscriptParser.nonEmptyTranscriptID(payload["cwd"]) {
                    cwdByTurnID[turnID] = cwd
                }
                return
            }
            if json["type"] as? String == "history_mutation",
               let payload = json["payload"] as? [String: Any],
               payload["operation"] as? String == "append",
               let items = payload["items"] as? [[String: Any]] {
                let turnID = TranscriptParser.nonEmptyTranscriptID(payload["turn_id"])
                let timestamp = TranscriptParser.transcriptDate(json["timestamp"])
                let cwd = turnID.flatMap { cwdByTurnID[$0] } ?? sessionCwd
                for item in items where item["type"] as? String == "message" {
                    guard let role = item["role"] as? String,
                          role == "user" || role == "assistant",
                          let message = TranscriptParser.codexContentMessage(
                              from: item,
                              role: role,
                              turnID: turnID,
                              cwd: cwd
                          ) else { continue }
                    mutationMessages.append(ConversationMessage(
                        isUser: message.isUser,
                        text: message.text,
                        turnID: message.turnID,
                        timestamp: timestamp,
                        imageAttachments: message.imageAttachments
                    ))
                }
                return
            }
            if json["type"] as? String == "response_item",
               let payload = json["payload"] as? [String: Any] {
                let metadata = payload["internal_chat_message_metadata_passthrough"] as? [String: Any]
                let turnID = TranscriptParser.nonEmptyTranscriptID(metadata?["turn_id"]) ?? activeTurnID
                let cwd = turnID.flatMap { cwdByTurnID[$0] } ?? sessionCwd
                guard let message = TranscriptParser.codexResponseMessage(
                    from: payload,
                    fallbackTurnID: turnID,
                    cwd: cwd
                ) else { return }
                responseMessages.append(ConversationMessage(
                    isUser: message.isUser,
                    text: message.text,
                    turnID: message.turnID,
                    timestamp: TranscriptParser.transcriptDate(json["timestamp"]),
                    imageAttachments: message.imageAttachments
                ))
                return
            }
            guard json["type"] as? String == "event_msg",
                  let payload = json["payload"] as? [String: Any],
                  let msgType = payload["type"] as? String else { return }
            let timestamp = TranscriptParser.transcriptDate(json["timestamp"])
            if msgType == "task_started" || msgType == "task_complete"
                || msgType == "turn_aborted" || msgType == "turn_failed" {
                TranscriptParser.recordCodexTiming(
                    payload: payload,
                    eventTimestamp: timestamp,
                    activeTurnID: activeTurnID,
                    order: &timingOrder,
                    timings: &timingByTurnID
                )
            }
            let payloadTurnID = TranscriptParser.nonEmptyTranscriptID(payload["turn_id"]) ?? activeTurnID
            let payloadCwd = payloadTurnID.flatMap { cwdByTurnID[$0] } ?? sessionCwd
            if let message = TranscriptParser.codexCompletedItemMessage(
                from: payload,
                fallbackTurnID: payloadTurnID,
                cwd: payloadCwd
            ) {
                itemMessages.append(ConversationMessage(
                    isUser: message.isUser,
                    text: message.text,
                    turnID: message.turnID,
                    timestamp: timestamp,
                    imageAttachments: message.imageAttachments
                ))
                return
            }
            if msgType == "user_message",
               let message = TranscriptParser.codexLegacyUserMessage(
                   from: payload,
                   turnID: payloadTurnID,
                   cwd: payloadCwd
               ) {
                legacyMessages.append(ConversationMessage(
                    isUser: true,
                    text: message.text,
                    turnID: message.turnID,
                    timestamp: timestamp,
                    imageAttachments: message.imageAttachments
                ))
            } else if msgType == "agent_message",
                      let msg = (payload["message"] as? String)?
                          .trimmingCharacters(in: .whitespacesAndNewlines),
                      !msg.isEmpty {
                legacyMessages.append(ConversationMessage(
                    isUser: false,
                    text: msg,
                    turnID: activeTurnID,
                    timestamp: timestamp
                ))
            }
        }

        var transcript: CodexTranscript {
            let sources = [mutationMessages, legacyMessages, itemMessages, responseMessages]
            let winningIndex = sources.firstIndex(where: { $0.contains(where: \.isUser) })
                ?? sources.firstIndex(where: { !$0.isEmpty })
                ?? sources.endIndex
            let selected = winningIndex < sources.endIndex ? sources[winningIndex] : []
            let alternates = winningIndex + 1 < sources.endIndex
                ? Array(sources[(winningIndex + 1)...])
                : []
            let messages = TranscriptParser.enrichCodexAttachments(
                selected: selected,
                alternateSources: alternates
            )
            let timings = timingOrder.compactMap { turnID -> AgentTurnTiming? in
                guard let timing = timingByTurnID[turnID] else { return nil }
                let duration = timing.duration ?? timing.startedAt.flatMap { start in
                    timing.endedAt.map { max(0, $0.timeIntervalSince(start)) }
                }
                return AgentTurnTiming(
                    turnID: turnID,
                    startedAt: timing.startedAt,
                    endedAt: timing.endedAt,
                    duration: duration
                )
            }
            return CodexTranscript(messages: messages, turnTimings: timings)
        }
    }

    private final class CodexTranscriptCache: @unchecked Sendable {
        static let shared = CodexTranscriptCache()

        private struct Entry {
            let fileID: UInt64
            var offset: UInt64
            var modificationDate: Date
            var pendingLine = Data()
            var parser = CodexParserState()
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]
        private var order: [String] = []

        func transcript(path: String) -> CodexTranscript {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attributes[.size] as? NSNumber)?.uint64Value,
                  let fileID = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value else {
                return CodexTranscript(messages: [], turnTimings: [])
            }
            let modificationDate = attributes[.modificationDate] as? Date ?? .distantPast

            lock.lock()
            defer { lock.unlock() }
            let previous = entries[path]
            var entry: Entry
            if let previous,
               previous.fileID == fileID,
               size >= previous.offset,
               size != previous.offset || modificationDate == previous.modificationDate {
                entry = previous
            } else {
                entry = Entry(
                    fileID: fileID,
                    offset: 0,
                    modificationDate: modificationDate
                )
            }

            if size > entry.offset {
                guard let handle = FileHandle(forReadingAtPath: path) else {
                    return CodexTranscript(messages: [], turnTimings: [])
                }
                defer { handle.closeFile() }
                handle.seek(toFileOffset: entry.offset)
                while !Task.isCancelled {
                    let chunk = handle.readData(ofLength: 64 * 1024)
                    if chunk.isEmpty { break }
                    let searchStart = entry.pendingLine.endIndex
                    entry.pendingLine.append(chunk)
                    entry.offset += UInt64(chunk.count)
                    var lineStart = entry.pendingLine.startIndex
                    var cursor = searchStart
                    while cursor < entry.pendingLine.endIndex,
                          let newline = entry.pendingLine[cursor...].firstIndex(of: 0x0A) {
                        parse(entry.pendingLine[lineStart..<newline], into: &entry.parser)
                        lineStart = entry.pendingLine.index(after: newline)
                        cursor = lineStart
                    }
                    if lineStart > entry.pendingLine.startIndex {
                        entry.pendingLine.removeSubrange(entry.pendingLine.startIndex..<lineStart)
                    }
                }
                guard !Task.isCancelled else {
                    return CodexTranscript(messages: [], turnTimings: [])
                }
            }

            let latestAttributes = try? FileManager.default.attributesOfItem(atPath: path)
            entry.modificationDate = latestAttributes?[.modificationDate] as? Date ?? modificationDate
            entries[path] = entry
            order.removeAll { $0 == path }
            order.append(path)
            while order.count > 16 {
                entries.removeValue(forKey: order.removeFirst())
            }

            var parser = entry.parser
            parse(entry.pendingLine[entry.pendingLine.startIndex..<entry.pendingLine.endIndex], into: &parser)
            return parser.transcript
        }

        private func parse(_ line: Data.SubSequence, into parser: inout CodexParserState) {
            guard !line.isEmpty,
                  let json = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { return }
            parser.consume(json)
        }
    }

    /// Codex rollouts come in several generations, and each stores the visible
    /// conversation differently:
    /// - TraeCli-style `history_mutation` appends;
    /// - legacy `event_msg` `user_message` / `agent_message` records;
    /// - paginated history (`history_mode: paginated`, Codex 0.150+), which only
    ///   writes `event_msg` `item_completed` records with `UserMessage` /
    ///   `AgentMessage` items;
    /// - raw `response_item` messages, present in every generation but mixed
    ///   with injected context, so they are used only when nothing else exists.
    /// The first non-empty source in that order wins so turns never duplicate.
    /// JSONL is streamed from byte zero because tool output can make rollouts
    /// much larger than the previous fixed-size tail window.
    static func codexTranscript(path: String) -> CodexTranscript {
        CodexTranscriptCache.shared.transcript(path: path)
    }

    static func codexConversation(path: String) -> [ConversationMessage] {
        codexTranscript(path: path).messages
    }

    private struct CodexParsedMessage {
        let isUser: Bool
        let text: String
        let turnID: String?
        let imageAttachments: [ConversationImageAttachment]
    }

    /// A user or agent message from a paginated-history `item_completed` event.
    private static func codexCompletedItemMessage(
        from payload: [String: Any],
        fallbackTurnID: String?,
        cwd: String?
    ) -> CodexParsedMessage? {
        guard payload["type"] as? String == "item_completed",
              let item = payload["item"] as? [String: Any],
              let itemType = item["type"] as? String else { return nil }
        let role: String
        switch itemType {
        case "UserMessage": role = "user"
        case "AgentMessage": role = "assistant"
        default: return nil
        }
        return codexContentMessage(
            from: item,
            role: role,
            turnID: nonEmptyTranscriptID(payload["turn_id"]) ?? fallbackTurnID,
            cwd: cwd
        )
    }

    /// A visible user or assistant message from a raw `response_item`. Codex
    /// also stores developer instructions and injected context (environment,
    /// AGENTS.md, plugin lists) as messages; those are skipped.
    private static func codexResponseMessage(
        from payload: [String: Any],
        fallbackTurnID: String?,
        cwd: String?
    ) -> CodexParsedMessage? {
        guard payload["type"] as? String == "message",
              let role = payload["role"] as? String,
              role == "user" || role == "assistant" else { return nil }
        let metadata = payload["internal_chat_message_metadata_passthrough"] as? [String: Any]
        let turnID = nonEmptyTranscriptID(metadata?["turn_id"]) ?? fallbackTurnID
        guard let message = codexContentMessage(
            from: payload,
            role: role,
            turnID: turnID,
            cwd: cwd
        ) else { return nil }
        if role == "user" {
            if let kinds = metadata?["content_item_kinds"] as? [String] {
                guard kinds.contains("user.text") || kinds.contains("user.image") else { return nil }
            } else if message.imageAttachments.isEmpty && isCodexInjectedContext(message.text) {
                return nil
            }
        }
        return message
    }

    private static func codexContentMessage(
        from container: [String: Any],
        role: String,
        turnID: String?,
        cwd: String?
    ) -> CodexParsedMessage? {
        let isUser = role == "user"
        guard isUser || role == "assistant" else { return nil }
        var parts: [String] = []
        var attachments: [ConversationImageAttachment] = []
        var imageOrdinal = 0

        if let blocks = container["content"] as? [[String: Any]] {
            var index = 0
            while index < blocks.count {
                let block = blocks[index]
                let type = (block["type"] as? String)?.lowercased() ?? ""
                if isUser,
                   index + 2 < blocks.count,
                   let opener = textValue(fromCodexBlock: block),
                   let framed = codexCanonicalImageFrame(opener),
                   (blocks[index + 1]["type"] as? String)?.lowercased() == "input_image",
                   textValue(fromCodexBlock: blocks[index + 2])?
                    .trimmingCharacters(in: .whitespacesAndNewlines) == "</image>" {
                    imageOrdinal = max(imageOrdinal + 1, framed.ordinal)
                    parts.append("[Image #\(framed.ordinal)]")
                    if attachments.count < CursorPromptAttachmentParser.maxAttachments,
                       let url = resolveCodexLocalImagePath(framed.path, cwd: cwd) {
                        attachments.append(ConversationImageAttachment(
                            ordinal: framed.ordinal,
                            source: .file(url)
                        ))
                    }
                    index += 3
                    continue
                }

                if let raw = textValue(fromCodexBlock: block) {
                    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { parts.append(text) }
                } else if isUser && (type == "local_image" || type == "local_video" || type == "input_video" || type == "video" || type == "local_file" || type == "input_file") {
                    if let rawPath = (block["path"] as? String)
                        ?? (block["file_path"] as? String)
                        ?? (block["uri"] as? String)
                        ?? (block["url"] as? String),
                       let url = resolveCodexLocalImagePath(rawPath, cwd: cwd) {
                        let mime = ((block["mime_type"] as? String) ?? (block["mimeType"] as? String))?.lowercased()
                        let isVideo = type.contains("video")
                            || (mime?.hasPrefix("video/") == true)
                            || FilePreviewKind.isVideoURL(url)
                        let isImage = type == "local_image"
                            || (mime?.hasPrefix("image/") == true)
                            || (!isVideo && isKnownImageExtension(url.pathExtension))
                        if isVideo || isImage {
                            imageOrdinal += 1
                            if attachments.count < CursorPromptAttachmentParser.maxAttachments {
                                attachments.append(ConversationImageAttachment(
                                    ordinal: imageOrdinal,
                                    source: .file(url),
                                    mediaKind: isVideo ? .video : .image
                                ))
                            }
                        }
                    }
                } else if isUser && (type == "image" || type == "input_image") {
                    imageOrdinal += 1
                }
                index += 1
            }
        } else if let raw = container["content"] as? String {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { parts.append(text) }
        } else if let raw = container["text"] as? String {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { parts.append(text) }
        }

        let joined = parts.joined(separator: "\n")
        guard !joined.isEmpty || !attachments.isEmpty else { return nil }
        return CodexParsedMessage(
            isUser: isUser,
            text: joined,
            turnID: turnID,
            imageAttachments: attachments
        )
    }

    private static func textValue(fromCodexBlock block: [String: Any]) -> String? {
        guard let type = (block["type"] as? String)?.lowercased(),
              type == "text" || type == "input_text" || type == "output_text" else { return nil }
        return block["text"] as? String
    }

    private static func codexCanonicalImageFrame(_ text: String) -> (ordinal: Int, path: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "<image name=[Image #"
        let separator = "] path=\""
        let suffix = "\">"
        guard trimmed.hasPrefix(prefix), trimmed.hasSuffix(suffix),
              let separatorRange = trimmed.range(of: separator) else { return nil }
        let ordinalStart = trimmed.index(trimmed.startIndex, offsetBy: prefix.count)
        guard ordinalStart < separatorRange.lowerBound,
              let ordinal = Int(trimmed[ordinalStart..<separatorRange.lowerBound]),
              ordinal > 0 else { return nil }
        let pathStart = separatorRange.upperBound
        let pathEnd = trimmed.index(trimmed.endIndex, offsetBy: -suffix.count)
        guard pathStart < pathEnd else { return nil }
        return (ordinal, String(trimmed[pathStart..<pathEnd]))
    }

    private static func resolveCodexLocalImagePath(_ rawPath: String, cwd: String?) -> URL? {
        guard !rawPath.isEmpty, !rawPath.contains("\0") else { return nil }
        if rawPath.hasPrefix("file://") {
            guard let url = URL(string: rawPath), url.isFileURL,
                  url.host.map({ $0.isEmpty || $0 == "localhost" }) ?? true else { return nil }
            return url.standardizedFileURL
        }
        if rawPath.hasPrefix("/") {
            return URL(fileURLWithPath: rawPath).standardizedFileURL
        }
        guard let cwd, cwd.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: cwd, isDirectory: true)
            .appendingPathComponent(rawPath)
            .standardizedFileURL
    }

    private static func codexLegacyUserMessage(
        from payload: [String: Any],
        turnID: String?,
        cwd: String?
    ) -> CodexParsedMessage? {
        let text = (payload["message"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let localImages = payload["local_images"] as? [String] ?? []
        let localVideos = payload["local_videos"] as? [String] ?? []
        let remoteImages = payload["images"] as? [Any] ?? []
        let fileIDs = payload["file_ids"] as? [Any] ?? []
        var attachments: [ConversationImageAttachment] = []

        // Without provider ordering metadata, mixed remote/file/local images have
        // ambiguous global ordinals. Exact lower-priority representations may enrich them.
        if remoteImages.isEmpty && fileIDs.isEmpty {
            let combinedPaths = localImages.map { (path: $0, forceVideo: false) }
                + localVideos.map { (path: $0, forceVideo: true) }
            for (offset, entry) in combinedPaths.prefix(CursorPromptAttachmentParser.maxAttachments).enumerated() {
                if let url = resolveCodexLocalImagePath(entry.path, cwd: cwd) {
                    let kind: ConversationAttachmentMediaKind = entry.forceVideo
                        ? .video
                        : ConversationAttachmentMediaKind.infer(from: .file(url))
                    attachments.append(ConversationImageAttachment(
                        ordinal: offset + 1,
                        source: .file(url),
                        mediaKind: kind
                    ))
                }
            }
        }
        guard !text.isEmpty || !attachments.isEmpty else { return nil }
        return CodexParsedMessage(
            isUser: true,
            text: text,
            turnID: turnID,
            imageAttachments: attachments
        )
    }

    private struct CodexEnrichmentKey: Hashable {
        let turnID: String
        let text: String
        let occurrence: Int
    }

    private static func enrichCodexAttachments(
        selected: [ConversationMessage],
        alternateSources: [[ConversationMessage]]
    ) -> [ConversationMessage] {
        let alternateMaps = alternateSources.map(codexAttachmentMap)
        var occurrences: [String: Int] = [:]
        return selected.map { message in
            guard message.isUser,
                  let turnID = message.turnID, !turnID.isEmpty else { return message }
            let occurrenceBase = "\(turnID)\u{0}\(message.text)"
            let occurrence = occurrences[occurrenceBase, default: 0]
            occurrences[occurrenceBase] = occurrence + 1
            guard message.imageAttachments.isEmpty else { return message }
            let key = CodexEnrichmentKey(turnID: turnID, text: message.text, occurrence: occurrence)
            let candidates = alternateMaps.compactMap { $0[key] }.filter { !$0.isEmpty }
            guard let first = candidates.first,
                  candidates.allSatisfy({ $0 == first }) else { return message }
            return ConversationMessage(
                id: message.id,
                isUser: true,
                text: message.text,
                turnID: message.turnID,
                timestamp: message.timestamp,
                imageAttachments: first
            )
        }
    }

    private static func codexAttachmentMap(
        _ messages: [ConversationMessage]
    ) -> [CodexEnrichmentKey: [ConversationImageAttachment]] {
        var occurrences: [String: Int] = [:]
        var result: [CodexEnrichmentKey: [ConversationImageAttachment]] = [:]
        for message in messages where message.isUser {
            guard let turnID = message.turnID, !turnID.isEmpty else { continue }
            let occurrenceBase = "\(turnID)\u{0}\(message.text)"
            let occurrence = occurrences[occurrenceBase, default: 0]
            occurrences[occurrenceBase] = occurrence + 1
            result[CodexEnrichmentKey(
                turnID: turnID,
                text: message.text,
                occurrence: occurrence
            )] = message.imageAttachments
        }
        return result
    }

    static func isCodexInjectedContext(_ text: String) -> Bool {
        text.hasPrefix("<") || text.hasPrefix("# AGENTS.md instructions")
    }

    static func cursorConversation(path: String) -> [ConversationMessage] {
        if let storeMessages = CursorChatStoreReader.loadMessages(forTranscriptPath: path),
           !storeMessages.isEmpty {
            return cursorStoreConversation(from: storeMessages)
        }
        guard let text = readText(path: path) else { return [] }
        var messages: [ConversationMessage] = []
        var activeTurnID: String?
        var turnIndex = 0
        for line in text.components(separatedBy: "\n") {
            guard !line.isEmpty, let lineData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let role = json["role"] as? String,
                  let message = json["message"] as? [String: Any] else { continue }
            switch role {
            case "user":
                if let rawPrompt = allRawUserText(from: message["content"]) {
                    let cleaned = JSONLTailer.stripPromptWrappers(rawPrompt)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let attachments = CursorPromptAttachmentParser.attachments(in: rawPrompt)
                    guard !cleaned.isEmpty || !attachments.isEmpty else { continue }
                    turnIndex += 1
                    activeTurnID = nonEmptyTranscriptID(json["promptId"])
                        ?? nonEmptyTranscriptID(json["uuid"])
                        ?? "cursor-turn-\(turnIndex)"
                    messages.append(ConversationMessage(
                        isUser: true,
                        text: cleaned,
                        turnID: activeTurnID,
                        timestamp: transcriptDate(json["timestamp"]),
                        imageAttachments: attachments
                    ))
                }
            case "assistant":
                if let t = allText(from: message["content"]) {
                    messages.append(ConversationMessage(
                        isUser: false,
                        text: t,
                        turnID: activeTurnID,
                        timestamp: transcriptDate(json["timestamp"])
                    ))
                }
            default:
                break
            }
        }
        return messages
    }

    private static func cursorStoreConversation(
        from storeMessages: [CursorChatStoreReader.Message]
    ) -> [ConversationMessage] {
        var messages: [ConversationMessage] = []
        var activeTurnID: String?
        var turnIndex = 0

        for entry in storeMessages {
            switch entry.role {
            case "user":
                guard let prompt = CursorChatStoreReader.extractUserPrompt(from: entry.content) else {
                    continue
                }
                turnIndex += 1
                activeTurnID = "cursor-turn-\(turnIndex)"
                messages.append(ConversationMessage(
                    isUser: true,
                    text: prompt.cleaned,
                    turnID: activeTurnID,
                    timestamp: nil,
                    imageAttachments: prompt.attachments
                ))

            case "assistant":
                if let reply = CursorChatStoreReader.extractAssistantText(from: entry.content) {
                    messages.append(ConversationMessage(
                        isUser: false,
                        text: reply,
                        turnID: activeTurnID,
                        timestamp: nil
                    ))
                }

            default:
                break
            }
        }
        return messages
    }

    static func geminiConversation(path: String) -> [ConversationMessage] {
        guard let data = FileManager.default.contents(atPath: path),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawMessages = json["messages"] as? [[String: Any]] else { return [] }
        var messages: [ConversationMessage] = []
        var activeTurnID: String?
        for message in rawMessages {
            let type = (message["type"] as? String)?.lowercased() ?? ""
            let isUser = type == "user"
            let text = (allText(from: message["content"]) ?? (message["content"] as? String)) ?? ""
            let attachments = isUser ? geminiMediaAttachments(from: message) : []
            guard !text.isEmpty || !attachments.isEmpty else { continue }
            if isUser {
                activeTurnID = nonEmptyTranscriptID(message["id"])
            }
            messages.append(ConversationMessage(
                isUser: isUser,
                text: text,
                turnID: activeTurnID,
                timestamp: transcriptDate(message["timestamp"]),
                imageAttachments: attachments
            ))
        }
        return messages
    }

    /// Extracts local image/video and inline base64 image attachments from
    /// Gemini CLI `messages[]` entries (`media`, `attachments`, or `content` parts).
    private static func geminiMediaAttachments(from message: [String: Any]) -> [ConversationImageAttachment] {
        var attachments: [ConversationImageAttachment] = []
        var seen: Set<String> = []

        func appendFile(_ rawPath: String, mimeType: String?) {
            guard attachments.count < CursorPromptAttachmentParser.maxAttachments else { return }
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("\0") else { return }
            let url: URL
            if trimmed.hasPrefix("file://") {
                guard let parsed = URL(string: trimmed), parsed.isFileURL else { return }
                url = parsed.standardizedFileURL
            } else if trimmed.hasPrefix("/") {
                url = URL(fileURLWithPath: trimmed).standardizedFileURL
            } else {
                return
            }
            let mime = mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isVideo = (mime?.hasPrefix("video/") == true) || FilePreviewKind.isVideoURL(url)
            let isImage = (mime?.hasPrefix("image/") == true) || (!isVideo && isKnownImageExtension(url.pathExtension))
            guard isVideo || isImage else { return }
            let key = url.path(percentEncoded: false)
            guard seen.insert("file:\(key)").inserted else { return }
            attachments.append(ConversationImageAttachment(
                ordinal: attachments.count + 1,
                source: .file(url),
                mediaKind: isVideo ? .video : .image
            ))
        }

        for listKey in ["media", "attachments"] {
            if let list = message[listKey] as? [[String: Any]] {
                for item in list {
                    let mime = (item["mime_type"] as? String) ?? (item["mimeType"] as? String)
                    if let uri = (item["uri"] as? String) ?? (item["path"] as? String) ?? (item["fileUri"] as? String) {
                        appendFile(uri, mimeType: mime)
                    }
                }
            }
        }

        if let parts = message["content"] as? [[String: Any]] {
            var retainedBytes = 0
            for part in parts {
                if let fileData = part["fileData"] as? [String: Any],
                   let uri = (fileData["fileUri"] as? String) ?? (fileData["uri"] as? String) {
                    let mime = (fileData["mimeType"] as? String) ?? (fileData["mime_type"] as? String)
                    appendFile(uri, mimeType: mime)
                } else if let inlineData = part["inlineData"] as? [String: Any],
                          let mime = (inlineData["mimeType"] as? String) ?? (inlineData["mime_type"] as? String),
                          let encoded = inlineData["data"] as? String,
                          let source = AgentPromptEmbeddedImageValidator.decodeSource(
                              encoded: encoded,
                              mediaType: mime
                          ),
                          case .embedded(let data, _, _) = source,
                          attachments.count < CursorPromptAttachmentParser.maxAttachments,
                          retainedBytes + data.count <= AgentPromptEmbeddedImageValidator.maximumDecodedBytesPerMessage {
                    let candidate = ConversationImageAttachment(
                        ordinal: attachments.count + 1,
                        source: source,
                        mediaKind: .image
                    )
                    if seen.insert(candidate.stableIdentity).inserted {
                        retainedBytes += data.count
                        attachments.append(candidate)
                    }
                } else if let uri = (part["uri"] as? String) ?? (part["path"] as? String) {
                    let mime = (part["mime_type"] as? String) ?? (part["mimeType"] as? String)
                    appendFile(uri, mimeType: mime)
                }
            }
        }

        return attachments
    }

    private static func isKnownImageExtension(_ rawExt: String) -> Bool {
        let ext = rawExt.lowercased()
        guard !ext.isEmpty else { return false }
        return FilePreviewKind.wincNativeImageExtensions.contains(ext)
            || ["heic", "heif", "tif", "tiff", "avif", "svg", "icns"].contains(ext)
    }

    static func agyConversation(path: String) -> [ConversationMessage] {
        var messages: [ConversationMessage] = []
        var activeTurnID: String?
        var turnIndex = 0

        forEachCompleteJSONLine(path: path) { json in
            guard let type = json["type"] as? String else { return }
            let timestamp = transcriptDate(json["created_at"]) ?? transcriptDate(json["timestamp"])

            switch type {
            case "USER_INPUT":
                let raw = (json["content"] as? String) ?? ""
                let cleaned = JSONLTailer.stripPromptWrappers(raw)
                let attachments = agyImageAttachments(in: json, rawContent: raw)
                guard !cleaned.isEmpty || !attachments.isEmpty else { return }
                turnIndex += 1
                let stepIndex = (json["step_index"] as? Int)
                    ?? (json["step_index"] as? NSNumber)?.intValue
                activeTurnID = stepIndex.map { "agy-step-\($0)" } ?? "agy-turn-\(turnIndex)"
                messages.append(ConversationMessage(
                    isUser: true,
                    text: cleaned,
                    turnID: activeTurnID,
                    timestamp: timestamp,
                    imageAttachments: attachments
                ))
            case "PLANNER_RESPONSE":
                guard let raw = json["content"] as? String else { return }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                messages.append(ConversationMessage(
                    isUser: false,
                    text: trimmed,
                    turnID: activeTurnID,
                    timestamp: timestamp
                ))
            default:
                break
            }
        }
        return messages
    }

    /// Extracts uploaded image and video attachments from Antigravity `USER_INPUT` rows.
    /// Reads the structured top-level `"media"` array first, falling back to
    /// `<ADDITIONAL_METADATA>` bullet paths when `"media"` is absent.
    private static func agyImageAttachments(
        in json: [String: Any],
        rawContent: String
    ) -> [ConversationImageAttachment] {
        var attachments: [ConversationImageAttachment] = []
        var seenPaths: Set<String> = []

        func appendFilePath(_ rawPath: String, mimeType: String? = nil) {
            guard attachments.count < CursorPromptAttachmentParser.maxAttachments else { return }
            let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("\0") else { return }
            let url: URL
            if trimmed.hasPrefix("file://") {
                guard let parsed = URL(string: trimmed), parsed.isFileURL else { return }
                url = parsed.standardizedFileURL
            } else if trimmed.hasPrefix("/") {
                url = URL(fileURLWithPath: trimmed).standardizedFileURL
            } else {
                return
            }
            let normalizedMime = mimeType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let isVideo = (normalizedMime?.hasPrefix("video/") == true) || FilePreviewKind.isVideoURL(url)
            if let normalizedMime, !normalizedMime.isEmpty,
               !normalizedMime.hasPrefix("image/"),
               !normalizedMime.hasPrefix("video/") {
                return
            }
            let key = url.path(percentEncoded: false)
            guard seenPaths.insert(key).inserted else { return }
            attachments.append(ConversationImageAttachment(
                ordinal: attachments.count + 1,
                source: .file(url),
                mediaKind: isVideo ? .video : .image
            ))
        }

        if let media = json["media"] as? [[String: Any]] {
            for item in media {
                let mime = item["mime_type"] as? String
                if let uri = (item["uri"] as? String) ?? (item["path"] as? String) {
                    appendFilePath(uri, mimeType: mime)
                }
            }
        }

        if attachments.isEmpty,
           let metaStart = rawContent.range(of: "<ADDITIONAL_METADATA>"),
           let metaEnd = rawContent.range(
               of: "</ADDITIONAL_METADATA>",
               range: metaStart.upperBound..<rawContent.endIndex
           ) {
            let meta = rawContent[metaStart.upperBound..<metaEnd.lowerBound]
            var inUploadedSection = false
            for rawLine in meta.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.hasPrefix("The user has uploaded ")
                    && (line.contains("image") || line.contains("video")) {
                    inUploadedSection = true
                    continue
                }
                guard inUploadedSection else { continue }
                if line.hasPrefix("- ") {
                    let candidate = String(line.dropFirst(2))
                    appendFilePath(candidate)
                } else if !line.isEmpty {
                    inUploadedSection = false
                }
            }
        }

        return attachments
    }

    private static func recordCodexTiming(
        payload: [String: Any],
        eventTimestamp: Date?,
        activeTurnID: String?,
        order: inout [String],
        timings: inout [String: CodexTimingDraft]
    ) {
        guard let type = payload["type"] as? String,
              let turnID = nonEmptyTranscriptID(payload["turn_id"])
                ?? nonEmptyTranscriptID(payload["root_turn_id"])
                ?? activeTurnID else { return }
        if timings[turnID] == nil {
            order.append(turnID)
        }
        var timing = timings[turnID] ?? CodexTimingDraft()
        let payloadStart = unixTimestamp(payload["started_at"])
        if type == "task_started" {
            timing.startedAt = eventTimestamp ?? payloadStart ?? timing.startedAt
        } else {
            timing.startedAt = timing.startedAt ?? payloadStart
            timing.endedAt = eventTimestamp
                ?? unixTimestamp(payload["completed_at"])
                ?? timing.endedAt
            if let milliseconds = numericValue(payload["duration_ms"]),
               milliseconds >= 0,
               milliseconds <= 365 * 24 * 60 * 60 * 1_000 {
                timing.duration = milliseconds / 1_000
            }
        }
        timings[turnID] = timing
    }

    private static func numericValue(_ value: Any?) -> Double? {
        let number: Double?
        if let value = value as? NSNumber {
            number = value.doubleValue
        } else if let value = value as? String {
            number = Double(value)
        } else {
            number = nil
        }
        guard let number, number.isFinite else { return nil }
        return number
    }

    private static func unixTimestamp(_ value: Any?) -> Date? {
        guard let seconds = numericValue(value),
              seconds >= 0,
              seconds <= 4_102_444_800 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private static func forEachCompleteJSONLine(
        path: String,
        maximumLineBytes: Int = 32 * 1024 * 1024,
        maximumReadBytes: UInt64 = 64 * 1024 * 1024,
        body: ([String: Any]) -> Void
    ) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { handle.closeFile() }
        let size = handle.seekToEndOfFile()
        let start = size > maximumReadBytes ? size - maximumReadBytes : 0
        handle.seek(toFileOffset: start)
        var pending = Data()
        // A nonzero tail offset may land inside a JSON row; discard through its newline.
        var discardingOversizedLine = start > 0

        while !Task.isCancelled {
            let chunk = handle.readData(ofLength: 64 * 1024)
            if chunk.isEmpty { break }
            if discardingOversizedLine {
                guard let newline = chunk.firstIndex(of: 0x0A) else { continue }
                discardingOversizedLine = false
                pending.append(chunk[chunk.index(after: newline)...])
            } else {
                pending.append(chunk)
            }

            autoreleasepool {
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = pending[pending.startIndex..<newline]
                    if line.count <= maximumLineBytes,
                       let json = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] {
                        body(json)
                    }
                    pending.removeSubrange(pending.startIndex...newline)
                }
            }
            if pending.count > maximumLineBytes {
                pending.removeAll(keepingCapacity: true)
                discardingOversizedLine = true
            }
        }

        if !discardingOversizedLine, !pending.isEmpty, pending.count <= maximumLineBytes {
            autoreleasepool {
                if let json = try? JSONSerialization.jsonObject(with: pending) as? [String: Any] {
                    body(json)
                }
            }
        }
    }

    private static func readText(path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { handle.closeFile() }
        let size = handle.seekToEndOfFile()
        if size > UInt64(maxReadBytes) {
            handle.seek(toFileOffset: size - UInt64(maxReadBytes))
        } else {
            handle.seek(toFileOffset: 0)
        }
        let data = handle.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)
    }

    /// Join every raw text block of a Claude/Cursor-style `content` value,
    /// skipping tool_result-only turns. Cursor consumes this before wrapper
    /// stripping so both message-scoped `<image_files>` metadata and any
    /// `<user_query>` block placed after a mode/system preamble remain visible.
    private static func allRawUserText(from content: Any?) -> String? {
        if let raw = content as? String { return raw }
        if let blocks = content as? [[String: Any]] {
            let parts = blocks.compactMap { block -> String? in
                guard (block["type"] as? String) == "text",
                      let raw = block["text"] as? String,
                      !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return raw
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        }
        return nil
    }

    /// First text block of a Claude `content` value (best approximation of the
    /// user's typed prompt), skipping tool_result-only turns.
    private static func firstUserText(from content: Any?) -> String? {
        if let raw = content as? String {
            let cleaned = stripWrappers(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? nil : cleaned
        }
        if let blocks = content as? [[String: Any]] {
            for block in blocks where (block["type"] as? String) == "text" {
                if let raw = block["text"] as? String {
                    let cleaned = stripWrappers(raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { return cleaned }
                }
            }
        }
        return nil
    }

    /// Concatenate every text block of an assistant `content` value.
    private static func allText(from content: Any?) -> String? {
        if let raw = content as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let blocks = content as? [[String: Any]] {
            var parts: [String] = []
            for block in blocks where (block["type"] as? String) == "text" {
                if let t = (block["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                    parts.append(t)
                }
            }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        }
        return nil
    }

    private static func historyMutationText(from message: [String: Any]) -> String? {
        if let raw = message["content"] as? String {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        guard let blocks = message["content"] as? [[String: Any]] else { return nil }
        let parts = blocks.compactMap { block -> String? in
            guard let type = block["type"] as? String,
                  type == "input_text" || type == "output_text" || type == "text",
                  let raw = block["text"] as? String else { return nil }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    private static func stripWrappers(_ text: String) -> String {
        var out = text
        // Claude wraps the real prompt in <USER_REQUEST>…</USER_REQUEST>; Cursor
        // wraps it in <user_query>…</user_query> and prefixes a <timestamp> block.
        for (open, close) in [("<USER_REQUEST>", "</USER_REQUEST>"), ("<user_query>", "</user_query>")] {
            if let start = out.range(of: open),
               let end = out.range(of: close, range: start.upperBound..<out.endIndex) {
                out = String(out[start.upperBound..<end.lowerBound])
            }
        }
        if let start = out.range(of: "<timestamp>"),
           let end = out.range(of: "</timestamp>", range: start.upperBound..<out.endIndex) {
            out.removeSubrange(start.lowerBound..<end.upperBound)
        }
        return out
    }

    private static func transcriptDate(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    private static func nonEmptyTranscriptID(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty else { return nil }
        return value
    }

    static func titleize(_ text: String) -> String {
        let firstLine = text
            .components(separatedBy: "\n")
            .first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) ?? text
        let trimmed = firstLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count > 80 {
            return String(trimmed.prefix(80)) + "…"
        }
        return trimmed
    }
}

// MARK: - Title cache

/// A row title plus whether it is the agent's own summary of the session. The
/// two travel together because everything downstream that wants to override a
/// derived title must leave a real summary alone.
struct AgentTitle {
    let text: String
    let isSummary: Bool

    static func summary(_ text: String) -> AgentTitle {
        AgentTitle(text: text, isSummary: true)
    }

    static func derived(_ text: String) -> AgentTitle {
        AgentTitle(text: text, isSummary: false)
    }
}

/// Caches parsed session titles keyed by (path, mtime) in memory and in
/// `index.sqlite` so repeated scans and cold launches don't re-read transcripts
/// that haven't changed.
private final class TitleCache: @unchecked Sendable {
    static let shared = TitleCache()
    private var entries: [String: (mtime: Date, title: AgentTitle)] = [:]
    private let lock = NSLock()

    func title(path: String, modified: Date, compute: () -> AgentTitle) -> AgentTitle {
        title(path: path, modified: modified) {
            (true, compute())
        }
    }

    func title(
        path: String,
        modified: Date,
        compute: () -> (cacheable: Bool, title: AgentTitle)
    ) -> AgentTitle {
        lock.lock()
        if let entry = entries[path], entry.mtime == modified {
            let cached = entry.title
            lock.unlock()
            return cached
        }
        lock.unlock()

        if let persisted = AdeckIndexDatabase.shared.sessionTitle(forPath: path, modified: modified) {
            lock.lock()
            entries[path] = (modified, persisted)
            lock.unlock()
            return persisted
        }

        let computed = compute()
        if computed.cacheable {
            lock.lock()
            entries[path] = (modified, computed.title)
            lock.unlock()
            AdeckIndexDatabase.shared.setSessionTitle(computed.title, forPath: path, modified: modified)
        }
        return computed.title
    }
}

/// Caches an immutable string value keyed by path (e.g. a rollout's recorded
/// cwd, which lives in the never-changing first line). Optionally backed by
/// `index.sqlite` so cold launches avoid re-reading every transcript file.
final class PathStringCache: @unchecked Sendable {
    private var entries: [String: String] = [:]
    private let lock = NSLock()
    private let indexDatabase: AdeckIndexDatabase?

    init(indexDatabase: AdeckIndexDatabase? = nil) {
        self.indexDatabase = indexDatabase
    }

    func get(_ path: String) -> String? {
        lock.lock()
        if let cached = entries[path] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        if let persisted = indexDatabase?.sessionCwd(forPath: path) {
            lock.lock()
            entries[path] = persisted
            lock.unlock()
            return persisted
        }
        return nil
    }

    func set(_ path: String, _ value: String) {
        lock.lock()
        entries[path] = value
        lock.unlock()
        indexDatabase?.setSessionCwd(value, forPath: path)
    }
}

private struct PathFileVersion: Equatable {
    let size: UInt64
    let modified: Date

    static func read(_ path: String) -> Self? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return Self(size: size, modified: modified)
    }
}

/// Negative cache scoped to an exact file version. A growing session_meta is
/// retried as soon as either its size or modification time changes.
private final class PathFileVersionCache: @unchecked Sendable {
    private var entries: [String: PathFileVersion] = [:]
    private let lock = NSLock()

    func contains(_ path: String, version: PathFileVersion) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[path] == version
    }

    func set(_ path: String, version: PathFileVersion) {
        lock.lock(); entries[path] = version; lock.unlock()
    }

    func remove(_ path: String) {
        lock.lock(); entries.removeValue(forKey: path); lock.unlock()
    }
}

/// Coordinates cross-tab `AgentSessionScanner.allSessions` calls so concurrent
/// scans for the same `(cwd, limit, filterEmptySessions)` merge into a single
/// disk + SQLite pass (single-flight) and reuse recent results within a short
/// freshness window.
final class AgentSessionScanCoordinator: @unchecked Sendable {
    static let shared = AgentSessionScanCoordinator()

    struct Key: Hashable {
        let normalizedCwd: String
        let limit: Int
        let filterEmptySessions: Bool
    }

    private final class InFlight {
        var completed = false
        var succeeded = false
        var records: [AgentSessionRecord] = []
    }

    private struct CachedResult {
        let records: [AgentSessionRecord]
        let completedAt: TimeInterval
    }

    private let condition = NSCondition()
    private var inFlight: [Key: InFlight] = [:]
    private var cache: [Key: CachedResult] = [:]
    private let freshnessWindow: TimeInterval
    private let maxCacheEntries: Int

    init(freshnessWindow: TimeInterval = 2.0, maxCacheEntries: Int = 64) {
        self.freshnessWindow = freshnessWindow
        self.maxCacheEntries = maxCacheEntries
    }

    func invalidate(normalizedCwd: String? = nil) {
        condition.lock()
        defer { condition.unlock() }
        if let normalizedCwd, !normalizedCwd.isEmpty {
            cache = cache.filter { $0.key.normalizedCwd != normalizedCwd }
        } else {
            cache.removeAll(keepingCapacity: true)
        }
    }

    func run(
        key: Key,
        bypassCache: Bool = false,
        work: () -> [AgentSessionRecord]
    ) -> [AgentSessionRecord] {
        while true {
            guard !Task.isCancelled else { return [] }

            condition.lock()
            let now = ProcessInfo.processInfo.systemUptime
            if !bypassCache,
               let cached = cache[key],
               now - cached.completedAt < freshnessWindow {
                let records = cached.records
                condition.unlock()
                return records
            }

            if let existing = inFlight[key] {
                while !existing.completed && !Task.isCancelled {
                    condition.wait(until: Date().addingTimeInterval(0.05))
                }
                let completed = existing.completed
                let succeeded = existing.succeeded
                let records = existing.records
                condition.unlock()
                if Task.isCancelled { return [] }
                if completed && succeeded {
                    return records
                }
                // Leader was cancelled; loop and take leadership ourselves.
                continue
            }

            let flight = InFlight()
            inFlight[key] = flight
            condition.unlock()

            let result = work()
            let succeeded = !Task.isCancelled

            condition.lock()
            flight.records = result
            flight.succeeded = succeeded
            flight.completed = true
            inFlight.removeValue(forKey: key)
            if succeeded {
                let finishedAt = ProcessInfo.processInfo.systemUptime
                if cache.count >= maxCacheEntries, cache[key] == nil {
                    let cutoff = finishedAt - freshnessWindow
                    cache = cache.filter { $0.value.completedAt >= cutoff }
                    if cache.count >= maxCacheEntries,
                       let oldestKey = cache.min(by: { $0.value.completedAt < $1.value.completedAt })?.key {
                        cache.removeValue(forKey: oldestKey)
                    }
                }
                cache[key] = CachedResult(records: result, completedAt: finishedAt)
            }
            condition.broadcast()
            condition.unlock()
            return result
        }
    }
}

// MARK: - Session row preview cache

/// Lightweight prompt + reply preview extracted from the tail of a transcript
/// so historical sidebar rows show meaningful context even when no live hook is active.
struct AgentSessionRowPreview: Equatable, Sendable {
    let userPrompt: String?
    let assistantPreview: String?

    var isEmpty: Bool {
        userPrompt == nil && assistantPreview == nil
    }
}

final class AgentSessionPreviewCache: @unchecked Sendable {
    static let shared = AgentSessionPreviewCache()

    private struct CacheKey: Hashable {
        let path: String
        let mtime: TimeInterval
        let size: UInt64
    }

    private let lock = NSLock()
    private var entries: [CacheKey: AgentSessionRowPreview] = [:]
    private let maxEntries = 256
    private static let tailReadBytes: UInt64 = 192 * 1024

    func preview(
        for record: AgentSessionRecord,
        indexDatabase: AdeckIndexDatabase = .shared
    ) -> AgentSessionRowPreview {
        let rawPath = record.transcriptPath

        // 1. DB-first lookup: avoid even a `stat` or tail read when Adeck's
        //    own index DB already holds a preview for this exact session mtime.
        if !rawPath.isEmpty,
           let persisted = indexDatabase.sessionPreview(
               forPath: rawPath,
               modified: record.lastModified
           ) {
            return persisted
        }
        if let catalog = indexDatabase.loadCatalogSession(
            sourceID: record.source.id,
            sessionID: record.id
        ),
           abs(catalog.lastModified - record.lastModified.timeIntervalSince1970) < 0.001,
           (catalog.previewUser != nil || catalog.previewAssistant != nil) {
            return AgentSessionRowPreview(
                userPrompt: catalog.previewUser,
                assistantPreview: catalog.previewAssistant
            )
        }

        guard !rawPath.isEmpty else {
            return AgentSessionRowPreview(userPrompt: nil, assistantPreview: nil)
        }
        let targetPath = Self.resolvedFilePath(for: rawPath)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: targetPath),
              let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970,
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              size > 0 else {
            return AgentSessionRowPreview(userPrompt: nil, assistantPreview: nil)
        }

        let key = CacheKey(path: targetPath, mtime: mtime, size: size)
        lock.lock()
        if let cached = entries[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        if let persisted = indexDatabase.sessionPreview(
            forPath: targetPath,
            mtime: mtime,
            size: size
        ) {
            lock.lock()
            if entries.count >= maxEntries {
                entries.removeAll(keepingCapacity: true)
            }
            entries[key] = persisted
            lock.unlock()
            return persisted
        }

        let parsed = Self.parseTail(path: targetPath, size: size, sourceID: record.source.id)
        lock.lock()
        if entries.count >= maxEntries {
            entries.removeAll(keepingCapacity: true)
        }
        entries[key] = parsed
        lock.unlock()
        indexDatabase.setSessionPreview(
            parsed,
            forPath: targetPath,
            mtime: mtime,
            size: size
        )
        if !parsed.isEmpty {
            indexDatabase.updateCatalogMetadata(
                sourceID: record.source.id,
                sessionID: record.id,
                lastModified: record.lastModified.timeIntervalSince1970,
                previewUser: parsed.userPrompt,
                previewAssistant: parsed.assistantPreview
            )
        }
        return parsed
    }

    /// Opportunistically warms the preview cache from an already-loaded detail
    /// conversation so returning to the sidebar renders straight from DB.
    func store(
        preview: AgentSessionRowPreview,
        for record: AgentSessionRecord,
        indexDatabase: AdeckIndexDatabase = .shared
    ) {
        let rawPath = record.transcriptPath
        if !rawPath.isEmpty {
            let targetPath = Self.resolvedFilePath(for: rawPath)
            let attrs = try? FileManager.default.attributesOfItem(atPath: targetPath)
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970
                ?? record.lastModified.timeIntervalSince1970
            let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            let key = CacheKey(path: targetPath, mtime: mtime, size: size)
            lock.lock()
            if entries.count >= maxEntries {
                entries.removeAll(keepingCapacity: true)
            }
            entries[key] = preview
            lock.unlock()
            indexDatabase.setSessionPreview(
                preview,
                forPath: targetPath,
                mtime: mtime,
                size: size
            )
        }
        if !preview.isEmpty {
            indexDatabase.updateCatalogMetadata(
                sourceID: record.source.id,
                sessionID: record.id,
                lastModified: record.lastModified.timeIntervalSince1970,
                previewUser: preview.userPrompt,
                previewAssistant: preview.assistantPreview
            )
        }
    }

    static func resolvedFilePath(for path: String) -> String {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            return "\(path)/events.jsonl"
        }
        return path
    }

    static func parseTail(path: String, size: UInt64, sourceID: String) -> AgentSessionRowPreview {
        _ = size
        _ = sourceID
        let scanned = JSONLTailer.scanFileTail(path: path, tailBytes: Int(tailReadBytes))
        return AgentSessionRowPreview(
            userPrompt: normalizeSingleLine(scanned.lastUserPrompt),
            assistantPreview: normalizeSingleLine(scanned.lastAssistantMessage)
        )
    }

    static func normalizeSingleLine(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let stripped = AgentComposerPromptFileExtractor.strippingFileRefLines(
            from: AgentComposerPromptAttachmentExtractor.strippingAttachmentLines(from: raw)
        )
        let collapsed = stripped
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }
}

// MARK: - Session row view

/// Presentation model for a single session row's subtitle content.
enum AgentSessionRowPresentation {
    struct Activity: Equatable {
        enum Kind: Equatable {
            case thinking
            case tool
            case waitingApproval
            case waitingQuestion
            case errored
        }

        let kind: Kind
        let text: String
    }

    static func displayUserPrompt(
        title: String,
        titleIsSummary: Bool,
        livePrompt: String?,
        cachedPrompt: String?
    ) -> String? {
        let candidate = AgentSessionPreviewCache.normalizeSingleLine(livePrompt)
            ?? AgentSessionPreviewCache.normalizeSingleLine(cachedPrompt)
        guard let prompt = candidate else { return nil }
        let normalizedTitle = AgentSessionPreviewCache.normalizeSingleLine(title) ?? ""
        if !titleIsSummary, !normalizedTitle.isEmpty {
            if prompt == normalizedTitle { return nil }
            let trimmedEllipsis = normalizedTitle.hasSuffix("…")
                ? String(normalizedTitle.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                : normalizedTitle
            if !trimmedEllipsis.isEmpty, prompt.hasPrefix(trimmedEllipsis),
               prompt.count <= trimmedEllipsis.count + 24 {
                return nil
            }
        }
        return prompt
    }

    static func activity(
        liveSummary: AgentLiveSessionSummary?,
        isRunningFallback: Bool
    ) -> Activity? {
        if let liveSummary {
            switch liveSummary.status {
            case .idle:
                return nil
            case .errored:
                return Activity(
                    kind: .errored,
                    text: liveSummary.errorMessage ?? String(localized: "Turn failed")
                )
            case .waitingApproval:
                if let tool = liveSummary.activeToolText {
                    return Activity(
                        kind: .waitingApproval,
                        text: String(
                            format: String(localized: "Waiting for approval · %@"),
                            tool
                        )
                    )
                }
                return Activity(
                    kind: .waitingApproval,
                    text: String(localized: "Waiting for approval")
                )
            case .waitingQuestion:
                if let tool = liveSummary.activeToolText {
                    return Activity(
                        kind: .waitingQuestion,
                        text: String(
                            format: String(localized: "Waiting for input · %@"),
                            tool
                        )
                    )
                }
                return Activity(
                    kind: .waitingQuestion,
                    text: String(localized: "Waiting for input")
                )
            case .running, .processing:
                if let tool = liveSummary.activeToolText {
                    return Activity(kind: .tool, text: tool)
                }
                if liveSummary.hasBackgroundTasks {
                    return Activity(kind: .thinking, text: String(localized: "Running background task"))
                }
                return Activity(kind: .thinking, text: String(localized: "Thinking"))
            }
        }
        if isRunningFallback {
            return Activity(kind: .thinking, text: String(localized: "Thinking"))
        }
        return nil
    }
}

/// Subtle left-to-right highlight shimmer for live "Thinking" status in the
/// right sidebar. Keeps the text mask fixed at the exact un-offset glyph bounds
/// while sweeping only the highlight gradient band across it.
private struct AgentThinkingLabel: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isAnimating = false

    var body: some View {
        let baseColor = colorScheme == .dark
            ? Color.white.opacity(0.46)
            : Color.black.opacity(0.45)
        let peakColor = colorScheme == .dark
            ? Color.white.opacity(0.96)
            : Color.black.opacity(0.95)

        Text(text)
            .font(.system(size: 11, design: .monospaced))
            .lineLimit(1)
            .truncationMode(.tail)
            .foregroundStyle(baseColor)
            .overlay {
                if !reduceMotion {
                    GeometryReader { proxy in
                        let width = max(proxy.size.width, 1)
                        let bandWidth = max(24, width * 0.45)
                        let startX = -bandWidth
                        let endX = width
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: peakColor, location: 0.5),
                                .init(color: .clear, location: 1),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: bandWidth, height: proxy.size.height)
                        .offset(x: isAnimating ? endX : startX)
                    }
                    .clipped()
                    .mask(alignment: .leading) {
                        Text(text)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .allowsHitTesting(false)
                }
            }
            .task(id: reduceMotion) {
                isAnimating = false
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 1.8).repeatForever(autoreverses: false)) {
                    isAnimating = true
                }
            }
            .onDisappear {
                isAnimating = false
            }
    }
}

/// One session row. Shows the agent's brand icon, session title, user prompt,
/// and live activity/status; tapping opens the conversation in a standalone window.
struct AgentSessionRow: View {
    let record: AgentSessionRecord
    /// Retained for compatibility with callers; agent identity is now conveyed
    /// by `AgentBrandIcon` and included in tooltips.
    var showsSource = false
    /// The directory this session belongs to, used to resume it in the right cwd.
    var directory: URL?
    /// Host window for attaching modal sheets such as the session rename prompt.
    var anchorWindow: NSWindow?
    /// Live hook state for this session when active in any terminal pane.
    var liveSummary: AgentLiveSessionSummary?
    /// True when this row represents the live Current Session card (or a known active session).
    var isActiveSession = false
    /// Renders the row as an elevated card (used for the Current Session section).
    var isHighlightedCard = false
    /// Disable hover state in long scrolling surfaces to avoid enter/exit redraws
    /// as rows pass underneath a stationary pointer.
    var enableHoverHighlight = true
    var initialSearchQuery = ""
    var initialSearchOptions = AgentSessionSearchOptions()
    /// Optional batch-preloaded preview & conversation turn count supplied by
    /// the parent model to avoid spawning per-row background tasks and layout
    /// mutations.
    var preloadedPreview: AgentSessionRowPreview? = nil
    var preloadedTurnCount: Int? = nil
    var skipsPerRowMetadataLoad = false
    var isSelectionMode = false
    var isSelected = false
    var onEnterSelectionMode: (() -> Void)?
    var onToggleSelection: ((Bool) -> Void)?
    var onExitSelectionMode: (() -> Void)?
    var onOpen: ((AgentSessionRecord, String?) -> Void)? = nil
    var onViewInTerminal: (() -> Void)? = nil
    var onDeleted: (() -> Void)?
    @State private var hovering = false
    @State private var confirmDelete = false
    @State private var rowPreview: AgentSessionRowPreview?
    @State private var turnCount = 0
    @State private var isTurnsExpanded = false
    @State private var turnPreviews: [AgentSessionTurnPreview] = []
    @State private var isLoadingTurns = false
    @State private var visibleExpandedTurns = AgentSessionTurnListView.initialPageSize

    private var effectivePreview: AgentSessionRowPreview? {
        rowPreview ?? preloadedPreview
    }

    private var effectiveTurnCount: Int {
        let base = max(turnCount, preloadedTurnCount ?? 0)
        if base == 0, liveSummary?.userPrompt != nil {
            return 1
        }
        return base
    }

    private var displayedPrompt: String? {
        AgentSessionRowPresentation.displayUserPrompt(
            title: record.title,
            titleIsSummary: record.titleIsSummary,
            livePrompt: liveSummary?.userPrompt,
            cachedPrompt: effectivePreview?.userPrompt
        )
    }

    private var liveActivity: AgentSessionRowPresentation.Activity? {
        AgentSessionRowPresentation.activity(
            liveSummary: liveSummary,
            isRunningFallback: record.isRunning
        )
    }

    private var displayedAssistantPreview: String? {
        guard liveActivity == nil else { return nil }
        if let livePreview = AgentSessionPreviewCache.normalizeSingleLine(liveSummary?.assistantPreview) {
            return livePreview
        }
        if record.isSyntheticSessionID {
            return String(localized: "Ready · Click to open visual Agent")
        }
        return effectivePreview?.assistantPreview
    }

    private var hasSubtitleLines: Bool {
        displayedPrompt != nil || liveActivity != nil || displayedAssistantPreview != nil
    }

    private var rowTooltip: String {
        var lines: [String] = []
        lines.append(record.title.isEmpty ? record.shortID : record.title)
        if record.isSyntheticSessionID {
            lines.append(record.source.displayName)
        } else {
            lines.append("\(record.source.displayName) · \(record.shortID)")
        }
        if let prompt = displayedPrompt {
            lines.append(String(format: String(localized: "You: %@"), prompt))
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .top, spacing: 4) {
                Button {
                    if isSelectionMode {
                        let extendRange = NSEvent.modifierFlags.contains(.shift)
                        onToggleSelection?(extendRange)
                    } else if let onOpen {
                        onOpen(record, nil)
                    } else {
                        AgentSessionDetailWindowController.present(
                            record: record,
                            workingDirectory: record.isRemote ? nil : directory?.path,
                            initialSearchQuery: initialSearchQuery,
                            initialSearchOptions: initialSearchOptions,
                            over: NSApp.currentEvent?.window ?? NSApp.keyWindow
                        )
                    }
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        if isSelectionMode {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(isSelected ? AdeckHighlight.foreground : Color.secondary.opacity(0.65))
                                .padding(.top, 2)
                                .transition(.opacity.combined(with: .scale(scale: 0.85)))
                        }

                        AgentBrandIcon(
                            source: record.source.id,
                            size: 18,
                            fallbackColor: record.source.color,
                            status: liveSummary?.status,
                            isRunning: liveSummary == nil && record.isRunning
                        )
                        .padding(.top, 1)

                        VStack(alignment: .leading, spacing: 3) {
                            let isPlaceholderTitle = record.isSyntheticSessionID
                                && !record.titleIsSummary
                                && record.title == String(localized: "New Session")
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(record.title.isEmpty ? record.shortID : record.title)
                                    .font(.system(size: 12, weight: isPlaceholderTitle ? .regular : .medium))
                                    .foregroundStyle(isPlaceholderTitle ? .secondary : .primary)
                                    .lineLimit(hasSubtitleLines ? 1 : 2)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                Text(AgentRelativeTime.string(from: record.lastModified))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                                    .fixedSize()
                            }

                            if let prompt = displayedPrompt {
                                Text(String(format: String(localized: "You: %@"), prompt))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }

                            if let activity = liveActivity {
                                activityLine(activity)
                            } else if let reply = displayedAssistantPreview {
                                Text(reply)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if effectiveTurnCount > 0 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            isTurnsExpanded.toggle()
                        }
                        if isTurnsExpanded {
                            visibleExpandedTurns = AgentSessionTurnListView.initialPageSize
                            loadTurnPreviews()
                        } else {
                            turnPreviews = []
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: isTurnsExpanded ? "chevron.down" : "chevron.right")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text(verbatim: "\(effectiveTurnCount)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                        }
                        .foregroundStyle(
                            isTurnsExpanded
                                ? AdeckHighlight.foreground
                                : Color.secondary
                        )
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill(
                                isTurnsExpanded
                                    ? AdeckHighlight.accent.opacity(0.14)
                                    : Color.secondary.opacity(0.12)
                            )
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(
                        isTurnsExpanded
                            ? String(localized: "Hide conversation turns")
                            : String(localized: "Show conversation turns")
                    )
                    .accessibilityLabel(
                        effectiveTurnCount == 1
                            ? String(localized: "1 turn")
                            : String(format: String(localized: "%lld turns"), Int64(effectiveTurnCount))
                    )
                }
            }
            .padding(.horizontal, isHighlightedCard ? 9 : 8)
            .padding(.vertical, isHighlightedCard ? 8 : 6)
            .background(
                RoundedRectangle(cornerRadius: isHighlightedCard ? 8 : 6, style: .continuous)
                    .fill(rowBackgroundColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: isHighlightedCard ? 8 : 6, style: .continuous)
                    .stroke(rowBorderColor, lineWidth: 1)
            )

            if isTurnsExpanded {
                if isLoadingTurns && turnPreviews.isEmpty {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(String(localized: "Conversation Turns"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 22)
                    .padding(.vertical, 4)
                } else if !turnPreviews.isEmpty {
                    AgentSessionTurnListView(
                        turns: turnPreviews,
                        sessionID: record.id,
                        visibleLimit: $visibleExpandedTurns,
                        onSelect: { turn in
                            if let onOpen {
                                onOpen(record, turn.id)
                            } else {
                                AgentSessionDetailWindowController.present(
                                    record: record,
                                    workingDirectory: record.isRemote ? nil : directory?.path,
                                    initialSearchQuery: initialSearchQuery,
                                    initialSearchOptions: initialSearchOptions,
                                    initialScrollToTurnID: turn.id,
                                    over: NSApp.currentEvent?.window ?? NSApp.keyWindow
                                )
                            }
                        }
                    )
                    .padding(.leading, 14)
                    .padding(.trailing, 4)
                    .padding(.bottom, 4)
                } else {
                    Text(String(localized: "No conversation turns"))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 22)
                        .padding(.vertical, 4)
                }
            }
        }
        .onHover { h in
            guard enableHoverHighlight else {
                hovering = false
                return
            }
            hovering = h
        }
        .help(rowTooltip)
        .onAppear {
            if !skipsPerRowMetadataLoad {
                loadRowPreview()
                probeTurnCount()
            }
            if isTurnsExpanded {
                loadTurnPreviews()
            }
        }
        .onChange(of: record.id) { _, _ in
            isTurnsExpanded = false
            turnPreviews = []
            visibleExpandedTurns = AgentSessionTurnListView.initialPageSize
            rowPreview = nil
            turnCount = 0
            if !skipsPerRowMetadataLoad {
                loadRowPreview()
                probeTurnCount()
            }
        }
        .onChange(of: record.lastModified) { _, _ in
            if !skipsPerRowMetadataLoad {
                loadRowPreview()
                probeTurnCount()
            }
            if isTurnsExpanded {
                loadTurnPreviews()
            }
        }
        .lazyAppKitContextMenu { buildContextMenu() }
        .confirmationDialog(
            "Delete this session transcript?",
            isPresented: $confirmDelete
        ) {
            Button("Delete Transcript", role: .destructive) {
                _ = AgentHistoryBatchOperations.deleteTranscripts(for: [record])
                AgentSessionCustomTitleStore.shared.removeTitle(for: record)
                AgentSessionLaunchProfileStore.shared.removeProfile(for: record)
                onDeleted?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the underlying transcript file on disk. This cannot be undone.")
        }
    }

    private var rowBackgroundColor: Color {
        if isSelectionMode && isSelected {
            return AdeckHighlight.accent.opacity(0.11)
        }
        if isHighlightedCard {
            return hovering ? Color.primary.opacity(0.08) : Color.primary.opacity(0.045)
        }
        return hovering ? Color.secondary.opacity(0.12) : Color.clear
    }

    private var rowBorderColor: Color {
        if isSelectionMode && isSelected {
            return AdeckHighlight.accent.opacity(0.32)
        }
        return isHighlightedCard ? Color.primary.opacity(0.08) : Color.clear
    }

    @ViewBuilder
    private func activityLine(_ activity: AgentSessionRowPresentation.Activity) -> some View {
        let dollarColor: Color = switch activity.kind {
        case .thinking, .tool:
            Color(red: 0.85, green: 0.47, blue: 0.34)
        case .waitingApproval:
            Color(red: 0.96, green: 0.64, blue: 0.22)
        case .waitingQuestion:
            AdeckHighlight.foreground
        case .errored:
            Color(red: 0.95, green: 0.34, blue: 0.32)
        }

        let textColor: Color = switch activity.kind {
        case .thinking:
            .secondary
        case .tool:
            .secondary
        case .waitingApproval:
            Color(red: 0.96, green: 0.64, blue: 0.22)
        case .waitingQuestion:
            AdeckHighlight.foreground
        case .errored:
            Color(red: 0.95, green: 0.34, blue: 0.32)
        }

        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(verbatim: "$")
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(dollarColor)
            if activity.kind == .thinking {
                AgentThinkingLabel(text: activity.text)
            } else {
                Text(activity.text)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Builds the row's context menu lazily on right-click instead of eagerly
    /// during SwiftUI `body` evaluation (which previously scanned all windows
    /// and terminal surfaces for every visible row on every refresh).
    @MainActor
    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let liveSurface = AgentSessionActions.activeSurface(for: record)
        let isCurrentlyActive = isActiveSession || liveSummary != nil || liveSurface != nil
        let hasIdleCurrentTerminal = AgentSessionActions.idleSurface(in: anchorWindow) != nil
        let supportsRemoteOrLocal = !record.isRemote || record.remoteEndpoint != nil
        let resumeCmd = resumeSessionCommand
        let forkCmd = forkSessionCommand

        if let onViewInTerminal {
            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "View in Terminal"),
                symbol: "terminal",
                handler: onViewInTerminal
            ))
            menu.addItem(.separator())
        } else if liveSurface != nil && !isActiveSession {
            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "View in Terminal"),
                symbol: "terminal"
            ) {
                _ = AgentSessionActions.focusLiveSessionInTerminal(
                    agentID: record.source.id,
                    sessionID: record.id,
                    liveSurfaceID: record.boundLiveSurfaceID
                )
            })
            menu.addItem(.separator())
        }

        if let onEnterSelectionMode {
            if isSelectionMode {
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: isSelected
                        ? String(localized: "Deselect")
                        : String(localized: "Select"),
                    symbol: isSelected ? "circle" : "checkmark.circle.fill"
                ) {
                    onToggleSelection?(false)
                })
                if let onExitSelectionMode {
                    menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                        title: String(localized: "Exit Selection"),
                        symbol: "xmark.circle",
                        handler: onExitSelectionMode
                    ))
                }
            } else {
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Select"),
                    symbol: "checkmark.circle",
                    handler: onEnterSelectionMode
                ))
            }
            menu.addItem(.separator())
        }

        if !record.isSyntheticSessionID {
            if !isCurrentlyActive,
               resumeCmd != nil,
               supportsRemoteOrLocal {
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                if hasIdleCurrentTerminal {
                    submenu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                        title: String(localized: "Resume in Current Terminal"),
                        symbol: "terminal"
                    ) {
                        resume(target: .currentTerminal)
                    })
                }
                submenu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Resume in New Terminal"),
                    symbol: "plus.square.on.square"
                ) {
                    resume(target: .newTerminal)
                })
                submenu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Visual Resume"),
                    symbol: "sparkles"
                ) {
                    resume(target: .visual)
                })
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeSubmenuItem(
                    title: String(localized: "Resume"),
                    symbol: "arrow.counterclockwise",
                    submenu: submenu
                ))
            }

            if forkCmd != nil, supportsRemoteOrLocal {
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                if hasIdleCurrentTerminal {
                    submenu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                        title: String(localized: "Fork in Current Terminal"),
                        symbol: "terminal"
                    ) {
                        fork(target: .currentTerminal)
                    })
                }
                submenu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Fork in New Terminal"),
                    symbol: "plus.square.on.square"
                ) {
                    fork(target: .newTerminal)
                })
                submenu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Visual Fork"),
                    symbol: "sparkles"
                ) {
                    fork(target: .visual)
                })
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeSubmenuItem(
                    title: String(localized: "Fork Session"),
                    symbol: "arrow.triangle.branch",
                    submenu: submenu
                ))
            }

            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Rename..."),
                symbol: "pencil"
            ) {
                AgentSessionRenameAlert.prompt(
                    for: record,
                    anchorWindow: anchorWindow
                )
            })

            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Export as Markdown…"),
                symbol: "square.and.arrow.up"
            ) {
                AgentHistoryBatchOperations.exportMarkdown(for: [record]) { _ in }
            })

            if !record.isRemote,
               AgentHistoryBatchOperations.candidateFilePath(for: record.transcriptPath) != nil {
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Reveal Transcript in Finder"),
                    symbol: "folder"
                ) {
                    if let transcriptURL = AgentHistoryBatchOperations.resolvedFileURL(for: record.transcriptPath) {
                        NSWorkspace.shared.activateFileViewerSelecting([transcriptURL])
                    }
                })
            }

            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Copy Session ID"),
                symbol: "doc.on.doc"
            ) {
                AgentSessionActions.copySessionID(record.id)
            })

            if resumeCmd != nil {
                menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                    title: String(localized: "Copy Resume Command"),
                    symbol: "terminal"
                ) {
                    AgentSessionActions.copyResumeCommand(for: record)
                })
            }
        }

        if let cwd = directory?.path(percentEncoded: false), !cwd.isEmpty {
            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Copy Working Directory"),
                symbol: "folder.badge.gearshape"
            ) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(cwd, forType: .string)
            })
        }

        if !isCurrentlyActive && AgentHistoryBatchOperations.canDeleteSession(record) {
            menu.addItem(.separator())
            menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
                title: String(localized: "Delete Transcript"),
                symbol: "trash"
            ) {
                confirmDelete = true
            })
        }

        return menu
    }

    private func loadRowPreview() {
        guard liveSummary?.userPrompt == nil else { return }
        let record = record
        guard !record.isRemote, !record.transcriptPath.isEmpty else { return }
        Task.detached(priority: .utility) {
            let preview = AgentSessionPreviewCache.shared.preview(for: record)
            await MainActor.run {
                guard self.record.id == record.id else { return }
                rowPreview = preview.isEmpty ? nil : preview
            }
        }
    }

    private func probeTurnCount() {
        let record = record
        guard !record.isRemote, !record.transcriptPath.isEmpty else { return }
        Task.detached(priority: .utility) {
            let count = AgentSessionTurnCache.quickCount(for: record)
            await MainActor.run {
                guard self.record.id == record.id else { return }
                turnCount = count
            }
        }
    }

    private func loadTurnPreviews() {
        let record = record
        isLoadingTurns = true
        Task.detached(priority: .utility) {
            let previews = AgentSessionTurnCache.turnPreviews(for: record)
            await MainActor.run {
                guard self.record.id == record.id else { return }
                if isTurnsExpanded {
                    turnPreviews = previews
                }
                if !previews.isEmpty {
                    turnCount = previews.count
                }
                isLoadingTurns = false
            }
        }
    }

    /// The agent's command to resume *this specific session* by id, built from
    /// the `resumeSessionCommand` template (e.g. `claude --resume {{sessionId}}`).
    /// Nil when the agent's CLI can't resume a session by id.
    private var resumeSessionCommand: String? {
        AgentResumeCommand.command(agentID: record.source.id, sessionID: record.id)
    }

    /// The agent's command to fork *this specific session* into a new thread.
    /// Nil when the agent's CLI can't fork a session by id.
    private var forkSessionCommand: String? {
        AgentResumeCommand.forkCommand(agentID: record.source.id, sessionID: record.id)
    }

    private func resume(target: AgentSessionLaunchTarget) {
        AgentSessionActions.resumeSession(
            record,
            workingDirectory: record.isRemote ? record.remoteEndpoint?.remotePath : directory?.path,
            target: target,
            anchorWindow: anchorWindow
        )
    }

    private func fork(target: AgentSessionLaunchTarget) {
        AgentSessionActions.forkSession(
            record,
            workingDirectory: record.isRemote ? record.remoteEndpoint?.remotePath : directory?.path,
            target: target,
            anchorWindow: anchorWindow
        )
    }
}

/// Compact inline preview list of a session's conversation turns shown beneath
/// an expanded `AgentSessionRow` in the sidebar.
struct AgentSessionTurnListView: View {
    static let initialPageSize = 12
    static let pageIncrement = 20

    /// Displays conversation turns newest-first so the most recent prompt is
    /// immediately visible at the top when expanding a history session row.
    static func displayOrdered(_ turns: [AgentSessionTurnPreview]) -> [AgentSessionTurnPreview] {
        Array(turns.reversed())
    }

    let turns: [AgentSessionTurnPreview]
    let sessionID: String
    @Binding var visibleLimit: Int
    let onSelect: (AgentSessionTurnPreview) -> Void

    var body: some View {
        let ordered = Self.displayOrdered(turns)
        let displayed = Array(ordered.prefix(visibleLimit))
        let remaining = max(0, ordered.count - displayed.count)

        HStack(alignment: .top, spacing: 6) {
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1.5)
                .padding(.vertical, 3)

            VStack(alignment: .leading, spacing: 1) {
                ForEach(displayed) { turn in
                    AgentSessionTurnPreviewRow(
                        turn: turn,
                        sessionID: sessionID,
                        onSelect: { onSelect(turn) }
                    )
                }

                if remaining > 0 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            visibleLimit += Self.pageIncrement
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                            Text(
                                String(
                                    format: String(localized: "Show %lld more turns"),
                                    Int64(remaining)
                                )
                            )
                            .font(.system(size: 10.5, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button(String(localized: "Show All")) {
                            withAnimation(.easeInOut(duration: 0.14)) {
                                visibleLimit = turns.count
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 2)
    }
}

private struct AgentSessionTurnPreviewRow: View {
    let turn: AgentSessionTurnPreview
    let sessionID: String
    let onSelect: () -> Void

    @State private var hovering = false

    private var tooltipText: String {
        var lines: [String] = []
        if let ts = turn.timestamp {
            lines.append("#\(turn.ordinal) · \(AgentRelativeTime.string(from: ts))")
        } else {
            lines.append("#\(turn.ordinal)")
        }
        let body = turn.fullPrompt ?? turn.prompt
        if body.count > 400 {
            lines.append(String(body.prefix(400)) + "…")
        } else {
            lines.append(body)
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(verbatim: "#\(turn.ordinal)")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .frame(minWidth: 18, alignment: .trailing)

                Text(turn.prompt)
                    .font(.system(size: 11))
                    .foregroundStyle(hovering ? Color.primary : Color.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(hovering ? Color.secondary.opacity(0.12) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(tooltipText)
        .contextMenu {
            Button {
                onSelect()
            } label: {
                Label(
                    String(localized: "Open in Session Detail"),
                    systemImage: "arrow.up.right.square"
                )
            }
            Button {
                AgentSessionClipboard.copy(turn.fullPrompt ?? turn.prompt)
            } label: {
                Label(
                    String(localized: "Copy Prompt"),
                    systemImage: "doc.on.doc"
                )
            }
            Divider()
            Button {
                AgentSessionActions.copySessionID(sessionID)
            } label: {
                Label(
                    String(localized: "Copy Session ID"),
                    systemImage: "number"
                )
            }
        }
    }
}

enum AgentRelativeTime {
    private static let formatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    static func string(from date: Date, relativeTo now: Date = Date()) -> String {
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 5 {
            return String(localized: "Just now")
        }
        return formatter.localizedString(for: date, relativeTo: now)
    }
}
