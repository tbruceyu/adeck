import Foundation

/// Tracks the remote origin of a locally cached file opened in Winc / FilePreview
/// so edits saved in Winc are atomically uploaded back to the remote SSH host.
struct RemoteFileOrigin: Equatable, Sendable {
    let endpoint: RemoteWorkspaceEndpoint
    let remotePath: String
    var downloadedMtime: Double
}

/// Manages local temp copies of remote SSH files under
/// `~/Library/Caches/dev.adeck.mac/remote-files/<hostHash>/`.
@MainActor
final class RemoteFileCache {
    static let shared = RemoteFileCache()

    static let softSizeLimitBytes: Int64 = 5 * 1024 * 1024
    static let hardSizeLimitBytes: Int64 = 25 * 1024 * 1024

    enum DownloadError: LocalizedError {
        case controlSocketUnavailable
        case fileNotFound
        case isDirectory
        case tooLarge(size: Int64, limit: Int64)
        case downloadFailed

        var errorDescription: String? {
            switch self {
            case .controlSocketUnavailable:
                return String(localized: "SSH connection multiplexing is unavailable for this tab.")
            case .fileNotFound:
                return String(localized: "Remote file does not exist.")
            case .isDirectory:
                return String(localized: "Cannot preview a directory.")
            case .tooLarge(let size, let limit):
                let sizeMB = String(format: "%.1f MB", Double(size) / (1024 * 1024))
                let limitMB = String(format: "%.0f MB", Double(limit) / (1024 * 1024))
                return String(localized: "Remote file is too large (\(sizeMB); limit is \(limitMB)).")
            case .downloadFailed:
                return String(localized: "Failed to download remote file.")
            }
        }
    }

    private var originsByLocalPath: [String: RemoteFileOrigin] = [:]

    private init() {}

    func origin(for localURL: URL) -> RemoteFileOrigin? {
        originsByLocalPath[localURL.standardizedFileURL.path]
    }

    func updateMtime(_ newMtime: Double, for localURL: URL) {
        let key = localURL.standardizedFileURL.path
        originsByLocalPath[key]?.downloadedMtime = newMtime
    }

    func localCacheURL(for remotePath: String, hostKey: String) -> URL {
        let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let bundleID = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
        let rel = "remote-files".withCString { catPtr in
            hostKey.withCString { hostPtr in
                remotePath.withCString { pathPtr in
                    "file".withCString { defPtr in
                        DeskCoreFFIJSON.takeString(
                            adeck_desk_remote_cache_relative_path(catPtr, hostPtr, pathPtr, defPtr)
                        )
                    }
                }
            }
        } ?? "remote-files/fallback/file"
        return cacheRoot
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent(rel)
    }

    /// Download a remote file into the local cache and register its `RemoteFileOrigin`.
    func materialize(
        remotePath: String,
        endpoint: RemoteWorkspaceEndpoint
    ) async -> Result<(url: URL, origin: RemoteFileOrigin), DownloadError> {
        guard endpoint.hasLiveControlSocket else {
            return .failure(.controlSocketUnavailable)
        }
        let targetURL = localCacheURL(for: remotePath, hostKey: endpoint.hostKey)

        let result: Result<(Data, Double), DownloadError> = await Task.detached(priority: .userInitiated) {
            guard let stat = RemoteWorkspaceFS.statFile(path: remotePath, endpoint: endpoint),
                  stat.exists else {
                return .failure(.fileNotFound)
            }
            if stat.isDirectory { return .failure(.isDirectory) }
            if stat.size > Self.hardSizeLimitBytes {
                return .failure(.tooLarge(size: stat.size, limit: Self.hardSizeLimitBytes))
            }
            guard let data = RemoteWorkspaceFS.readFile(
                path: remotePath,
                endpoint: endpoint,
                maxBytes: Int(Self.hardSizeLimitBytes)
            ) else {
                return .failure(.downloadFailed)
            }
            return .success((data, stat.mtime))
        }.value

        switch result {
        case .failure(let error):
            return .failure(error)
        case .success(let (data, mtime)):
            do {
                try FileManager.default.createDirectory(
                    at: targetURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: targetURL, options: .atomic)
            } catch {
                return .failure(.downloadFailed)
            }
            let origin = RemoteFileOrigin(
                endpoint: endpoint,
                remotePath: remotePath,
                downloadedMtime: mtime
            )
            originsByLocalPath[targetURL.standardizedFileURL.path] = origin
            return .success((targetURL, origin))
        }
    }

    /// Upload a locally saved cached file back to its registered remote SSH origin.
    func uploadSavedFile(
        at localURL: URL,
        forceOverwrite: Bool = false
    ) async -> RemoteWorkspaceFS.WriteResult? {
        guard let origin = origin(for: localURL) else { return nil }
        guard let data = try? Data(contentsOf: localURL) else {
            return .failed(String(localized: "Unable to read saved local copy."))
        }
        let expectedMtime = forceOverwrite ? nil : origin.downloadedMtime
        let writeResult = await Task.detached(priority: .userInitiated) {
            RemoteWorkspaceFS.writeFileAtomic(
                path: origin.remotePath,
                data: data,
                endpoint: origin.endpoint,
                expectedMtime: expectedMtime
            )
        }.value

        if case .saved(let newMtime) = writeResult {
            updateMtime(newMtime, for: localURL)
        }
        return writeResult
    }
}

/// Caches remote SSH agent transcript files locally under
/// `~/Library/Caches/dev.adeck.mac/remote-transcripts/<hostHash>/<pathHash>/<filename>`
/// so `AgentSessionDetailLoader` parses them from local cache without ever
/// touching remote paths on the macOS filesystem (which can trigger TCC prompts).
final class RemoteTranscriptCache: @unchecked Sendable {
    static let shared = RemoteTranscriptCache()

    static let maxTranscriptBytes: Int64 = 64 * 1024 * 1024

    private struct CachedMeta {
        let size: Int64
        let mtime: Double
    }

    private let lock = NSLock()
    private var metaByCachePath: [String: CachedMeta] = [:]

    private init() {}

    func localCacheURL(for remotePath: String, hostKey: String) -> URL {
        let cacheRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let bundleID = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
        let rel = "remote-transcripts".withCString { catPtr in
            hostKey.withCString { hostPtr in
                remotePath.withCString { pathPtr in
                    "transcript.jsonl".withCString { defPtr in
                        DeskCoreFFIJSON.takeString(
                            adeck_desk_remote_cache_relative_path(catPtr, hostPtr, pathPtr, defPtr)
                        )
                    }
                }
            }
        } ?? "remote-transcripts/fallback/transcript.jsonl"
        return cacheRoot
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent(rel)
    }

    /// Ensures the remote transcript is downloaded to a local cache file and
    /// returns its local file path, or nil when unavailable. Reuses the cached
    /// file whenever remote `(size, mtime)` is unchanged.
    func materialize(
        remotePath: String,
        endpoint: RemoteWorkspaceEndpoint
    ) -> String? {
        guard !remotePath.isEmpty, endpoint.hasLiveControlSocket else { return nil }
        let cacheURL = localCacheURL(for: remotePath, hostKey: endpoint.hostKey)
        let cachePath = cacheURL.path

        guard let stat = RemoteWorkspaceFS.statFile(path: remotePath, endpoint: endpoint),
              stat.exists,
              !stat.isDirectory,
              stat.size <= Self.maxTranscriptBytes else {
            return FileManager.default.fileExists(atPath: cachePath) ? cachePath : nil
        }

        lock.lock()
        let cached = metaByCachePath[cachePath]
        lock.unlock()

        if let cached,
           cached.size == stat.size,
           abs(cached.mtime - stat.mtime) < 0.001,
           FileManager.default.fileExists(atPath: cachePath) {
            return cachePath
        }

        guard let data = RemoteWorkspaceFS.readFile(
            path: remotePath,
            endpoint: endpoint,
            maxBytes: Int(Self.maxTranscriptBytes)
        ) else {
            return FileManager.default.fileExists(atPath: cachePath) ? cachePath : nil
        }

        do {
            try FileManager.default.createDirectory(
                at: cacheURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: cacheURL, options: .atomic)
            lock.lock()
            metaByCachePath[cachePath] = CachedMeta(size: stat.size, mtime: stat.mtime)
            lock.unlock()
            return cachePath
        } catch {
            return nil
        }
    }
}
