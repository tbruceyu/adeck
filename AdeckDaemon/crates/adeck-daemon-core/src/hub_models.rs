use std::collections::HashMap;

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

/// Active cloud authentication session returned exclusively over the local
/// private Unix socket (`0600`) when a Cloud extension is active.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CloudSessionCredentials {
    pub server_url: String,
    pub username: String,
    pub user_id: Option<String>,
    pub auth_session_id: Option<String>,
    pub token: String,
    pub platform: String,
    pub device_id: String,
    #[serde(default)]
    pub installation_id: Option<String>,
    pub device_name: String,
}

impl CloudSessionCredentials {
    /// Returns a canonical RFC 4122 UUID suitable for `/api/devices/register`.
    pub fn resolved_installation_id(&self) -> String {
        resolve_valid_installation_id(self.installation_id.as_deref(), &self.device_id)
    }
}

pub fn resolve_valid_installation_id(candidate: Option<&str>, device_id: &str) -> String {
    if let Some(raw) = candidate
        && let Ok(parsed) = Uuid::parse_str(raw.trim())
    {
        return parsed.to_string();
    }
    if let Ok(parsed) = Uuid::parse_str(device_id.trim()) {
        return parsed.to_string();
    }
    // Deterministic v5-like fallback derived from device_id bytes so an existing
    // machine keeps a stable UUID across daemon restarts.
    use sha2::{Digest, Sha256};
    let hash = Sha256::digest(format!("adeck-installation:{device_id}").as_bytes());
    let mut bytes = [0u8; 16];
    bytes.copy_from_slice(&hash[..16]);
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    Uuid::from_bytes(bytes).to_string()
}

/// Capability summary advertised by an attached optional Cloud extension.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct CloudCapabilityStatus {
    pub available: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_name: Option<String>,
    #[serde(default)]
    pub supports_e2ee_secrets: bool,
    #[serde(default)]
    pub supports_blob_sync: bool,
    #[serde(default)]
    pub supports_recycle_bin: bool,
    #[serde(default)]
    pub supports_conflict_resolution: bool,
}

/// Status of the optional E2EE Secrets Vault managed by a Cloud extension.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct CloudSecretsVaultStatus {
    pub configured: bool,
    pub unlocked: bool,
    pub cache_mode: String,
    pub secret_count: usize,
}

/// Canonical identifier for the 7 primary CLI Agents supported by Adeck Hub.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum HubAgentId {
    Claude,
    Codex,
    Cursor,
    TraeCli,
    Agy,
    Gemini,
    OpenCode,
}

impl HubAgentId {
    pub const ALL: [HubAgentId; 7] = [
        HubAgentId::Claude,
        HubAgentId::Codex,
        HubAgentId::Cursor,
        HubAgentId::TraeCli,
        HubAgentId::Agy,
        HubAgentId::Gemini,
        HubAgentId::OpenCode,
    ];

    pub fn as_str(&self) -> &'static str {
        match self {
            HubAgentId::Claude => "claude",
            HubAgentId::Codex => "codex",
            HubAgentId::Cursor => "cursor",
            HubAgentId::TraeCli => "traecli",
            HubAgentId::Agy => "agy",
            HubAgentId::Gemini => "gemini",
            HubAgentId::OpenCode => "opencode",
        }
    }

    pub fn display_name(&self) -> &'static str {
        match self {
            HubAgentId::Claude => "Claude Code",
            HubAgentId::Codex => "Codex",
            HubAgentId::Cursor => "Cursor Agent",
            HubAgentId::TraeCli => "TraeCli",
            HubAgentId::Agy => "Antigravity (agy)",
            HubAgentId::Gemini => "Gemini CLI",
            HubAgentId::OpenCode => "OpenCode",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "claude" | "claude-code" => Some(HubAgentId::Claude),
            "codex" => Some(HubAgentId::Codex),
            "cursor" | "cursor-agent" => Some(HubAgentId::Cursor),
            "traecli" | "trae" | "trae-cli" => Some(HubAgentId::TraeCli),
            "agy" | "antigravity" => Some(HubAgentId::Agy),
            "gemini" | "gemini-cli" => Some(HubAgentId::Gemini),
            "opencode" => Some(HubAgentId::OpenCode),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum HubHooksStatus {
    Ok,
    Missing,
    Broken,
    Unsupported,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HubConfigAnomaly {
    pub code: String,
    pub severity: String,
    pub path: String,
    pub message: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubAgentHealthReport {
    pub agent: String,
    pub display_name: String,
    pub installed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binary_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    pub hooks_status: HubHooksStatus,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub config_path: Option<String>,
    pub config_valid: bool,
    #[serde(default)]
    pub anomalies: Vec<HubConfigAnomaly>,
    pub managed_skill_count: usize,
    pub unmanaged_skill_count: usize,
}

/// Classification of local files discovered on disk (read-only first).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HubDiscoveryState {
    Managed,
    UnmanagedLocal,
    ExternalSymlink,
}

/// Asset categories managed in Adeck Hub.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HubAssetKind {
    Skill,
    Rule,
    Command,
    Mcp,
    CliConfigPatch,
}

impl HubAssetKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            HubAssetKind::Skill => "skill",
            HubAssetKind::Rule => "rule",
            HubAssetKind::Command => "command",
            HubAssetKind::Mcp => "mcp",
            HubAssetKind::CliConfigPatch => "cli_config_patch",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "skill" => Some(HubAssetKind::Skill),
            "rule" => Some(HubAssetKind::Rule),
            "command" => Some(HubAssetKind::Command),
            "mcp" => Some(HubAssetKind::Mcp),
            "cli_config_patch" | "config_patch" | "cli_config" => Some(HubAssetKind::CliConfigPatch),
            _ => None,
        }
    }
}

/// Lightweight two-level per-item sync boundary (no heavy Device Profiles).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum HubSyncScope {
    #[default]
    LocalOnly,
    CloudSynced,
}

impl HubSyncScope {
    pub fn as_str(&self) -> &'static str {
        match self {
            HubSyncScope::LocalOnly => "local_only",
            HubSyncScope::CloudSynced => "cloud_synced",
        }
    }

    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "cloud_synced" | "cloud" => HubSyncScope::CloudSynced,
            _ => HubSyncScope::LocalOnly,
        }
    }
}

/// Canonical Hub asset stored in `adeck-daemon-core` SQLite and materialized to disk.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubAssetRecord {
    pub id: String,
    pub kind: HubAssetKind,
    pub slug: String,
    pub title: String,
    #[serde(default)]
    pub description: String,
    /// Per-Agent distribution matrix (`claude`, `codex`, `cursor`, ...).
    #[serde(default)]
    pub target_agents: Vec<String>,
    /// Machine-local enablement toggle (independent of Cloud deletion).
    #[serde(default = "default_true")]
    pub local_enabled: bool,
    /// `local_only` vs `cloud_synced`.
    #[serde(default)]
    pub sync_scope: HubSyncScope,
    #[serde(default = "default_managed")]
    pub discovery_state: HubDiscoveryState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub source_path: Option<String>,
    #[serde(default)]
    pub content_sha256: String,
    #[serde(default)]
    pub base_revision: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub base_sha256: Option<String>,
    #[serde(default)]
    pub payload: serde_json::Value,
    /// `${secret:<name>}` references discovered in this asset.
    #[serde(default)]
    pub secret_placeholders: Vec<String>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deleted_at: Option<DateTime<Utc>>,
}

fn default_true() -> bool {
    true
}

fn default_managed() -> HubDiscoveryState {
    HubDiscoveryState::Managed
}

/// Read-only discovery item surfaced in the Unmanaged Asset Discovery Inbox.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubDiscoveredAsset {
    pub id: String,
    pub kind: HubAssetKind,
    pub slug: String,
    pub title: String,
    pub agent: String,
    pub path: String,
    pub discovery_state: HubDiscoveryState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub symlink_target: Option<String>,
    pub file_count: usize,
    pub total_bytes: u64,
    #[serde(default)]
    pub ignored_entries: Vec<String>,
}

/// Deterministic single operation inside a Dry-Run Apply / Restore Plan.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubApplyOperation {
    /// `create` | `update` | `patch` | `symlink` | `delete` | `repair_hooks`
    pub op: String,
    pub target_path: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asset_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub diff_preview: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub symlink_target: Option<String>,
}

/// Dry-run preview produced before any disk mutation or Restore.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubApplyPlan {
    pub plan_id: String,
    pub operations: Vec<HubApplyOperation>,
    /// Secret placeholder names that must be filled locally unless unlocked via E2EE vault.
    #[serde(default)]
    pub missing_secrets: Vec<String>,
    #[serde(default)]
    pub affected_paths: Vec<String>,
    #[serde(default)]
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubSnapshotFileEntry {
    pub original_path: String,
    pub backup_rel_path: String,
    pub existed_before: bool,
    pub is_symlink: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub symlink_target: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<u32>,
    pub byte_size: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubSnapshotRecord {
    pub id: String,
    pub reason: String,
    pub created_at: DateTime<Utc>,
    pub file_count: usize,
    pub total_bytes: u64,
    #[serde(default)]
    pub files: Vec<HubSnapshotFileEntry>,
}

/// Project directory whitelist entry for Transcript & multimodal attachment indexing/sync.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubTranscriptWhitelistEntry {
    pub id: String,
    pub project_path: String,
    pub canonical_key: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub git_fingerprint: Option<String>,
    pub display_name: String,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default)]
    pub pinned: bool,
    #[serde(default = "default_true")]
    pub include_images: bool,
    #[serde(default)]
    pub include_videos: bool,
    #[serde(default = "default_true")]
    pub include_files: bool,
    #[serde(default = "default_max_image_bytes")]
    pub max_image_bytes: u64,
    #[serde(default = "default_max_video_bytes")]
    pub max_video_bytes: u64,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

pub const DEFAULT_MAX_IMAGE_BYTES: u64 = 10 * 1024 * 1024;
pub const DEFAULT_MAX_VIDEO_BYTES: u64 = 50 * 1024 * 1024;

fn default_max_image_bytes() -> u64 {
    DEFAULT_MAX_IMAGE_BYTES
}

fn default_max_video_bytes() -> u64 {
    DEFAULT_MAX_VIDEO_BYTES
}

/// Global + per-Agent Transcript whitelist and attachment capture policy.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubTranscriptPolicy {
    #[serde(default)]
    pub global_enabled: bool,
    #[serde(default)]
    pub agent_overrides: HashMap<String, bool>,
    #[serde(default = "default_max_image_bytes")]
    pub default_max_image_bytes: u64,
    #[serde(default = "default_max_video_bytes")]
    pub default_max_video_bytes: u64,
    /// `skip` | `thumbnail_only` | `full`
    #[serde(default = "default_video_mode")]
    pub video_mode: String,
    #[serde(default)]
    pub entries: Vec<HubTranscriptWhitelistEntry>,
}

fn default_video_mode() -> String {
    "thumbnail_only".to_string()
}

impl Default for HubTranscriptPolicy {
    fn default() -> Self {
        Self {
            global_enabled: false,
            agent_overrides: HashMap::new(),
            default_max_image_bytes: DEFAULT_MAX_IMAGE_BYTES,
            default_max_video_bytes: DEFAULT_MAX_VIDEO_BYTES,
            video_mode: default_video_mode(),
            entries: Vec::new(),
        }
    }
}

/// Three-way sync conflict entry surfaced when a Cloud extension detects divergence.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubSyncConflict {
    pub item_id: String,
    pub kind: HubAssetKind,
    pub slug: String,
    pub title: String,
    pub local_sha256: String,
    pub remote_sha256: String,
    pub base_revision: i64,
    pub remote_revision: i64,
    pub local_preview: String,
    pub remote_preview: String,
    #[serde(default)]
    pub remote_device: String,
    pub detected_at: DateTime<Utc>,
}

/// Soft-deleted item retained in the 30-day Cloud Recycle Bin.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubRecycleBinEntry {
    pub item_id: String,
    pub kind: HubAssetKind,
    pub slug: String,
    pub title: String,
    pub deleted_at: DateTime<Utc>,
    pub expires_at: DateTime<Utc>,
    #[serde(default)]
    pub source_device: String,
}

/// Summary returned by `GET /v1/hub/overview`.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HubOverview {
    pub installed_agent_count: usize,
    pub total_agent_count: usize,
    pub healthy_hooks_count: usize,
    pub managed_asset_count: usize,
    pub cloud_synced_asset_count: usize,
    pub snapshot_count: usize,
    pub whitelisted_project_count: usize,
    pub cloud_capabilities: CloudCapabilityStatus,
}
