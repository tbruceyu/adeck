import Foundation
import ImageIO
import Nuke
import os
import UIKit

// MARK: - Remote Image URL Encoding

/// Canonical versioned URL scheme used to cache remote Mac files inside Nuke's
/// unified memory + disk caches alongside standard HTTP/HTTPS network images.
enum MobileRemoteImageURL {
    static let scheme = "adeck-remote-image"

    struct Components: Equatable, Sendable {
        let accountID: String
        let deviceID: String
        let path: String
        let size: UInt64
        let mtimeMillis: Int64
    }

    static func makeURL(
        accountID: String,
        deviceID: String,
        path: String,
        size: UInt64,
        mtime: Double
    ) -> URL? {
        let mtimeMillis = Int64((mtime * 1000.0).rounded())
        return makeURL(
            accountID: accountID,
            deviceID: deviceID,
            path: path,
            size: size,
            mtimeMillis: mtimeMillis
        )
    }

    static func makeURL(
        accountID: String,
        deviceID: String,
        path: String,
        size: UInt64,
        mtimeMillis: Int64
    ) -> URL? {
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = "remote"
        comps.path = "/file"
        comps.queryItems = [
            URLQueryItem(name: "account", value: accountID),
            URLQueryItem(name: "device", value: deviceID),
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "size", value: String(size)),
            URLQueryItem(name: "mtime", value: String(mtimeMillis)),
        ]
        return comps.url
    }

    static func parse(_ url: URL) -> Components? {
        guard url.scheme == scheme,
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = comps.queryItems else {
            return nil
        }
        var dict: [String: String] = [:]
        for item in items {
            if let value = item.value {
                dict[item.name] = value
            }
        }
        guard let accountID = dict["account"], !accountID.isEmpty,
              let deviceID = dict["device"], !deviceID.isEmpty,
              let path = dict["path"], !path.isEmpty,
              let sizeStr = dict["size"], let size = UInt64(sizeStr),
              let mtimeStr = dict["mtime"], let mtimeMillis = Int64(mtimeStr) else {
            return nil
        }
        return Components(
            accountID: accountID,
            deviceID: deviceID,
            path: path,
            size: size,
            mtimeMillis: mtimeMillis
        )
    }

    static func isRemoteImageURL(_ url: URL?) -> Bool {
        url?.scheme == scheme
    }
}

// MARK: - Persisted Stat / Version Index (Stale-While-Revalidate + Offline Cache)

struct RemoteImageVersionEntry: Codable, Equatable, Sendable {
    let accountID: String
    let deviceID: String
    let path: String
    let name: String
    let size: UInt64
    let mtime: Double
    let mimeType: String?
    var lastCheckedAt: Date
    var lastAccessedAt: Date
    let isImmutable: Bool

    init(
        accountID: String,
        deviceID: String,
        path: String,
        name: String,
        size: UInt64,
        mtime: Double,
        mimeType: String?,
        lastCheckedAt: Date,
        lastAccessedAt: Date,
        isImmutable: Bool = false
    ) {
        self.accountID = accountID
        self.deviceID = deviceID
        self.path = path
        self.name = name
        self.size = size
        self.mtime = mtime
        self.mimeType = mimeType
        self.lastCheckedAt = lastCheckedAt
        self.lastAccessedAt = lastAccessedAt
        self.isImmutable = isImmutable
    }

    private enum CodingKeys: String, CodingKey {
        case accountID, deviceID, path, name, size, mtime, mimeType, lastCheckedAt, lastAccessedAt, isImmutable
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        accountID = try container.decode(String.self, forKey: .accountID)
        deviceID = try container.decode(String.self, forKey: .deviceID)
        path = try container.decode(String.self, forKey: .path)
        name = try container.decode(String.self, forKey: .name)
        size = try container.decode(UInt64.self, forKey: .size)
        mtime = try container.decode(Double.self, forKey: .mtime)
        mimeType = try container.decodeIfPresent(String.self, forKey: .mimeType)
        lastCheckedAt = try container.decode(Date.self, forKey: .lastCheckedAt)
        lastAccessedAt = try container.decode(Date.self, forKey: .lastAccessedAt)
        isImmutable = try container.decodeIfPresent(Bool.self, forKey: .isImmutable) ?? false
    }

    var mtimeMillis: Int64 {
        Int64((mtime * 1000.0).rounded())
    }

    var versionedURL: URL? {
        MobileRemoteImageURL.makeURL(
            accountID: accountID,
            deviceID: deviceID,
            path: path,
            size: size,
            mtimeMillis: mtimeMillis
        )
    }

    var lookupKey: String {
        Self.makeLookupKey(accountID: accountID, deviceID: deviceID, path: path)
    }

    static func makeLookupKey(accountID: String, deviceID: String, path: String) -> String {
        "\(accountID)::\(deviceID)::\(path)"
    }

    func matches(stat: RemoteFileStat) -> Bool {
        size == stat.size && mtimeMillis == Int64((stat.mtime * 1000.0).rounded())
    }
}

/// Bounded LRU index mapping `(accountID, deviceID, path)` to its last known
/// remote file metadata so cached images render immediately on revisit or cold
/// restart and automatically invalidate whenever `size` or `mtime` changes on Mac.
@MainActor
final class RemoteImageVersionIndex {
    static let defaultMaxEntries = 500
    static let defaultFreshnessTTL: TimeInterval = 30

    private let storageURL: URL?
    private let maxEntries: Int
    private var entries: [String: RemoteImageVersionEntry] = [:]
    private var persistTask: Task<Void, Never>?
    private var hydrateTask: Task<Void, Never>?

    init(storageURL: URL?, maxEntries: Int = defaultMaxEntries) {
        self.storageURL = storageURL
        self.maxEntries = max(1, maxEntries)
        startAsyncHydration()
    }

    /// Awaits initial off-main-thread disk hydration before cache-first remote
    /// image lookups so cold launches never block `@MainActor` on JSON decoding.
    func ensureHydrated() async {
        await hydrateTask?.value
    }

    var count: Int { entries.count }

    func entry(accountID: String, deviceID: String, path: String, touch: Bool = true) -> RemoteImageVersionEntry? {
        let key = RemoteImageVersionEntry.makeLookupKey(accountID: accountID, deviceID: deviceID, path: path)
        guard var entry = entries[key] else { return nil }
        if touch {
            entry.lastAccessedAt = Date()
            entries[key] = entry
        }
        return entry
    }

    func isFresh(
        _ entry: RemoteImageVersionEntry,
        now: Date = Date(),
        ttl: TimeInterval = defaultFreshnessTTL
    ) -> Bool {
        now.timeIntervalSince(entry.lastCheckedAt) < ttl
    }

    /// Upserts metadata for a remote file and returns the superseded versioned URL
    /// (if the file changed on disk) so callers can evict the stale Nuke entry.
    @discardableResult
    func upsert(
        accountID: String,
        deviceID: String,
        stat: RemoteFileStat,
        now: Date = Date()
    ) -> URL? {
        let key = RemoteImageVersionEntry.makeLookupKey(accountID: accountID, deviceID: deviceID, path: stat.path)
        var supersededURL: URL?
        if let existing = entries[key], !existing.matches(stat: stat) {
            supersededURL = existing.versionedURL
        }
        entries[key] = RemoteImageVersionEntry(
            accountID: accountID,
            deviceID: deviceID,
            path: stat.path,
            name: stat.name,
            size: stat.size,
            mtime: stat.mtime,
            mimeType: stat.mime_type,
            lastCheckedAt: now,
            lastAccessedAt: now,
            isImmutable: MobileImagePipeline.isImmutableAttachmentPath(stat.path)
        )
        trimIfNeeded()
        schedulePersist()
        return supersededURL
    }

    /// Persists an immutable entry for an image uploaded directly from this iOS
    /// device so future previews always serve straight from local memory/disk
    /// cache with zero remote `fileStat` or download round-trips.
    @discardableResult
    func upsertImmutableLocalUpload(
        accountID: String,
        deviceID: String,
        path: String,
        size: UInt64,
        mimeType: String?,
        now: Date = Date()
    ) -> (entry: RemoteImageVersionEntry, supersededURL: URL?) {
        let key = RemoteImageVersionEntry.makeLookupKey(accountID: accountID, deviceID: deviceID, path: path)
        let existing = entries[key]
        let name = URL(fileURLWithPath: path).lastPathComponent
        let entry = RemoteImageVersionEntry(
            accountID: accountID,
            deviceID: deviceID,
            path: path,
            name: name.isEmpty ? "image.jpg" : name,
            size: size,
            mtime: 0,
            mimeType: mimeType,
            lastCheckedAt: now,
            lastAccessedAt: now,
            isImmutable: true
        )
        let supersededURL = (existing?.versionedURL != entry.versionedURL) ? existing?.versionedURL : nil
        entries[key] = entry
        trimIfNeeded()
        schedulePersist()
        return (entry, supersededURL)
    }

    func markChecked(accountID: String, deviceID: String, path: String, now: Date = Date()) {
        let key = RemoteImageVersionEntry.makeLookupKey(accountID: accountID, deviceID: deviceID, path: path)
        guard var entry = entries[key] else { return }
        entry.lastCheckedAt = now
        entry.lastAccessedAt = now
        entries[key] = entry
        schedulePersist()
    }

    @discardableResult
    func remove(accountID: String, deviceID: String, path: String) -> URL? {
        let key = RemoteImageVersionEntry.makeLookupKey(accountID: accountID, deviceID: deviceID, path: path)
        guard let removed = entries.removeValue(forKey: key) else { return nil }
        schedulePersist()
        return removed.versionedURL
    }

    @discardableResult
    func removeAccount(_ accountID: String) -> [URL] {
        var removedURLs: [URL] = []
        let keysToRemove = entries.compactMap { key, entry in
            entry.accountID == accountID ? key : nil
        }
        for key in keysToRemove {
            if let url = entries.removeValue(forKey: key)?.versionedURL {
                removedURLs.append(url)
            }
        }
        if !keysToRemove.isEmpty {
            persistNow()
        }
        return removedURLs
    }

    func removeAll() {
        hydrateTask?.cancel()
        hydrateTask = nil
        entries.removeAll()
        persistTask?.cancel()
        persistTask = nil
        if let storageURL {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: storageURL)
            }
        }
    }

    func flushPersistence() {
        persistNow()
    }

    private func trimIfNeeded() {
        guard entries.count > maxEntries else { return }
        let overflow = entries.count - maxEntries
        let oldestKeys = entries
            .sorted { $0.value.lastAccessedAt < $1.value.lastAccessedAt }
            .prefix(overflow)
            .map(\.key)
        for key in oldestKeys {
            entries.removeValue(forKey: key)
        }
    }

    private func startAsyncHydration() {
        guard let storageURL else { return }
        hydrateTask = Task { @MainActor [weak self] in
            let decoded: [RemoteImageVersionEntry]? = await Task.detached(priority: .utility) {
                guard let data = try? Data(contentsOf: storageURL) else { return nil }
                return try? JSONDecoder().decode([RemoteImageVersionEntry].self, from: data)
            }.value
            guard !Task.isCancelled, let self, let decoded else { return }
            for item in decoded where self.entries[item.lookupKey] == nil {
                self.entries[item.lookupKey] = item
            }
            self.trimIfNeeded()
        }
    }

    private func schedulePersist() {
        guard storageURL != nil else { return }
        persistTask?.cancel()
        persistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            self?.persistNow()
        }
    }

    private func persistNow() {
        persistTask?.cancel()
        persistTask = nil
        guard let storageURL else { return }
        let snapshot = Array(entries.values)
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            let dir = storageURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: storageURL, options: .atomic)
        }
    }
}

// MARK: - Hybrid Nuke DataLoader (HTTP/HTTPS + Remote Mac Transfer)

struct RemoteImageFetchContext: @unchecked Sendable {
    let api: RemoteAPI
    let accountID: String
    let deviceID: String
    let mode: String
    let stat: RemoteFileStat
    let onUnauthorized: (@MainActor (String) -> Void)?
    let onProgress: (@MainActor (RemoteFileTransferProgress) -> Void)?
}

/// Bounded pool of `MobileFileTransferClient` instances shared across Nuke
/// remote-image downloads so rapid gallery swipes and thumbnails reuse warm
/// WebRTC/Relay connections and automatically tear down when idle or backgrounded.
@MainActor
final class MobileRemoteImageTransferPool {
    private static let maxCachedClients = 2
    private static let idleDisconnectSeconds: UInt64 = 60

    @MainActor
    private final class Slot {
        let key: String
        let accountID: String
        let client = MobileFileTransferClient()
        var activeStreams = 0
        var lastUsedAt = Date()
        var idleTask: Task<Void, Never>?

        init(key: String, accountID: String) {
            self.key = key
            self.accountID = accountID
        }
    }

    private var slots: [String: Slot] = [:]

    func stream(
        context: RemoteImageFetchContext,
        onChunk: @escaping @Sendable (Data) async throws -> Void
    ) async throws -> RemoteFileStreamSummary {
        let slotKey = "\(context.accountID)::\(context.deviceID)"
        let slot = acquireSlot(key: slotKey, accountID: context.accountID)
        slot.idleTask?.cancel()
        slot.idleTask = nil
        slot.activeStreams += 1
        slot.lastUsedAt = Date()
        slot.client.onUnauthorized = context.onUnauthorized

        defer {
            slot.activeStreams = max(0, slot.activeStreams - 1)
            slot.lastUsedAt = Date()
            if slot.activeStreams == 0 {
                scheduleIdleDisconnect(for: slot)
            }
        }

        return try await slot.client.streamChunks(
            api: context.api,
            deviceID: context.deviceID,
            mode: context.mode,
            stat: context.stat,
            onChunk: onChunk,
            onProgress: { progress in
                context.onProgress?(progress)
            }
        )
    }

    func disconnectAccount(_ accountID: String) {
        let matching = slots.values.filter { $0.accountID == accountID }
        for slot in matching {
            slot.idleTask?.cancel()
            slot.client.disconnect(error: nil)
            slots.removeValue(forKey: slot.key)
        }
    }

    func disconnectAll(forBackground: Bool = false) {
        for slot in slots.values {
            slot.idleTask?.cancel()
            if forBackground {
                slot.client.disconnectForBackground()
            } else {
                slot.client.disconnect(error: nil)
            }
        }
        slots.removeAll()
    }

    private func acquireSlot(key: String, accountID: String) -> Slot {
        if let existing = slots[key] {
            return existing
        }
        if slots.count >= Self.maxCachedClients {
            if let victim = slots.values
                .filter({ $0.activeStreams == 0 })
                .min(by: { $0.lastUsedAt < $1.lastUsedAt }) {
                victim.idleTask?.cancel()
                victim.client.disconnect(error: nil)
                slots.removeValue(forKey: victim.key)
            }
        }
        let created = Slot(key: key, accountID: accountID)
        slots[key] = created
        return created
    }

    private func scheduleIdleDisconnect(for slot: Slot) {
        slot.idleTask?.cancel()
        let key = slot.key
        slot.idleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleDisconnectSeconds))
            guard !Task.isCancelled, let self,
                  let current = self.slots[key],
                  current.activeStreams == 0 else { return }
            current.client.disconnect(error: nil)
            self.slots.removeValue(forKey: key)
        }
    }
}

/// Nuke `DataLoading` implementation that serves standard `http`/`https` URLs
/// through Nuke's stock `DataLoader` and custom `adeck-remote-image://` URLs
/// through Adeck's WebRTC/Relay `MobileFileTransferClient`.
final class AdeckImageDataLoader: DataLoading, @unchecked Sendable {
    typealias RemoteStreamer = @Sendable (
        URL,
        RemoteImageFetchContext,
        @escaping @Sendable (Data) async throws -> Void
    ) async throws -> Void

    private final class TaskCancellable: Cancellable, @unchecked Sendable {
        private let state = OSAllocatedUnfairLock(initialState: false)
        private let onCancel: @Sendable () -> Void

        init(onCancel: @escaping @Sendable () -> Void) {
            self.onCancel = onCancel
        }

        var isCancelled: Bool {
            state.withLock { $0 }
        }

        func cancel() {
            let shouldCancel = state.withLock { cancelled -> Bool in
                if cancelled { return false }
                cancelled = true
                return true
            }
            if shouldCancel {
                onCancel()
            }
        }
    }

    private let httpLoader: any DataLoading
    private let remoteStreamer: RemoteStreamer
    private let contextLock = OSAllocatedUnfairLock<[String: [(UUID, RemoteImageFetchContext)]]>(initialState: [:])

    init(
        httpLoader: any DataLoading = AdeckImageDataLoader.makeDefaultHTTPLoader(),
        remoteStreamer: @escaping RemoteStreamer
    ) {
        self.httpLoader = httpLoader
        self.remoteStreamer = remoteStreamer
    }

    static func makeDefaultHTTPLoader() -> DataLoader {
        // Disable URLSession's URLCache so Nuke's LRU DataCache is the sole
        // canonical disk cache (no duplicate storage, accurate cache metrics).
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        return DataLoader(configuration: configuration)
    }

    @discardableResult
    func registerContext(_ context: RemoteImageFetchContext, for url: URL) -> UUID {
        let token = UUID()
        contextLock.withLock { store in
            store[url.absoluteString, default: []].append((token, context))
        }
        return token
    }

    func unregisterContext(_ token: UUID, for url: URL) {
        contextLock.withLock { store in
            guard var entries = store[url.absoluteString] else { return }
            entries.removeAll { $0.0 == token }
            if entries.isEmpty {
                store.removeValue(forKey: url.absoluteString)
            } else {
                store[url.absoluteString] = entries
            }
        }
    }

    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> any Cancellable {
        guard let url = request.url else {
            completion(URLError(.badURL))
            return TaskCancellable {}
        }

        guard MobileRemoteImageURL.isRemoteImageURL(url) else {
            return httpLoader.loadData(
                with: request,
                didReceiveData: didReceiveData,
                completion: completion
            )
        }

        guard let context = contextLock.withLock({ $0[url.absoluteString]?.last?.1 }) else {
            completion(RemoteAPIError(code: "remote_image_context_missing", status: 0))
            return TaskCancellable {}
        }

        let response = URLResponse(
            url: url,
            mimeType: context.stat.mime_type,
            expectedContentLength: Int(min(context.stat.size, UInt64(Int.max))),
            textEncodingName: nil
        )

        let taskBox = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        let cancellable = TaskCancellable {
            taskBox.withLock { $0 }?.cancel()
        }

        let remoteStreamer = self.remoteStreamer
        let task = Task {
            do {
                try await remoteStreamer(url, context) { chunk in
                    if cancellable.isCancelled || Task.isCancelled {
                        throw CancellationError()
                    }
                    didReceiveData(chunk, response)
                }
                if !cancellable.isCancelled && !Task.isCancelled {
                    completion(nil)
                }
            } catch is CancellationError {
                if !cancellable.isCancelled {
                    completion(CancellationError())
                }
            } catch {
                if !cancellable.isCancelled {
                    completion(error)
                }
            }
        }
        taskBox.withLock { $0 = task }
        return cancellable
    }
}

// MARK: - Loaded Remote Image Result

struct LoadedRemoteImage: @unchecked Sendable {
    let image: UIImage
    let pixelDimensions: (width: Int, height: Int)
    let fileByteSize: UInt64
    let versionedURL: URL
    let fromCache: Bool
}

// MARK: - Unified Nuke Image Pipeline Facade

/// Canonical iOS image loading and caching subsystem powered by Nuke.
///
/// Handles both:
/// 1. Remote Mac images (`adeck-remote-image://`) transferred via WebRTC/Relay
///    with stale-while-revalidate `fileStat` checks and multi-account isolation.
/// 2. Standard HTTP/HTTPS network images (`http://` / `https://`) via Nuke's
///    built-in `DataLoader` and `NukeUI.LazyImage`.
///
/// Both share one bounded memory LRU cache (64 MiB) and one bounded disk LRU
/// cache (180 MiB) with Settings visibility and one-tap clearing.
@MainActor
final class MobileImagePipeline {
    static let memoryCostLimitBytes = 64 * 1024 * 1024
    static let memoryCountLimit = 80
    static let diskSizeLimitBytes = 180 * 1024 * 1024
    static let diskCacheDirectoryName = "dev.adeck.ios.ImageCache"
    static let fullDisplayMaxPixelSize = 2_560
    static let filmstripThumbnailMaxPixelSize = 180

    static let shared = MobileImagePipeline()

    let pipeline: ImagePipeline
    let imageCache: ImageCache
    let dataCache: DataCache?
    let versionIndex: RemoteImageVersionIndex

    private let dataLoader: AdeckImageDataLoader
    private let transferPool: MobileRemoteImageTransferPool
    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    private var pendingLocalUploads: [PendingLocalUpload] = []
    private var backgroundObserver: NSObjectProtocol?

    struct LocalUploadPayload {
        let image: UIImage
        let data: Data
        let mimeType: String
    }

    private struct PendingLocalUpload {
        let id = UUID()
        let accountID: String
        let deviceID: String
        let sessionID: String
        let normalizedPrompt: String
        let payloads: [LocalUploadPayload]
        let createdAt: Date
    }

    /// Write-once UUID files materialized by Mac's `RemoteImageAttachment` never
    /// mutate after creation and can always be served locally once cached.
    nonisolated static func isImmutableAttachmentPath(_ path: String) -> Bool {
        path.contains("/.adeck/attachments/remote/")
            || path.contains("/.adeck/attachments-debug/remote/")
    }

    init(
        diskCacheDirectory: URL? = nil,
        versionIndexURL: URL? = nil,
        httpLoader: (any DataLoading)? = nil,
        remoteStreamer: AdeckImageDataLoader.RemoteStreamer? = nil,
        observeAppLifecycle: Bool = true
    ) {
        let imageCache = ImageCache(
            costLimit: Self.memoryCostLimitBytes,
            countLimit: Self.memoryCountLimit
        )
        self.imageCache = imageCache

        let resolvedDiskCache: DataCache?
        if let diskCacheDirectory {
            resolvedDiskCache = try? DataCache(path: diskCacheDirectory)
        } else {
            resolvedDiskCache = try? DataCache(name: Self.diskCacheDirectoryName)
        }
        resolvedDiskCache?.sizeLimit = Self.diskSizeLimitBytes
        self.dataCache = resolvedDiskCache

        let resolvedIndexURL: URL?
        if let versionIndexURL {
            resolvedIndexURL = versionIndexURL
        } else if let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            resolvedIndexURL = cachesDir.appendingPathComponent("\(Self.diskCacheDirectoryName)-index.json")
        } else {
            resolvedIndexURL = nil
        }
        self.versionIndex = RemoteImageVersionIndex(storageURL: resolvedIndexURL)

        let transferPool = MobileRemoteImageTransferPool()
        self.transferPool = transferPool

        let effectiveStreamer: AdeckImageDataLoader.RemoteStreamer = remoteStreamer ?? { _, context, onChunk in
            _ = try await transferPool.stream(context: context, onChunk: onChunk)
        }
        let dataLoader = AdeckImageDataLoader(
            httpLoader: httpLoader ?? AdeckImageDataLoader.makeDefaultHTTPLoader(),
            remoteStreamer: effectiveStreamer
        )
        self.dataLoader = dataLoader

        var configuration = ImagePipeline.Configuration()
        configuration.dataLoader = dataLoader
        configuration.imageCache = imageCache
        configuration.dataCache = resolvedDiskCache
        configuration.dataCachePolicy = .storeOriginalData
        configuration.isTaskCoalescingEnabled = true
        configuration.isDecompressionEnabled = true
        configuration.isProgressiveDecodingEnabled = true
        self.pipeline = ImagePipeline(configuration: configuration)

        if observeAppLifecycle {
            backgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    // Flush metadata immediately; active remote transfer sockets stay warm
                    // during the short background keep-alive window and disconnect only on
                    // `disconnectBackgroundTransfers()` right before iOS suspends the process.
                    self?.versionIndex.flushPersistence()
                }
            }
        }
    }

    /// Registers this pipeline as `ImagePipeline.shared` so `NukeUI.LazyImage`
    /// and any standard HTTP/HTTPS image caller reuse the same caches.
    func installAsSharedDefault() {
        ImagePipeline.shared = pipeline
    }

    static func makeRequest(
        url: URL,
        maxPixelSize: Int?,
        priority: ImageRequest.Priority = .normal
    ) -> ImageRequest {
        var request = ImageRequest(url: url, priority: priority)
        if let maxPixelSize, maxPixelSize > 0 {
            var options = ImageRequest.ThumbnailOptions(maxPixelSize: Float(maxPixelSize))
            options.createThumbnailFromImageAlways = true
            options.createThumbnailWithTransform = true
            options.shouldCacheImmediately = true
            request.thumbnail = options
        }
        return request
    }

    /// Canonical `ImageRequest` without `thumbnail` options matching Nuke's
    /// `.storeOriginalData` disk `DataCache` key. In Nuke 13, passing a request
    /// with `thumbnail != nil` to `containsData`/`cachedData` appends the
    /// thumbnail identifier and misses the original disk entry.
    nonisolated static func originalDataRequest(for url: URL) -> ImageRequest {
        ImageRequest(url: url)
    }

    private func cachedDiskDataAsync(for url: URL) async -> Data? {
        let cache = pipeline.cache
        let dataRequest = Self.originalDataRequest(for: url)
        return await Task.detached(priority: .userInitiated) {
            cache.cachedData(for: dataRequest)
        }.value
    }

    private func containsDiskDataAsync(for url: URL) async -> Bool {
        let cache = pipeline.cache
        let dataRequest = Self.originalDataRequest(for: url)
        return await Task.detached(priority: .userInitiated) {
            cache.containsData(for: dataRequest)
        }.value
    }

    // MARK: - Standard HTTP/HTTPS Network Images

    func loadNetworkImage(
        url: URL,
        maxPixelSize: Int? = fullDisplayMaxPixelSize,
        priority: ImageRequest.Priority = .normal,
        onProgress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> LoadedRemoteImage {
        let request = Self.makeRequest(url: url, maxPixelSize: maxPixelSize, priority: priority)
        if let memoryCached = pipeline.cache.cachedImage(for: request, caches: [.memory]) {
            let cachedData: Data?
            if let inlineData = memoryCached.data {
                cachedData = inlineData
            } else {
                cachedData = await cachedDiskDataAsync(for: url)
            }
            let dims = await Self.readPixelDimensions(for: memoryCached.image, cachedData: cachedData)
            let byteSize = UInt64(cachedData?.count ?? 0)
            return LoadedRemoteImage(
                image: memoryCached.image,
                pixelDimensions: dims,
                fileByteSize: byteSize,
                versionedURL: url,
                fromCache: true
            )
        }

        let task = pipeline.imageTask(with: request)
        let progressTask: Task<Void, Never>? = onProgress.map { handler in
            Task { @MainActor in
                for await progress in task.progress {
                    handler(Double(progress.fraction))
                }
            }
        }
        defer { progressTask?.cancel() }

        let response = try await task.response
        let cachedData = await cachedDiskDataAsync(for: url)
        let dims = await Self.readPixelDimensions(for: response.image, cachedData: cachedData)
        let byteSize = UInt64(cachedData?.count ?? response.urlResponse?.expectedContentLength.nonNegativeInt ?? 0)
        return LoadedRemoteImage(
            image: response.image,
            pixelDimensions: dims,
            fileByteSize: byteSize,
            versionedURL: url,
            fromCache: response.cacheType != nil
        )
    }

    // MARK: - Remote Mac Images (Nuke Memory + Disk Cache + Stale-While-Revalidate)

    /// Seeds Nuke's memory and disk caches with an image uploaded directly from
    /// this iOS device so previewing our own sent image is instant and requires
    /// zero remote `fileStat` or transfer round-trips (even offline or after restart).
    func seedUploadedImage(
        accountID: String,
        deviceID: String,
        path: String,
        image: UIImage,
        data: Data,
        mimeType: String? = "image/jpeg",
        now: Date = Date()
    ) {
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty, !data.isEmpty else { return }

        let (entry, supersededURL) = versionIndex.upsertImmutableLocalUpload(
            accountID: accountID,
            deviceID: deviceID,
            path: trimmedPath,
            size: UInt64(data.count),
            mimeType: mimeType,
            now: now
        )
        if let supersededURL {
            evict(url: supersededURL)
        }
        guard let versionedURL = entry.versionedURL else { return }

        let baseRequest = Self.originalDataRequest(for: versionedURL)
        pipeline.cache.storeCachedData(data, for: baseRequest)
        let fullContainer = ImageContainer(image: image, data: data)
        pipeline.cache.storeCachedImage(
            fullContainer,
            for: Self.makeRequest(url: versionedURL, maxPixelSize: Self.fullDisplayMaxPixelSize),
            caches: [.memory]
        )

        // Downsample and pre-decode a real 180px filmstrip thumbnail off the main
        // thread instead of duplicating the full-res bitmap into the thumbnail slot.
        let thumbRequest = Self.makeRequest(url: versionedURL, maxPixelSize: Self.filmstripThumbnailMaxPixelSize)
        let thumbMaxPx = Self.filmstripThumbnailMaxPixelSize
        Task.detached(priority: .utility) { [weak self] in
            guard let thumbImage = Self.downsampleThumbnail(from: data, maxPixelSize: thumbMaxPx) else {
                return
            }
            let prepared = thumbImage.preparingForDisplay() ?? thumbImage
            let thumbContainer = ImageContainer(image: prepared, data: nil)
            await MainActor.run {
                self?.pipeline.cache.storeCachedImage(thumbContainer, for: thumbRequest, caches: [.memory])
            }
        }
    }

    nonisolated private static func downsampleThumbnail(from data: Data, maxPixelSize: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelSize),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// Returns `true` when `(accountID, deviceID, path)` is an immutable cached
    /// upload already resident in local memory or disk cache (no remote round-trip needed).
    func isImmutableCachedImage(
        accountID: String,
        deviceID: String,
        path: String,
        maxPixelSize: Int = fullDisplayMaxPixelSize
    ) -> Bool {
        guard let entry = versionIndex.entry(accountID: accountID, deviceID: deviceID, path: path, touch: false),
              entry.isImmutable || Self.isImmutableAttachmentPath(entry.path),
              let url = entry.versionedURL else {
            return false
        }
        let memoryRequest = Self.makeRequest(url: url, maxPixelSize: maxPixelSize)
        if pipeline.cache.cachedImage(for: memoryRequest, caches: [.memory]) != nil {
            return true
        }
        return pipeline.cache.containsData(for: Self.originalDataRequest(for: url))
    }

    /// Records uploaded images for older Mac hosts that do not yet return
    /// materialized `attachment_paths` in `agent_command_result`, so they still
    /// bind cleanly to local image bytes once the user turn appears in the transcript.
    func recordPendingLocalUpload(
        accountID: String,
        deviceID: String,
        sessionID: String,
        promptText: String,
        payloads: [LocalUploadPayload],
        now: Date = Date()
    ) {
        guard !payloads.isEmpty else { return }
        pruneExpiredPendingLocalUploads(now: now)
        pendingLocalUploads.append(PendingLocalUpload(
            accountID: accountID,
            deviceID: deviceID,
            sessionID: sessionID,
            normalizedPrompt: Self.normalizePromptForUploadMatch(promptText),
            payloads: payloads,
            createdAt: now
        ))
        if pendingLocalUploads.count > 16 {
            pendingLocalUploads.removeFirst(pendingLocalUploads.count - 16)
        }
    }

    /// Matches any un-bound local uploads against extracted remote attachment
    /// paths from user prompt bubbles and seeds them into the local image cache.
    @discardableResult
    func bindPendingLocalUploadsIfMatched(
        accountID: String,
        deviceID: String,
        sessionID: String,
        cleanedPromptText: String,
        remotePaths: [String],
        now: Date = Date()
    ) -> Bool {
        guard !remotePaths.isEmpty,
              remotePaths.allSatisfy({ Self.isImmutableAttachmentPath($0) }) else {
            return false
        }
        pruneExpiredPendingLocalUploads(now: now)
        let normalized = Self.normalizePromptForUploadMatch(cleanedPromptText)
        guard let matchIdx = pendingLocalUploads.lastIndex(where: { pending in
            pending.accountID == accountID
                && pending.deviceID == deviceID
                && pending.sessionID == sessionID
                && pending.payloads.count == remotePaths.count
                && (pending.normalizedPrompt == normalized || pending.normalizedPrompt.isEmpty)
        }) else {
            return false
        }

        let matched = pendingLocalUploads.remove(at: matchIdx)
        for (path, payload) in zip(remotePaths, matched.payloads) {
            seedUploadedImage(
                accountID: accountID,
                deviceID: deviceID,
                path: path,
                image: payload.image,
                data: payload.data,
                mimeType: payload.mimeType,
                now: now
            )
        }
        return true
    }

    private func pruneExpiredPendingLocalUploads(now: Date) {
        pendingLocalUploads.removeAll { now.timeIntervalSince($0.createdAt) > 600 }
    }

    nonisolated private static func normalizePromptForUploadMatch(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Synchronously checks Nuke's in-memory cache for a previously loaded remote image.
    func cachedMemoryImage(
        accountID: String,
        deviceID: String,
        path: String,
        maxPixelSize: Int? = fullDisplayMaxPixelSize
    ) -> LoadedRemoteImage? {
        guard let entry = versionIndex.entry(accountID: accountID, deviceID: deviceID, path: path, touch: false),
              let url = entry.versionedURL else {
            return nil
        }
        let request = Self.makeRequest(url: url, maxPixelSize: maxPixelSize)
        guard let container = pipeline.cache.cachedImage(for: request, caches: [.memory]) else {
            return nil
        }
        let dims = Self.pixelDimensions(for: container.image, cachedData: nil)
        return LoadedRemoteImage(
            image: container.image,
            pixelDimensions: dims,
            fileByteSize: entry.size,
            versionedURL: url,
            fromCache: true
        )
    }

    /// Loads a remote Mac image through Nuke's memory + disk caches with
    /// stale-while-revalidate freshness checks and offline fallback.
    func loadRemoteImage(
        store: MobileStore,
        deviceID: String,
        path: String,
        knownStat: RemoteFileStat? = nil,
        maxPixelSize: Int = fullDisplayMaxPixelSize,
        priority: ImageRequest.Priority = .high,
        onImmediateCacheHit: (@MainActor (LoadedRemoteImage) -> Void)? = nil,
        onProgress: (@MainActor (RemoteFileTransferProgress) -> Void)? = nil
    ) async throws -> LoadedRemoteImage {
        await versionIndex.ensureHydrated()
        let accountID = store.activeAccountID ?? "default"

        // Fast path when caller already fetched `RemoteFileStat` (e.g., RemoteFileViewerView).
        if let knownStat {
            return try await fetchOrDecodeRemoteImage(
                store: store,
                accountID: accountID,
                deviceID: deviceID,
                stat: knownStat,
                maxPixelSize: maxPixelSize,
                priority: priority,
                onProgress: onProgress
            )
        }

        // 1. Check persisted version index + Nuke memory/disk caches for instant display.
        var cachedResult: LoadedRemoteImage?
        if let existing = versionIndex.entry(accountID: accountID, deviceID: deviceID, path: path),
           let cachedURL = existing.versionedURL {
            let cachedRequest = Self.makeRequest(url: cachedURL, maxPixelSize: maxPixelSize, priority: priority)
            let hasMemory = pipeline.cache.cachedImage(for: cachedRequest, caches: [.memory]) != nil
            let hasCache = hasMemory ? true : await containsDiskDataAsync(for: cachedURL)
            if hasCache {
                if let decoded = try? await loadCachedOnly(
                    request: cachedRequest,
                    url: cachedURL,
                    fileByteSize: existing.size,
                    maxPixelSize: maxPixelSize
                ) {
                    cachedResult = decoded
                    onImmediateCacheHit?(decoded)
                    if existing.isImmutable
                        || Self.isImmutableAttachmentPath(existing.path)
                        || versionIndex.isFresh(existing) {
                        return decoded
                    }
                }
            }
        }

        // 2. Fetch remote metadata to discover or revalidate `(size, mtime)`.
        guard let api = store.api else {
            if let cachedResult { return cachedResult }
            throw RemoteAPIError(code: "network", status: 0)
        }

        let stat: RemoteFileStat
        do {
            stat = try await api.fileStat(deviceID: deviceID, path: path)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if let apiError = error as? RemoteAPIError, apiError.unauthorized {
                throw error
            }
            // Keep showing valid cached image when Mac is temporarily offline.
            if let cachedResult {
                return cachedResult
            }
            throw error
        }

        try Task.checkCancellation()
        guard !stat.is_dir, stat.size > 0, stat.size <= RemoteFileLimits.inlineImagePreviewMaxBytes else {
            throw RemoteAPIError(code: "file_too_large", status: 413)
        }

        if let existing = versionIndex.entry(accountID: accountID, deviceID: deviceID, path: path),
           existing.matches(stat: stat),
           let cachedResult {
            versionIndex.markChecked(accountID: accountID, deviceID: deviceID, path: path)
            return cachedResult
        }

        return try await fetchOrDecodeRemoteImage(
            store: store,
            accountID: accountID,
            deviceID: deviceID,
            stat: stat,
            maxPixelSize: maxPixelSize,
            priority: priority,
            onProgress: onProgress
        )
    }

    /// Loads a lightweight thumbnail for gallery filmstrips, sharing original
    /// disk bytes with the full-resolution lightbox view.
    func loadRemoteThumbnail(
        store: MobileStore,
        deviceID: String,
        path: String,
        maxPixelSize: Int = filmstripThumbnailMaxPixelSize
    ) async -> UIImage? {
        let accountID = store.activeAccountID ?? "default"
        if let mem = cachedMemoryImage(
            accountID: accountID,
            deviceID: deviceID,
            path: path,
            maxPixelSize: maxPixelSize
        ) {
            return mem.image
        }
        return try? await loadRemoteImage(
            store: store,
            deviceID: deviceID,
            path: path,
            maxPixelSize: maxPixelSize,
            priority: .low
        ).image
    }

    /// Prefetches adjacent gallery images at low priority so swiping left/right
    /// renders from Nuke's memory/disk cache with zero wait.
    func prefetchRemoteImages(
        store: MobileStore,
        deviceID: String,
        paths: [String],
        maxPixelSize: Int = fullDisplayMaxPixelSize
    ) {
        let wantedKeys = Set(paths.map { "\(deviceID)::\($0)" })
        for (key, task) in prefetchTasks where !wantedKeys.contains(key) {
            task.cancel()
            prefetchTasks.removeValue(forKey: key)
        }
        let accountID = store.activeAccountID ?? "default"
        for path in paths {
            if isImmutableCachedImage(
                accountID: accountID,
                deviceID: deviceID,
                path: path,
                maxPixelSize: maxPixelSize
            ) {
                continue
            }
            let key = "\(deviceID)::\(path)"
            guard prefetchTasks[key] == nil else { continue }
            prefetchTasks[key] = Task { @MainActor [weak self, weak store] in
                defer { self?.prefetchTasks.removeValue(forKey: key) }
                guard let self, let store else { return }
                _ = try? await self.loadRemoteImage(
                    store: store,
                    deviceID: deviceID,
                    path: path,
                    maxPixelSize: maxPixelSize,
                    priority: .low
                )
            }
        }
    }

    func cancelAllPrefetches() {
        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks.removeAll()
    }

    /// Returns cached original file bytes from Nuke's disk cache (if available)
    /// so Share / Save sheets can export without re-downloading.
    func cachedOriginalData(accountID: String, deviceID: String, path: String) -> Data? {
        guard let entry = versionIndex.entry(accountID: accountID, deviceID: deviceID, path: path, touch: false),
              let url = entry.versionedURL else {
            return nil
        }
        return pipeline.cache.cachedData(for: Self.originalDataRequest(for: url))
    }

    /// Off-main-thread variant of `cachedOriginalData` for Share / Export sheets.
    func cachedOriginalDataAsync(accountID: String, deviceID: String, path: String) async -> Data? {
        await versionIndex.ensureHydrated()
        guard let entry = versionIndex.entry(accountID: accountID, deviceID: deviceID, path: path, touch: false),
              let url = entry.versionedURL else {
            return nil
        }
        return await cachedDiskDataAsync(for: url)
    }

    // MARK: - Cache Maintenance & Account Isolation

    func diskCacheUsageBytes() async -> Int64 {
        guard let dataCache else { return 0 }
        dataCache.flush()
        return await withCheckedContinuation { continuation in
            dataCache.queue.async {
                let bytes = Int64(max(0, dataCache.totalSize))
                continuation.resume(returning: bytes)
            }
        }
    }

    /// Closes pooled remote file/image transfer connections when the background
    /// keep-alive grace period expires right before iOS suspends the process.
    func disconnectBackgroundTransfers() {
        transferPool.disconnectAll(forBackground: true)
        versionIndex.flushPersistence()
    }

    func clearAllCaches() async {
        cancelAllPrefetches()
        pendingLocalUploads.removeAll()
        transferPool.disconnectAll()
        imageCache.removeAll()
        versionIndex.removeAll()
        if let dataCache {
            dataCache.removeAll()
            dataCache.flush()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                dataCache.queue.async {
                    continuation.resume()
                }
            }
        }
    }

    /// Evicts any cached memory/disk representation for a single remote image so an
    /// explicit manual refresh always fetches fresh metadata and bytes from the host.
    func invalidateImage(accountID: String, deviceID: String, path: String) {
        if let staleURL = versionIndex.remove(accountID: accountID, deviceID: deviceID, path: path) {
            evict(url: staleURL)
        }
    }

    func purgeAccountCaches(accountID: String, isLastAccount: Bool) {
        cancelAllPrefetches()
        pendingLocalUploads.removeAll { $0.accountID == accountID }
        transferPool.disconnectAccount(accountID)
        if isLastAccount {
            Task { await clearAllCaches() }
            return
        }
        let staleURLs = versionIndex.removeAccount(accountID)
        for url in staleURLs {
            evict(url: url)
        }
        // Clear decoded memory cache so no cross-account bitmaps remain in RAM.
        imageCache.removeAll()
    }

    // MARK: - Internals

    private func fetchOrDecodeRemoteImage(
        store: MobileStore,
        accountID: String,
        deviceID: String,
        stat: RemoteFileStat,
        maxPixelSize: Int,
        priority: ImageRequest.Priority,
        onProgress: (@MainActor (RemoteFileTransferProgress) -> Void)?
    ) async throws -> LoadedRemoteImage {
        guard !stat.is_dir, stat.size > 0, stat.size <= RemoteFileLimits.inlineImagePreviewMaxBytes else {
            throw RemoteAPIError(code: "file_too_large", status: 413)
        }

        if let supersededURL = versionIndex.upsert(accountID: accountID, deviceID: deviceID, stat: stat) {
            evict(url: supersededURL)
        }

        guard let versionedURL = MobileRemoteImageURL.makeURL(
            accountID: accountID,
            deviceID: deviceID,
            path: stat.path,
            size: stat.size,
            mtime: stat.mtime
        ) else {
            throw URLError(.badURL)
        }

        let request = Self.makeRequest(url: versionedURL, maxPixelSize: maxPixelSize, priority: priority)

        // Memory cache hit: zero synchronous disk I/O on @MainActor.
        if let memoryHit = pipeline.cache.cachedImage(for: request, caches: [.memory]) {
            let cachedData: Data? = if let inlineData = memoryHit.data {
                inlineData
            } else {
                await cachedDiskDataAsync(for: versionedURL)
            }
            let dims = await Self.readPixelDimensions(for: memoryHit.image, cachedData: cachedData)
            return LoadedRemoteImage(
                image: memoryHit.image,
                pixelDimensions: dims,
                fileByteSize: stat.size,
                versionedURL: versionedURL,
                fromCache: true
            )
        }

        // Disk cache hit: decode off-main-thread via Nuke without opening a transfer channel.
        if await containsDiskDataAsync(for: versionedURL) {
            return try await loadCachedOnly(
                request: request,
                url: versionedURL,
                fileByteSize: stat.size,
                maxPixelSize: maxPixelSize
            )
        }

        guard let api = store.api else {
            throw RemoteAPIError(code: "network", status: 0)
        }

        let context = RemoteImageFetchContext(
            api: api,
            accountID: accountID,
            deviceID: deviceID,
            mode: store.mode,
            stat: stat,
            onUnauthorized: { [weak store] code in
                guard let store, let activeID = store.activeAccountID else { return }
                store.handleUnauthorized(accountID: activeID, code: code)
            },
            onProgress: onProgress
        )
        let contextToken = dataLoader.registerContext(context, for: versionedURL)
        defer { dataLoader.unregisterContext(contextToken, for: versionedURL) }

        let task = pipeline.imageTask(with: request)
        let progressTask: Task<Void, Never>? = onProgress.map { handler in
            Task { @MainActor in
                for await progress in task.progress {
                    guard progress.total > 0 else { continue }
                    handler(RemoteFileTransferProgress(
                        bytesReceived: UInt64(max(0, progress.completed)),
                        totalBytes: UInt64(max(0, progress.total)),
                        wireBytesReceived: UInt64(max(0, progress.completed)),
                        usedCompression: false,
                        transport: ""
                    ))
                }
            }
        }
        defer { progressTask?.cancel() }

        do {
            let response = try await task.response
            let cachedData = await cachedDiskDataAsync(for: versionedURL)
            let dims = await Self.readPixelDimensions(for: response.image, cachedData: cachedData)
            return LoadedRemoteImage(
                image: response.image,
                pixelDimensions: dims,
                fileByteSize: stat.size,
                versionedURL: versionedURL,
                fromCache: response.cacheType != nil
            )
        } catch {
            throw Self.unwrapError(error)
        }
    }

    private func loadCachedOnly(
        request: ImageRequest,
        url: URL,
        fileByteSize: UInt64,
        maxPixelSize: Int
    ) async throws -> LoadedRemoteImage {
        if let memoryHit = pipeline.cache.cachedImage(for: request, caches: [.memory]) {
            let cachedData: Data? = if let inlineData = memoryHit.data {
                inlineData
            } else {
                await cachedDiskDataAsync(for: url)
            }
            let dims = await Self.readPixelDimensions(for: memoryHit.image, cachedData: cachedData)
            return LoadedRemoteImage(
                image: memoryHit.image,
                pixelDimensions: dims,
                fileByteSize: fileByteSize,
                versionedURL: url,
                fromCache: true
            )
        }
        // Decode directly from the original-URL DataCache entry off the main thread
        // (avoiding Nuke's thumbnail-suffixed DataCache key miss on `.returnCacheDataDontLoad`).
        if let diskData = await cachedDiskDataAsync(for: url) {
            let targetMaxPx = max(64, maxPixelSize)
            let decoded: UIImage? = await Task.detached(priority: .userInitiated) {
                guard let image = Self.downsampleThumbnail(from: diskData, maxPixelSize: targetMaxPx)
                    ?? UIImage(data: diskData) else {
                    return nil
                }
                return image.preparingForDisplay() ?? image
            }.value
            if let decoded {
                pipeline.cache.storeCachedImage(
                    ImageContainer(image: decoded, data: nil),
                    for: request,
                    caches: [.memory]
                )
                let dims = await Self.readPixelDimensions(for: decoded, cachedData: diskData)
                return LoadedRemoteImage(
                    image: decoded,
                    pixelDimensions: dims,
                    fileByteSize: fileByteSize,
                    versionedURL: url,
                    fromCache: true
                )
            }
        }
        var cacheOnlyRequest = request
        cacheOnlyRequest.options.insert(.returnCacheDataDontLoad)
        let response = try await pipeline.imageTask(with: cacheOnlyRequest).response
        let cachedData = await cachedDiskDataAsync(for: url)
        let dims = await Self.readPixelDimensions(for: response.image, cachedData: cachedData)
        return LoadedRemoteImage(
            image: response.image,
            pixelDimensions: dims,
            fileByteSize: fileByteSize,
            versionedURL: url,
            fromCache: true
        )
    }

    private func evict(url: URL) {
        let baseRequest = ImageRequest(url: url)
        pipeline.cache.removeCachedData(for: baseRequest)
        pipeline.cache.removeCachedImage(
            for: Self.makeRequest(url: url, maxPixelSize: Self.fullDisplayMaxPixelSize),
            caches: [.memory]
        )
        pipeline.cache.removeCachedImage(
            for: Self.makeRequest(url: url, maxPixelSize: Self.filmstripThumbnailMaxPixelSize),
            caches: [.memory]
        )
        pipeline.cache.removeCachedImage(for: baseRequest, caches: [.memory])
    }

    private static func unwrapError(_ error: ImagePipeline.Error) -> Error {
        switch error {
        case .dataLoadingFailed(let underlying):
            return underlying
        case .cancelled:
            return CancellationError()
        default:
            return error
        }
    }

    private static func readPixelDimensions(
        for image: UIImage,
        cachedData: Data?
    ) async -> (width: Int, height: Int) {
        if let cachedData {
            let extracted = await Task.detached(priority: .utility) { () -> (Int, Int)? in
                Self.headerPixelDimensions(from: cachedData)
            }.value
            if let extracted {
                return extracted
            }
        }
        return pixelDimensions(for: image, cachedData: nil)
    }

    nonisolated static func pixelDimensions(
        for image: UIImage,
        cachedData: Data?
    ) -> (width: Int, height: Int) {
        if let cachedData, let header = headerPixelDimensions(from: cachedData) {
            return header
        }
        if let cg = image.cgImage {
            return (cg.width, cg.height)
        }
        return (
            Int((image.size.width * image.scale).rounded()),
            Int((image.size.height * image.scale).rounded())
        )
    }

    nonisolated private static func headerPixelDimensions(from data: Data) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ), CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(
                src,
                0,
                [kCGImageSourceShouldCache: false] as CFDictionary
              ) as? [CFString: Any] else {
            return nil
        }
        var w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        var h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        if let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
           (5...8).contains(orientation) {
            swap(&w, &h)
        }
        guard w > 0, h > 0 else { return nil }
        return (w, h)
    }
}

private extension Int64 {
    var nonNegativeInt: Int {
        self > 0 ? Int(Swift.min(self, Int64(Int.max))) : 0
    }
}
