#if os(macOS)
import AppKit
import Combine
import AdeckHUD
import CryptoKit
import GhosttyKit
import OSLog
import SwiftUI

enum RemoteTerminalResizePolicy: String, Equatable, Sendable {
    case preserveDesktop = "preserve_desktop"
    case fitMobile = "fit_mobile"

    static func parse(_ raw: String?) -> RemoteTerminalResizePolicy {
        guard let raw, let parsed = RemoteTerminalResizePolicy(rawValue: raw) else {
            return .fitMobile
        }
        return parsed
    }
}

/// Resolves a clean, disambiguated terminal title for remote mobile lists
/// without leaking Ghostty's `"👻"` placeholder, truncated raw `/Users/...`
/// paths, or bare `user@host` shell defaults.
///
/// Backed by the single cross-platform Rust implementation in
/// `adeck-protocol::remote_title` via `AdeckDeskCore`.
enum RemoteTerminalTitleResolver {
    static func resolve(
        titleOverride: String?,
        agentTitle: String?,
        surfaceTitle: String,
        workingDirectory: String?,
        remoteHost: String?,
        fallbackTitle: String = String(localized: "Terminal")
    ) -> String {
        let rawPtr: UnsafeMutablePointer<CChar>? = withOptionalCString(titleOverride) { overridePtr in
            withOptionalCString(agentTitle) { agentPtr in
                surfaceTitle.withCString { surfacePtr in
                    withOptionalCString(workingDirectory) { cwdPtr in
                        withOptionalCString(remoteHost) { hostPtr in
                            fallbackTitle.withCString { fallbackPtr in
                                adeck_desk_remote_resolve_terminal_title(
                                    overridePtr,
                                    agentPtr,
                                    surfacePtr,
                                    cwdPtr,
                                    hostPtr,
                                    fallbackPtr
                                )
                            }
                        }
                    }
                }
            }
        }
        guard let rawPtr else { return fallbackTitle }
        defer { adeck_desk_string_free(rawPtr) }
        return String(cString: rawPtr)
    }

    private static func withOptionalCString<R>(
        _ value: String?,
        _ body: (UnsafePointer<CChar>?) -> R
    ) -> R {
        guard let value else { return body(nil) }
        return value.withCString { body($0) }
    }
}

struct RemoteTerminalStreamFrame: Equatable, Sendable {
    let kind: String
    let streamToken: String
    let seq: Int
    let data: Data
    let cols: Int
    let rows: Int

    var payload: [String: Any] {
        [
            "type": kind,
            "data": data.base64EncodedString(),
            "cols": cols,
            "rows": rows,
            "seq": seq,
            "stream_token": streamToken,
        ]
    }
}

struct RemoteTerminalStreamBuffer: Equatable, Sendable {
    enum ResumeDecision: Equatable, Sendable {
        case resumed([RemoteTerminalStreamFrame])
        case needsSnapshot
    }

    static let defaultMaxFrames = 64
    static let defaultMaxBytes = 256 * 1024

    let maxFrames: Int
    let maxBytes: Int
    private(set) var streamToken: String
    private(set) var latestSeq: Int = 0
    private(set) var baselineSeq: Int = 0
    private(set) var lastCols: Int = 0
    private(set) var lastRows: Int = 0
    private(set) var lastSnapshot: RemoteTerminalStreamFrame?
    private var lastFrameDigest: Data?
    private var history: [RemoteTerminalStreamFrame] = []
    private var historyBytes: Int = 0

    init(
        streamToken: String = UUID().uuidString.lowercased(),
        maxFrames: Int = defaultMaxFrames,
        maxBytes: Int = defaultMaxBytes
    ) {
        self.streamToken = streamToken
        self.maxFrames = max(1, maxFrames)
        self.maxBytes = max(1024, maxBytes)
    }

    private static func digest(kind: String, cols: Int, rows: Int, data: Data) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data(kind.utf8))
        hasher.update(data: Data(":\(cols)x\(rows):".utf8))
        hasher.update(data: data)
        return Data(hasher.finalize())
    }

    @discardableResult
    mutating func recordSnapshot(data: Data, cols: Int, rows: Int) -> RemoteTerminalStreamFrame {
        latestSeq += 1
        baselineSeq = latestSeq
        lastCols = cols
        lastRows = rows
        history.removeAll(keepingCapacity: true)
        historyBytes = 0
        let frame = RemoteTerminalStreamFrame(
            kind: "snapshot",
            streamToken: streamToken,
            seq: latestSeq,
            data: data,
            cols: cols,
            rows: rows
        )
        lastSnapshot = frame
        lastFrameDigest = Self.digest(kind: "snapshot", cols: cols, rows: rows, data: data)
        return frame
    }

    /// Records a delta frame and returns it, or `nil` when the payload and
    /// dimensions are byte-for-byte identical to the previous frame.
    @discardableResult
    mutating func recordDelta(data: Data, cols: Int, rows: Int) -> RemoteTerminalStreamFrame? {
        let digest = Self.digest(kind: "delta", cols: cols, rows: rows, data: data)
        if digest == lastFrameDigest, cols == lastCols, rows == lastRows {
            return nil
        }
        latestSeq += 1
        lastCols = cols
        lastRows = rows
        lastFrameDigest = digest
        let frame = RemoteTerminalStreamFrame(
            kind: "delta",
            streamToken: streamToken,
            seq: latestSeq,
            data: data,
            cols: cols,
            rows: rows
        )
        history.append(frame)
        historyBytes += data.count
        while history.count > maxFrames || (history.count > 1 && historyBytes > maxBytes) {
            let removed = history.removeFirst()
            historyBytes = max(0, historyBytes - removed.data.count)
        }
        return frame
    }

    func evaluateResume(streamToken clientToken: String, lastSeq clientSeq: Int) -> ResumeDecision {
        guard !clientToken.isEmpty,
              clientToken == streamToken,
              baselineSeq > 0,
              clientSeq >= baselineSeq,
              clientSeq <= latestSeq else {
            return .needsSnapshot
        }
        if clientSeq == latestSeq {
            return .resumed([])
        }
        let neededFirst = clientSeq + 1
        guard let firstBuffered = history.first?.seq,
              let lastBuffered = history.last?.seq,
              neededFirst >= firstBuffered,
              lastBuffered == latestSeq else {
            return .needsSnapshot
        }
        let missed = history.filter { $0.seq >= neededFirst }
        guard missed.count == (latestSeq - clientSeq),
              missed.first?.seq == neededFirst,
              missed.last?.seq == latestSeq else {
            return .needsSnapshot
        }
        return .resumed(missed)
    }

    func frames(after seq: Int) -> [RemoteTerminalStreamFrame]? {
        switch evaluateResume(streamToken: streamToken, lastSeq: seq) {
        case .resumed(let missed): return missed
        case .needsSnapshot: return nil
        }
    }
}

struct RemoteAgentSkill: Equatable, Sendable {
    let name: String
    let description: String
    let scope: String
    let workspace: String?

    var dictionary: [String: Any] {
        var value: [String: Any] = [
            "name": name,
            "description": description,
            "scope": scope,
        ]
        if let workspace { value["workspace"] = workspace }
        return value
    }
}

struct RemoteAgentSnapshotRevision: Equatable {
    private(set) var value = 0

    @discardableResult
    mutating func advance(upstreamRevision: Int? = nil) -> Int {
        value = max(value + 1, upstreamRevision ?? 0)
        return value
    }
}

enum RemoteAgentCatalog {
    static func enriching(
        _ catalog: [String: Any],
        commonProjectDirectories: [AgentCommonProjectDirectory],
        skills: [RemoteAgentSkill] = [],
        quickCommands: [RemoteQuickCommand] = []
    ) -> [String: Any] {
        var enriched = catalog
        enriched["common_project_directories"] = commonProjectDirectories.map {
            ["path": $0.path, "run_count": $0.runCount]
        }
        enriched["skills"] = skills.map(\.dictionary)
        enriched["quick_commands"] = quickCommands.map(\.dictionary)
        return enriched
    }
}

enum RemoteImageAttachment {
    static let maximumBytes = 200_000
    static let maximumUploadedFileBytes: Int64 = 50 * 1024 * 1024 // 50 MiB
    static let maximumTotalBytes: Int64 = 1_073_741_824 // 1 GB

    static func allowedRootDirectories(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        [
            rootDirectory(homeDirectory: homeDirectory, isDebug: false),
            rootDirectory(homeDirectory: homeDirectory, isDebug: true),
        ]
    }

    static func validateUploadedPath(
        _ rawPath: String,
        fileManager: FileManager = .default,
        allowedRoots: [URL]? = nil
    ) -> URL? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.hasPrefix("/"), !trimmed.contains("\0") else { return nil }
        let candidate = URL(fileURLWithPath: trimmed)
        guard let values = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              let size = values.fileSize,
              size > 0,
              Int64(size) <= maximumUploadedFileBytes else {
            return nil
        }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        let roots = allowedRoots ?? allowedRootDirectories()
        let allowed = roots.contains { root in
            let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
            let prefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
            return resolved.path.hasPrefix(prefix)
        }
        return allowed ? resolved : nil
    }

    static func formattedAttachmentLine(for url: URL, mediaType: String?) -> String {
        let mime = (mediaType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ext = url.pathExtension.lowercased()
        let isVideo = mime.hasPrefix("video/")
            || ["mp4", "mov", "m4v", "mkv", "avi", "webm", "3gp"].contains(ext)
        let isImage = !isVideo && (mime.hasPrefix("image/")
            || ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif"].contains(ext))
        if isVideo {
            return "Attached video: \(url.path)"
        } else if isImage {
            return String(format: String(localized: "Attached image: %@"), url.path)
        } else {
            return "Attached file: \(url.path)"
        }
    }

    static func rootDirectory(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        isDebug: Bool = {
            #if DEBUG
            return true
            #else
            return false
            #endif
        }()
    ) -> URL {
        let folderName = isDebug ? "attachments-debug" : "attachments"
        return homeDirectory
            .appendingPathComponent(".adeck", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent("remote", isDirectory: true)
    }

    static func monthBucket(for date: Date = Date(), calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month], from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        return String(format: "%04d-%02d", year, month)
    }

    static func storageDirectory(
        date: Date = Date(),
        rootDirectory: URL? = nil,
        calendar: Calendar = .current
    ) -> URL {
        let root = rootDirectory ?? Self.rootDirectory()
        return root.appendingPathComponent(monthBucket(for: date, calendar: calendar), isDirectory: true)
    }

    static func materialize(
        _ value: Any,
        fileManager: FileManager = .default,
        rootDirectory: URL? = nil,
        directory: URL? = nil,
        now: Date = Date(),
        maximumTotalBytes: Int64 = maximumTotalBytes
    ) -> URL? {
        guard let attachment = value as? [String: Any],
              attachment["media_type"] as? String == "image/jpeg",
              let encoded = attachment["data"] as? String,
              let data = Data(base64Encoded: encoded),
              !data.isEmpty,
              data.count <= maximumBytes,
              data.starts(with: [0xFF, 0xD8, 0xFF]) else { return nil }
        let resolvedRoot = rootDirectory ?? directory?.deletingLastPathComponent() ?? Self.rootDirectory()
        let resolvedDirectory = directory ?? storageDirectory(date: now, rootDirectory: resolvedRoot)
        do {
            try fileManager.createDirectory(
                at: resolvedRoot,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: resolvedRoot.path)
            try fileManager.createDirectory(
                at: resolvedDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: resolvedDirectory.path)
            let url = resolvedDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("jpg")
            try data.write(to: url, options: [.atomic])
            try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            pruneToTotalSizeLimit(
                in: resolvedRoot,
                fileManager: fileManager,
                maximumTotalBytes: maximumTotalBytes,
                preservingURL: url
            )
            return url
        } catch {
            return nil
        }
    }

    /// Extracts `attachment` / `attachments` from a remote agent action payload,
    /// materializes each JPEG on disk, and appends localized file path lines to
    /// `textKey` (`"text"` for `send_message`, `"task"` for `launch`).
    /// Returns `nil` (removing any already-written temp files) if any supplied
    /// attachment fails validation or materialization.
    static func applyingAttachments(
        to payload: [String: Any],
        textKey: String,
        fileManager: FileManager = .default,
        rootDirectory: URL? = nil,
        directory: URL? = nil,
        now: Date = Date()
    ) -> (payload: [String: Any], attachmentPaths: [String])? {
        var updated = payload
        var rawAttachments: [Any] = []
        if let single = updated.removeValue(forKey: "attachment") {
            rawAttachments.append(single)
        }
        if let rawMulti = updated.removeValue(forKey: "attachments") {
            guard let multi = rawMulti as? [Any] else { return nil }
            rawAttachments.append(contentsOf: multi.prefix(6))
        }
        guard !rawAttachments.isEmpty else { return (updated, []) }
        var writtenURLs: [URL] = []
        var allURLs: [URL] = []
        var attachmentLines: [String] = []
        for raw in rawAttachments {
            if let dict = raw as? [String: Any],
               let rawPath = dict["path"] as? String,
               dict["data"] == nil {
                var roots = allowedRootDirectories()
                if let rootDirectory { roots.append(rootDirectory) }
                if let directory { roots.append(directory.deletingLastPathComponent()) }
                guard let validated = validateUploadedPath(
                    rawPath,
                    fileManager: fileManager,
                    allowedRoots: roots
                ) else {
                    for written in writtenURLs {
                        try? fileManager.removeItem(at: written)
                    }
                    return nil
                }
                allURLs.append(validated)
                attachmentLines.append(
                    formattedAttachmentLine(for: validated, mediaType: dict["media_type"] as? String)
                )
                continue
            }
            guard let url = materialize(
                raw,
                fileManager: fileManager,
                rootDirectory: rootDirectory,
                directory: directory,
                now: now
            ) else {
                for written in writtenURLs {
                    try? fileManager.removeItem(at: written)
                }
                return nil
            }
            writtenURLs.append(url)
            allURLs.append(url)
            attachmentLines.append(
                String(
                    format: String(localized: "Attached image: %@"),
                    url.path
                )
            )
        }
        let existingText = updated[textKey] as? String ?? ""
        updated[textKey] = ([existingText] + attachmentLines)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
        return (updated, allURLs.map(\.path))
    }

    private static func pruneToTotalSizeLimit(
        in rootDirectory: URL,
        fileManager: FileManager,
        maximumTotalBytes: Int64,
        preservingURL: URL
    ) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = fileManager.enumerator(
            at: rootDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return }

        struct StoredFile {
            let url: URL
            let size: Int64
            let modified: Date
        }

        var files: [StoredFile] = []
        var totalBytes: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension.lowercased() != "part",
                  let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate ?? .distantPast
            totalBytes += size
            files.append(StoredFile(url: fileURL, size: size, modified: modified))
        }

        guard totalBytes > maximumTotalBytes else { return }
        let preservedPath = preservingURL.standardizedFileURL.path
        let candidates = files
            .filter { $0.url.standardizedFileURL.path != preservedPath }
            .sorted { $0.modified < $1.modified }

        var touchedDirs = Set<URL>()
        for entry in candidates {
            guard totalBytes > maximumTotalBytes else { break }
            if (try? fileManager.removeItem(at: entry.url)) != nil {
                totalBytes -= entry.size
                touchedDirs.insert(entry.url.deletingLastPathComponent())
            }
        }

        // Remove empty legacy YYYY-MM folders after eviction.
        let rootPath = rootDirectory.standardizedFileURL.path
        for dir in touchedDirs where dir.standardizedFileURL.path != rootPath {
            let remaining = (try? fileManager.contentsOfDirectory(atPath: dir.path)) ?? []
            if remaining.isEmpty {
                try? fileManager.removeItem(at: dir)
            }
        }
    }
}

struct RemoteDirectoryEntry: Equatable, Sendable {
    let name: String
    let path: String
    let hidden: Bool
}

struct RemoteDirectoryListing: Equatable, Sendable {
    let path: String
    let parentPath: String?
    let entries: [RemoteDirectoryEntry]
}

enum RemoteDirectoryBrowseResult: Equatable, Sendable {
    case success(RemoteDirectoryListing)
    case failure(String)
}

enum RemoteDirectoryBrowser {
    static let maximumEntries = 500
    private static let maximumPathBytes = 4_096
    private static let maximumNameBytes = 255

    static func browse(path suppliedPath: String?, includeHidden: Bool) -> RemoteDirectoryBrowseResult {
        let fileManager = FileManager.default
        let rawPath = suppliedPath ?? fileManager.homeDirectoryForCurrentUser.path
        guard !rawPath.isEmpty,
              rawPath.hasPrefix("/"),
              !rawPath.contains("\0"),
              rawPath.utf8.count <= maximumPathBytes else {
            return .failure("invalid_directory_path")
        }

        let directory = URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory) else {
            return .failure("directory_not_found")
        }
        guard isDirectory.boolValue else {
            return .failure("invalid_directory_path")
        }

        let resourceKeys: Set<URLResourceKey> = [.isDirectoryKey, .isHiddenKey, .nameKey]
        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: Array(resourceKeys),
                options: []
            )
        } catch {
            return .failure("directory_unreadable")
        }

        let entries = children.compactMap { child -> RemoteDirectoryEntry? in
            guard !Task.isCancelled,
                  let values = try? child.resourceValues(forKeys: resourceKeys),
                  values.isDirectory == true else { return nil }
            let name = values.name ?? child.lastPathComponent
            let path = child.standardizedFileURL.path
            let hidden = values.isHidden == true || name.hasPrefix(".")
            guard includeHidden || !hidden,
                  !name.isEmpty,
                  name.utf8.count <= maximumNameBytes,
                  path.utf8.count <= maximumPathBytes else { return nil }
            return RemoteDirectoryEntry(name: name, path: path, hidden: hidden)
        }.sorted { lhs, rhs in
            let comparison = lhs.name.compare(rhs.name, options: [.caseInsensitive, .literal])
            return comparison == .orderedSame ? lhs.name < rhs.name : comparison == .orderedAscending
        }

        let parentPath = directory.path == "/"
            ? nil
            : directory.deletingLastPathComponent().path
        return .success(RemoteDirectoryListing(
            path: directory.path,
            parentPath: parentPath,
            entries: Array(entries.prefix(maximumEntries))
        ))
    }
}

@MainActor
final class RemoteAccessController: ObservableObject {
    static let shared = RemoteAccessController()
    private static let standaloneModeKey = "remote.standaloneMode"
    private static let standaloneServerKey = "remote.standaloneServer"
    private static var isCloudAccountAvailable: Bool {
        CloudExtensionBootstrap.registerIfAvailable()
        return CloudAccountExtensionRegistry.shared.isCloudAccountAvailable
    }
    private static var defaultCloudServerURL: String? {
        CloudExtensionBootstrap.registerIfAvailable()
        return CloudAccountExtensionRegistry.shared.service.defaultCloudServerURL
    }
    private static func isCloudServer(_ value: String) -> Bool {
        CloudExtensionBootstrap.registerIfAvailable()
        return CloudAccountExtensionRegistry.shared.service.isCloudServer(value)
    }
    private static func initialStandaloneMode() -> Bool {
        !isCloudAccountAvailable || UserDefaults.standard.bool(forKey: standaloneModeKey)
    }
    private static func initialServer() -> String {
        if initialStandaloneMode() {
            if let standalone = UserDefaults.standard.string(forKey: standaloneServerKey),
               !standalone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return standalone
            }
            if let saved = UserDefaults.standard.string(forKey: "remote.server") {
                let migrated = migratedServer(saved)
                if !isCloudServer(migrated) {
                    return migrated
                }
            }
            return ""
        }
        if let saved = UserDefaults.standard.string(forKey: "remote.server"),
           !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return migratedServer(saved)
        }
        return defaultCloudServerURL ?? ""
    }
    static func defaultHostName() -> String {
        let baseName = Host.current().localizedName ?? "Mac"
        #if DEBUG
        return "\(baseName) (Debug)"
        #else
        return baseName
        #endif
    }
    private static let deviceLabelKey = "remote.deviceLabel"
    private static let deviceLabelPendingSyncKey = "remote.deviceLabelPendingSync"
    @Published private var server = RemoteAccessController.initialServer()
    @Published private(set) var standaloneMode = RemoteAccessController.initialStandaloneMode()
    @Published private(set) var registrationEnabled = true
    @Published private(set) var username = ""
    @Published private(set) var signedIn = false
    @Published private(set) var connected = false
    @Published private(set) var isMobileProcessing = false
    @Published private(set) var deviceLabel = UserDefaults.standard.string(forKey: "remote.deviceLabel") ?? ""
    @Published private(set) var defaultDeviceName = RemoteAccessController.defaultHostName()
    @Published private(set) var email: String?
    @Published private(set) var emailVerified = false
    @Published private(set) var hasPassword = false
    @Published private(set) var accountNeedsAttention = false
    @Published private(set) var activeSessions: [RemoteAccountSession] = []
    @Published private(set) var isLoadingAccountDetails = false
    @Published private(set) var accountDetailsError: String?
    @Published var enabled = UserDefaults.standard.bool(forKey: "remote.enabled")
    @Published var error: String?
    private var currentAuthSessionID = ""
    private var currentUserID = ""
    private var api: RemoteAPI?

    var currentServerURLString: String { server }

    private var effectiveDeviceName: String {
        let trimmedLabel = deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedLabel.isEmpty ? defaultDeviceName : trimmedLabel
    }

    func makeCloudLoginContext(
        language: String = AdeckAppLanguage.loadAndMigrate().rawValue
    ) -> MacCloudLoginContext {
        MacCloudLoginContext(
            serverURL: server,
            deviceName: effectiveDeviceName,
            language: language,
            completeSignIn: { [weak self] session in
                await self?.activateExternalSession(session)
            }
        )
    }

    func currentAccountSessionContext(
        language: String = AdeckAppLanguage.loadAndMigrate().rawValue
    ) -> MacCloudAccountSessionContext? {
        guard signedIn, let token = api?.token, !token.isEmpty else {
            return nil
        }
        return MacCloudAccountSessionContext(
            server: server,
            token: token,
            authSessionID: currentAuthSessionID,
            userID: currentUserID,
            username: username,
            email: email,
            emailVerified: emailVerified,
            language: language
        )
    }
    var adeckDaemonTransportAllowed: Bool {
        Self.isBotsTransportAllowed(
            hasAPI: api != nil,
            botsEnabled: ExperimentalFeaturesSettings.isAdeckDaemonEnabled()
        )
    }

    static func isBotsTransportAllowed(hasAPI: Bool, botsEnabled: Bool) -> Bool {
        hasAPI && botsEnabled
    }

    static func advertisedCapabilities(botsEnabled: Bool) -> [String] {
        var capabilities = [
            "files_v1",
            "agent_detail_v1",
            "e2ee_splice_v2",
            "e2ee_p2p_v2",
            "device_p2p_v1",
            "device_e2ee_v2",
        ]
        if botsEnabled {
            capabilities.append(contentsOf: ["bots_v1", "adeck_daemon_v1"])
        }
        return capabilities
    }
    struct AuthenticatedCloudVaultContext {
        let api: RemoteAPI
        let serverURL: String
        let token: String
        let username: String
        let deviceID: String
        let deviceName: String
    }

    /// Reuses the active Adeck Cloud session for Personal AI Vault sync without duplicate sign-in.
    var authenticatedVaultContext: AuthenticatedCloudVaultContext? {
        guard signedIn, let api, let token = api.token, !token.isEmpty else {
            return nil
        }
        let resolvedName = deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? defaultDeviceName
            : deviceLabel
        return AuthenticatedCloudVaultContext(
            api: api,
            serverURL: api.baseURL.absoluteString,
            token: token,
            username: username,
            deviceID: deviceID ?? resolvedName,
            deviceName: resolvedName
        )
    }

    /// True whenever authenticated REST calls for remote Leader conversations can
    /// succeed, independent of transient WebSocket disconnects.
    var isAdeckDaemonHTTPAvailable: Bool {
        signedIn && api != nil && deviceID != nil && adeckDaemonTransportAllowed
    }
    private let providerBridge = AdeckDaemonProviderBridge()
    private var terminalObservers: [NSObjectProtocol] = []
    private var publishTask: Task<Void, Never>?
    private var framePublishTask: Task<Void, Never>?
    private var mobileCommandPulseTask: Task<Void, Never>?
    private var activeMobileCommandCount = 0
    private var activeMobileAdeckDaemonRunIDs: Set<String> = []
    private var inFlightLocalAdeckDaemonSubmissions = 0
    private var locallySubmittedRunIDs: Set<String> = []
    private var mobilePulseActive = false
    private var agentSnapshotRevision = RemoteAgentSnapshotRevision()
    private var agentItems: [[String: Any]] = []
    private var agentPrompts: [[String: Any]] = []
    private var agentCatalog: [String: Any] = [
        "agents": [],
        "workspaces": [],
        "common_project_directories": [],
        "skills": [],
    ]
    private var commonProjectDirectories: [AgentCommonProjectDirectory] = []
    private var commonProjectDirectoriesTask: Task<Void, Never>?
    private var commonProjectDirectoriesLoadedAt: Date?
    private var deviceID: String?
    @Published private(set) var hostE2EEFingerprint: String?
    var adeckDaemonRevision: Int { agentSnapshotRevision.value }
    var adeckDaemonItems: [[String: Any]] { agentItems }
    var adeckDaemonPrompts: [[String: Any]] { agentPrompts }
    var adeckDaemonCatalogSnapshot: [String: Any] { agentCatalog }
    private var attachments: [String: Attachment] = [:]

    func isTerminalControlledByMobile(_ terminalID: String) -> Bool {
        attachments.values.contains { $0.terminalID == terminalID }
    }
    private var surfaceStreams: [String: RemoteTerminalStreamBuffer] = [:]
    private var surfaceIdleTimers: [String: Task<Void, Never>] = [:]
    private var pendingSkillScans: Set<String> = []
    private struct CachedAgentDetailPayload {
        let loadedAt: Date
        let detailJSONData: Data
    }
    private var agentDetailCache: [String: CachedAgentDetailPayload] = [:]
    private var inFlightAgentDetailTasks: [String: Task<Data?, Never>] = [:]
    private var commandResults: [String: [String: Any]] = [:]
    private var settingsCancellables: Set<AnyCancellable> = []
    private var daemonAuthStreamTask: Task<Void, Never>?
    private var daemonAuthObservers: [NSObjectProtocol] = []
    private var daemonAuthCancellables: Set<AnyCancellable> = []
    private var experimentalFeatureObserver: NSObjectProtocol?
    private var lastAdvertisedBotsEnabled: Bool?
    private var lastDaemonAuthEventSeq: Int64 = 0
    private var isAuthMutationInFlight = false
    private var didMigrateE2EEKeypairToDaemon = false
    private var hasResolvedDaemonInstallationID: Bool = {
        let existing = UserDefaults.standard.string(forKey: "remote.installation")?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !existing.isEmpty
    }()
    private var daemonActiveProcessing = 0
    private struct Credential: Codable { let server: String; let login: RemoteLogin }
    private final class Attachment {
        let generation = UUID()
        let terminalID: String
        var ready = false
        var needsInitialSync = true
        var lastSentSeq = 0
        var ackedSeq = 0
        var originalSize: ghostty_surface_size_s?
        var resizeTask: Task<Void, Never>?
        var initialSyncTask: Task<Void, Never>?
        init(_ terminalID: String) { self.terminalID = terminalID }
    }

    func start() {
        startProviderBridge()
        observeTerminalLifecycle()
        observeExperimentalFeatures()
        startDaemonAuthObserver()
        // Keep credential file I/O off the main thread during launch, then align
        // with AdeckDaemon as the single source of truth for cloud authentication.
        Task.detached(priority: .utility) {
            let data = RemoteCredentialStore.read()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.restoreCredential(data)
                Task { @MainActor [weak self] in
                    await self?.syncAuthFromAdeckDaemon(
                        allowLegacyMigration: true,
                        ensureDaemon: true
                    )
                }
            }
        }
    }

    private func restoreCredential(_ data: Data?) {
        // A login that finished while the read was in flight wins.
        guard !signedIn else { return }
        if let data, let credential = try? JSONDecoder().decode(Credential.self, from: data),
           let url = try? RemoteAPI.serverURL(Self.migratedServer(credential.server)) {
            let normalized = url.absoluteString
            let isManagedCloud = Self.isCloudServer(normalized)
            if !Self.isCloudAccountAvailable && isManagedCloud {
                return
            }
            server = normalized
            username = credential.login.user.username
            email = credential.login.user.email
            emailVerified = credential.login.user.email_verified ?? false
            currentAuthSessionID = credential.login.auth_session_id
            currentUserID = credential.login.user.id
            signedIn = true
            api = RemoteAPI(baseURL: url, token: credential.login.token)
            UserDefaults.standard.set(normalized, forKey: "remote.server")
            if !Self.isCloudAccountAvailable || !isManagedCloud {
                standaloneMode = true
                UserDefaults.standard.set(true, forKey: Self.standaloneModeKey)
                UserDefaults.standard.set(normalized, forKey: Self.standaloneServerKey)
            }
            if credential.server != normalized,
               let migrated = try? JSONEncoder().encode(Credential(server: normalized, login: credential.login)) {
                Task.detached(priority: .utility) { try? RemoteCredentialStore.save(migrated) }
            }
        }
        if signedIn { scheduleConnection() }
    }

    private func observeExperimentalFeatures() {
        guard experimentalFeatureObserver == nil else { return }
        lastAdvertisedBotsEnabled = ExperimentalFeaturesSettings.isAdeckDaemonEnabled()
        experimentalFeatureObserver = NotificationCenter.default.addObserver(
            forName: ExperimentalFeaturesSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleExperimentalFeaturesDidChange()
            }
        }
    }

    private func handleExperimentalFeaturesDidChange() {
        let botsEnabled = ExperimentalFeaturesSettings.isAdeckDaemonEnabled()
        guard lastAdvertisedBotsEnabled != botsEnabled else { return }
        lastAdvertisedBotsEnabled = botsEnabled
        if !botsEnabled {
            Task { await AdeckDaemonRuntime.shared.stopRemoteRuns() }
            activeMobileAdeckDaemonRunIDs.removeAll()
            updateMobileProcessingState()
        }
        guard FileManager.default.fileExists(atPath: AdeckDaemonClient.controlSocketPath) else {
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let status = try? await AdeckDaemonClient.shared.updateRemoteHostConfig(
                botsEnabled: botsEnabled
            ) {
                self.applyDaemonRemoteHostStatus(status)
            }
        }
    }

    /// Observe live `cloud.auth_changed` events from the local AdeckDaemon daemon,
    /// daemon startup transitions, and app activation so CLI logins/logouts
    /// (`adeck-daemon cloud login` / `logout`) take effect immediately in Adeck.
    private func startDaemonAuthObserver() {
        guard daemonAuthStreamTask == nil else { return }

        let activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.syncAuthFromAdeckDaemon(allowLegacyMigration: false, ensureDaemon: false)
            }
        }
        daemonAuthObservers.append(activeObserver)

        AdeckDaemonSupervisor.shared.$status
            .removeDuplicates()
            .sink { [weak self] newStatus in
                guard newStatus.isRunning else { return }
                Task { @MainActor [weak self] in
                    await self?.syncAuthFromAdeckDaemon(allowLegacyMigration: true, ensureDaemon: false)
                }
            }
            .store(in: &daemonAuthCancellables)

        daemonAuthStreamTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let socketPath = AdeckDaemonClient.controlSocketPath
                guard FileManager.default.fileExists(atPath: socketPath) else {
                    try? await Task.sleep(for: .seconds(5))
                    continue
                }
                do {
                    for try await event in AdeckDaemonClient.shared.streamEvents(sinceSeq: self.lastDaemonAuthEventSeq) {
                        guard !Task.isCancelled else { break }
                        if event.seq > self.lastDaemonAuthEventSeq {
                            self.lastDaemonAuthEventSeq = event.seq
                        }
                        let lowered = event.eventType.lowercased()
                        if lowered == "remote_host.status_changed" {
                            if let data = event.rawJSON.data(using: .utf8),
                               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                               let payload = obj["payload"],
                               let payloadData = try? JSONSerialization.data(withJSONObject: payload),
                               let status = try? JSONDecoder().decode(AdeckDaemonClient.DaemonRemoteHostStatus.self, from: payloadData) {
                                self.applyDaemonRemoteHostStatus(status)
                            } else if let status = try? await AdeckDaemonClient.shared.fetchRemoteHostStatus() {
                                self.applyDaemonRemoteHostStatus(status)
                            }
                        } else if lowered == "remote_host.auth_revoked" {
                            self.handleDaemonRemoteHostAuthRevoked()
                        } else if lowered == "remote.auth_changed" {
                            if let status = try? await AdeckDaemonClient.shared.fetchRemoteHostStatus() {
                                self.applyDaemonRemoteHostStatus(status)
                            }
                        } else if lowered == "cloud.auth_changed" {
                            await self.syncAuthFromAdeckDaemon(allowLegacyMigration: false, ensureDaemon: false)
                        } else if lowered == "cloud.sync_state" {
                            if let data = event.rawJSON.data(using: .utf8),
                               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                               let payload = obj["payload"],
                               let payloadData = try? JSONSerialization.data(withJSONObject: payload),
                               let status = try? JSONDecoder().decode(AdeckDaemonCloudStatus.self, from: payloadData) {
                                if ExperimentalFeaturesSettings.isPersonalAIVaultEnabled() {
                                    PersonalAIVaultService.shared.applyDaemonCloudStatusSnapshot(status)
                                } else if status.configured && status.autoSyncEnabled {
                                    await PersonalAIVaultService.shared.pauseDaemonAutoSyncIfDisabled()
                                }
                            } else if ExperimentalFeaturesSettings.isPersonalAIVaultEnabled() {
                                await PersonalAIVaultService.shared.refreshLocalDaemon()
                            } else {
                                await PersonalAIVaultService.shared.pauseDaemonAutoSyncIfDisabled()
                            }
                        } else if lowered == "cloud.synced" {
                            if ExperimentalFeaturesSettings.isPersonalAIVaultEnabled() {
                                await PersonalAIVaultService.shared.refreshLocalDaemon()
                            } else {
                                await PersonalAIVaultService.shared.pauseDaemonAutoSyncIfDisabled()
                            }
                        }
                    }
                } catch {
                    if Task.isCancelled { break }
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// Synchronize active cloud authentication state from AdeckDaemon (`GET /v1/cloud/session`).
    /// When `allowLegacyMigration` is true and AdeckDaemon has no session yet, any
    /// pre-existing local desktop credential is migrated into AdeckDaemon once.
    func syncAuthFromAdeckDaemon(
        allowLegacyMigration: Bool = false,
        ensureDaemon: Bool = false
    ) async {
        guard !isAuthMutationInFlight else { return }
        if ensureDaemon {
            let ready = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 3.0)
            guard ready else { return }
        } else {
            let socketPath = AdeckDaemonClient.controlSocketPath
            guard FileManager.default.fileExists(atPath: socketPath) else { return }
        }

        do {
            let session = try await AdeckDaemonClient.shared.fetchCloudSession()
            guard !isAuthMutationInFlight else { return }
            if let session {
                applyDaemonCloudSession(session)
                if !ExperimentalFeaturesSettings.isPersonalAIVaultEnabled() {
                    await PersonalAIVaultService.shared.pauseDaemonAutoSyncIfDisabled()
                }
            } else if allowLegacyMigration, signedIn, let api, let token = api.token, !token.isEmpty {
                // One-time seamless migration of an existing Mac desktop session into AdeckDaemon.
                // Push macOS remote host identity first so cloud.auth_changed never registers a duplicate device.
                let installation = UserDefaults.standard.string(forKey: "remote.installation") ?? UUID().uuidString
                UserDefaults.standard.set(installation, forKey: "remote.installation")
                hasResolvedDaemonInstallationID = true
                let migratedSecret = await Task.detached(priority: .utility) {
                    RemoteLegacyE2EEKeypairMigration.loadExistingSecretKeyBase64()
                }.value
                let devName = deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? defaultDeviceName
                    : deviceLabel
                _ = try? await AdeckDaemonClient.shared.updateRemoteHostConfig(
                    enabled: enabled,
                    botsEnabled: adeckDaemonTransportAllowed,
                    deviceLabel: deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : deviceLabel,
                    installationID: installation,
                    e2eeSecretKeyB64: migratedSecret
                )
                didMigrateE2EEKeypairToDaemon = true
                _ = try? await AdeckDaemonClient.shared.configureCloud(
                    serverURL: api.baseURL.absoluteString,
                    username: username,
                    token: token,
                    deviceName: devName,
                    platform: "macos",
                    installationID: installation,
                    autoSyncEnabled: PersonalAIVaultService.shared.desiredDaemonAutoSyncEnabled
                )
            } else if signedIn {
                // Standalone / open-source daemon builds return `nil` from `/v1/cloud/session`
                // while persisting credentials via `/v1/remote-host/credentials`; sync those
                // instead of logging out a valid standalone session.
                if standaloneMode {
                    await syncRemoteHostWithDaemon(ensureDaemon: false)
                } else {
                    applyDaemonCloudSession(nil)
                }
            }
            await syncRemoteHostWithDaemon(ensureDaemon: false)
        } catch {
            // Daemon unavailable or restarting; retain current desktop session until reachable.
        }
    }

    /// Resolves the canonical `installation_id` shared between macOS `Adeck.app` and
    /// `adeck-daemon`. Pre-existing macOS installations or legacy E2EE keypair migrations
    /// preserve macOS's `remote.installation` so mobile clients reconnect seamlessly to the
    /// same device ID with zero TOFU mismatch. Brand-new macOS installs adopt an existing
    /// CLI-configured daemon `installation_id` when present to avoid creating duplicate devices.
    nonisolated static func resolveDaemonInstallationID(
        hadPersistedLocalInstallation: Bool,
        localInstallation: String?,
        hasLegacyE2EEKeypair: Bool,
        daemonCredentialSource: String?,
        daemonInstallationID: String?,
        fallbackGenerator: () -> String = { UUID().uuidString }
    ) -> String {
        let trimmedLocal = localInstallation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !hadPersistedLocalInstallation,
           !hasLegacyE2EEKeypair,
           let source = daemonCredentialSource?.trimmingCharacters(in: .whitespacesAndNewlines),
           !source.isEmpty,
           let daemonID = daemonInstallationID?.trimmingCharacters(in: .whitespacesAndNewlines),
           UUID(uuidString: daemonID) != nil {
            return daemonID
        }
        if !trimmedLocal.isEmpty, UUID(uuidString: trimmedLocal) != nil {
            return trimmedLocal
        }
        return fallbackGenerator()
    }

    /// Synchronizes macOS's remote host identity (`e2ee-keypair.json`, `remote.installation`),
    /// config (`enabled`, `bots_enabled`, `device_label`), and standalone credentials into
    /// `adeck-daemon` so `adeck-daemon` acts as the sole `/api/ws/desktop` remote host
    /// with zero duplicate host connections.
    private func syncRemoteHostWithDaemon(ensureDaemon: Bool) async {
        if ensureDaemon {
            let ready = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 3.0)
            guard ready else { return }
        } else {
            guard FileManager.default.fileExists(atPath: AdeckDaemonClient.controlSocketPath) else {
                return
            }
        }

        var migratedSecret: String?
        if !didMigrateE2EEKeypairToDaemon {
            migratedSecret = await Task.detached(priority: .utility) {
                RemoteLegacyE2EEKeypairMigration.loadExistingSecretKeyBase64()
            }.value
        }

        var existingDaemonStatus: AdeckDaemonClient.DaemonRemoteHostStatus?
        if !hasResolvedDaemonInstallationID && migratedSecret == nil {
            existingDaemonStatus = try? await AdeckDaemonClient.shared.fetchRemoteHostStatus()
        }
        let installation = Self.resolveDaemonInstallationID(
            hadPersistedLocalInstallation: hasResolvedDaemonInstallationID,
            localInstallation: UserDefaults.standard.string(forKey: "remote.installation"),
            hasLegacyE2EEKeypair: migratedSecret != nil,
            daemonCredentialSource: existingDaemonStatus?.credential_source,
            daemonInstallationID: existingDaemonStatus?.installation_id
        )
        UserDefaults.standard.set(installation, forKey: "remote.installation")
        hasResolvedDaemonInstallationID = true

        let labelOverride = deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let botsEnabled = adeckDaemonTransportAllowed

        do {
            var status = try await AdeckDaemonClient.shared.updateRemoteHostConfig(
                enabled: enabled,
                botsEnabled: botsEnabled,
                deviceLabel: labelOverride.isEmpty ? nil : labelOverride,
                installationID: installation,
                e2eeSecretKeyB64: migratedSecret
            )
            didMigrateE2EEKeypairToDaemon = true

            if signedIn,
               let api,
               let token = api.token,
               !token.isEmpty,
               status.credential_source == nil {
                let devName = labelOverride.isEmpty ? defaultDeviceName : labelOverride
                status = try await AdeckDaemonClient.shared.saveRemoteHostCredentials(
                    serverURL: api.baseURL.absoluteString,
                    username: username,
                    token: token,
                    deviceName: devName,
                    installationID: installation,
                    e2eeSecretKeyB64: migratedSecret
                )
            }
            applyDaemonRemoteHostStatus(status)
        } catch {
            // Daemon unreachable; keep existing state until next reconnect.
        }
    }

    private func applyDaemonRemoteHostStatus(_ status: AdeckDaemonClient.DaemonRemoteHostStatus) {
        let nextConnected = status.connected && enabled
        if connected != nextConnected {
            connected = nextConnected
        }
        if let devID = status.server_device_id, !devID.isEmpty, deviceID != devID {
            deviceID = devID
        }
        if let fp = status.host_e2ee_fingerprint, !fp.isEmpty, hostE2EEFingerprint != fp {
            hostE2EEFingerprint = fp
        }
        if let label = status.device_label,
           !label.isEmpty,
           !UserDefaults.standard.bool(forKey: Self.deviceLabelPendingSyncKey),
           label != defaultDeviceName,
           deviceLabel != label {
            applyLocalDeviceLabel(label, pendingSync: false)
        }
        daemonActiveProcessing = status.active_sessions + (status.active_processing ?? 0)
        if status.mounted_provider_count == 0 {
            providerBridge.ensureMounted(reason: "daemon_status_zero_providers")
        }
        if nextConnected {
            error = nil
        } else if let lastErr = status.last_error, !lastErr.isEmpty, signedIn, enabled {
            error = RemoteAPIError(code: lastErr, status: 0).errorDescription ?? lastErr
        }
        updateMobileProcessingState()
    }

    private func handleDaemonRemoteHostAuthRevoked() {
        guard signedIn else { return }
        stop()
        signedIn = false
        api = nil
        username = ""
        deviceID = nil
        clearAccountDetails()
        AdeckDaemonStore.shared.clearForLogout()
        Task.detached(priority: .utility) { try? RemoteCredentialStore.save(nil) }
        error = RemoteAPIError(code: "session_revoked", status: 401).errorDescription
    }

    private func applyDaemonCloudSession(_ session: AdeckDaemonClient.DaemonCloudSession?) {
        guard let session else {
            guard signedIn else { return }
            stop()
            api = nil
            signedIn = false
            username = ""
            error = nil
            deviceID = nil
            applyLocalDeviceLabel("", pendingSync: false)
            AdeckDaemonStore.shared.clearForLogout()
            Task.detached(priority: .utility) { try? RemoteCredentialStore.save(nil) }
            Task { @MainActor in await PersonalAIVaultService.shared.reconcileExperimentalGateWithDaemon() }
            return
        }

        guard let url = try? RemoteAPI.serverURL(Self.migratedServer(session.serverURL)) else {
            return
        }
        let normalizedServer = url.absoluteString
        if signedIn,
           server == normalizedServer,
           username == session.username,
           api?.token == session.token {
            return
        }

        if signedIn {
            stop()
            deviceID = nil
        }

        let client = RemoteAPI(baseURL: url, token: session.token)
        server = normalizedServer
        api = client
        username = session.username
        currentAuthSessionID = session.authSessionID ?? ""
        currentUserID = session.userID ?? ""
        signedIn = true
        error = nil
        UserDefaults.standard.set(normalizedServer, forKey: "remote.server")
        let isCustomServer = !Self.isCloudAccountAvailable || !Self.isCloudServer(normalizedServer)
        if standaloneMode != isCustomServer {
            standaloneMode = isCustomServer
            UserDefaults.standard.set(isCustomServer, forKey: Self.standaloneModeKey)
        }
        if isCustomServer {
            UserDefaults.standard.set(normalizedServer, forKey: Self.standaloneServerKey)
        }

        let login = RemoteLogin(
            token: session.token,
            auth_session_id: session.authSessionID ?? "",
            user: RemoteUser(id: session.userID ?? "", username: session.username)
        )
        if let encoded = try? JSONEncoder().encode(Credential(server: normalizedServer, login: login)) {
            Task.detached(priority: .utility) { try? RemoteCredentialStore.save(encoded) }
        }
        scheduleConnection()
        Task { @MainActor in await PersonalAIVaultService.shared.reconcileExperimentalGateWithDaemon() }
    }

    private static func localizedDaemonAuthError(_ error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == "AdeckDaemon",
           let code = nsError.userInfo["AdeckDaemonErrorCode"] as? String,
           !code.isEmpty {
            return RemoteAPIError(code: code, status: nsError.code).localizedDescription
        }
        return error.localizedDescription
    }

    struct SettingsPublishers {
        let server: AnyPublisher<String, Never>
        let username: AnyPublisher<String, Never>
        let signedIn: AnyPublisher<Bool, Never>
        let connected: AnyPublisher<Bool, Never>
        let enabled: AnyPublisher<Bool, Never>
        let error: AnyPublisher<String?, Never>
        let deviceLabel: AnyPublisher<String, Never>
        let defaultDeviceName: AnyPublisher<String, Never>

        init(
            server: AnyPublisher<String, Never>,
            username: AnyPublisher<String, Never>,
            signedIn: AnyPublisher<Bool, Never>,
            connected: AnyPublisher<Bool, Never>,
            enabled: AnyPublisher<Bool, Never>,
            error: AnyPublisher<String?, Never>,
            deviceLabel: AnyPublisher<String, Never> = Just("").eraseToAnyPublisher(),
            defaultDeviceName: AnyPublisher<String, Never> = Just("").eraseToAnyPublisher()
        ) {
            self.server = server
            self.username = username
            self.signedIn = signedIn
            self.connected = connected
            self.enabled = enabled
            self.error = error
            self.deviceLabel = deviceLabel
            self.defaultDeviceName = defaultDeviceName
        }
    }

    static func bindSettings(
        _ publishers: SettingsPublishers,
        to integration: RemoteAccessIntegration
    ) -> AnyCancellable {
        Publishers.CombineLatest3(
            Publishers.CombineLatest3(publishers.server, publishers.username, publishers.signedIn),
            Publishers.CombineLatest3(publishers.connected, publishers.enabled, publishers.error),
            Publishers.CombineLatest(publishers.deviceLabel, publishers.defaultDeviceName)
        )
        .sink { [weak integration] identity, status, naming in
            guard let integration else { return }
            let (server, username, signedIn) = identity
            let (connected, enabled, error) = status
            let (deviceLabel, defaultDeviceName) = naming
            let mobileConnected = enabled && connected
            if integration.serverURL != server {
                integration.updateServerURL(server)
            }
            integration.update(
                username: username,
                signedIn: signedIn,
                connected: mobileConnected,
                enabled: enabled,
                errorMessage: mobileConnected ? nil : ((!signedIn || enabled) ? error : nil),
                deviceLabel: deviceLabel,
                defaultDeviceName: defaultDeviceName
            )
        }
    }

    func configureSettings(_ integration: RemoteAccessIntegration) {
        settingsCancellables.removeAll()
        Self.bindSettings(
            SettingsPublishers(
                server: $server.eraseToAnyPublisher(),
                username: $username.eraseToAnyPublisher(),
                signedIn: $signedIn.eraseToAnyPublisher(),
                connected: $connected.eraseToAnyPublisher(),
                enabled: $enabled.eraseToAnyPublisher(),
                error: $error.eraseToAnyPublisher(),
                deviceLabel: $deviceLabel.eraseToAnyPublisher(),
                defaultDeviceName: $defaultDeviceName.eraseToAnyPublisher()
            ),
            to: integration
        )
        .store(in: &settingsCancellables)
        $standaloneMode
            .sink { [weak integration] standalone in
                integration?.updateStandaloneMode(standalone)
            }
            .store(in: &settingsCancellables)
        $registrationEnabled
            .sink { [weak integration] allowed in
                integration?.updateRegistrationEnabled(allowed)
            }
            .store(in: &settingsCancellables)
        $accountNeedsAttention
            .sink { [weak integration] needsAttention in
                integration?.updateAccountAttention(needsAttention)
            }
            .store(in: &settingsCancellables)
        Publishers.CombineLatest3(
            Publishers.CombineLatest($email, $emailVerified),
            Publishers.CombineLatest($hasPassword, $activeSessions),
            Publishers.CombineLatest($isLoadingAccountDetails, $accountDetailsError)
        )
        .sink { [weak integration] emailState, accountState, statusState in
            integration?.updateAccountDetails(
                email: emailState.0,
                emailVerified: emailState.1,
                hasPassword: accountState.0,
                sessions: accountState.1,
                isLoading: statusState.0,
                errorMessage: statusState.1
            )
        }
        .store(in: &settingsCancellables)
        $hostE2EEFingerprint
            .sink { [weak integration] fp in
                integration?.updateE2EEKeyFingerprint(fp)
            }
            .store(in: &settingsCancellables)
        integration.setServerURL = { [weak self] serverURL in
            self?.setServerURL(serverURL)
        }
        integration.setStandaloneMode = { [weak self] standalone in
            self?.setStandaloneMode(standalone)
        }
        integration.login = { [weak self] username, password in
            await self?.login(username: username, password: password)
        }
        integration.refreshServerCapabilities = { [weak self] in
            await self?.refreshServerCapabilities()
        }
        integration.refreshAccountDetails = { [weak self] in
            await self?.refreshAccountDetails()
        }
        integration.checkUsernameAvailability = { [weak self] candidate in
            await self?.checkUsernameAvailability(candidate)
        }
        integration.updateAccountCredentials = { [weak self] username, currentPassword, newPassword in
            await self?.updateAccountCredentials(
                username: username,
                currentPassword: currentPassword,
                newPassword: newPassword
            )
        }
        integration.revokeSession = { [weak self] sessionID in
            await self?.revokeSession(id: sessionID) ?? false
        }
        integration.register = { [weak self] username, password in
            await self?.register(username: username, password: password) ?? false
        }
        integration.setEnabled = { [weak self] enabled in self?.setEnabled(enabled) }
        integration.setDeviceLabel = { [weak self] label in
            await self?.setDeviceLabel(label) ?? false
        }
        integration.logout = { [weak self] in await self?.logout() }
        integration.completeExternalSignIn = { [weak self] session in
            await self?.activateExternalSession(session)
        }
        integration.sessionContextProvider = { [weak self] language in
            self?.currentAccountSessionContext(language: language)
        }
        integration.applyExternalProfileUpdate = { [weak self] username, email, emailVerified in
            self?.applyExternalProfileUpdate(
                username: username,
                email: email,
                emailVerified: emailVerified
            )
        }
        integration.setAccountAttention = { [weak self] needsAttention in
            self?.setAccountAttention(needsAttention)
        }
        integration.handleExternalUnauthorized = { [weak self] code in
            self?.handleExternalUnauthorized(code: code)
        }
    }
    func configureAgentControl() {
        AdeckHUDManager.shared.setRemoteAgentSnapshotHandler { [weak self] revision, agents, prompts, catalog in
            guard let self else { return }
            self.agentSnapshotRevision.advance(upstreamRevision: revision)
            self.agentItems = agents
            self.agentPrompts = prompts
            // Invalidate cached remote agent details whenever live agent state advances
            // so mobile never receives stale transcript snapshots after a live update.
            self.agentDetailCache.removeAll(keepingCapacity: true)
            self.agentCatalog = RemoteAgentCatalog.enriching(
                catalog,
                commonProjectDirectories: self.commonProjectDirectories,
                skills: self.remoteSkills(),
                quickCommands: QuickCommandsStore.shared.commands
            )
            self.publishAgents()
            self.loadCommonProjectDirectoriesIfNeeded()
        }
        QuickCommandsStore.shared.$commands
            .dropFirst()
            .sink { [weak self] commands in
                guard let self else { return }
                self.agentCatalog = RemoteAgentCatalog.enriching(
                    self.agentCatalog,
                    commonProjectDirectories: self.commonProjectDirectories,
                    skills: self.remoteSkills(),
                    quickCommands: commands
                )
                self.agentSnapshotRevision.advance()
                self.publishAgents()
            }
            .store(in: &settingsCancellables)
        loadCommonProjectDirectoriesIfNeeded(force: true)
    }

    private func loadCommonProjectDirectoriesIfNeeded(force: Bool = false) {
        guard commonProjectDirectoriesTask == nil else { return }
        if !force,
           let loadedAt = commonProjectDirectoriesLoadedAt,
           Date().timeIntervalSince(loadedAt) < 60 {
            return
        }
        let worker = Task.detached(priority: .utility) {
            AgentCommonProjectDirectories.ranked(from: AgentSessionScanner.sessionHistory())
        }
        commonProjectDirectoriesTask = Task { [weak self] in
            let directories = await worker.value
            guard let self else { return }
            self.commonProjectDirectoriesTask = nil
            guard !Task.isCancelled else { return }
            self.commonProjectDirectoriesLoadedAt = Date()
            guard directories != self.commonProjectDirectories else { return }
            self.commonProjectDirectories = directories
            self.agentCatalog = RemoteAgentCatalog.enriching(
                self.agentCatalog,
                commonProjectDirectories: directories,
                skills: self.remoteSkills(),
                quickCommands: QuickCommandsStore.shared.commands
            )
            self.agentSnapshotRevision.advance()
            self.publishAgents()
        }
    }

    private func remoteSkills() -> [RemoteAgentSkill] {
        let workspaces: Set<String> = Set(agentItems.compactMap { item -> String? in
            if (item["is_remote"] as? Bool) == true { return nil }
            guard let cwd = item["cwd"] as? String,
                  cwd.hasPrefix("/"),
                  !cwd.contains("\0") else { return nil }
            return cwd
        })
        var result: [RemoteAgentSkill] = []
        var seen = Set<String>()
        var catalogs: [(String?, [ALSkill])] = []
        if let globalCached = ALSkillCatalog.cached(workspace: nil) {
            catalogs.append((nil, globalCached))
        } else {
            scheduleBackgroundSkillScan(workspace: nil)
        }
        for workspace in workspaces.sorted() {
            if let cached = ALSkillCatalog.cached(workspace: workspace) {
                catalogs.append((workspace, cached))
            } else {
                scheduleBackgroundSkillScan(workspace: workspace)
            }
        }
        for (workspace, skills) in catalogs {
            for skill in skills {
                guard !skill.name.isEmpty,
                      skill.name.utf8.count <= 256,
                      !skill.name.contains("/"),
                      !skill.name.contains("\0") else { continue }
                let skillWorkspace = skill.scope == "workspace" ? workspace : nil
                let key = [skill.scope, skillWorkspace ?? "", skill.name].joined(separator: "\0")
                guard seen.insert(key).inserted else { continue }
                result.append(RemoteAgentSkill(
                    name: skill.name,
                    description: String(skill.description.prefix(512)),
                    scope: skill.scope,
                    workspace: skillWorkspace
                ))
            }
        }
        return result.sorted {
            if $0.scope != $1.scope { return $0.scope == "workspace" }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private func scheduleBackgroundSkillScan(workspace: String?) {
        let key = workspace ?? ""
        guard pendingSkillScans.insert(key).inserted else { return }
        Task.detached(priority: .utility) {
            let discovered = ALSkillCatalog.scanDisk(workspace: workspace)
            await MainActor.run { [weak self] in
                ALSkillCatalog.store(discovered, for: workspace)
                guard let self else { return }
                self.pendingSkillScans.remove(key)
                guard !discovered.isEmpty else { return }
                self.agentCatalog = RemoteAgentCatalog.enriching(
                    self.agentCatalog,
                    commonProjectDirectories: self.commonProjectDirectories,
                    skills: self.remoteSkills(),
                    quickCommands: QuickCommandsStore.shared.commands
                )
                self.agentSnapshotRevision.advance()
                self.publishAgents()
            }
        }
    }

    private func startProviderBridge() {
        let installation = UserDefaults.standard.string(forKey: "remote.installation") ?? UUID().uuidString
        UserDefaults.standard.set(installation, forKey: "remote.installation")
        let resolvedName = deviceLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? defaultDeviceName
            : deviceLabel
        providerBridge.onRegistered = { [weak self] in
            guard let self else { return }
            self.publishTerminalsToProvider()
            self.publishAgentsToProvider()
        }
        providerBridge.onMessage = { [weak self] msg in
            self?.handleProviderMessage(msg)
        }
        providerBridge.onDisconnected = { [weak self] in
            guard let self else { return }
            for cid in Array(self.attachments.keys) {
                self.detach(cid)
            }
        }
        providerBridge.start(
            providerID: AdeckDaemonProviderBridge.providerID(installation: installation),
            providerName: resolvedName
        )
    }

    private func sendReply(_ message: [String: Any]) {
        providerBridge.send(message)
    }

    private func sendPreEncodedReply(_ text: String) {
        providerBridge.sendPreEncoded(text)
    }

    private func handleProviderMessage(_ message: [String: Any]) {
        guard let kind = message["type"] as? String else { return }
        switch kind {
        case "command": command(message)
        case "agent_command": agentCommand(message)
        case "agent_sessions_command": agentSessionsCommand(message)
        case "agent_detail_command": agentDetailCommand(message)
        case "terminal_attach": attachFromProvider(message)
        case "terminal_detach":
            if let id = message["connection_id"] as? String {
                detach(id)
            }
        case "terminal_frame":
            if let id = message["connection_id"] as? String,
               let payload = message["payload"] as? [String: Any] {
                input(payload, id: id)
            }
        default:
            break
        }
    }

    private func attachFromProvider(_ message: [String: Any]) {
        guard let id = message["connection_id"] as? String,
              let terminalID = message["terminal_id"] as? String else { return }
        guard enabled,
              let view = surface(terminalID),
              let raw = view.surface else {
            providerBridge.send([
                "type": "terminal_frame",
                "connection_id": id,
                "terminal_id": terminalID,
                "payload": ["type": "ended"],
            ])
            return
        }
        let item = Attachment(terminalID)
        item.ready = true
        attachments[id] = item
        surfaceIdleTimers.removeValue(forKey: terminalID)?.cancel()
        if surfaceStreams[terminalID] == nil {
            surfaceStreams[terminalID] = RemoteTerminalStreamBuffer()
            ghostty_surface_remote_set_active(raw, true)
        }
        updateMobileProcessingState()
        scheduleFallbackInitialSync(for: id, generation: item.generation)
    }

    private func publishAgents() {
        publishAgentsToProvider()
    }

    /// Retained for compatibility with `AdeckDaemonRuntime`; live Bot updates are
    /// broadcast directly by `adeck-daemon`'s Rust remote host event bus.
    func publishBotDeviceEvent(
        conversationID _: String,
        runID _: String?,
        content _: String?,
        status _: String
    ) {}

    private func publishAgentsToProvider() {
        guard providerBridge.isMounted else { return }
        if enabled {
            providerBridge.send([
                "type": "agent_snapshot",
                "revision": agentSnapshotRevision.value,
                "agents": agentItems,
                "prompts": agentPrompts,
                "catalog": agentCatalog,
            ])
        } else {
            providerBridge.send([
                "type": "agent_snapshot",
                "revision": agentSnapshotRevision.value,
                "agents": [],
                "prompts": [],
                "catalog": ["agents": [], "workspaces": []],
            ])
        }
    }

    static func migratedServer(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func login(username: String, password: String) async {
        isAuthMutationInFlight = true
        defer { isAuthMutationInFlight = false }
        do {
            let url = try RemoteAPI.serverURL(server)
            let devName = Host.current().localizedName ?? "Mac"
            if Self.isCloudAccountAvailable && !standaloneMode,
               await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 4.0) {
                let installation = UserDefaults.standard.string(forKey: "remote.installation") ?? UUID().uuidString
                UserDefaults.standard.set(installation, forKey: "remote.installation")
                hasResolvedDaemonInstallationID = true
                let migratedSecret = await Task.detached(priority: .utility) {
                    RemoteLegacyE2EEKeypairMigration.loadExistingSecretKeyBase64()
                }.value
                _ = try? await AdeckDaemonClient.shared.updateRemoteHostConfig(
                    enabled: enabled,
                    botsEnabled: adeckDaemonTransportAllowed,
                    installationID: installation,
                    e2eeSecretKeyB64: migratedSecret
                )
                didMigrateE2EEKeypairToDaemon = true
                _ = try await AdeckDaemonClient.shared.loginCloud(
                    serverURL: url.absoluteString,
                    username: username,
                    password: password,
                    deviceName: devName,
                    platform: "macos",
                    installationID: installation,
                    autoSyncEnabled: PersonalAIVaultService.shared.desiredDaemonAutoSyncEnabled
                )
                if let session = try await AdeckDaemonClient.shared.fetchCloudSession() {
                    applyDaemonCloudSession(session)
                    await syncRemoteHostWithDaemon(ensureDaemon: false)
                    return
                }
            }

            // Standalone mode or fallback when running without CloudExtension on AdeckDaemon.
            let client = RemoteAPI(baseURL: url)
            let login: RemoteLogin = try await client.request("auth/login", method: "POST", body: [
                "username": username, "password": password, "platform": "macos", "device_name": devName])
            let credential = try JSONEncoder().encode(Credential(server: url.absoluteString, login: login))
            try await Task.detached(priority: .userInitiated) { try RemoteCredentialStore.save(credential) }.value
            if await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 4.0) {
                let installation = UserDefaults.standard.string(forKey: "remote.installation") ?? UUID().uuidString
                UserDefaults.standard.set(installation, forKey: "remote.installation")
                let migratedSecret = await Task.detached(priority: .utility) {
                    RemoteLegacyE2EEKeypairMigration.loadExistingSecretKeyBase64()
                }.value
                if let status = try? await AdeckDaemonClient.shared.saveRemoteHostCredentials(
                    serverURL: url.absoluteString,
                    username: login.user.username,
                    token: login.token,
                    deviceName: devName,
                    userID: login.user.id,
                    authSessionID: login.auth_session_id,
                    installationID: installation,
                    e2eeSecretKeyB64: migratedSecret
                ) {
                    applyDaemonRemoteHostStatus(status)
                }
            }
            self.server = url.absoluteString
            self.api = client; client.token = login.token
            self.username = login.user.username
            self.email = login.user.email
            self.emailVerified = login.user.email_verified ?? false
            self.currentAuthSessionID = login.auth_session_id
            self.currentUserID = login.user.id
            self.signedIn = true; self.error = nil
            UserDefaults.standard.set(url.absoluteString, forKey: "remote.server")
            scheduleConnection()
        } catch {
            self.error = Self.localizedDaemonAuthError(error)
        }
    }

    func setServerURL(_ value: String) {
        server = value
        if standaloneMode {
            UserDefaults.standard.set(value, forKey: Self.standaloneServerKey)
        }
    }

    func setStandaloneMode(_ enabled: Bool) {
        let effectiveEnabled = Self.isCloudAccountAvailable ? enabled : true
        CloudAccountExtensionRegistry.shared.service.cancelPendingAuth()
        error = nil
        standaloneMode = effectiveEnabled
        UserDefaults.standard.set(effectiveEnabled, forKey: Self.standaloneModeKey)
        if effectiveEnabled {
            let trimmedCurrent = server.trimmingCharacters(in: .whitespacesAndNewlines)
            let savedStandalone = UserDefaults.standard.string(forKey: Self.standaloneServerKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if trimmedCurrent.isEmpty || Self.isCloudServer(Self.migratedServer(trimmedCurrent)) {
                server = savedStandalone
            } else {
                UserDefaults.standard.set(trimmedCurrent, forKey: Self.standaloneServerKey)
            }
            registrationEnabled = true
        } else {
            let trimmedCurrent = server.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedCurrent.isEmpty && !Self.isCloudServer(Self.migratedServer(trimmedCurrent)) {
                UserDefaults.standard.set(trimmedCurrent, forKey: Self.standaloneServerKey)
            }
            server = Self.defaultCloudServerURL ?? ""
            registrationEnabled = true
        }
        Task { await refreshServerCapabilities() }
    }

    func refreshServerCapabilities() async {
        guard let url = try? RemoteAPI.serverURL(Self.migratedServer(server)) else {
            return
        }
        let client = RemoteAPI(baseURL: url)
        guard let payload: RemoteServerCapabilitiesPayload = try? await client.request("auth/providers") else {
            return
        }
        if let regAllowed = payload.registration_enabled {
            registrationEnabled = regAllowed
        }
        if payload.mode?.lowercased() == "standalone" {
            if !standaloneMode {
                standaloneMode = true
                UserDefaults.standard.set(true, forKey: Self.standaloneModeKey)
            }
            UserDefaults.standard.set(url.absoluteString, forKey: Self.standaloneServerKey)
        }
    }

    /// Activates an authenticated session returned across the optional Cloud
    /// account extension SPI, persisting local credentials and syncing with
    /// `adeck-daemon`.
    func activateExternalSession(_ external: MacCloudAuthenticatedSession) async -> String? {
        guard Self.isCloudAccountAvailable else {
            return RemoteAPIError(code: "unauthorized", status: 401).errorDescription
        }
        do {
            let url = try RemoteAPI.serverURL(Self.migratedServer(external.server))
            let devName = effectiveDeviceName
            let client = RemoteAPI(baseURL: url, token: external.token)
            let login = RemoteLogin(
                token: external.token,
                auth_session_id: external.authSessionID,
                user: RemoteUser(
                    id: external.userID,
                    username: external.username,
                    email: external.email,
                    email_verified: external.emailVerified,
                    requires_email_binding: external.requiresEmailBinding
                )
            )
            let isManagedCloud = Self.isCloudServer(url.absoluteString)
            standaloneMode = !isManagedCloud
            UserDefaults.standard.set(standaloneMode, forKey: Self.standaloneModeKey)
            await completeSignedInSession(url: url, client: client, login: login, deviceName: devName)
            NSApp.activate(ignoringOtherApps: true)
            return error
        } catch {
            let msg = Self.localizedDaemonAuthError(error)
            self.error = msg
            return msg
        }
    }

    /// Forwards custom-scheme auth callback URLs to the optional Cloud account
    /// extension SPI (no-op in pure open-source builds).
    func handleIncomingAuthCallbackURL(_ callbackURL: URL) {
        let language = AdeckAppLanguage.loadAndMigrate().rawValue
        let targetServer = Self.migratedServer(server)
        let devName = effectiveDeviceName
        _ = CloudAccountExtensionRegistry.shared.service.handleIncomingAuthCallbackURL(
            callbackURL,
            server: targetServer,
            deviceName: devName,
            language: language,
            completeSignIn: { [weak self] session in
                await self?.activateExternalSession(session)
            }
        )
    }

    func setAccountAttention(_ needsAttention: Bool) {
        if accountNeedsAttention != needsAttention {
            accountNeedsAttention = needsAttention
        }
    }

    func handleExternalUnauthorized(code: String) {
        stop()
        signedIn = false
        api = nil
        clearAccountDetails()
        AdeckDaemonStore.shared.clearForLogout()
        try? RemoteCredentialStore.save(nil)
        error = RemoteAPIError(code: code, status: 401).errorDescription
    }

    func applyExternalProfileUpdate(
        username updatedUsername: String,
        email updatedEmail: String?,
        emailVerified updatedVerified: Bool
    ) {
        let previousUsername = username
        username = updatedUsername
        email = updatedEmail
        emailVerified = updatedVerified
        accountNeedsAttention = Self.isCloudAccountAvailable && !standaloneMode && !updatedVerified
        accountDetailsError = nil

        let updatedServer = server
        let updatedDeviceName = effectiveDeviceName
        let desiredAutoSync = PersonalAIVaultService.shared.desiredDaemonAutoSyncEnabled
        let shouldSyncDaemon = previousUsername != updatedUsername
        Task { @MainActor in
            if let existingData = await Task.detached(priority: .utility, operation: { RemoteCredentialStore.read() }).value,
               let existing = try? JSONDecoder().decode(Credential.self, from: existingData) {
                let updatedUser = RemoteUser(
                    id: existing.login.user.id,
                    username: updatedUsername,
                    email: updatedEmail,
                    email_verified: updatedVerified,
                    requires_email_binding: !updatedVerified
                )
                let updatedLogin = RemoteLogin(
                    token: existing.login.token,
                    auth_session_id: existing.login.auth_session_id,
                    user: updatedUser
                )
                let updatedCredential = Credential(server: existing.server, login: updatedLogin)
                if let encoded = try? JSONEncoder().encode(updatedCredential) {
                    try? await Task.detached(priority: .utility) {
                        try RemoteCredentialStore.save(encoded)
                    }.value
                }
                if shouldSyncDaemon, await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 2.0) {
                    _ = try? await AdeckDaemonClient.shared.configureCloud(
                        serverURL: updatedServer,
                        username: updatedUsername,
                        token: updatedLogin.token,
                        deviceName: updatedDeviceName,
                        userID: updatedLogin.user.id,
                        authSessionID: updatedLogin.auth_session_id,
                        platform: "macos",
                        autoSyncEnabled: desiredAutoSync
                    )
                }
            }
        }
    }

    private func completeSignedInSession(
        url: URL,
        client: RemoteAPI,
        login: RemoteLogin,
        deviceName: String
    ) async {
        isAuthMutationInFlight = true
        defer { isAuthMutationInFlight = false }
        do {
            let credential = try JSONEncoder().encode(Credential(server: url.absoluteString, login: login))
            try await Task.detached(priority: .userInitiated) { try RemoteCredentialStore.save(credential) }.value

            if await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 4.0) {
                let installation = UserDefaults.standard.string(forKey: "remote.installation") ?? UUID().uuidString
                UserDefaults.standard.set(installation, forKey: "remote.installation")
                hasResolvedDaemonInstallationID = true
                let migratedSecret = await Task.detached(priority: .utility) {
                    RemoteLegacyE2EEKeypairMigration.loadExistingSecretKeyBase64()
                }.value
                // Sync canonical macOS installation_id + E2EE identity BEFORE cloud auth emits
                // `cloud.auth_changed` so adeck-daemon never registers a second device row.
                _ = try? await AdeckDaemonClient.shared.updateRemoteHostConfig(
                    enabled: enabled,
                    botsEnabled: adeckDaemonTransportAllowed,
                    installationID: installation,
                    e2eeSecretKeyB64: migratedSecret
                )
                didMigrateE2EEKeypairToDaemon = true
                var configuredViaCloud = false
                if Self.isCloudAccountAvailable && !standaloneMode {
                    configuredViaCloud = (try? await AdeckDaemonClient.shared.configureCloud(
                        serverURL: url.absoluteString,
                        username: login.user.username,
                        token: login.token,
                        deviceName: deviceName,
                        userID: login.user.id,
                        authSessionID: login.auth_session_id,
                        platform: "macos",
                        installationID: installation,
                        autoSyncEnabled: PersonalAIVaultService.shared.desiredDaemonAutoSyncEnabled
                    )) != nil
                }
                if !configuredViaCloud {
                    _ = try? await AdeckDaemonClient.shared.saveRemoteHostCredentials(
                        serverURL: url.absoluteString,
                        username: login.user.username,
                        token: login.token,
                        deviceName: deviceName,
                        userID: login.user.id,
                        authSessionID: login.auth_session_id,
                        installationID: installation,
                        e2eeSecretKeyB64: migratedSecret
                    )
                }
            }

            self.server = url.absoluteString
            self.api = client
            client.token = login.token
            self.username = login.user.username
            self.email = login.user.email
            self.emailVerified = login.user.email_verified ?? false
            self.currentAuthSessionID = login.auth_session_id
            self.currentUserID = login.user.id
            self.accountNeedsAttention = Self.isCloudAccountAvailable
                && !self.standaloneMode
                && !(login.user.email_verified ?? false)
            self.signedIn = true
            self.error = nil
            UserDefaults.standard.set(url.absoluteString, forKey: "remote.server")
            scheduleConnection()
            Task { await self.refreshAccountDetails() }
        } catch {
            self.error = Self.localizedDaemonAuthError(error)
        }
    }

    private func clearAccountDetails() {
        CloudAccountExtensionRegistry.shared.service.cancelPendingAuth()
        currentAuthSessionID = ""
        currentUserID = ""
        email = nil
        emailVerified = false
        hasPassword = false
        accountNeedsAttention = false
        activeSessions = []
        isLoadingAccountDetails = false
        accountDetailsError = nil
    }

    /// Checks whether a username is valid and globally unique for the signed-in account.
    func checkUsernameAvailability(_ rawUsername: String) async -> RemoteUsernameAvailability? {
        guard signedIn, let client = api else { return nil }
        let trimmed = rawUsername.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return nil
        }
        do {
            let payload: RemoteUsernameAvailabilityPayload = try await client.request(
                "auth/username-availability?username=\(encoded)"
            )
            guard signedIn, self.api === client else { return nil }
            return RemoteUsernameAvailability(
                username: payload.username,
                valid: payload.valid,
                available: payload.available,
                isCurrent: payload.is_current,
                reason: payload.reason
            )
        } catch {
            return nil
        }
    }

    /// Sets or updates the signed-in Standalone account's username and/or password.
    /// Returns `nil` on success, or a localized error message on failure.
    func updateAccountCredentials(
        username newUsername: String?,
        currentPassword: String?,
        newPassword: String?
    ) async -> String? {
        guard signedIn, let client = api else {
            return RemoteAPIError(code: "unauthorized", status: 401).errorDescription
        }
        var payloadBody: [String: Any] = [:]
        if let newUsername {
            let normalized = newUsername.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalized.isEmpty {
                payloadBody["username"] = normalized
            }
        }
        if let currentPassword, !currentPassword.isEmpty {
            payloadBody["current_password"] = currentPassword
        }
        if let newPassword, !newPassword.isEmpty {
            payloadBody["new_password"] = newPassword
        }

        do {
            let payload: RemoteUpdateCredentialsPayload = try await client.request(
                "auth/credentials",
                method: "PUT",
                body: payloadBody
            )
            guard signedIn, self.api === client else { return nil }

            let updatedUsername = payload.user.username
            self.username = updatedUsername
            self.hasPassword = payload.has_password
            self.accountDetailsError = nil

            let updatedServer = self.server
            let updatedDeviceName = effectiveDeviceName
            if let existingData = await Task.detached(priority: .utility, operation: { RemoteCredentialStore.read() }).value,
               let existing = try? JSONDecoder().decode(Credential.self, from: existingData) {
                let updatedLogin = RemoteLogin(
                    token: existing.login.token,
                    auth_session_id: existing.login.auth_session_id,
                    user: payload.user
                )
                let updatedCredential = Credential(server: existing.server, login: updatedLogin)
                if let encoded = try? JSONEncoder().encode(updatedCredential) {
                    try? await Task.detached(priority: .utility) {
                        try RemoteCredentialStore.save(encoded)
                    }.value
                }
                if await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 2.0) {
                    let installation = UserDefaults.standard.string(forKey: "remote.installation")
                    _ = try? await AdeckDaemonClient.shared.saveRemoteHostCredentials(
                        serverURL: updatedServer,
                        username: updatedUsername,
                        token: updatedLogin.token,
                        deviceName: updatedDeviceName,
                        userID: updatedLogin.user.id,
                        authSessionID: updatedLogin.auth_session_id,
                        installationID: installation
                    )
                }
            }
            return nil
        } catch let apiError as RemoteAPIError where apiError.unauthorized && apiError.code != "invalid_current_password" {
            stop()
            signedIn = false
            self.api = nil
            clearAccountDetails()
            AdeckDaemonStore.shared.clearForLogout()
            try? RemoteCredentialStore.save(nil)
            self.error = apiError.errorDescription
            return apiError.errorDescription
        } catch {
            return Self.localizedDaemonAuthError(error)
        }
    }

    /// Loads active login sessions (and Standalone credential status or optional
    /// Cloud account attention status) for the signed-in account.
    func refreshAccountDetails() async {
        guard signedIn, let client = api else {
            clearAccountDetails()
            return
        }
        isLoadingAccountDetails = true
        accountDetailsError = nil
        defer { isLoadingAccountDetails = false }

        do {
            let sessionRows: [RemoteLoginDevice] = try await client.request("auth/sessions")
            guard signedIn, self.api === client else { return }

            activeSessions = sessionRows.map {
                RemoteAccountSession(
                    id: $0.id,
                    deviceName: $0.device_name,
                    platform: $0.platform,
                    lastSeen: $0.last_seen,
                    isCurrent: $0.is_current
                )
            }

            if standaloneMode || !Self.isCloudAccountAvailable {
                if let identitiesPayload: RemoteIdentitiesResponsePayload = try? await client.request("auth/identities"),
                   signedIn,
                   self.api === client {
                    hasPassword = identitiesPayload.has_password
                }
                accountNeedsAttention = false
            } else if let sessionCtx = currentAccountSessionContext() {
                if let status = await CloudAccountExtensionRegistry.shared.service.refreshAccountStatus(
                    session: sessionCtx
                ), signedIn, self.api === client {
                    email = status.email ?? email
                    emailVerified = status.emailVerified
                    accountNeedsAttention = status.needsAttention
                }
            }
            accountDetailsError = nil
        } catch let apiError as RemoteAPIError where apiError.unauthorized {
            stop()
            signedIn = false
            self.api = nil
            clearAccountDetails()
            AdeckDaemonStore.shared.clearForLogout()
            try? RemoteCredentialStore.save(nil)
            self.error = apiError.errorDescription
        } catch {
            guard signedIn, self.api === client else { return }
            accountDetailsError = Self.localizedDaemonAuthError(error)
        }
    }

    /// Revokes another signed-in device session on the server.
    @discardableResult
    func revokeSession(id sessionID: String) async -> Bool {
        guard signedIn, let client = api else { return false }
        let trimmed = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return false
        }
        accountDetailsError = nil
        do {
            let _: [String: Bool] = try await client.request("auth/sessions/\(encoded)", method: "DELETE")
            activeSessions.removeAll { $0.id == trimmed }
            await refreshAccountDetails()
            return true
        } catch let apiError as RemoteAPIError where apiError.unauthorized {
            stop()
            signedIn = false
            self.api = nil
            clearAccountDetails()
            AdeckDaemonStore.shared.clearForLogout()
            try? RemoteCredentialStore.save(nil)
            self.error = apiError.errorDescription
            return false
        } catch {
            accountDetailsError = Self.localizedDaemonAuthError(error)
            return false
        }
    }
    func register(username: String, password: String) async -> Bool {
        do {
            let url = try RemoteAPI.serverURL(server)
            if await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 4.0) {
                try await AdeckDaemonClient.shared.registerCloud(
                    serverURL: url.absoluteString,
                    username: username,
                    password: password
                )
            } else {
                let client = RemoteAPI(baseURL: url)
                let _: RemoteUser = try await client.request("auth/register", method: "POST", body: [
                    "username": username, "password": password])
            }
            server = url.absoluteString
            error = nil
            UserDefaults.standard.set(url.absoluteString, forKey: "remote.server")
            return true
        } catch {
            self.error = Self.localizedDaemonAuthError(error)
            return false
        }
    }
    func setEnabled(_ value: Bool) {
        enabled = value; UserDefaults.standard.set(value, forKey: "remote.enabled")
        error = nil
        if value {
            publishTerminalsToProvider()
            publishAgentsToProvider()
            if signedIn {
                scheduleConnection()
            }
        } else {
            disableMobileRemoteAccess()
            publishTerminalsToProvider()
            publishAgentsToProvider()
            if FileManager.default.fileExists(atPath: AdeckDaemonClient.controlSocketPath) {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let status = try? await AdeckDaemonClient.shared.updateRemoteHostConfig(enabled: false) {
                        self.applyDaemonRemoteHostStatus(status)
                    }
                }
            }
        }
        updateMobileProcessingState()
    }
    func setDeviceLabel(_ rawValue: String) async -> Bool {
        if rawValue.contains("\0") || rawValue.contains("\r") || rawValue.contains("\n") {
            error = RemoteAPIError(code: "invalid_label", status: 400).localizedDescription
            return false
        }
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count > 128 {
            error = RemoteAPIError(code: "invalid_label", status: 400).localizedDescription
            return false
        }
        let normalized: String? = (trimmed.isEmpty || trimmed == defaultDeviceName) ? nil : trimmed
        error = nil
        applyLocalDeviceLabel(normalized ?? "", pendingSync: true)

        if FileManager.default.fileExists(atPath: AdeckDaemonClient.controlSocketPath) {
            Task { @MainActor [weak self] in
                if let status = try? await AdeckDaemonClient.shared.updateRemoteHostConfig(
                    deviceLabel: normalized ?? ""
                ) {
                    self?.applyDaemonRemoteHostStatus(status)
                }
            }
        }

        guard signedIn, let api, let deviceID else {
            return true
        }
        do {
            let updated: RegisteredRemoteDevice = try await api.request(
                "devices/\(deviceID)",
                method: "PATCH",
                body: ["label": normalized ?? NSNull()]
            )
            applyLocalDeviceLabel(updated.label ?? "", pendingSync: false)
            if let hostName = updated.host_name, !hostName.isEmpty {
                defaultDeviceName = hostName
            }
            return true
        } catch let issue as RemoteAPIError where issue.unauthorized {
            stop(); signedIn = false; self.api = nil; clearAccountDetails(); AdeckDaemonStore.shared.clearForLogout()
            try? RemoteCredentialStore.save(nil); error = issue.localizedDescription
            Task { _ = try? await AdeckDaemonClient.shared.logoutCloud() }
            return false
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func applyLocalDeviceLabel(_ value: String, pendingSync: Bool) {
        if deviceLabel != value {
            deviceLabel = value
        }
        UserDefaults.standard.set(value, forKey: Self.deviceLabelKey)
        UserDefaults.standard.set(pendingSync, forKey: Self.deviceLabelPendingSyncKey)
        let resolvedName = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? defaultDeviceName
            : value
        providerBridge.updateProviderName(resolvedName)
    }

    func logout() async {
        isAuthMutationInFlight = true
        defer { isAuthMutationInFlight = false }
        stop()
        let client = api
        api = nil; signedIn = false; username = ""; error = nil
        deviceID = nil
        clearAccountDetails()
        applyLocalDeviceLabel("", pendingSync: false)
        AdeckDaemonStore.shared.clearForLogout()
        do { try RemoteCredentialStore.save(nil) } catch { self.error = error.localizedDescription }

        var revokedOnServer = false
        if FileManager.default.fileExists(atPath: AdeckDaemonClient.controlSocketPath) {
            _ = try? await AdeckDaemonClient.shared.clearRemoteHostCredentials()
            revokedOnServer = (try? await AdeckDaemonClient.shared.logoutCloud()) ?? false
        }
        if !revokedOnServer {
            do {
                let _: [String: Bool]? = try await client?.request("auth/logout", method: "POST")
            } catch {
                self.error = String(localized: "Logged out locally. Server revocation could not be confirmed.")
            }
        }
        await PersonalAIVaultService.shared.reconcileExperimentalGateWithDaemon()
    }
    private func scheduleConnection() {
        Task { @MainActor [weak self] in
            await self?.syncRemoteHostWithDaemon(ensureDaemon: true)
        }
    }

    func stop() {
        Task { await AdeckDaemonRuntime.shared.stopRemoteRuns() }
        publishTask?.cancel(); publishTask = nil
        framePublishTask?.cancel(); framePublishTask = nil
        mobileCommandPulseTask?.cancel(); mobileCommandPulseTask = nil
        mobilePulseActive = false
        activeMobileCommandCount = 0
        activeMobileAdeckDaemonRunIDs.removeAll()
        connected = false
        for id in Array(attachments.keys) { detach(id) }
        clearSurfaceStreams()
        updateMobileProcessingState()
    }
    private func disableMobileRemoteAccess() {
        publishTask?.cancel(); publishTask = nil
        framePublishTask?.cancel(); framePublishTask = nil
        mobileCommandPulseTask?.cancel(); mobileCommandPulseTask = nil
        mobilePulseActive = false
        activeMobileAdeckDaemonRunIDs.removeAll()
        for id in Array(attachments.keys) { detach(id) }
        clearSurfaceStreams()
        agentSnapshotRevision.advance()
    }
    private func updateMobileProcessingState() {
        let processing = enabled
            && connected
            && (
                !attachments.isEmpty
                    || daemonActiveProcessing > 0
                    || activeMobileCommandCount > 0
                    || !activeMobileAdeckDaemonRunIDs.isEmpty
                    || mobilePulseActive
            )
        if isMobileProcessing != processing {
            isMobileProcessing = processing
        }
    }
    private func triggerMobileCommandPulse() {
        guard enabled, connected else { return }
        mobilePulseActive = true
        updateMobileProcessingState()
        mobileCommandPulseTask?.cancel()
        mobileCommandPulseTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self else { return }
            self.mobilePulseActive = false
            self.mobileCommandPulseTask = nil
            self.updateMobileProcessingState()
        }
    }
    func notifyMobileAdeckDaemonRunEnded(runID: String?) {
        guard let runID else { return }
        locallySubmittedRunIDs.remove(runID)
        if activeMobileAdeckDaemonRunIDs.remove(runID) != nil {
            updateMobileProcessingState()
        }
    }
    private func surfaces() -> [Ghostty.SurfaceView] {
        BaseTerminalController.allLive.flatMap(\.allManagedSurfaces)
    }
    private func surface(_ id: String) -> Ghostty.SurfaceView? { surfaces().first { $0.id.uuidString == id } }
    private func terminal(_ view: Ghostty.SurfaceView) -> [String: Any] {
        let controller = BaseTerminalController.controller(owning: view)
        let titleOverride = controller?.titleOverride
        let hudContext = AdeckHUDManager.shared.currentAgentTitleContext(
            forSurfaceId: view.id.uuidString,
            foregroundProcess: {
                (
                    pid: view.surfaceModel?.foregroundPID,
                    executablePath: view.surfaceModel?.foregroundExecutablePath
                )
            }
        )
        let agentTitle = hudContext?.renamedTitle ?? hudContext?.sessionTitle
        let agentName: String? = hudContext?.source.flatMap { source in
            let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return VisualAgentPreferences.catalogAgent(forAnyID: trimmed)?.displayName ?? trimmed
        }
        let remoteHost: String? = {
            if case .remote(let endpoint) = view.sshConnectionState {
                let host = endpoint.groupLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                return host.isEmpty ? nil : host
            }
            return nil
        }()
        let cwd: String? = {
            let raw = (remoteHost != nil ? view.currentRemoteWorkingDirectory() : nil) ?? view.effectivePwd
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }()
        let resolvedName = RemoteTerminalTitleResolver.resolve(
            titleOverride: titleOverride,
            agentTitle: agentTitle,
            surfaceTitle: view.title,
            workingDirectory: cwd,
            remoteHost: remoteHost
        )
        var payload: [String: Any] = [
            "id": view.id.uuidString,
            "name": resolvedName,
            "ended": view.surface.map { ghostty_surface_process_exited($0) } ?? true,
        ]
        if let cwd {
            payload["cwd"] = cwd
        }
        if let agentName {
            payload["agent_name"] = agentName
        }
        if let remoteHost {
            payload["remote_host"] = remoteHost
        }
        return payload
    }
    private func publishTerminals() {
        publishTerminalsToProvider()
    }
    private func publishTerminalsToProvider() {
        guard providerBridge.isMounted else { return }
        providerBridge.send([
            "type": "terminals",
            "items": enabled ? surfaces().map(terminal) : [],
        ])
    }
    private func publishTerminalsSoon() {
        guard (connected || providerBridge.isMounted), enabled else { return }
        publishTask?.cancel()
        publishTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.publishTerminals()
        }
    }
    private func observeTerminalLifecycle() {
        guard terminalObservers.isEmpty else { return }
        let center = NotificationCenter.default
        terminalObservers.append(center.addObserver(
            forName: TerminalWindow.terminalDidAwake,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.publishTerminalsSoon() }
        })
        terminalObservers.append(center.addObserver(
            forName: TerminalWindow.terminalWillCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.publishTerminalsSoon() }
        })
        terminalObservers.append(center.addObserver(
            forName: Ghostty.Notification.ghosttyNewSplit,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.publishTerminalsSoon() }
        })
        terminalObservers.append(center.addObserver(
            forName: Ghostty.Notification.ghosttyCloseSurface,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.publishTerminalsSoon() }
        })
        terminalObservers.append(center.addObserver(
            forName: .agentSessionStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.publishTerminalsSoon() }
        })
        terminalObservers.append(center.addObserver(
            forName: .ghosttyRemoteContentDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.publishFramesSoon() }
        })
    }

    private func publishFramesSoon() {
        // Only poll surfaces while at least one remote client is actively attached.
        // Idle warm streams are refreshed on demand when a client resumes.
        guard (connected || providerBridge.isMounted), enabled, !attachments.isEmpty, framePublishTask == nil else { return }
        framePublishTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, let self else { return }
            self.framePublishTask = nil
            self.captureAndFanOutFrames()
        }
    }
    private func command(_ message: [String: Any]) {
        guard let requestID = message["request_id"] as? String, let operationID = message["operation_id"] as? String else { return }
        guard enabled else {
            sendReply(["type": "command_result", "request_id": requestID, "error": "remote_access_disabled"])
            return
        }
        triggerMobileCommandPulse()
        var result = commandResults[operationID] ?? [:]
        if result.isEmpty {
            if message["operation"] as? String == "create", let app = NSApp.delegate as? AppDelegate {
                let controller = TerminalController.newTab(app.ghostty, from: TerminalController.preferredParent?.window)
                    ?? TerminalController.newWindow(app.ghostty)
                if let view = controller.surfaceTree.first { result["data"] = terminal(view) } else { result["error"] = "terminal_unavailable" }
            } else if message["operation"] as? String == "close", let id = message["terminal_id"] as? String,
                      let view = surface(id), let controller = BaseTerminalController.controller(owning: view) {
                for cid in attachments.filter({ $0.value.terminalID == id }).map(\.key) { detach(cid) }
                controller.closeSurface(view, withConfirmation: false)
                result["data"] = ["closed": true]
            } else { result["error"] = "terminal_ended" }
            if commandResults.count >= 512 { commandResults.removeAll() }
            commandResults[operationID] = result
        }
        result["type"] = "command_result"; result["request_id"] = requestID
        publishTerminals(); sendReply(result)
    }
    private func agentCommand(_ message: [String: Any]) {
        guard let requestID = message["request_id"] as? String,
              let operationID = message["operation_id"] as? String,
              let action = message["action"] as? String,
              let payload = message["payload"] as? [String: Any] else { return }
        guard enabled else {
            sendReply(["type": "agent_command_result", "request_id": requestID, "error": "remote_access_disabled"])
            return
        }
        triggerMobileCommandPulse()
        var result = commandResults[operationID] ?? [:]
        if result.isEmpty {
            var scopedPayload = payload
            if action == "launch" { scopedPayload["remote_session_id"] = operationID }
            var materializedAttachmentPaths: [String] = []
            if action == "send_message" || action == "launch" {
                let textKey = (action == "launch") ? "task" : "text"
                guard let materialized = RemoteImageAttachment.applyingAttachments(
                    to: scopedPayload,
                    textKey: textKey
                ) else {
                    result["error"] = "invalid_attachment"
                    result["type"] = "agent_command_result"
                    result["request_id"] = requestID
                    if commandResults.count >= 512 { commandResults.removeAll() }
                    commandResults[operationID] = result
                    sendReply(result)
                    return
                }
                scopedPayload = materialized.payload
                materializedAttachmentPaths = materialized.attachmentPaths
            }
            if action == "upsert_quick_command" {
                if let raw = scopedPayload["command"] as? [String: Any],
                   let command = RemoteQuickCommand.fromDictionary(raw),
                   QuickCommandsStore.shared.upsert(command) {
                    result["data"] = ["accepted": true, "delivery": "quick_command_synced"]
                } else {
                    result["error"] = "invalid_quick_command"
                }
            } else if action == "delete_quick_command" {
                if let commandID = scopedPayload["command_id"] as? String,
                   !commandID.isEmpty {
                    _ = QuickCommandsStore.shared.delete(id: commandID)
                    result["data"] = ["accepted": true, "delivery": "quick_command_synced"]
                } else {
                    result["error"] = "invalid_quick_command"
                }
            } else {
                switch AdeckHUDManager.shared.performRemoteAgentAction(action, payload: scopedPayload) {
                case .accepted(let delivery):
                    var data: [String: Any] = ["accepted": true, "delivery": delivery]
                    if !materializedAttachmentPaths.isEmpty {
                        data["attachment_paths"] = materializedAttachmentPaths
                    }
                    result["data"] = data
                case .rejected(let code):
                    result["error"] = code
                }
            }
            if commandResults.count >= 512 { commandResults.removeAll() }
            commandResults[operationID] = result
        }
        result["type"] = "agent_command_result"
        result["request_id"] = requestID
        sendReply(result)
    }

    private func agentSessionsCommand(_ message: [String: Any]) {
        guard let commandID = message["command_id"] as? String, !commandID.isEmpty else { return }
        guard enabled else {
            sendAgentSessionsResult(commandID: commandID, error: "remote_access_disabled")
            return
        }
        guard let agentID = message["agent_id"] as? String,
              let cwd = message["cwd"] as? String,
              let limit = message["limit"] as? Int,
              1...50 ~= limit else { return }
        var isDirectory: ObjCBool = false
        guard cwd.hasPrefix("/"), !cwd.contains("\0"),
              FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            sendAgentSessionsResult(commandID: commandID, error: "invalid_directory_path")
            return
        }
        if AgentBotExecutionFilter.isBotManagedPath(cwd) {
            sendAgentSessionsResult(commandID: commandID, sessions: [])
            return
        }
        guard let launchAgent = ALAgentCatalog.agent(id: agentID),
              ALAgentCatalog.resolveBinary(launchAgent) != nil,
              launchAgent.supportsResume,
              let source = AgentRegistry.shared.source(id: Self.sessionSourceID(for: agentID)) else {
            sendAgentSessionsResult(commandID: commandID, error: "invalid_agent")
            return
        }
        activeMobileCommandCount += 1
        updateMobileProcessingState()
        let worker = Task.detached(priority: .utility) {
            AgentSessionScanner.sessions(source: source, cwd: cwd, limit: limit)
        }
        Task { [weak self] in
            let records = await worker.value
            guard let self else { return }
            self.activeMobileCommandCount = max(0, self.activeMobileCommandCount - 1)
            self.updateMobileProcessingState()
            guard !Task.isCancelled else { return }
            let sessions = AgentSessionRunning.applyingLiveFlags(records)
                .filter { !$0.isRunning && !$0.isBotExecutionRecord(inDirectory: cwd) }
            self.sendAgentSessionsResult(commandID: commandID, sessions: sessions)
        }
    }

    private func agentDetailCommand(_ message: [String: Any]) {
        guard let commandID = message["command_id"] as? String, !commandID.isEmpty else { return }
        guard enabled else {
            sendReply([
                "type": "agent_detail_result",
                "command_id": commandID,
                "ok": false,
                "error": "remote_access_disabled",
            ])
            return
        }
        guard let sessionID = message["session_id"] as? String, !sessionID.isEmpty else {
            sendReply([
                "type": "agent_detail_result",
                "command_id": commandID,
                "ok": false,
                "error": "invalid_request",
            ])
            return
        }
        let terminalID = message["terminal_id"] as? String
        let source = message["source"] as? String
        let cwd = message["cwd"] as? String
        let maxTurnsCap = 100
        let maxPayloadBytes = RemoteAgentDetailService.encryptedChannelMaxPayloadBytes
        let maxTurns = max(1, min(message["max_turns"] as? Int ?? 30, maxTurnsCap))
        let beforeTurnIndex: Int? = (message["before_turn_index"] as? NSNumber)
            .map(\.intValue)
            .flatMap { $0 >= 0 ? $0 : nil }
        let knownContentSignature: Int? = beforeTurnIndex == nil
            ? (message["known_content_signature"] as? NSNumber).map(\.intValue)
            : nil
        let currentRevision = agentSnapshotRevision.value
        let beforeTag = beforeTurnIndex.map(String.init) ?? "end"
        let cacheKey = "\(sessionID)::\(terminalID ?? "")::\(maxTurns)::b\(beforeTag)::r\(currentRevision)"

        let sendDetailEnvelope: (Data) -> Void = { [weak self] detailData in
            guard let self else { return }
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let idData = try? JSONSerialization.data(withJSONObject: [commandID]),
                      let idArray = String(data: idData, encoding: .utf8),
                      idArray.count >= 2 else {
                    return
                }
                let encodedID = String(idArray.dropFirst().dropLast())
                var payloadJSON: String?
                if let knownSig = knownContentSignature,
                   let obj = try? JSONSerialization.jsonObject(with: detailData) as? [String: Any],
                   let actualSig = (obj["content_signature"] as? NSNumber)?.intValue,
                   actualSig == knownSig {
                    let compact: [String: Any] = [
                        "unchanged": true,
                        "session_id": sessionID,
                        "content_signature": actualSig,
                        "snapshot_revision": obj["snapshot_revision"] ?? currentRevision,
                        "total_turns": obj["total_turns"] ?? 0,
                    ]
                    if let compactData = try? JSONSerialization.data(withJSONObject: compact),
                       let compactStr = String(data: compactData, encoding: .utf8) {
                        payloadJSON = compactStr
                    }
                }
                guard let detailJSON = payloadJSON ?? String(data: detailData, encoding: .utf8) else {
                    return
                }
                let envelope = "{\"type\":\"agent_detail_result\",\"command_id\":\(encodedID),\"ok\":true,\"detail\":\(detailJSON)}"
                await MainActor.run { [weak self] in
                    self?.sendPreEncodedReply(envelope)
                }
            }
        }

        // Reuse a very recent serialization or coalesce overlapping requests for the
        // same session so rapid mobile refreshes do not parse multi-MB transcripts in parallel.
        if let cached = agentDetailCache[cacheKey],
           Date().timeIntervalSince(cached.loadedAt) < 1.5 {
            sendDetailEnvelope(cached.detailJSONData)
            return
        }

        let loadTask: Task<Data?, Never>
        if let existing = inFlightAgentDetailTasks[cacheKey] {
            loadTask = existing
        } else {
            let context = RemoteAgentDetailService.makeLookupContext(
                sessionID: sessionID,
                terminalID: terminalID,
                source: source,
                cwd: cwd,
                maxTurns: maxTurns,
                beforeTurnIndex: beforeTurnIndex,
                maxTurnsCap: maxTurnsCap,
                maxPayloadBytes: maxPayloadBytes,
                snapshotRevision: currentRevision
            )
            // Local sessions are resolved natively inside adeck-daemon; provider
            // requests reach Adeck.app only for remote SSH sessions whose transcripts
            // are fetched through the local SSH terminal bridge.
            let created = Task.detached(priority: .userInitiated) { () -> Data? in
                let detail = RemoteAgentDetailService.loadDetailDictionary(context: context)
                return try? JSONSerialization.data(withJSONObject: detail)
            }
            inFlightAgentDetailTasks[cacheKey] = created
            loadTask = created
            Task { [weak self] in
                let detailData = await created.value
                guard let self else { return }
                self.inFlightAgentDetailTasks.removeValue(forKey: cacheKey)
                if let detailData {
                    if self.agentDetailCache.count >= 16 {
                        self.agentDetailCache.removeAll(keepingCapacity: true)
                    }
                    self.agentDetailCache[cacheKey] = CachedAgentDetailPayload(
                        loadedAt: Date(),
                        detailJSONData: detailData
                    )
                }
            }
        }

        Task { [weak self] in
            let detailData = await loadTask.value
            guard !Task.isCancelled, let self else { return }
            guard let detailData else {
                self.sendReply([
                    "type": "agent_detail_result",
                    "command_id": commandID,
                    "ok": false,
                    "error": "agent_detail_failed",
                ])
                return
            }
            sendDetailEnvelope(detailData)
        }
    }

    private static func sessionSourceID(for agentID: String) -> String {
        switch agentID {
        case "traeCli": "traecli"
        case "openCode": "opencode"
        default: agentID
        }
    }

    private func sendAgentSessionsResult(
        commandID: String,
        sessions: [AgentSessionRecord] = [],
        error: String? = nil
    ) {
        var message: [String: Any] = [
            "type": "agent_sessions_result",
            "command_id": commandID,
        ]
        if let error {
            message["ok"] = false
            message["error"] = error
        } else {
            let formatter = ISO8601DateFormatter()
            message["ok"] = true
            message["sessions"] = sessions.map {
                [
                    "id": $0.id,
                    "title": String($0.title.prefix(1024)),
                    "last_modified": formatter.string(from: $0.lastModified),
                    "is_running": $0.isRunning,
                ]
            }
        }
        sendReply(message)
    }

    func loadAdeckDaemonSnapshot(conversationID: String? = nil) async throws -> AdeckDaemonConversationSnapshot {
        guard signedIn, let api, let deviceID else {
            throw RemoteAPIError(code: "sign_in_required", status: 401)
        }
        guard adeckDaemonTransportAllowed else {
            throw RemoteAPIError(code: "bot_requires_secure_transport", status: 0)
        }
        if let conversationID {
            return try await api.request("devices/\(deviceID)/bots/conversations/\(conversationID)")
        }
        return try await api.request("devices/\(deviceID)/bots")
    }

    func loadAdeckDaemonConversations(limit: Int = 50) async throws -> [AdeckDaemonConversationSummary] {
        guard signedIn, let api, let deviceID else {
            throw RemoteAPIError(code: "sign_in_required", status: 401)
        }
        guard adeckDaemonTransportAllowed else {
            throw RemoteAPIError(code: "bot_requires_secure_transport", status: 0)
        }
        let response: AdeckDaemonConversationListResponse = try await api.request(
            "devices/\(deviceID)/bots/conversations?limit=\(max(1, min(limit, 100)))"
        )
        return response.items
    }

    func createAdeckDaemonConversation(title: String? = nil) async throws -> AdeckDaemonConversationSnapshot {
        guard signedIn, let api, let deviceID else {
            throw RemoteAPIError(code: "sign_in_required", status: 401)
        }
        guard adeckDaemonTransportAllowed else {
            throw RemoteAPIError(code: "bot_requires_secure_transport", status: 0)
        }
        var payload: [String: Any] = [:]
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["title"] = title
        }
        return try await api.request(
            "devices/\(deviceID)/bots/conversations",
            method: "POST",
            body: payload
        )
    }

    func updateAdeckDaemonConversation(
        conversationID: String,
        title: String?? = nil,
        pinned: Bool? = nil
    ) async throws -> AdeckDaemonConversationSummary {
        guard signedIn, let api, let deviceID else {
            throw RemoteAPIError(code: "sign_in_required", status: 401)
        }
        guard adeckDaemonTransportAllowed else {
            throw RemoteAPIError(code: "bot_requires_secure_transport", status: 0)
        }
        var payload: [String: Any] = [:]
        if let title {
            payload["title"] = title ?? NSNull()
        }
        if let pinned {
            payload["pinned"] = pinned
        }
        return try await api.request(
            "devices/\(deviceID)/bots/conversations/\(conversationID)",
            method: "PATCH",
            body: payload
        )
    }

    func deleteAdeckDaemonConversation(conversationID: String) async throws -> AdeckDaemonConversationDeleteResult {
        guard signedIn, let api, let deviceID else {
            throw RemoteAPIError(code: "sign_in_required", status: 401)
        }
        guard adeckDaemonTransportAllowed else {
            throw RemoteAPIError(code: "bot_requires_secure_transport", status: 0)
        }
        return try await api.request(
            "devices/\(deviceID)/bots/conversations/\(conversationID)",
            method: "DELETE"
        )
    }

    func submitAdeckDaemonMessage(
        text: String,
        operationID: String,
        expectedVersion: Int,
        conversationID: String? = nil
    ) async throws -> AdeckDaemonSubmission {
        guard signedIn, let api, let deviceID else {
            throw RemoteAPIError(code: "sign_in_required", status: 401)
        }
        guard adeckDaemonTransportAllowed else {
            throw RemoteAPIError(code: "bot_requires_secure_transport", status: 0)
        }
        let path = if let conversationID {
            "devices/\(deviceID)/bots/conversations/\(conversationID)/messages"
        } else {
            "devices/\(deviceID)/bots/messages"
        }
        inFlightLocalAdeckDaemonSubmissions += 1
        defer { inFlightLocalAdeckDaemonSubmissions = max(0, inFlightLocalAdeckDaemonSubmissions - 1) }
        let submission: AdeckDaemonSubmission = try await api.request(path, method: "POST", body: [
            "operation_id": operationID,
            "expected_version": expectedVersion,
            "text": text,
        ])
        let runID = submission.run.id
        if locallySubmittedRunIDs.count >= 64 {
            locallySubmittedRunIDs.removeAll()
        }
        locallySubmittedRunIDs.insert(runID)
        if activeMobileAdeckDaemonRunIDs.remove(runID) != nil {
            updateMobileProcessingState()
        }
        return submission
    }

    func cancelAdeckDaemonRun(conversationID: String, runID: String) async throws {
        guard signedIn, let api else {
            throw RemoteAPIError(code: "sign_in_required", status: 401)
        }
        guard adeckDaemonTransportAllowed else {
            throw RemoteAPIError(code: "bot_requires_secure_transport", status: 0)
        }
        let _: AdeckDaemonCancelResult = try await api.request(
            "bots/conversations/\(conversationID)/runs/\(runID)/cancel",
            method: "POST"
        )
    }

    /// Retained for compatibility with `AdeckDaemonRuntime`; remote Bot frames
    /// are hosted directly by `adeck-daemon`.
    func sendAdeckDaemonFrame(_ _: [String: Any]) {}

    private func scheduleFallbackInitialSync(for id: String, generation: UUID) {
        guard let item = attachments[id], item.generation == generation else { return }
        item.initialSyncTask?.cancel()
        item.initialSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self,
                  let current = self.attachments[id],
                  current.generation == generation,
                  current.ready,
                  current.needsInitialSync else { return }
            current.initialSyncTask = nil
            self.sendFullSnapshot(to: id, forceCapture: true)
        }
    }

    private func detach(_ id: String) {
        guard let item = attachments.removeValue(forKey: id) else { return }
        item.resizeTask?.cancel()
        item.resizeTask = nil
        item.initialSyncTask?.cancel()
        item.initialSyncTask = nil
        updateMobileProcessingState()
        let terminalID = item.terminalID
        if let raw = surface(terminalID)?.surface {
            if let size = item.originalSize,
               !attachments.values.contains(where: { $0.terminalID == terminalID && $0.originalSize != nil }) {
                ghostty_surface_set_size(raw, size.width_px, size.height_px)
            }
            if !attachments.values.contains(where: { $0.terminalID == terminalID }) {
                // Keep the surface stream warm briefly so switching back to this tab
                // on mobile can resume incrementally without a full snapshot flash.
                surfaceIdleTimers[terminalID]?.cancel()
                surfaceIdleTimers[terminalID] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(60))
                    guard !Task.isCancelled, let self else { return }
                    guard !self.attachments.values.contains(where: { $0.terminalID == terminalID }) else { return }
                    self.surfaceIdleTimers.removeValue(forKey: terminalID)
                    self.surfaceStreams.removeValue(forKey: terminalID)
                    if let currentRaw = self.surface(terminalID)?.surface {
                        ghostty_surface_remote_set_active(currentRaw, false)
                    }
                }
            }
        } else {
            surfaceIdleTimers.removeValue(forKey: terminalID)?.cancel()
            surfaceStreams.removeValue(forKey: terminalID)
        }
    }

    private func clearSurfaceStreams() {
        for timer in surfaceIdleTimers.values { timer.cancel() }
        surfaceIdleTimers.removeAll()
        for terminalID in surfaceStreams.keys {
            if let raw = surface(terminalID)?.surface {
                ghostty_surface_remote_set_active(raw, false)
            }
        }
        surfaceStreams.removeAll()
    }

    private func input(_ object: [String: Any], id: String) {
        guard let item = attachments[id],
              providerBridge.isMounted,
              let view = surface(item.terminalID), let raw = view.surface,
              !ghostty_surface_process_exited(raw) else { return }
        switch object["type"] as? String {
        case "input":
            guard let text = object["data"] as? String, let data = Data(base64Encoded: text), !data.isEmpty, data.count <= 64 * 1024 else { return }
            let success = data.withUnsafeBytes { bytes in ghostty_surface_remote_input(raw, bytes.baseAddress!.assumingMemoryBound(to: CChar.self), UInt(data.count)) }
            send(["type": "ack", "id": object["id"] as? String ?? "", "success": success], id: id)
        case "output_ack":
            if let seq = object["seq"] as? Int, seq > item.ackedSeq {
                item.ackedSeq = seq
                if let stream = surfaceStreams[item.terminalID], item.lastSentSeq < stream.latestSeq {
                    publishFramesSoon()
                }
            }
        case "resume":
            item.initialSyncTask?.cancel()
            item.initialSyncTask = nil
            handleResumeOrSync(object, id: id)
        case "sync":
            item.initialSyncTask?.cancel()
            item.initialSyncTask = nil
            if object["stream_token"] is String, object["last_seq"] is Int {
                handleResumeOrSync(object, id: id)
            } else {
                sendFullSnapshot(to: id, forceCapture: true)
            }
        case "resize":
            guard let cols = object["cols"] as? Int, let rows = object["rows"] as? Int,
                  (10...400).contains(cols), (3...200).contains(rows) else { return }
            let policy = RemoteTerminalResizePolicy.parse(object["policy"] as? String)
            guard policy == .fitMobile else { return }
            let currentSize = ghostty_surface_size(raw)
            if Int(currentSize.columns) == cols && Int(currentSize.rows) == rows {
                return
            }
            let generation = item.generation
            let terminalID = item.terminalID
            item.resizeTask?.cancel()
            item.resizeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self,
                      let activeItem = self.attachments[id],
                      activeItem.generation == generation,
                      let currentView = self.surface(terminalID),
                      let currentRaw = currentView.surface,
                      !ghostty_surface_process_exited(currentRaw) else { return }
                let size = ghostty_surface_size(currentRaw)
                guard Int(size.columns) != cols || Int(size.rows) != rows else {
                    activeItem.resizeTask = nil
                    return
                }
                if activeItem.originalSize == nil { activeItem.originalSize = size }
                ghostty_surface_set_size(
                    currentRaw,
                    UInt32(cols) * size.cell_width_px,
                    UInt32(rows) * size.cell_height_px
                )
                // Wait briefly for Ghostty's async Termio thread to apply the new grid
                // so the snapshot matches the settled dimensions instead of flickering old->new.
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled,
                      let settledItem = self.attachments[id],
                      settledItem.generation == generation else { return }
                settledItem.resizeTask = nil
                self.sendFullSnapshot(to: id, forceCapture: true)
            }
        default:
            return
        }
    }

    private func handleResumeOrSync(_ object: [String: Any], id: String) {
        guard let item = attachments[id], item.ready else { return }
        let terminalID = item.terminalID
        guard let raw = surface(terminalID)?.surface, !ghostty_surface_process_exited(raw) else {
            send(["type": "ended"], id: id)
            return
        }
        // Flush any pending dirty surface state into the ring buffer first so
        // resume evaluation sees the latest seq and frames.
        _ = captureIntoStream(terminalID: terminalID, raw: raw, forceSnapshot: false)
        guard let stream = surfaceStreams[terminalID],
              let clientToken = object["stream_token"] as? String,
              let clientSeq = object["last_seq"] as? Int else {
            sendFullSnapshot(to: id, forceCapture: true)
            return
        }
        switch stream.evaluateResume(streamToken: clientToken, lastSeq: clientSeq) {
        case .resumed(let missed):
            let header: [String: Any] = [
                "type": "resumed",
                "stream_token": stream.streamToken,
                "seq": stream.latestSeq,
                "cols": stream.lastCols,
                "rows": stream.lastRows,
            ]
            guard send(header, id: id) else { return }
            item.needsInitialSync = false
            item.lastSentSeq = clientSeq
            for frame in missed {
                if send(frame.payload, id: id) {
                    item.lastSentSeq = frame.seq
                } else {
                    break
                }
            }
        case .needsSnapshot:
            sendFullSnapshot(to: id, forceCapture: true)
        }
    }

    private func sendFullSnapshot(to id: String, forceCapture: Bool) {
        guard let item = attachments[id], item.ready else { return }
        let terminalID = item.terminalID
        guard let raw = surface(terminalID)?.surface, !ghostty_surface_process_exited(raw) else {
            send(["type": "ended"], id: id)
            return
        }
        if forceCapture || surfaceStreams[terminalID]?.lastSnapshot == nil {
            _ = captureIntoStream(terminalID: terminalID, raw: raw, forceSnapshot: true)
        }
        guard let snapshotFrame = surfaceStreams[terminalID]?.lastSnapshot else { return }
        if send(snapshotFrame.payload, id: id) {
            item.needsInitialSync = false
            item.lastSentSeq = snapshotFrame.seq
        }
    }

    private func captureAndFanOutFrames() {
        let terminalIDs = Set(attachments.values.map(\.terminalID))
        for terminalID in terminalIDs {
            let terminalAttachments = attachments.filter { $0.value.terminalID == terminalID && $0.value.ready }
            guard let raw = surface(terminalID)?.surface, !ghostty_surface_process_exited(raw) else {
                for (cid, _) in terminalAttachments {
                    send(["type": "ended"], id: cid)
                }
                surfaceIdleTimers.removeValue(forKey: terminalID)?.cancel()
                surfaceStreams.removeValue(forKey: terminalID)
                continue
            }
            let capturedFrame = captureIntoStream(terminalID: terminalID, raw: raw, forceSnapshot: false)
            guard let stream = surfaceStreams[terminalID], stream.latestSeq > 0 else { continue }
            for (cid, item) in terminalAttachments {
                guard !item.needsInitialSync else { continue }
                guard item.lastSentSeq < stream.latestSeq else { continue }
                if isAttachmentBackpressured(item) {
                    continue
                }
                if let missed = stream.frames(after: item.lastSentSeq) {
                    for frame in missed {
                        if isAttachmentBackpressured(item) {
                            break
                        }
                        if send(frame.payload, id: cid) {
                            item.lastSentSeq = frame.seq
                        } else {
                            break
                        }
                    }
                } else if let latestSnapshot = capturedFrame?.kind == "snapshot" ? capturedFrame : stream.lastSnapshot {
                    if send(latestSnapshot.payload, id: cid) {
                        item.lastSentSeq = latestSnapshot.seq
                    }
                }
            }
        }
    }

    private func isAttachmentBackpressured(_ item: Attachment) -> Bool {
        if item.ackedSeq > 0 && (item.lastSentSeq - item.ackedSeq) >= 24 {
            return true
        }
        return providerBridge.isBackpressured
    }

    @discardableResult
    private func captureIntoStream(
        terminalID: String,
        raw: ghostty_surface_t,
        forceSnapshot: Bool
    ) -> RemoteTerminalStreamFrame? {
        if forceSnapshot {
            ghostty_surface_remote_force_snapshot(raw)
        }
        var stream = surfaceStreams[terminalID] ?? RemoteTerminalStreamBuffer()
        let needsSnapshot = forceSnapshot || stream.baselineSeq == 0 || ghostty_surface_remote_needs_snapshot(raw)
        var text = ghostty_text_s()
        let captured = needsSnapshot
            ? ghostty_surface_remote_snapshot(raw, &text)
            : ghostty_surface_remote_delta(raw, &text)
        guard captured, let bytes = text.text else {
            surfaceStreams[terminalID] = stream
            return nil
        }
        defer { ghostty_surface_free_text(raw, &text) }
        let data = Data(bytes: bytes, count: Int(text.text_len))
        let size = ghostty_surface_size(raw)
        let cols = Int(size.columns)
        let rows = Int(size.rows)
        let frame: RemoteTerminalStreamFrame?
        if needsSnapshot {
            frame = stream.recordSnapshot(data: data, cols: cols, rows: rows)
        } else {
            frame = stream.recordDelta(data: data, cols: cols, rows: rows)
        }
        surfaceStreams[terminalID] = stream
        return frame
    }

    @discardableResult
    private func send(_ object: [String: Any], id: String) -> Bool {
        guard let item = attachments[id], providerBridge.isMounted else { return false }
        providerBridge.send([
            "type": "terminal_frame",
            "connection_id": id,
            "terminal_id": item.terminalID,
            "payload": object,
        ])
        return true
    }
}
#endif
