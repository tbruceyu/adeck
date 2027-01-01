import Foundation

// MARK: - Disk Usage & Safe Manual Cleanup Models

public struct AdeckDiskUsageItem: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let subtitle: String
    public let path: String
    public let sizeBytes: UInt64
    public let fileCount: UInt64
    public let lastModifiedAt: String?
    public let protected: Bool
    public let protectedReason: String?
    public let canDelete: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, subtitle, path, protected
        case sizeBytes = "size_bytes"
        case fileCount = "file_count"
        case lastModifiedAt = "last_modified_at"
        case protectedReason = "protected_reason"
        case canDelete = "can_delete"
    }
}

public struct AdeckDiskUsageCategory: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let description: String
    public let path: String
    public let sizeBytes: UInt64
    public let itemCount: Int
    public let reclaimable: Bool
    public let items: [AdeckDiskUsageItem]

    enum CodingKeys: String, CodingKey {
        case id, title, description, path, reclaimable, items
        case sizeBytes = "size_bytes"
        case itemCount = "item_count"
    }

    public var cleanableBytes: UInt64 {
        items.filter(\.canDelete).reduce(0) { $0 &+ $1.sizeBytes }
    }

    public var cleanableItems: [AdeckDiskUsageItem] {
        items.filter(\.canDelete)
    }
}

public struct AdeckDiskUsageSnapshot: Codable, Equatable, Sendable {
    public let dataDir: String
    public let totalBytes: UInt64
    public let reclaimableBytes: UInt64
    public let runtimeHomeAutoCleanupEnabled: Bool
    public let runtimeHomeTTLDays: Int
    public let categories: [AdeckDiskUsageCategory]

    enum CodingKeys: String, CodingKey {
        case categories
        case dataDir = "data_dir"
        case totalBytes = "total_bytes"
        case reclaimableBytes = "reclaimable_bytes"
        case runtimeHomeAutoCleanupEnabled = "runtime_home_auto_cleanup_enabled"
        case runtimeHomeTTLDays = "runtime_home_ttl_days"
    }

    public init(
        dataDir: String,
        totalBytes: UInt64,
        reclaimableBytes: UInt64,
        runtimeHomeAutoCleanupEnabled: Bool,
        runtimeHomeTTLDays: Int,
        categories: [AdeckDiskUsageCategory]
    ) {
        self.dataDir = dataDir
        self.totalBytes = totalBytes
        self.reclaimableBytes = reclaimableBytes
        self.runtimeHomeAutoCleanupEnabled = runtimeHomeAutoCleanupEnabled
        self.runtimeHomeTTLDays = runtimeHomeTTLDays
        self.categories = categories
    }
}

public struct AdeckDiskCleanupTarget: Codable, Equatable, Sendable {
    public let category: String
    public let id: String

    public init(category: String, id: String) {
        self.category = category
        self.id = id
    }
}

public struct AdeckDiskCleanupSkipped: Codable, Equatable, Sendable {
    public let category: String
    public let id: String
    public let reason: String
}

public struct AdeckDiskCleanupResult: Codable, Equatable, Sendable {
    public let ok: Bool
    public let removedCount: Int
    public let freedBytes: UInt64
    public let skipped: [AdeckDiskCleanupSkipped]
    public let usage: AdeckDiskUsageSnapshot

    enum CodingKeys: String, CodingKey {
        case ok, skipped, usage
        case removedCount = "removed_count"
        case freedBytes = "freed_bytes"
    }
}

public enum AdeckDiskUsageError: LocalizedError, Sendable {
    case daemonUnavailable
    case badStatus(Int, String?)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .daemonUnavailable:
            return "AdeckDaemon is not currently running."
        case .badStatus(let code, let detail):
            if let detail, !detail.isEmpty {
                return "Daemon returned HTTP \(code): \(detail)"
            }
            return "Daemon returned HTTP \(code)."
        case .invalidResponse:
            return "Unexpected response from AdeckDaemon."
        }
    }
}

// MARK: - Async Disk Usage Client Extensions

extension AdeckDaemonStoreClient {
    private static let diskUsageSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    public static func fetchDiskUsage() async throws -> AdeckDiskUsageSnapshot {
        struct Envelope: Decodable {
            let ok: Bool
            let usage: AdeckDiskUsageSnapshot
        }
        let data = try await performDiskRequest(path: "/v1/disk-usage", method: "GET")
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            throw AdeckDiskUsageError.invalidResponse
        }
        return envelope.usage
    }

    public static func updateRuntimeHomeAutoCleanup(
        enabled: Bool? = nil,
        ttlDays: Int? = nil
    ) async throws -> (enabled: Bool, ttlDays: Int) {
        struct ConfigDTO: Decodable {
            let runtimeHomeAutoCleanupEnabled: Bool?
            let runtimeHomeTTLDays: Int?
            enum CodingKeys: String, CodingKey {
                case runtimeHomeAutoCleanupEnabled = "runtime_home_auto_cleanup_enabled"
                case runtimeHomeTTLDays = "runtime_home_ttl_days"
            }
        }
        struct Envelope: Decodable {
            let ok: Bool
            let config: ConfigDTO
        }
        var payload: [String: Any] = [:]
        if let enabled {
            payload["runtime_home_auto_cleanup_enabled"] = enabled
        }
        if let ttlDays {
            payload["runtime_home_ttl_days"] = max(0, min(365, ttlDays))
        }
        let bodyData = try JSONSerialization.data(withJSONObject: payload)
        let data = try await performDiskRequest(path: "/v1/config", method: "PATCH", body: bodyData)
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else {
            throw AdeckDiskUsageError.invalidResponse
        }
        return (
            enabled: envelope.config.runtimeHomeAutoCleanupEnabled ?? false,
            ttlDays: envelope.config.runtimeHomeTTLDays ?? 7
        )
    }

    public static func cleanupDiskUsage(
        targets: [AdeckDiskCleanupTarget]
    ) async throws -> AdeckDiskCleanupResult {
        struct RequestBody: Encodable {
            let targets: [AdeckDiskCleanupTarget]
        }
        let bodyData = try JSONEncoder().encode(RequestBody(targets: targets))
        let data = try await performDiskRequest(
            path: "/v1/disk-usage/cleanup",
            method: "POST",
            body: bodyData
        )
        guard let result = try? JSONDecoder().decode(AdeckDiskCleanupResult.self, from: data) else {
            throw AdeckDiskUsageError.invalidResponse
        }
        return result
    }

    private static func performDiskRequest(
        path: String,
        method: String,
        body: Data? = nil
    ) async throws -> Data {
        for attempt in 0..<2 {
            guard let endpoint = resolveLiveEndpoint(),
                  let url = endpoint.endpointURL(for: path) else {
                throw AdeckDiskUsageError.daemonUnavailable
            }
            var request = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: 30
            )
            request.httpMethod = method
            request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
            if let body {
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            do {
                let (data, response) = try await diskUsageSession.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw AdeckDiskUsageError.invalidResponse
                }
                guard (200..<300).contains(http.statusCode) else {
                    let message = extractDaemonErrorMessage(from: data)
                    throw AdeckDiskUsageError.badStatus(http.statusCode, message)
                }
                return data
            } catch let error as AdeckDiskUsageError {
                throw error
            } catch {
                if attempt == 0 {
                    invalidateEndpointCache()
                    continue
                }
                throw error
            }
        }
        throw AdeckDiskUsageError.daemonUnavailable
    }

    private static func extractDaemonErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return (obj["error"] as? String) ?? (obj["message"] as? String)
    }
}
