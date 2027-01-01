#if os(macOS)
import AdeckCore
import Foundation

// MARK: - Open-Source Adeck Hub Models (matching `/v1/hub/*` daemon routes)

struct HubOverviewDTO: Codable, Equatable, Sendable {
    let installedAgentCount: Int
    let totalAgentCount: Int
    let healthyHooksCount: Int
    let managedAssetCount: Int
    let cloudSyncedAssetCount: Int
    let snapshotCount: Int
    let whitelistedProjectCount: Int
    let cloudCapabilities: CloudCapabilitySummary

    enum CodingKeys: String, CodingKey {
        case installedAgentCount = "installed_agent_count"
        case totalAgentCount = "total_agent_count"
        case healthyHooksCount = "healthy_hooks_count"
        case managedAssetCount = "managed_asset_count"
        case cloudSyncedAssetCount = "cloud_synced_asset_count"
        case snapshotCount = "snapshot_count"
        case whitelistedProjectCount = "whitelisted_project_count"
        case cloudCapabilities = "cloud_capabilities"
    }
}

struct HubConfigAnomalyDTO: Identifiable, Codable, Equatable, Sendable {
    var id: String { "\(code):\(path)" }
    let code: String
    let severity: String
    let path: String
    let message: String
}

struct HubAgentHealthDTO: Identifiable, Codable, Equatable, Sendable {
    var id: String { agent }
    let agent: String
    let displayName: String
    let installed: Bool
    let binaryPath: String?
    let version: String?
    let hooksStatus: String
    let configPath: String?
    let configValid: Bool
    let anomalies: [HubConfigAnomalyDTO]
    let managedSkillCount: Int
    let unmanagedSkillCount: Int

    enum CodingKeys: String, CodingKey {
        case agent
        case displayName = "display_name"
        case installed
        case binaryPath = "binary_path"
        case version
        case hooksStatus = "hooks_status"
        case configPath = "config_path"
        case configValid = "config_valid"
        case anomalies
        case managedSkillCount = "managed_skill_count"
        case unmanagedSkillCount = "unmanaged_skill_count"
    }
}

struct HubDiscoveredAssetDTO: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let kind: String
    let slug: String
    let title: String
    let agent: String
    let path: String
    let discoveryState: String
    let symlinkTarget: String?
    let fileCount: Int
    let totalBytes: UInt64
    let ignoredEntries: [String]

    enum CodingKeys: String, CodingKey {
        case id, kind, slug, title, agent, path
        case discoveryState = "discovery_state"
        case symlinkTarget = "symlink_target"
        case fileCount = "file_count"
        case totalBytes = "total_bytes"
        case ignoredEntries = "ignored_entries"
    }
}

struct HubAssetRecordDTO: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let kind: String
    let slug: String
    let title: String
    let description: String
    var targetAgents: [String]
    var localEnabled: Bool
    var syncScope: String
    let discoveryState: String
    let sourcePath: String?
    let contentSha256: String
    let baseRevision: Int
    let secretPlaceholders: [String]
    let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id, kind, slug, title, description
        case targetAgents = "target_agents"
        case localEnabled = "local_enabled"
        case syncScope = "sync_scope"
        case discoveryState = "discovery_state"
        case sourcePath = "source_path"
        case contentSha256 = "content_sha256"
        case baseRevision = "base_revision"
        case secretPlaceholders = "secret_placeholders"
        case updatedAt = "updated_at"
    }
}

struct HubApplyOperationDTO: Identifiable, Codable, Equatable, Sendable {
    var id: String { "\(op):\(targetPath)" }
    let op: String
    let targetPath: String
    let agent: String?
    let assetId: String?
    let diffPreview: String?
    let symlinkTarget: String?

    enum CodingKeys: String, CodingKey {
        case op
        case targetPath = "target_path"
        case agent
        case assetId = "asset_id"
        case diffPreview = "diff_preview"
        case symlinkTarget = "symlink_target"
    }
}

struct HubApplyPlanDTO: Codable, Equatable, Sendable {
    let planId: String
    let operations: [HubApplyOperationDTO]
    let missingSecrets: [String]
    let affectedPaths: [String]
    let warnings: [String]

    enum CodingKeys: String, CodingKey {
        case planId = "plan_id"
        case operations
        case missingSecrets = "missing_secrets"
        case affectedPaths = "affected_paths"
        case warnings
    }
}

struct HubSnapshotFileDTO: Identifiable, Codable, Equatable, Sendable {
    var id: String { originalPath }
    let originalPath: String
    let existedBefore: Bool
    let isSymlink: Bool
    let byteSize: UInt64

    enum CodingKeys: String, CodingKey {
        case originalPath = "original_path"
        case existedBefore = "existed_before"
        case isSymlink = "is_symlink"
        case byteSize = "byte_size"
    }
}

struct HubSnapshotRecordDTO: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let reason: String
    let createdAt: String
    let fileCount: Int
    let totalBytes: UInt64
    let files: [HubSnapshotFileDTO]

    enum CodingKeys: String, CodingKey {
        case id, reason
        case createdAt = "created_at"
        case fileCount = "file_count"
        case totalBytes = "total_bytes"
        case files
    }
}

struct HubTranscriptWhitelistEntryDTO: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let projectPath: String
    let canonicalKey: String
    let gitFingerprint: String?
    let displayName: String
    var enabled: Bool
    var pinned: Bool
    var includeImages: Bool
    var includeVideos: Bool
    var includeFiles: Bool
    let maxImageBytes: UInt64
    let maxVideoBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case id
        case projectPath = "project_path"
        case canonicalKey = "canonical_key"
        case gitFingerprint = "git_fingerprint"
        case displayName = "display_name"
        case enabled, pinned
        case includeImages = "include_images"
        case includeVideos = "include_videos"
        case includeFiles = "include_files"
        case maxImageBytes = "max_image_bytes"
        case maxVideoBytes = "max_video_bytes"
    }
}

struct HubTranscriptPolicyDTO: Codable, Equatable, Sendable {
    var globalEnabled: Bool
    var agentOverrides: [String: Bool]
    var defaultMaxImageBytes: UInt64
    var defaultMaxVideoBytes: UInt64
    var videoMode: String
    var entries: [HubTranscriptWhitelistEntryDTO]

    enum CodingKeys: String, CodingKey {
        case globalEnabled = "global_enabled"
        case agentOverrides = "agent_overrides"
        case defaultMaxImageBytes = "default_max_image_bytes"
        case defaultMaxVideoBytes = "default_max_video_bytes"
        case videoMode = "video_mode"
        case entries
    }

    static let empty = HubTranscriptPolicyDTO(
        globalEnabled: false,
        agentOverrides: [:],
        defaultMaxImageBytes: 10 * 1024 * 1024,
        defaultMaxVideoBytes: 50 * 1024 * 1024,
        videoMode: "thumbnail_only",
        entries: []
    )
}
#endif
