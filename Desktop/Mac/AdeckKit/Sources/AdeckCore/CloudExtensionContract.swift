import Foundation

/// Capability summary advertised by an optional Cloud extension provider.
public struct CloudCapabilitySummary: Codable, Equatable, Sendable {
    public let available: Bool
    public let providerName: String?
    public let supportsE2EESecrets: Bool
    public let supportsBlobSync: Bool
    public let supportsRecycleBin: Bool
    public let supportsConflictResolution: Bool

    public init(
        available: Bool = false,
        providerName: String? = nil,
        supportsE2EESecrets: Bool = false,
        supportsBlobSync: Bool = false,
        supportsRecycleBin: Bool = false,
        supportsConflictResolution: Bool = false
    ) {
        self.available = available
        self.providerName = providerName
        self.supportsE2EESecrets = supportsE2EESecrets
        self.supportsBlobSync = supportsBlobSync
        self.supportsRecycleBin = supportsRecycleBin
        self.supportsConflictResolution = supportsConflictResolution
    }

    enum CodingKeys: String, CodingKey {
        case available
        case providerName = "provider_name"
        case supportsE2EESecrets = "supports_e2ee_secrets"
        case supportsBlobSync = "supports_blob_sync"
        case supportsRecycleBin = "supports_recycle_bin"
        case supportsConflictResolution = "supports_conflict_resolution"
    }
}

/// Snapshot of the optional client-side E2EE Secrets Vault.
public struct CloudSecretsVaultSnapshot: Codable, Equatable, Sendable {
    public let configured: Bool
    public let unlocked: Bool
    public let cacheMode: String
    public let secretCount: Int

    public init(
        configured: Bool = false,
        unlocked: Bool = false,
        cacheMode: String = "keyfile",
        secretCount: Int = 0
    ) {
        self.configured = configured
        self.unlocked = unlocked
        self.cacheMode = cacheMode
        self.secretCount = secretCount
    }

    enum CodingKeys: String, CodingKey {
        case configured
        case unlocked
        case cacheMode = "cache_mode"
        case secretCount = "secret_count"
    }
}

/// Three-way sync conflict entry surfaced by a Cloud extension.
public struct CloudSyncConflictSnapshot: Identifiable, Codable, Equatable, Sendable {
    public var id: String { itemId }
    public let itemId: String
    public let kind: String
    public let slug: String
    public let title: String
    public let localSha256: String
    public let remoteSha256: String
    public let baseRevision: Int
    public let remoteRevision: Int
    public let localPreview: String
    public let remotePreview: String
    public let remoteDevice: String
    public let detectedAt: String

    enum CodingKeys: String, CodingKey {
        case itemId = "item_id"
        case kind
        case slug
        case title
        case localSha256 = "local_sha256"
        case remoteSha256 = "remote_sha256"
        case baseRevision = "base_revision"
        case remoteRevision = "remote_revision"
        case localPreview = "local_preview"
        case remotePreview = "remote_preview"
        case remoteDevice = "remote_device"
        case detectedAt = "detected_at"
    }
}

/// Soft-deleted item retained in the 30-day Cloud Recycle Bin.
public struct CloudRecycleBinSnapshot: Identifiable, Codable, Equatable, Sendable {
    public var id: String { itemId }
    public let itemId: String
    public let kind: String
    public let slug: String
    public let title: String
    public let deletedAt: String
    public let expiresAt: String
    public let sourceDevice: String

    enum CodingKeys: String, CodingKey {
        case itemId = "item_id"
        case kind
        case slug
        case title
        case deletedAt = "deleted_at"
        case expiresAt = "expires_at"
        case sourceDevice = "source_device"
    }
}

/// Clean open-source extension contract implemented by optional private Cloud
/// client packages. Open-source builds stay on `NoopCloudExtensionProvider`.
@MainActor
public protocol CloudExtensionProvider: AnyObject {
    var isAvailable: Bool { get }
    var providerDisplayName: String { get }
    var defaultCloudServerURL: String? { get }
    var supportsCloudRemoteAccessLogin: Bool { get }
    var capabilities: CloudCapabilitySummary { get }
}

/// Default open-source provider with zero Cloud dependencies or UI.
@MainActor
public final class NoopCloudExtensionProvider: CloudExtensionProvider {
    public init() {}
    public var isAvailable: Bool { false }
    public var providerDisplayName: String { "" }
    public var defaultCloudServerURL: String? { nil }
    public var supportsCloudRemoteAccessLogin: Bool { false }
    public var capabilities: CloudCapabilitySummary { CloudCapabilitySummary() }
}

/// Global registry exposing whether the optional Private Cloud extension is embedded.
@MainActor
public final class CloudExtensionRegistry: ObservableObject {
    public static let shared = CloudExtensionRegistry()

    @Published public private(set) var provider: any CloudExtensionProvider = NoopCloudExtensionProvider()

    private init() {}

    public var isCloudAvailable: Bool {
        provider.isAvailable
    }

    public var supportsCloudRemoteAccessLogin: Bool {
        provider.isAvailable && provider.supportsCloudRemoteAccessLogin
    }

    public func register(_ provider: any CloudExtensionProvider) {
        self.provider = provider
    }

    public func resetToOpenSourceDefault() {
        self.provider = NoopCloudExtensionProvider()
    }
}
