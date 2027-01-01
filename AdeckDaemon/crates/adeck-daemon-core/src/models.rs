use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TargetKind {
    Local,
    Ssh,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InjectMode {
    /// Only inject into isolated per-session runtime homes (never touch global configs).
    Scoped,
    /// Patch global CLI configs for passive observation of manual runs.
    HostWide,
    /// Support both scoped dispatch isolation and host-wide passive monitoring.
    Both,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TargetStatus {
    Disconnected,
    Connecting,
    Connected,
    Failed,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct TargetCapabilities {
    pub hostname: Option<String>,
    pub uid: Option<u32>,
    pub home: Option<String>,
    pub shell: Option<String>,
    pub python3: Option<String>,
    pub has_tmux: bool,
    pub has_git: bool,
    pub installed_clis: Vec<String>,
    pub hook_installed: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Target {
    pub id: String,
    pub name: String,
    pub kind: TargetKind,
    pub host: String,
    pub user: Option<String>,
    pub port: Option<u16>,
    pub identity_file: Option<String>,
    pub auth_socket: Option<String>,
    pub inject_mode: InjectMode,
    pub auto_connect: bool,
    pub remote_socket_path: Option<String>,
    pub status: TargetStatus,
    pub last_error: Option<String>,
    pub capabilities: TargetCapabilities,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

impl Target {
    pub fn ssh_destination(&self) -> String {
        match &self.user {
            Some(u) if !u.trim().is_empty() => format!("{}@{}", u.trim(), self.host.trim()),
            _ => self.host.trim().to_string(),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ChannelKind {
    MacClient,
    WechatClaw,
    FeishuCli,
    Webhook,
    Cli,
}

impl ChannelKind {
    pub const ALL: [ChannelKind; 5] = [
        ChannelKind::MacClient,
        ChannelKind::WechatClaw,
        ChannelKind::FeishuCli,
        ChannelKind::Webhook,
        ChannelKind::Cli,
    ];

    pub fn as_str(&self) -> &'static str {
        match self {
            ChannelKind::MacClient => "mac_client",
            ChannelKind::WechatClaw => "wechat_claw",
            ChannelKind::FeishuCli => "feishu_cli",
            ChannelKind::Webhook => "webhook",
            ChannelKind::Cli => "cli",
        }
    }

    pub fn capabilities(&self) -> &'static crate::channel_capabilities::ChannelCapabilities {
        crate::channel_capabilities::channel_capabilities(*self)
    }

    pub fn capability_profile(
        &self,
    ) -> &'static crate::channel_capabilities::ChannelCapabilityProfile {
        crate::channel_capabilities::channel_capability_profile(*self)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Channel {
    pub id: String,
    pub name: String,
    pub kind: ChannelKind,
    pub enabled: bool,
    pub config: serde_json::Value,
    #[serde(default)]
    pub agent_id: Option<String>,
    pub default_target_id: Option<String>,
    pub default_executor: Option<String>,
    pub status: String,
    #[serde(default)]
    pub capabilities: crate::channel_capabilities::ChannelCapabilities,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

impl Channel {
    /// Return the canonical capability profile for this channel's kind.
    pub fn canonical_capabilities(
        &self,
    ) -> &'static crate::channel_capabilities::ChannelCapabilities {
        self.kind.capabilities()
    }

    /// Populate `self.capabilities` from the canonical manifest for `self.kind`.
    pub fn with_canonical_capabilities(mut self) -> Self {
        self.capabilities = self.kind.capabilities().clone();
        self
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Session {
    pub id: String,
    pub session_key: String,
    pub channel_id: Option<String>,
    pub channel_kind: ChannelKind,
    #[serde(default)]
    pub agent_id: Option<String>,
    pub reply_target: serde_json::Value,
    pub title: String,
    pub runtime_home_digest: String,
    pub default_target_id: Option<String>,
    pub default_workspace: Option<String>,
    pub default_executor: Option<String>,
    pub coordinator_cli_session_id: Option<String>,
    pub active_project_id: Option<String>,
    pub state: String,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Message {
    pub id: String,
    pub session_id: String,
    pub turn_id: Option<String>,
    pub role: String,
    pub content: String,
    pub metadata: serde_json::Value,
    pub created_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ExecutionSurface {
    Headless,
    Tmux,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum WorktreePolicy {
    Auto,
    Always,
    Never,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DispatchState {
    Preparing,
    Launching,
    Running,
    WaitingPermission,
    WaitingInput,
    Stalled,
    Completed,
    Failed,
    ExitedUnexpectedly,
    Canceled,
}

impl DispatchState {
    pub fn is_terminal(self) -> bool {
        matches!(
            self,
            Self::Completed | Self::Failed | Self::ExitedUnexpectedly | Self::Canceled
        )
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Preparing => "preparing",
            Self::Launching => "launching",
            Self::Running => "running",
            Self::WaitingPermission => "waiting_permission",
            Self::WaitingInput => "waiting_input",
            Self::Stalled => "stalled",
            Self::Completed => "completed",
            Self::Failed => "failed",
            Self::ExitedUnexpectedly => "exited_unexpectedly",
            Self::Canceled => "canceled",
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Dispatch {
    pub id: String,
    pub session_id: String,
    pub project_id: Option<String>,
    pub ticket_id: Option<String>,
    pub target_id: String,
    pub executor: String,
    pub model: Option<String>,
    pub surface: ExecutionSurface,
    pub workspace_path: String,
    pub worktree_path: Option<String>,
    pub runtime_home_path: String,
    pub tmux_session: Option<String>,
    pub cli_session_id: Option<String>,
    pub pid: Option<u32>,
    pub prompt: String,
    pub attempt: u32,
    pub state: DispatchState,
    pub current_tool: Option<String>,
    pub progress_note: Option<String>,
    pub stop_reason: Option<String>,
    pub exit_code: Option<i32>,
    pub summary: Option<String>,
    pub diff_stat: Option<String>,
    pub modified_files: Vec<String>,
    pub tail_output: Option<String>,
    pub last_heartbeat_at: DateTime<Utc>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProjectState {
    Planned,
    Running,
    Blocked,
    Succeeded,
    Failed,
    Canceled,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TicketState {
    Planned,
    Ready,
    Running,
    Blocked,
    Succeeded,
    Failed,
    Canceled,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Project {
    pub id: String,
    pub session_id: String,
    pub title: String,
    pub objective: String,
    pub workspace_path: String,
    pub state: ProjectState,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Ticket {
    pub id: String,
    pub project_id: String,
    pub ticket_key: String,
    pub ordinal: i32,
    pub title: String,
    pub prompt: String,
    pub target_id: String,
    pub executor: String,
    pub model: Option<String>,
    pub surface: ExecutionSurface,
    pub worktree_policy: WorktreePolicy,
    pub depends_on: Vec<String>,
    pub state: TicketState,
    pub latest_dispatch_id: Option<String>,
    pub summary: Option<String>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProjectSnapshot {
    pub project: Project,
    pub tickets: Vec<Ticket>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AttentionKind {
    PermissionRequest,
    WorkerAsk,
    DecisionGate,
    BlockedLogin,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AttentionState {
    Open,
    Resolved,
    Dismissed,
    Expired,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Attention {
    pub id: String,
    pub session_id: Option<String>,
    pub dispatch_id: Option<String>,
    pub target_id: String,
    pub kind: AttentionKind,
    pub title: String,
    pub detail: String,
    pub options: Vec<String>,
    pub payload: serde_json::Value,
    pub state: AttentionState,
    pub resolution: Option<serde_json::Value>,
    pub created_at: DateTime<Utc>,
    pub resolved_at: Option<DateTime<Utc>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EventRecord {
    pub seq: i64,
    pub event_type: String,
    pub session_id: Option<String>,
    pub dispatch_id: Option<String>,
    pub target_id: Option<String>,
    pub payload: serde_json::Value,
    pub created_at: DateTime<Utc>,
}

/// Passive host-wide CLI session observed from an injected SSH or local host.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PassiveHostSession {
    pub cli_session_id: String,
    pub target_id: String,
    pub target_name: String,
    pub source: String,
    pub cwd: String,
    pub status: String,
    pub last_event: String,
    pub current_tool: Option<String>,
    pub tty: Option<String>,
    pub updated_at: DateTime<Utc>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CronMode {
    Coordinator,
    Dispatch,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CronScheduleKind {
    Interval,
    Cron,
    Once,
}

/// Recurring or one-shot scheduled job running inside an isolated `cron:<id>:run:<run_id>` session.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CronJob {
    pub id: String,
    pub name: String,
    pub enabled: bool,
    pub schedule_kind: CronScheduleKind,
    pub interval_secs: u64,
    #[serde(default)]
    pub cron_expr: Option<String>,
    #[serde(default)]
    pub run_at: Option<DateTime<Utc>>,
    #[serde(default)]
    pub timezone: String,
    #[serde(default)]
    pub delete_after_run: bool,
    #[serde(default = "default_retry_attempts")]
    pub retry_max_attempts: u32,
    pub mode: CronMode,
    #[serde(default)]
    pub agent_id: Option<String>,
    pub target_id: String,
    pub executor: String,
    pub workspace_path: String,
    pub prompt: String,
    #[serde(default)]
    pub delivery_channel_id: Option<String>,
    #[serde(default)]
    pub delivery_target_id: Option<String>,
    #[serde(default)]
    pub delivery_target_type: Option<String>,
    pub last_run_at: Option<DateTime<Utc>>,
    pub next_run_at: DateTime<Utc>,
    pub last_status: Option<String>,
    pub last_error: Option<String>,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

impl CronJob {
    /// Returns the canonical Bot ID owning this scheduled task, defaulting legacy
    /// unbound jobs to the built-in `"assistant"` Bot.
    pub fn effective_agent_id(&self) -> &str {
        self.agent_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("assistant")
    }
}

fn default_retry_attempts() -> u32 {
    1
}

/// Execution history record for a single CronJob firing.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CronRun {
    pub id: i64,
    pub job_id: String,
    pub session_id: Option<String>,
    pub status: String,
    pub attempt: u32,
    pub duration_ms: i64,
    pub output: Option<String>,
    pub error: Option<String>,
    pub started_at: DateTime<Utc>,
    pub finished_at: Option<DateTime<Utc>>,
}

fn default_true_bool() -> bool {
    true
}

/// Structured task delegation rule attached to a `LogicalAgent` (Bot).
///
/// Stored as first-class configuration on each Bot (`delegation_rules_json`) so
/// users can inspect, toggle, edit, add, or remove task-routing policies (for
/// example routing coding tasks from `assistant` to `coder`) without editing
/// raw system prompts.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BotDelegationRule {
    pub id: String,
    pub target_bot_id: String,
    pub when: String,
    #[serde(default)]
    pub instructions: String,
    #[serde(default = "default_true_bool")]
    pub enabled: bool,
}

/// Named Logical Agent profile (persona, instructions, delegation rules, default target/CLI/workspace).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LogicalAgent {
    pub id: String,
    pub name: String,
    pub title: String,
    pub description: String,
    pub system_prompt: String,
    pub soul: String,
    pub default_target_id: Option<String>,
    pub default_executor: Option<String>,
    pub default_model: Option<String>,
    #[serde(default)]
    pub default_reasoning_effort: Option<String>,
    #[serde(default)]
    pub default_permission_mode: Option<String>,
    pub default_workspace: Option<String>,
    #[serde(default)]
    pub delegation_rules: Vec<BotDelegationRule>,
    pub enabled: bool,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

/// Long-term durable memory record indexed by SQLite FTS5 and synced with Cloud Vault.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemoryRecord {
    pub id: String,
    /// `global` (all agents) or `agent` (scoped to `agent_id`).
    pub scope: String,
    pub agent_id: Option<String>,
    /// `identity` | `preference` | `context` | `experience` | `activity`.
    pub layer: String,
    /// `active` | `proposed` | `archived`.
    #[serde(default = "default_memory_status")]
    pub status: String,
    pub summary: String,
    pub content: String,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub source_agent: Option<String>,
    #[serde(default)]
    pub source_device: Option<String>,
    #[serde(default)]
    pub source_session_id: Option<String>,
    pub trust_score: f64,
    #[serde(default)]
    pub pinned: bool,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
    #[serde(default)]
    pub deleted_at: Option<DateTime<Utc>>,
}

fn default_memory_status() -> String {
    "active".to_string()
}

/// Portable AI configuration asset (rules, skills, MCP definitions, preferences) synced via Cloud Vault.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultConfigItem {
    pub id: String,
    /// `rule` | `skill` | `mcp` | `target` | `channel` | `cron` | `preference`.
    pub kind: String,
    pub slug: String,
    pub title: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub payload: serde_json::Value,
    #[serde(default = "default_true_flag")]
    pub secret_redacted: bool,
    #[serde(default = "default_true_flag")]
    pub enabled: bool,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
    #[serde(default)]
    pub deleted_at: Option<DateTime<Utc>>,
}

fn default_true_flag() -> bool {
    true
}

/// User-configurable category and project-whitelist filter controlling which
/// local assets and CLI Agent sessions upload to Cloud Vault.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudUploadScope {
    #[serde(default = "default_true_flag")]
    pub agents: bool,
    #[serde(default = "default_true_flag")]
    pub memories: bool,
    #[serde(default = "default_true_flag")]
    pub configs: bool,
    #[serde(default)]
    pub sessions: bool,
    /// Explicit opt-in whitelist of canonical project directory paths whose
    /// sessions are uploaded to Cloud Vault. When empty, no project sessions
    /// are uploaded.
    #[serde(default)]
    pub project_whitelist: Vec<String>,
}

impl Default for CloudUploadScope {
    fn default() -> Self {
        Self {
            agents: true,
            memories: true,
            configs: true,
            sessions: false,
            project_whitelist: Vec::new(),
        }
    }
}

/// Canonical live synchronization state reported by `adeck-daemon`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum CloudSyncPhase {
    #[default]
    Unconfigured,
    Idle,
    Syncing,
    Synced,
    Error,
}

/// Live progress counters while a `adeck-daemon` Cloud Vault sync cycle runs.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudSyncProgress {
    pub phase_detail: String,
    pub completed_sessions: usize,
    pub total_sessions: usize,
    pub uploaded_sessions: usize,
    pub skipped_sessions: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_project: Option<String>,
}

/// Ranked local project candidate with Cloud Vault whitelist and upload status.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CloudProjectSummary {
    pub path: String,
    pub canonical_key: String,
    pub display_name: String,
    pub session_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_modified: Option<DateTime<Utc>>,
    #[serde(default)]
    pub providers: Vec<String>,
    pub exists: bool,
    pub whitelisted: bool,
    pub uploaded_session_count: usize,
    pub pending_session_count: usize,
}

/// Status snapshot for AdeckDaemon Cloud Vault delta synchronization.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CloudSyncStatus {
    pub configured: bool,
    pub server_url: Option<String>,
    pub username: Option<String>,
    pub device_id: String,
    pub device_name: String,
    pub last_sync_revision: i64,
    pub last_synced_at: Option<DateTime<Utc>>,
    pub last_error: Option<String>,
    pub auto_sync_enabled: bool,
    #[serde(default = "default_true_flag")]
    pub redact_secrets: bool,
    #[serde(default)]
    pub upload_scope: CloudUploadScope,
    #[serde(default)]
    pub sync_phase: CloudSyncPhase,
    #[serde(default)]
    pub is_syncing: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sync_progress: Option<CloudSyncProgress>,
    #[serde(default)]
    pub whitelisted_project_count: usize,
    #[serde(default)]
    pub uploaded_session_count: usize,
    #[serde(default)]
    pub pending_session_count: usize,
}

/// Full-text search match across historical conversation sessions.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SessionSearchHit {
    pub session_id: String,
    pub session_key: String,
    pub session_title: String,
    pub message_id: String,
    pub role: String,
    pub snippet: String,
    pub created_at: DateTime<Utc>,
}

/// User-registered external Agent Client Protocol (ACP) executable configuration.
///
/// Supplemental to Adeck's built-in native CLI drivers (`claude`, `codex`, `cursor`,
/// `gemini`, `antigravity`, `opencode`, `traecli`) and built-in manifest ACP CLIs
/// (`copilot`, `goose`, `kimi`, `kiro`, `qwen`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AcpAgentConfig {
    pub id: String,
    pub display_name: String,
    pub command: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: std::collections::BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runtime_home_env: Option<String>,
    #[serde(default = "default_true_flag")]
    pub enabled: bool,
    pub created_at: DateTime<Utc>,
    pub updated_at: DateTime<Utc>,
}

/// Combined summary of a built-in or custom ACP agent exposed over the Daemon HTTP API.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AcpAgentSummary {
    pub id: String,
    pub display_name: String,
    /// `"builtin"` (from `agent-manifest.json`) or `"custom"` (SQLite `acp_agents`).
    pub source: String,
    pub command: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: std::collections::BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub runtime_home_env: Option<String>,
    pub enabled: bool,
    pub installed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolved_binary: Option<String>,
}
