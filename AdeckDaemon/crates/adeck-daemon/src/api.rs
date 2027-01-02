use std::convert::Infallible;
use std::time::Duration;

use axum::extract::ws::WebSocketUpgrade;
use axum::extract::{Path, Query, Request, State};
use axum::http::StatusCode;
use axum::middleware::{self, Next};
use axum::response::sse::{Event, KeepAlive, Sse};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use adeck_daemon_core::{
    AttentionState, BotDelegationRule, Channel, ChannelKind, CronJob, CronMode, CronSchedule,
    CronScheduleKind, InjectMode, LogicalAgent, MemoryRecord, SessionKey, Target, TargetKind,
    TargetStatus, TicketSpec, VaultConfigItem, parse_tz_offset_minutes,
};
use adeck_daemon_runtime::{
    CoordinatorTurnRequest, CoordinatorTurnStreamEvent, DirectStreamTurnRequest, DispatchRequest,
    is_coordinator_turn_canceled,
};
use tokio_stream::StreamExt;
use tokio_stream::wrappers::{BroadcastStream, UnboundedReceiverStream};
use uuid::Uuid;

use crate::channels::wechat_claw::{self, WeChatClawConfig};
use crate::state::AppContext;

pub fn build_router(ctx: AppContext) -> Router {
    Router::new()
        // Pure headless backend API (consumed by Adeck Mac client, CLI, and Bot adapters)
        .route("/v1/health", get(health))
        .route("/v1/config", get(get_config).patch(update_config))
        .route("/v1/disk-usage", get(get_disk_usage))
        .route("/v1/disk-usage/cleanup", post(cleanup_disk_usage))
        .route("/v1/events/stream", get(events_stream))
        .route("/v1/coordinator/turns", get(list_coordinator_turns))
        .route(
            "/v1/coordinator/turns/interrupted",
            get(list_interrupted_coordinator_turns),
        )
        .route(
            "/v1/coordinator/turns/{run_id}/dismiss",
            post(dismiss_interrupted_coordinator_turn),
        )
        .route("/v1/debug/snapshot", get(get_debug_snapshot))
        // Portable AI asset snapshot, open-source Hub routes, and optional Cloud extension routes
        .route("/v1/sync/snapshot", get(export_sync_snapshot))
        .route("/v1/sync/import", post(import_sync_snapshot))
        .route("/v1/vault/configs", get(list_vault_configs).post(upsert_vault_config))
        .route("/v1/vault/configs/{id}", delete(delete_vault_config))
        // Logical Agents (multi-role profiles)
        .route("/v1/agents", get(list_agents).post(upsert_agent))
        .route("/v1/agents/default-config", get(get_default_bots_config))
        .route("/v1/agents/recommended-models", get(get_recommended_agent_models))
        .route("/v1/agents/auto-assign-models", post(auto_assign_agent_models))
        .route("/v1/agents/{id}", get(get_agent).delete(delete_agent))
        // Long-Term Memories & Cross-Session FTS5 Search
        .route("/v1/memories", get(list_memories).post(create_memory))
        .route("/v1/memories/search", get(search_memories))
        .route("/v1/memories/{id}", delete(delete_memory))
        .route("/v1/memories/{id}/approve", post(approve_memory))
        .route("/v1/memories/{id}/pin", post(pin_memory))
        // Targets & SSH Inject 2.0
        .route("/v1/targets", get(list_targets).post(create_target))
        .route("/v1/targets/{id}", get(get_target).delete(delete_target))
        .route("/v1/targets/{id}/probe", post(probe_target))
        .route("/v1/targets/{id}/inject", post(inject_target))
        .route("/v1/targets/{id}/uninject", post(uninject_target))
        .route("/v1/targets/{id}/connect", post(connect_target))
        .route("/v1/targets/{id}/disconnect", post(disconnect_target))
        .route("/v1/targets/{id}/test-tunnel", post(test_target_tunnel))
        .route("/v1/passive-sessions", get(list_passive_sessions))
        .route("/v1/hooks/ingest", post(ingest_hook_event))
        // Mounted External Agent & Terminal Providers + Unified Cloud Remote Host
        .route("/v1/providers/attach", get(attach_provider_ws))
        .route("/v1/providers", get(list_mounted_providers))
        .route("/v1/mounted-agents", get(get_mounted_agents_snapshot))
        .route("/v1/mounted-agents/actions", post(perform_mounted_agent_action))
        .route("/v1/mounted-agents/detail", post(get_mounted_agent_detail))
        .route("/v1/mounted-agents/history", post(get_mounted_agent_history))
        .route("/v1/mounted-agents/sessions", post(get_mounted_agent_sessions))
        .route("/v1/mounted-terminals", get(list_mounted_terminals))
        .route("/v1/mounted-terminals/create", post(create_mounted_terminal))
        .route("/v1/mounted-terminals/close", post(close_mounted_terminal))
        .route("/v1/remote-host/status", get(remote_host_status))
        .route("/v1/remote-host/reload", post(reload_remote_host_auth))
        .route("/v1/remote-host/config", post(update_remote_host_config))
        .route(
            "/v1/remote-host/credentials",
            get(get_remote_host_credentials)
                .post(save_remote_host_credentials)
                .delete(delete_remote_host_credentials),
        )
        // Isolated Sessions & Coordinator Turns
        .route("/v1/sessions", get(list_sessions).post(create_session))
        .route("/v1/sessions/search", get(search_sessions))
        .route("/v1/sessions/unified-search", get(unified_search_sessions))
        .route(
            "/v1/sessions/{id}",
            get(get_session_detail)
                .patch(update_session_detail)
                .delete(delete_session_by_id),
        )
        .route("/v1/sessions/{id}/messages", get(list_session_messages))
        .route("/v1/sessions/{id}/turns", post(run_session_turn))
        .route("/v1/sessions/{id}/turns/stream", post(run_session_turn_stream))
        .route("/v1/sessions/{id}/turns/stop", post(stop_session_turn))
        // Direct headless streaming CLI turns (Visual Agent streaming mode)
        .route("/v1/agent-core/stream-turn", post(run_direct_agent_turn_stream))
        .route("/v1/agent-core/stream-turn/stop", post(stop_direct_agent_turn))
        // Dispatches & Execution Control
        .route("/v1/dispatches", get(list_dispatches).post(create_dispatch))
        .route("/v1/dispatches/{id}", get(get_dispatch))
        .route("/v1/dispatches/{id}/steer", post(steer_dispatch))
        .route("/v1/dispatches/{id}/followup", post(followup_dispatch))
        .route("/v1/dispatches/{id}/stop", post(stop_dispatch))
        .route("/v1/dispatches/{id}/attach", get(attach_dispatch))
        // DAG Orchestration Projects
        .route("/v1/projects", post(create_project))
        .route("/v1/projects/{id}", get(get_project))
        // Attention Gate (Blocking Permission / Worker Ask)
        .route("/v1/attentions", get(list_attentions))
        .route("/v1/attentions/{id}/resolve", post(resolve_attention))
        // Channels & Unified Bot Send (WeChat Claw, Feishu CLI, Webhook)
        .route("/v1/channels", get(list_channels).post(create_channel))
        .route("/v1/channels/capabilities", get(list_channel_capabilities))
        .route(
            "/v1/channels/{id}",
            delete(delete_channel).patch(update_channel),
        )
        .route("/v1/channels/wechat/qr", post(wechat_request_qr))
        .route("/v1/channels/{id}/wechat/poll-qr", post(wechat_poll_qr))
        .route("/v1/bot/send", post(send_bot_message))
        // Cron v2 scheduled jobs & run history (Bot-bound)
        .route("/v1/cron", get(list_cron_jobs).post(create_cron_job))
        .route("/v1/cron/runs/{run_id}", get(get_cron_run))
        .route(
            "/v1/cron/{id}",
            get(get_cron_job)
                .put(update_cron_job)
                .patch(update_cron_job)
                .delete(delete_cron_job),
        )
        .route("/v1/cron/{id}/run", post(run_cron_job_now))
        .route("/v1/cron/{id}/stop", post(stop_cron_job))
        .route("/v1/cron/{id}/runs", get(list_cron_runs))
        .route("/v1/cron/{id}/toggle", post(toggle_cron_job))
        // Projected Bridge endpoint for Coordinator CLI Agents
        .route("/v1/bridge/{tool}", post(invoke_bridge_tool))
        .merge(crate::acp_api::router())
        .merge(crate::hub::routes::router())
        .merge(build_cloud_router(&ctx))
        .with_state(ctx.clone())
        .merge(crate::agent_api::router(ctx))
}

fn build_cloud_router(ctx: &AppContext) -> Router<AppContext> {
    if ctx.cloud.is_available() {
        ctx.cloud.mount_routes()
    } else {
        Router::new().route("/v1/cloud/status", get(cloud_status_unavailable))
    }
}

/// Local-only router bound strictly to the private `0600` Unix domain socket.
/// When a Cloud extension is active, mounts `/v1/cloud/session` exclusively on
/// the local `0600` UDS so same-host desktop clients can reuse the daemon's
/// cloud session without exposing credentials over TCP listeners.
pub fn build_uds_router(ctx: AppContext) -> Router {
    let uds_only = if ctx.cloud.is_available() {
        ctx.cloud.mount_uds_routes().with_state(ctx.clone())
    } else {
        Router::new()
            .route("/v1/cloud/session", get(cloud_session_unavailable))
            .with_state(ctx.clone())
    };
    build_router(ctx).merge(uds_only)
}

/// Loopback TCP/IP router protected by a per-instance Bearer token persisted in
/// `<data_dir>/http.endpoint` (`0600` permissions). `/v1/health` remains accessible
/// for lightweight liveness probes without exposing any secrets or transcript data.
pub fn build_authenticated_tcp_router(ctx: AppContext, auth_token: String) -> Router {
    let expected = std::sync::Arc::new(auth_token);
    build_uds_router(ctx).layer(middleware::from_fn(move |req: Request, next: Next| {
        let expected = std::sync::Arc::clone(&expected);
        async move {
            if req.uri().path() == "/v1/health" {
                return next.run(req).await;
            }
            let bearer_ok = req
                .headers()
                .get("authorization")
                .and_then(|v| v.to_str().ok())
                .and_then(|s| s.strip_prefix("Bearer "))
                .is_some_and(|tok| constant_time_eq(tok.as_bytes(), expected.as_bytes()));
            let header_ok = req
                .headers()
                .get("x-adeck-daemon-token")
                .and_then(|v| v.to_str().ok())
                .is_some_and(|tok| constant_time_eq(tok.as_bytes(), expected.as_bytes()));
            if !bearer_ok && !header_ok {
                return (
                    StatusCode::UNAUTHORIZED,
                    Json(serde_json::json!({
                        "ok": false,
                        "error": "missing or invalid AdeckDaemon loopback token"
                    })),
                )
                    .into_response();
            }
            next.run(req).await
        }
    }))
}

fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

#[derive(Debug)]
pub(crate) struct ApiError {
    pub(crate) status: StatusCode,
    pub(crate) message: String,
    pub(crate) code: Option<String>,
}

impl ApiError {
    pub(crate) fn bad_request(msg: impl Into<String>) -> Self {
        Self {
            status: StatusCode::BAD_REQUEST,
            message: msg.into(),
            code: None,
        }
    }
    pub(crate) fn not_found(msg: impl Into<String>) -> Self {
        Self {
            status: StatusCode::NOT_FOUND,
            message: msg.into(),
            code: None,
        }
    }
    pub(crate) fn internal(err: impl std::fmt::Display) -> Self {
        Self {
            status: StatusCode::INTERNAL_SERVER_ERROR,
            message: err.to_string(),
            code: None,
        }
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let body = if let Some(code) = self.code {
            serde_json::json!({ "ok": false, "error": self.message, "code": code })
        } else {
            serde_json::json!({ "ok": false, "error": self.message })
        };
        (self.status, Json(body)).into_response()
    }
}

type ApiResult<T> = std::result::Result<Json<T>, ApiError>;

async fn health(State(ctx): State<AppContext>) -> ApiResult<serde_json::Value> {
    let targets = ctx.store.list_targets().map_err(ApiError::internal)?;
    let channels = ctx.store.list_channels().map_err(ApiError::internal)?;
    let active_dispatches = ctx
        .store
        .list_dispatches(None, true, 100)
        .map_err(ApiError::internal)?
        .len();
    let active_coordinator_turns = ctx.broker.list_coordinator_turns(None, true, 50).len();
    let interrupted_coordinator_turns = ctx.broker.list_interrupted_turns(None).len();
    let open_attentions = ctx
        .store
        .list_attentions(true)
        .map_err(ApiError::internal)?
        .len();

    let runtime_defaults = ctx.store.load_runtime_defaults().unwrap_or_default();
    let effective_cli = runtime_defaults
        .default_coordinator_cli
        .unwrap_or_else(|| ctx.config.default_coordinator_cli.clone());
    let effective_workspace = runtime_defaults
        .default_workspace
        .unwrap_or_else(|| ctx.config.default_workspace_dir().to_string_lossy().to_string());
    let effective_turn_timeout_minutes = runtime_defaults
        .turn_timeout_minutes
        .unwrap_or(adeck_daemon_core::store::DEFAULT_TURN_TIMEOUT_MINUTES);
    let effective_auto_cleanup_enabled = runtime_defaults
        .runtime_home_auto_cleanup_enabled
        .unwrap_or(adeck_daemon_core::store::DEFAULT_RUNTIME_HOME_AUTO_CLEANUP_ENABLED);
    let effective_runtime_home_ttl_days = runtime_defaults
        .runtime_home_ttl_days
        .unwrap_or(ctx.config.runtime_home_ttl_days);

    Ok(Json(serde_json::json!({
        "ok": true,
        "service": "adeck-daemon",
        "version": env!("CARGO_PKG_VERSION"),
        "edition": if ctx.cloud.is_available() { "Official" } else { "Standalone" },
        "binary_sha256": ctx.binary_sha256,
        "pid": std::process::id(),
        "data_dir": ctx.config.data_dir,
        "log_path": ctx.config.log_file_path(),
        "control_socket": ctx.config.control_socket_path,
        "hook_socket": ctx.config.hook_socket_path,
        "http_bind": ctx.effective_http_bind(),
        "default_coordinator_cli": effective_cli,
        "default_model": runtime_defaults.default_model,
        "default_reasoning_effort": runtime_defaults.default_reasoning_effort,
        "default_permission_mode": runtime_defaults.default_permission_mode,
        "default_workspace": effective_workspace,
        "permission_policy": ctx.ingress.permission_policy().as_str(),
        "turn_timeout_minutes": effective_turn_timeout_minutes,
        "runtime_home_auto_cleanup_enabled": effective_auto_cleanup_enabled,
        "runtime_home_ttl_days": effective_runtime_home_ttl_days,
        "target_count": targets.len(),
        "channel_count": channels.len(),
        "active_coordinator_turns": active_coordinator_turns,
        "interrupted_coordinator_turns": interrupted_coordinator_turns,
        "active_dispatches": active_dispatches,
        "open_attentions": open_attentions,
        "local_clis": crate::acp_api::discover_all_local_executors(&ctx),
    })))
}

fn config_payload(ctx: &AppContext) -> serde_json::Value {
    let runtime_defaults = ctx.store.load_runtime_defaults().unwrap_or_default();
    let effective_cli = runtime_defaults
        .default_coordinator_cli
        .unwrap_or_else(|| ctx.config.default_coordinator_cli.clone());
    let effective_workspace = runtime_defaults
        .default_workspace
        .unwrap_or_else(|| ctx.config.default_workspace_dir().to_string_lossy().to_string());
    let effective_turn_timeout_minutes = runtime_defaults
        .turn_timeout_minutes
        .unwrap_or(adeck_daemon_core::store::DEFAULT_TURN_TIMEOUT_MINUTES);
    let effective_auto_cleanup_enabled = runtime_defaults
        .runtime_home_auto_cleanup_enabled
        .unwrap_or(adeck_daemon_core::store::DEFAULT_RUNTIME_HOME_AUTO_CLEANUP_ENABLED);
    let effective_runtime_home_ttl_days = runtime_defaults
        .runtime_home_ttl_days
        .unwrap_or(ctx.config.runtime_home_ttl_days);
    serde_json::json!({
        "version": env!("CARGO_PKG_VERSION"),
        "data_dir": ctx.config.data_dir,
        "db_path": ctx.config.db_path(),
        "log_path": ctx.config.log_file_path(),
        "control_socket": ctx.config.control_socket_path,
        "hook_socket": ctx.config.hook_socket_path,
        "http_bind": ctx.effective_http_bind(),
        "default_coordinator_cli": effective_cli,
        "default_model": runtime_defaults.default_model,
        "default_reasoning_effort": runtime_defaults.default_reasoning_effort,
        "default_permission_mode": runtime_defaults.default_permission_mode,
        "default_workspace": effective_workspace,
        "permission_policy": ctx.ingress.permission_policy().as_str(),
        "turn_timeout_minutes": effective_turn_timeout_minutes,
        "runtime_home_auto_cleanup_enabled": effective_auto_cleanup_enabled,
        "runtime_home_ttl_days": effective_runtime_home_ttl_days,
        "local_clis": crate::acp_api::discover_all_local_executors(ctx),
    })
}

async fn get_config(State(ctx): State<AppContext>) -> ApiResult<serde_json::Value> {
    Ok(Json(serde_json::json!({
        "ok": true,
        "config": config_payload(&ctx),
    })))
}

#[derive(Deserialize)]
struct UpdateConfigBody {
    #[serde(default)]
    default_coordinator_cli: Option<String>,
    /// Present with empty string clears the default model override (falls back to CLI default).
    #[serde(default)]
    default_model: Option<String>,
    /// Present with empty string clears the default reasoning effort override.
    #[serde(default)]
    default_reasoning_effort: Option<String>,
    /// Present with empty string clears the default permission mode override.
    #[serde(default)]
    default_permission_mode: Option<String>,
    /// Present with empty string resets to `<data_dir>/workspace`.
    #[serde(default)]
    default_workspace: Option<String>,
    #[serde(default)]
    permission_policy: Option<String>,
    /// Per-turn coordinator timeout in minutes (`0` disables timeout).
    #[serde(default)]
    turn_timeout_minutes: Option<u64>,
    /// Enable automatic hourly TTL cleanup for stale runtime-home directories (default `false`).
    #[serde(default)]
    runtime_home_auto_cleanup_enabled: Option<bool>,
    /// Retention period in days when automatic runtime-home cleanup is enabled (`0` disables).
    #[serde(default)]
    runtime_home_ttl_days: Option<u64>,
}

async fn update_config(
    State(ctx): State<AppContext>,
    Json(body): Json<UpdateConfigBody>,
) -> ApiResult<serde_json::Value> {
    if let Some(ref cli) = body.default_coordinator_cli {
        ctx.store
            .set_runtime_setting("default_coordinator_cli", Some(cli))
            .map_err(ApiError::internal)?;
    }
    if let Some(ref model) = body.default_model {
        ctx.store
            .set_runtime_setting("default_model", Some(model))
            .map_err(ApiError::internal)?;
    }
    if let Some(ref effort) = body.default_reasoning_effort {
        let normalized = adeck_agent_core::transcript_signals::normalize_effort(Some(effort));
        ctx.store
            .set_runtime_setting("default_reasoning_effort", normalized.as_deref())
            .map_err(ApiError::internal)?;
    }
    let mut permission_settings_changed = false;
    if let Some(ref mode) = body.default_permission_mode {
        let normalized =
            adeck_agent_core::transcript_signals::normalize_permission_mode(Some(mode));
        ctx.store
            .set_runtime_setting("default_permission_mode", normalized.as_deref())
            .map_err(ApiError::internal)?;
        ctx.ingress.set_permission_mode(normalized);
        permission_settings_changed = true;
    }
    if let Some(ref workspace) = body.default_workspace {
        let trimmed = workspace.trim();
        if !trimmed.is_empty() {
            let _ = std::fs::create_dir_all(trimmed);
        }
        ctx.store
            .set_runtime_setting("default_workspace", Some(trimmed))
            .map_err(ApiError::internal)?;
    }
    if let Some(ref policy_raw) = body.permission_policy {
        let parsed = adeck_daemon_core::PermissionPolicy::from_str_lossy(policy_raw);
        ctx.store
            .set_runtime_setting("permission_policy", Some(parsed.as_str()))
            .map_err(ApiError::internal)?;
        ctx.ingress.set_permission_policy(parsed);
        permission_settings_changed = true;
    }
    if permission_settings_changed {
        ctx.ingress.sync_global_permission_settings();
    }
    if let Some(minutes) = body.turn_timeout_minutes {
        let clamped = minutes.min(adeck_daemon_core::store::MAX_TURN_TIMEOUT_MINUTES);
        ctx.store
            .set_runtime_setting("turn_timeout_minutes", Some(&clamped.to_string()))
            .map_err(ApiError::internal)?;
    }
    if let Some(enabled) = body.runtime_home_auto_cleanup_enabled {
        ctx.store
            .set_runtime_setting(
                "runtime_home_auto_cleanup_enabled",
                Some(if enabled { "true" } else { "false" }),
            )
            .map_err(ApiError::internal)?;
    }
    if let Some(days) = body.runtime_home_ttl_days {
        let clamped = days.min(adeck_daemon_core::store::MAX_RUNTIME_HOME_TTL_DAYS);
        ctx.store
            .set_runtime_setting("runtime_home_ttl_days", Some(&clamped.to_string()))
            .map_err(ApiError::internal)?;
    }
    Ok(Json(serde_json::json!({
        "ok": true,
        "config": config_payload(&ctx),
    })))
}

// -----------------------------------------------------------------------------
// Disk Usage Inspection & Safe Manual Cleanup
// -----------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
struct DiskUsageItem {
    id: String,
    name: String,
    subtitle: String,
    path: String,
    size_bytes: u64,
    file_count: u64,
    last_modified_at: Option<String>,
    protected: bool,
    protected_reason: Option<String>,
    can_delete: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct DiskUsageCategory {
    id: String,
    title: String,
    description: String,
    path: String,
    size_bytes: u64,
    item_count: usize,
    reclaimable: bool,
    items: Vec<DiskUsageItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct DiskUsageSnapshot {
    data_dir: String,
    total_bytes: u64,
    reclaimable_bytes: u64,
    runtime_home_auto_cleanup_enabled: bool,
    runtime_home_ttl_days: u64,
    categories: Vec<DiskUsageCategory>,
}

#[derive(Debug, Clone, Deserialize)]
struct DiskCleanupTarget {
    category: String,
    id: String,
}

#[derive(Debug, Clone, Deserialize)]
struct DiskCleanupBody {
    #[serde(default)]
    targets: Vec<DiskCleanupTarget>,
}

fn adeck_parent_dir(data_dir: &std::path::Path) -> Option<std::path::PathBuf> {
    let parent = data_dir.parent()?;
    if parent.file_name().and_then(|n| n.to_str()) == Some(".adeck") {
        Some(parent.to_path_buf())
    } else {
        None
    }
}

fn is_safe_disk_entry_id(id: &str) -> bool {
    !id.is_empty()
        && id != "."
        && id != ".."
        && !id.contains('/')
        && !id.contains('\\')
        && !id.contains('\0')
}

fn format_system_time(ts: Option<std::time::SystemTime>) -> Option<String> {
    ts.map(|t| DateTime::<Utc>::from(t).to_rfc3339())
}

fn collect_active_runtime_digests(ctx: &AppContext) -> std::collections::HashSet<String> {
    let mut active: std::collections::HashSet<String> = ctx
        .store
        .active_runtime_home_digests()
        .unwrap_or_default()
        .into_iter()
        .collect();
    for turn in ctx.broker.list_coordinator_turns(None, true, usize::MAX) {
        active.insert(adeck_daemon_core::session_home_digest(&turn.session_key));
    }
    active
}

fn build_disk_usage_snapshot(ctx: &AppContext) -> DiskUsageSnapshot {
    let runtime_defaults = ctx.store.load_runtime_defaults().unwrap_or_default();
    let auto_cleanup_enabled = runtime_defaults
        .runtime_home_auto_cleanup_enabled
        .unwrap_or(adeck_daemon_core::store::DEFAULT_RUNTIME_HOME_AUTO_CLEANUP_ENABLED);
    let ttl_days = runtime_defaults
        .runtime_home_ttl_days
        .unwrap_or(ctx.config.runtime_home_ttl_days);

    let active_dispatch_digests: std::collections::HashSet<String> = ctx
        .store
        .active_runtime_home_digests()
        .unwrap_or_default()
        .into_iter()
        .collect();
    let running_turn_digests: std::collections::HashSet<String> = ctx
        .broker
        .list_coordinator_turns(None, true, usize::MAX)
        .into_iter()
        .map(|t| adeck_daemon_core::session_home_digest(&t.session_key))
        .collect();

    let sessions = ctx.store.list_sessions(None, 500).unwrap_or_default();
    let mut session_by_digest: std::collections::HashMap<String, adeck_daemon_core::Session> =
        std::collections::HashMap::new();
    for s in sessions {
        session_by_digest
            .entry(s.runtime_home_digest.clone())
            .or_insert(s);
    }

    let mut categories = Vec::new();
    let mut total_bytes = 0u64;
    let mut reclaimable_bytes = 0u64;

    // 1. Runtime Homes
    let rh_root = ctx.broker.runtime_homes().root_dir().to_path_buf();
    let mut rh_items = Vec::new();
    if let Ok(entries) = ctx.broker.runtime_homes().list_entries() {
        for entry in entries {
            let is_dispatch_active = active_dispatch_digests.contains(&entry.digest);
            let is_turn_active = running_turn_digests.contains(&entry.digest);
            let protected = is_dispatch_active || is_turn_active;
            let protected_reason = if is_turn_active {
                Some("Active turn running".to_string())
            } else if is_dispatch_active {
                Some("Active dispatch running".to_string())
            } else {
                None
            };
            let matched_session = session_by_digest.get(&entry.digest);
            let name = matched_session
                .map(|s| s.title.clone())
                .filter(|t| !t.trim().is_empty())
                .or_else(|| entry.session_key.clone())
                .unwrap_or_else(|| entry.digest.clone());
            let mut subtitle_parts = Vec::new();
            if let Some(ref key) = entry.session_key {
                subtitle_parts.push(key.clone());
            } else if let Some(s) = matched_session {
                subtitle_parts.push(s.session_key.clone());
            }
            if !entry.executors.is_empty() {
                subtitle_parts.push(entry.executors.join(", "));
            }
            rh_items.push(DiskUsageItem {
                id: entry.digest,
                name,
                subtitle: subtitle_parts.join(" · "),
                path: entry.path,
                size_bytes: entry.size_bytes,
                file_count: entry.file_count,
                last_modified_at: entry.last_modified_at.map(|d| d.to_rfc3339()),
                protected,
                protected_reason,
                can_delete: !protected,
            });
        }
    }
    let rh_bytes: u64 = rh_items.iter().map(|i| i.size_bytes).sum();
    let rh_reclaimable: u64 = rh_items
        .iter()
        .filter(|i| i.can_delete)
        .map(|i| i.size_bytes)
        .sum();
    total_bytes = total_bytes.saturating_add(rh_bytes);
    reclaimable_bytes = reclaimable_bytes.saturating_add(rh_reclaimable);
    categories.push(DiskUsageCategory {
        id: "runtime_homes".to_string(),
        title: "Runtime Homes".to_string(),
        description: "Per-session isolated CLI transcripts, configs, and local memory".to_string(),
        path: rh_root.to_string_lossy().to_string(),
        size_bytes: rh_bytes,
        item_count: rh_items.len(),
        reclaimable: true,
        items: rh_items,
    });

    // 2. Logs
    let logs_dir = ctx.config.logs_dir();
    let active_log_path = ctx.config.log_file_path();
    let mut log_items = Vec::new();
    if let Ok(read_dir) = std::fs::read_dir(&logs_dir) {
        for entry in read_dir.flatten() {
            let path = entry.path();
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.file_type().is_symlink() || !meta.is_file() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            let is_active_log = path == active_log_path;
            log_items.push(DiskUsageItem {
                id: name.clone(),
                name,
                subtitle: if is_active_log {
                    "Current daemon log (truncated in place)".to_string()
                } else {
                    "Log file".to_string()
                },
                path: path.to_string_lossy().to_string(),
                size_bytes: meta.len(),
                file_count: 1,
                last_modified_at: format_system_time(meta.modified().ok()),
                protected: false,
                protected_reason: None,
                can_delete: meta.len() > 0 || !is_active_log,
            });
        }
    }
    // Also surface the rotating debug event log ring stored in Cache (`events.log`,
    // `events.log.1`, `events.log.2`) so Disk Cleanup can inspect and reclaim them.
    let events_cache_dir = ctx.config.events_cache_dir();
    if let Ok(read_dir) = std::fs::read_dir(&events_cache_dir) {
        for entry in read_dir.flatten() {
            let path = entry.path();
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.file_type().is_symlink() || !meta.is_file() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            if !adeck_daemon_runtime::RotatingEventLog::is_default_ring_filename(&name) {
                continue;
            }
            let is_active_event_log = name == "events.log";
            log_items.push(DiskUsageItem {
                id: name.clone(),
                name,
                subtitle: if is_active_event_log {
                    "Debug event log cache (15 MB × 3 ring, active)".to_string()
                } else {
                    "Debug event log cache (15 MB × 3 ring archive)".to_string()
                },
                path: path.to_string_lossy().to_string(),
                size_bytes: meta.len(),
                file_count: 1,
                last_modified_at: format_system_time(meta.modified().ok()),
                protected: false,
                protected_reason: None,
                can_delete: meta.len() > 0 || !is_active_event_log,
            });
        }
    }
    log_items.sort_by(|a, b| b.size_bytes.cmp(&a.size_bytes));
    let log_bytes: u64 = log_items.iter().map(|i| i.size_bytes).sum();
    total_bytes = total_bytes.saturating_add(log_bytes);
    reclaimable_bytes = reclaimable_bytes.saturating_add(log_bytes);
    categories.push(DiskUsageCategory {
        id: "logs".to_string(),
        title: "Logs".to_string(),
        description: "Daemon runtime and diagnostic log files".to_string(),
        path: logs_dir.to_string_lossy().to_string(),
        size_bytes: log_bytes,
        item_count: log_items.len(),
        reclaimable: true,
        items: log_items,
    });

    // 3. Worktrees
    let worktrees_dir = ctx.config.data_dir.join("worktrees");
    let mut wt_items = Vec::new();
    if let Ok(read_dir) = std::fs::read_dir(&worktrees_dir) {
        for entry in read_dir.flatten() {
            let path = entry.path();
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.file_type().is_symlink() || !meta.is_dir() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            let (size_bytes, file_count, latest) =
                adeck_daemon_core::dir_size_and_latest_mtime(&path);
            wt_items.push(DiskUsageItem {
                id: name.clone(),
                name,
                subtitle: "Task worktree".to_string(),
                path: path.to_string_lossy().to_string(),
                size_bytes,
                file_count,
                last_modified_at: format_system_time(latest),
                protected: false,
                protected_reason: None,
                can_delete: true,
            });
        }
    }
    wt_items.sort_by(|a, b| b.size_bytes.cmp(&a.size_bytes));
    let wt_bytes: u64 = wt_items.iter().map(|i| i.size_bytes).sum();
    total_bytes = total_bytes.saturating_add(wt_bytes);
    reclaimable_bytes = reclaimable_bytes.saturating_add(wt_bytes);
    categories.push(DiskUsageCategory {
        id: "worktrees".to_string(),
        title: "Worktrees".to_string(),
        description: "Isolated git worktrees created for dispatched tasks".to_string(),
        path: worktrees_dir.to_string_lossy().to_string(),
        size_bytes: wt_bytes,
        item_count: wt_items.len(),
        reclaimable: true,
        items: wt_items,
    });

    // 4. Attachments (sibling ~/.adeck/attachments when running under ~/.adeck/*)
    if let Some(adeck_root) = adeck_parent_dir(&ctx.config.data_dir) {
        let attachments_dir = adeck_root.join("attachments");
        if attachments_dir.exists() {
            let mut att_items = Vec::new();
            if let Ok(read_dir) = std::fs::read_dir(&attachments_dir) {
                for entry in read_dir.flatten() {
                    let path = entry.path();
                    let Ok(meta) = std::fs::symlink_metadata(&path) else {
                        continue;
                    };
                    if meta.file_type().is_symlink() {
                        continue;
                    }
                    let name = entry.file_name().to_string_lossy().to_string();
                    let (size_bytes, file_count, latest) =
                        adeck_daemon_core::dir_size_and_latest_mtime(&path);
                    att_items.push(DiskUsageItem {
                        id: name.clone(),
                        name,
                        subtitle: if meta.is_dir() {
                            "Attachment directory".to_string()
                        } else {
                            "Attachment file".to_string()
                        },
                        path: path.to_string_lossy().to_string(),
                        size_bytes,
                        file_count,
                        last_modified_at: format_system_time(latest),
                        protected: false,
                        protected_reason: None,
                        can_delete: true,
                    });
                }
            }
            att_items.sort_by(|a, b| b.size_bytes.cmp(&a.size_bytes));
            let att_bytes: u64 = att_items.iter().map(|i| i.size_bytes).sum();
            total_bytes = total_bytes.saturating_add(att_bytes);
            reclaimable_bytes = reclaimable_bytes.saturating_add(att_bytes);
            categories.push(DiskUsageCategory {
                id: "attachments".to_string(),
                title: "Attachments".to_string(),
                description: "Cached remote and uploaded attachment files".to_string(),
                path: attachments_dir.to_string_lossy().to_string(),
                size_bytes: att_bytes,
                item_count: att_items.len(),
                reclaimable: true,
                items: att_items,
            });
        }
    }

    // 5. Database (read-only visibility)
    let mut db_items = Vec::new();
    for filename in ["state.db", "state.db-wal", "state.db-shm"] {
        let path = ctx.config.data_dir.join(filename);
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if !meta.is_file() {
            continue;
        }
        db_items.push(DiskUsageItem {
            id: filename.to_string(),
            name: filename.to_string(),
            subtitle: "Core SQLite database (protected)".to_string(),
            path: path.to_string_lossy().to_string(),
            size_bytes: meta.len(),
            file_count: 1,
            last_modified_at: format_system_time(meta.modified().ok()),
            protected: true,
            protected_reason: Some("Core session and message database".to_string()),
            can_delete: false,
        });
    }
    let db_bytes: u64 = db_items.iter().map(|i| i.size_bytes).sum();
    total_bytes = total_bytes.saturating_add(db_bytes);
    categories.push(DiskUsageCategory {
        id: "database".to_string(),
        title: "Database".to_string(),
        description: "Sessions, messages, memories, and routing state".to_string(),
        path: ctx.config.db_path().to_string_lossy().to_string(),
        size_bytes: db_bytes,
        item_count: db_items.len(),
        reclaimable: false,
        items: db_items,
    });

    // 6. Bot Workspaces (read-only visibility)
    let bot_dir = ctx.config.data_dir.join("bot");
    let mut bot_items = Vec::new();
    if let Ok(read_dir) = std::fs::read_dir(&bot_dir) {
        for entry in read_dir.flatten() {
            let path = entry.path();
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.file_type().is_symlink() || !meta.is_dir() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().to_string();
            let (size_bytes, file_count, latest) =
                adeck_daemon_core::dir_size_and_latest_mtime(&path);
            bot_items.push(DiskUsageItem {
                id: name.clone(),
                name,
                subtitle: "Bot workspace files (protected)".to_string(),
                path: path.to_string_lossy().to_string(),
                size_bytes,
                file_count,
                last_modified_at: format_system_time(latest),
                protected: true,
                protected_reason: Some("User workspace files".to_string()),
                can_delete: false,
            });
        }
    }
    bot_items.sort_by(|a, b| b.size_bytes.cmp(&a.size_bytes));
    let bot_bytes: u64 = bot_items.iter().map(|i| i.size_bytes).sum();
    total_bytes = total_bytes.saturating_add(bot_bytes);
    categories.push(DiskUsageCategory {
        id: "bot_workspaces".to_string(),
        title: "Bot Workspaces".to_string(),
        description: "Persistent workspace directories used by Bots".to_string(),
        path: bot_dir.to_string_lossy().to_string(),
        size_bytes: bot_bytes,
        item_count: bot_items.len(),
        reclaimable: false,
        items: bot_items,
    });

    // 7. Other & Debug Data (cache + sibling ~/.adeck items)
    let mut other_items = Vec::new();
    let cache_path = ctx.config.data_dir.join("manifest-cache.json");
    if let Ok(meta) = std::fs::symlink_metadata(&cache_path)
        && meta.is_file()
    {
        other_items.push(DiskUsageItem {
            id: "manifest-cache.json".to_string(),
            name: "manifest-cache.json".to_string(),
            subtitle: "CLI manifest cache".to_string(),
            path: cache_path.to_string_lossy().to_string(),
            size_bytes: meta.len(),
            file_count: 1,
            last_modified_at: format_system_time(meta.modified().ok()),
            protected: false,
            protected_reason: None,
            can_delete: true,
        });
    }
    let engine_dir = ctx.config.data_dir.join("engine");
    if engine_dir.exists() {
        let (size_bytes, file_count, latest) =
            adeck_daemon_core::dir_size_and_latest_mtime(&engine_dir);
        other_items.push(DiskUsageItem {
            id: "engine".to_string(),
            name: "engine".to_string(),
            subtitle: "Daemon engine metadata (protected)".to_string(),
            path: engine_dir.to_string_lossy().to_string(),
            size_bytes,
            file_count,
            last_modified_at: format_system_time(latest),
            protected: true,
            protected_reason: Some("Daemon internal metadata".to_string()),
            can_delete: false,
        });
    }
    if let Some(adeck_root) = adeck_parent_dir(&ctx.config.data_dir) {
        for (name, subtitle, can_delete) in [
            ("daemon-debug", "Debug daemon data directory", true),
            ("superagent-debug", "Legacy debug SuperAgent directory", true),
            ("adeck-bridge-debug", "Debug bridge binary", true),
            ("superagent", "Legacy SuperAgent data (protected)", false),
            ("adeck-bridge", "Bridge binary (protected)", false),
            ("skills", "Installed skills (protected)", false),
        ] {
            let path = adeck_root.join(name);
            if path == ctx.config.data_dir || !path.exists() {
                continue;
            }
            let (size_bytes, file_count, latest) =
                adeck_daemon_core::dir_size_and_latest_mtime(&path);
            other_items.push(DiskUsageItem {
                id: name.to_string(),
                name: name.to_string(),
                subtitle: subtitle.to_string(),
                path: path.to_string_lossy().to_string(),
                size_bytes,
                file_count,
                last_modified_at: format_system_time(latest),
                protected: !can_delete,
                protected_reason: if can_delete {
                    None
                } else {
                    Some("Shared or legacy data directory".to_string())
                },
                can_delete,
            });
        }
    }
    other_items.sort_by(|a, b| b.size_bytes.cmp(&a.size_bytes));
    let other_bytes: u64 = other_items.iter().map(|i| i.size_bytes).sum();
    let other_reclaimable: u64 = other_items
        .iter()
        .filter(|i| i.can_delete)
        .map(|i| i.size_bytes)
        .sum();
    total_bytes = total_bytes.saturating_add(other_bytes);
    reclaimable_bytes = reclaimable_bytes.saturating_add(other_reclaimable);
    if !other_items.is_empty() {
        categories.push(DiskUsageCategory {
            id: "other_data".to_string(),
            title: "Other & Debug Data".to_string(),
            description: "Caches, debug builds, binaries, and shared ~/.adeck data".to_string(),
            path: adeck_parent_dir(&ctx.config.data_dir)
                .unwrap_or_else(|| ctx.config.data_dir.clone())
                .to_string_lossy()
                .to_string(),
            size_bytes: other_bytes,
            item_count: other_items.len(),
            reclaimable: other_reclaimable > 0,
            items: other_items,
        });
    }

    DiskUsageSnapshot {
        data_dir: ctx.config.data_dir.to_string_lossy().to_string(),
        total_bytes,
        reclaimable_bytes,
        runtime_home_auto_cleanup_enabled: auto_cleanup_enabled,
        runtime_home_ttl_days: ttl_days,
        categories,
    }
}

async fn get_disk_usage(State(ctx): State<AppContext>) -> ApiResult<serde_json::Value> {
    let usage = tokio::task::spawn_blocking(move || build_disk_usage_snapshot(&ctx))
        .await
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({
        "ok": true,
        "usage": usage,
    })))
}

async fn cleanup_disk_usage(
    State(ctx): State<AppContext>,
    Json(body): Json<DiskCleanupBody>,
) -> ApiResult<serde_json::Value> {
    let active_digests: Vec<String> = collect_active_runtime_digests(&ctx).into_iter().collect();
    let result = tokio::task::spawn_blocking(move || {
        let mut removed_count = 0usize;
        let mut freed_bytes = 0u64;
        let mut skipped: Vec<serde_json::Value> = Vec::new();
        let active_log_path = ctx.config.log_file_path();

        for target in body.targets {
            if !is_safe_disk_entry_id(&target.id) {
                skipped.push(serde_json::json!({
                    "category": target.category,
                    "id": target.id,
                    "reason": "invalid target id",
                }));
                continue;
            }
            match target.category.as_str() {
                "runtime_homes" => {
                    match ctx.broker.runtime_homes().remove_digest(&target.id, &active_digests) {
                        Ok(bytes) => {
                            removed_count += 1;
                            freed_bytes = freed_bytes.saturating_add(bytes);
                        }
                        Err(err) => skipped.push(serde_json::json!({
                            "category": target.category,
                            "id": target.id,
                            "reason": err.to_string(),
                        })),
                    }
                }
                "logs" => {
                    if adeck_daemon_runtime::RotatingEventLog::is_default_ring_filename(&target.id) {
                        match ctx.events.remove_cache_log_file(&target.id) {
                            Ok(bytes) => {
                                removed_count += 1;
                                freed_bytes = freed_bytes.saturating_add(bytes);
                            }
                            Err(err) => skipped.push(serde_json::json!({
                                "category": target.category,
                                "id": target.id,
                                "reason": err.to_string(),
                            })),
                        }
                        continue;
                    }
                    let path = ctx.config.logs_dir().join(&target.id);
                    match std::fs::symlink_metadata(&path) {
                        Ok(meta) if !meta.file_type().is_symlink() && meta.is_file() => {
                            let bytes = meta.len();
                            let op = if path == active_log_path {
                                std::fs::OpenOptions::new()
                                    .write(true)
                                    .truncate(true)
                                    .open(&path)
                                    .map(|_| ())
                            } else {
                                std::fs::remove_file(&path)
                            };
                            match op {
                                Ok(()) => {
                                    removed_count += 1;
                                    freed_bytes = freed_bytes.saturating_add(bytes);
                                }
                                Err(err) => skipped.push(serde_json::json!({
                                    "category": target.category,
                                    "id": target.id,
                                    "reason": err.to_string(),
                                })),
                            }
                        }
                        _ => skipped.push(serde_json::json!({
                            "category": target.category,
                            "id": target.id,
                            "reason": "log file not found",
                        })),
                    }
                }
                "worktrees" => {
                    let path = ctx.config.data_dir.join("worktrees").join(&target.id);
                    match std::fs::symlink_metadata(&path) {
                        Ok(meta) if !meta.file_type().is_symlink() && meta.is_dir() => {
                            let (bytes, _, _) = adeck_daemon_core::dir_size_and_latest_mtime(&path);
                            match std::fs::remove_dir_all(&path) {
                                Ok(()) => {
                                    removed_count += 1;
                                    freed_bytes = freed_bytes.saturating_add(bytes);
                                }
                                Err(err) => skipped.push(serde_json::json!({
                                    "category": target.category,
                                    "id": target.id,
                                    "reason": err.to_string(),
                                })),
                            }
                        }
                        _ => skipped.push(serde_json::json!({
                            "category": target.category,
                            "id": target.id,
                            "reason": "worktree directory not found",
                        })),
                    }
                }
                "attachments" => {
                    let Some(adeck_root) = adeck_parent_dir(&ctx.config.data_dir) else {
                        skipped.push(serde_json::json!({
                            "category": target.category,
                            "id": target.id,
                            "reason": "attachments directory unavailable",
                        }));
                        continue;
                    };
                    let path = adeck_root.join("attachments").join(&target.id);
                    match std::fs::symlink_metadata(&path) {
                        Ok(meta) if !meta.file_type().is_symlink() => {
                            let (bytes, _, _) = adeck_daemon_core::dir_size_and_latest_mtime(&path);
                            let op = if meta.is_dir() {
                                std::fs::remove_dir_all(&path)
                            } else {
                                std::fs::remove_file(&path)
                            };
                            match op {
                                Ok(()) => {
                                    removed_count += 1;
                                    freed_bytes = freed_bytes.saturating_add(bytes);
                                }
                                Err(err) => skipped.push(serde_json::json!({
                                    "category": target.category,
                                    "id": target.id,
                                    "reason": err.to_string(),
                                })),
                            }
                        }
                        _ => skipped.push(serde_json::json!({
                            "category": target.category,
                            "id": target.id,
                            "reason": "attachment entry not found",
                        })),
                    }
                }
                "other_data" => {
                    let target_path = if target.id == "manifest-cache.json" {
                        Some(ctx.config.data_dir.join("manifest-cache.json"))
                    } else if matches!(
                        target.id.as_str(),
                        "daemon-debug" | "superagent-debug" | "adeck-bridge-debug"
                    ) {
                        adeck_parent_dir(&ctx.config.data_dir)
                            .map(|root| root.join(&target.id))
                            .filter(|p| p != &ctx.config.data_dir)
                    } else {
                        None
                    };
                    let Some(path) = target_path else {
                        skipped.push(serde_json::json!({
                            "category": target.category,
                            "id": target.id,
                            "reason": "protected item",
                        }));
                        continue;
                    };
                    match std::fs::symlink_metadata(&path) {
                        Ok(meta) if !meta.file_type().is_symlink() => {
                            let (bytes, _, _) = adeck_daemon_core::dir_size_and_latest_mtime(&path);
                            let op = if meta.is_dir() {
                                std::fs::remove_dir_all(&path)
                            } else {
                                std::fs::remove_file(&path)
                            };
                            match op {
                                Ok(()) => {
                                    removed_count += 1;
                                    freed_bytes = freed_bytes.saturating_add(bytes);
                                }
                                Err(err) => skipped.push(serde_json::json!({
                                    "category": target.category,
                                    "id": target.id,
                                    "reason": err.to_string(),
                                })),
                            }
                        }
                        _ => skipped.push(serde_json::json!({
                            "category": target.category,
                            "id": target.id,
                            "reason": "entry not found",
                        })),
                    }
                }
                _ => {
                    skipped.push(serde_json::json!({
                        "category": target.category,
                        "id": target.id,
                        "reason": "category is protected or unknown",
                    }));
                }
            }
        }

        let usage = build_disk_usage_snapshot(&ctx);
        (removed_count, freed_bytes, skipped, usage)
    })
    .await
    .map_err(ApiError::internal)?;

    Ok(Json(serde_json::json!({
        "ok": true,
        "removed_count": result.0,
        "freed_bytes": result.1,
        "skipped": result.2,
        "usage": result.3,
    })))
}

// -----------------------------------------------------------------------------
// Portable AI Asset Snapshot & Import (Cross-Platform / Cloud Sync Foundation)
// -----------------------------------------------------------------------------

#[derive(Debug, Clone, Serialize, Deserialize)]
struct SyncSnapshot {
    schema_version: u32,
    exported_at: DateTime<Utc>,
    #[serde(default)]
    agents: Vec<LogicalAgent>,
    #[serde(default)]
    memories: Vec<MemoryRecord>,
    #[serde(default)]
    targets: Vec<Target>,
    #[serde(default)]
    channels: Vec<Channel>,
    #[serde(default)]
    cron_jobs: Vec<CronJob>,
}

#[derive(Deserialize)]
struct SnapshotQuery {
    #[serde(default)]
    include_secrets: bool,
}

fn redact_channel_secrets(mut ch: Channel) -> Channel {
    if let Some(obj) = ch.config.as_object_mut() {
        for secret_key in ["bot_token", "token", "secret", "api_key", "app_secret"] {
            if obj.contains_key(secret_key) {
                obj.insert(
                    secret_key.to_string(),
                    serde_json::Value::String("<redacted>".to_string()),
                );
            }
        }
    }
    ch
}

async fn export_sync_snapshot(
    State(ctx): State<AppContext>,
    Query(q): Query<SnapshotQuery>,
) -> ApiResult<serde_json::Value> {
    let agents = ctx.store.list_agents().map_err(ApiError::internal)?;
    let memories = ctx.store.list_memories(None, 200).map_err(ApiError::internal)?;
    let targets: Vec<Target> = ctx
        .store
        .list_targets()
        .map_err(ApiError::internal)?
        .into_iter()
        .filter(|t| t.kind != TargetKind::Local)
        .collect();
    let channels: Vec<Channel> = ctx
        .store
        .list_channels()
        .map_err(ApiError::internal)?
        .into_iter()
        .map(|c| {
            if q.include_secrets {
                c
            } else {
                redact_channel_secrets(c)
            }
        })
        .collect();
    let cron_jobs = ctx.store.list_cron_jobs().map_err(ApiError::internal)?;

    let snapshot = SyncSnapshot {
        schema_version: 1,
        exported_at: Utc::now(),
        agents,
        memories,
        targets,
        channels,
        cron_jobs,
    };
    Ok(Json(serde_json::json!({ "ok": true, "snapshot": snapshot })))
}

async fn import_sync_snapshot(
    State(ctx): State<AppContext>,
    Json(snapshot): Json<SyncSnapshot>,
) -> ApiResult<serde_json::Value> {
    if snapshot.schema_version != 1 {
        return Err(ApiError::bad_request(format!(
            "unsupported snapshot schema_version: {}",
            snapshot.schema_version
        )));
    }

    let mut imported_agents = 0usize;
    for agent in &snapshot.agents {
        ctx.store.upsert_agent(agent).map_err(ApiError::internal)?;
        imported_agents += 1;
    }

    let existing_memories: std::collections::HashSet<String> = ctx
        .store
        .list_memories(None, 200)
        .map_err(ApiError::internal)?
        .into_iter()
        .map(|m| format!("{}:{}:{}", m.scope, m.layer, m.summary))
        .collect();
    let mut imported_memories = 0usize;
    for mem in &snapshot.memories {
        let dedup_key = format!("{}:{}:{}", mem.scope, mem.layer, mem.summary);
        if !existing_memories.contains(&dedup_key) {
            ctx.store
                .add_memory(
                    &mem.scope,
                    mem.agent_id.as_deref(),
                    &mem.layer,
                    &mem.summary,
                    &mem.content,
                )
                .map_err(ApiError::internal)?;
            imported_memories += 1;
        }
    }

    let mut imported_targets = 0usize;
    for target in &snapshot.targets {
        if target.kind == TargetKind::Local {
            continue;
        }
        ctx.store.upsert_target(target).map_err(ApiError::internal)?;
        imported_targets += 1;
    }

    let mut imported_channels = 0usize;
    for ch in &snapshot.channels {
        ctx.store.upsert_channel(ch).map_err(ApiError::internal)?;
        imported_channels += 1;
    }

    let mut imported_cron = 0usize;
    for job in &snapshot.cron_jobs {
        ctx.store.upsert_cron_job(job).map_err(ApiError::internal)?;
        imported_cron += 1;
    }

    Ok(Json(serde_json::json!({
        "ok": true,
        "imported": {
            "agents": imported_agents,
            "memories": imported_memories,
            "targets": imported_targets,
            "channels": imported_channels,
            "cron_jobs": imported_cron,
        }
    })))
}

#[derive(Deserialize)]
struct StreamQuery {
    #[serde(default)]
    since_seq: i64,
    #[serde(default)]
    skip_backlog: bool,
}

#[derive(Deserialize)]
struct CoordinatorTurnsQuery {
    session_id: Option<String>,
    #[serde(default)]
    active_only: bool,
    #[serde(default = "default_turn_limit")]
    limit: usize,
}

fn default_turn_limit() -> usize {
    30
}

async fn list_coordinator_turns(
    State(ctx): State<AppContext>,
    Query(q): Query<CoordinatorTurnsQuery>,
) -> ApiResult<serde_json::Value> {
    let turns = ctx
        .broker
        .list_coordinator_turns(q.session_id.as_deref(), q.active_only, q.limit);
    Ok(Json(serde_json::json!({
        "ok": true,
        "coordinator_turns": turns,
    })))
}

#[derive(Deserialize)]
struct InterruptedTurnsQuery {
    session_id: Option<String>,
}

async fn list_interrupted_coordinator_turns(
    State(ctx): State<AppContext>,
    Query(q): Query<InterruptedTurnsQuery>,
) -> ApiResult<serde_json::Value> {
    let turns = ctx.broker.list_interrupted_turns(q.session_id.as_deref());
    Ok(Json(serde_json::json!({
        "ok": true,
        "interrupted_turns": turns,
    })))
}

async fn dismiss_interrupted_coordinator_turn(
    State(ctx): State<AppContext>,
    Path(run_id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let dismissed = ctx.broker.dismiss_interrupted_turn(&run_id);
    Ok(Json(serde_json::json!({
        "ok": true,
        "dismissed": dismissed,
    })))
}

async fn stop_session_turn(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let report = ctx.stop_session_execution(&id).await;
    Ok(Json(serde_json::json!({
        "ok": true,
        "stopped": report.any_stopped(),
        "report": report,
    })))
}

#[derive(Deserialize)]
struct DebugSnapshotQuery {
    session_id: Option<String>,
    #[serde(default = "default_debug_event_limit")]
    event_limit: usize,
}

fn default_debug_event_limit() -> usize {
    80
}

/// Single canonical runtime observability snapshot owned by the Rust daemon engine.
/// Aggregates active & recent coordinator turns (across Mac UI, Feishu, WeChat, Cron, CLI),
/// sub-agent dispatches, and recent AdeckDaemon lifecycle events in one atomic response.
async fn get_debug_snapshot(
    State(ctx): State<AppContext>,
    Query(q): Query<DebugSnapshotQuery>,
) -> ApiResult<serde_json::Value> {
    let coordinator_turns = ctx
        .broker
        .list_coordinator_turns(q.session_id.as_deref(), false, 30);
    let session_id = q.session_id.clone();
    let event_limit = q.event_limit;
    let dispatches = ctx
        .with_store_blocking(move |store| store.list_dispatches(session_id.as_deref(), false, 100))
        .await
        .map_err(ApiError::internal)?;
    let recent_events = ctx.events.list_recent_debug_events(event_limit);
    Ok(Json(serde_json::json!({
        "ok": true,
        "pid": std::process::id(),
        "coordinator_turns": coordinator_turns,
        "dispatches": dispatches,
        "recent_events": recent_events,
    })))
}

async fn events_stream(
    State(ctx): State<AppContext>,
    Query(q): Query<StreamQuery>,
) -> Sse<impl tokio_stream::Stream<Item = std::result::Result<Event, Infallible>>> {
    let since_seq = q.since_seq;
    let skip_backlog = q.skip_backlog;
    let backlog = if since_seq <= 0 && skip_backlog {
        Vec::new()
    } else if since_seq <= 0 {
        ctx.events.list_latest_events(50)
    } else {
        ctx.events.list_events_since(since_seq, 200)
    };
    let rx = ctx.events.subscribe();

    let backlog_stream = tokio_stream::iter(backlog.into_iter().map(|ev| {
        let data = serde_json::to_string(&ev).unwrap_or_default();
        Ok::<Event, Infallible>(
            Event::default()
                .id(ev.seq.to_string())
                .event(ev.event_type)
                .data(data),
        )
    }));

    let live_stream = BroadcastStream::new(rx).filter_map(|item| match item {
        Ok(ev) => {
            let data = serde_json::to_string(&ev).unwrap_or_default();
            let mut sse_event = Event::default().event(ev.event_type).data(data);
            if ev.seq > 0 {
                sse_event = sse_event.id(ev.seq.to_string());
            }
            Some(Ok::<Event, Infallible>(sse_event))
        }
        Err(_) => None,
    });

    Sse::new(backlog_stream.chain(live_stream)).keep_alive(
        KeepAlive::new()
            .interval(Duration::from_secs(15))
            .text("ping"),
    )
}

// -----------------------------------------------------------------------------
// Targets & SSH Inject 2.0
// -----------------------------------------------------------------------------

async fn list_targets(State(ctx): State<AppContext>) -> ApiResult<serde_json::Value> {
    let targets = ctx.store.list_targets().map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "targets": targets })))
}

async fn get_target(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let target = ctx
        .store
        .get_target(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("target '{id}' not found")))?;
    Ok(Json(serde_json::json!({ "ok": true, "target": target })))
}

#[derive(Deserialize)]
struct CreateTargetBody {
    /// Optional caller-supplied stable ID (for example `RemoteHost.id` from Adeck
    /// Remote SSH settings) so target sync is idempotent and 1:1.
    #[serde(default)]
    id: Option<String>,
    name: String,
    host: String,
    #[serde(default)]
    user: Option<String>,
    #[serde(default)]
    port: Option<u16>,
    #[serde(default)]
    identity_file: Option<String>,
    #[serde(default)]
    auth_socket: Option<String>,
    #[serde(default = "default_inject_mode")]
    inject_mode: InjectMode,
    #[serde(default)]
    auto_connect: bool,
}

fn default_inject_mode() -> InjectMode {
    InjectMode::Both
}

async fn create_target(
    State(ctx): State<AppContext>,
    Json(body): Json<CreateTargetBody>,
) -> ApiResult<serde_json::Value> {
    if body.name.trim().is_empty() || body.host.trim().is_empty() {
        return Err(ApiError::bad_request("name and host are required"));
    }
    let now = Utc::now();
    let target_id = body
        .id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .unwrap_or_else(|| Uuid::new_v4().to_string());
    let existing = ctx.store.get_target(&target_id).map_err(ApiError::internal)?;
    let target = Target {
        id: target_id,
        name: body.name.trim().to_string(),
        kind: TargetKind::Ssh,
        host: body.host.trim().to_string(),
        user: body.user,
        port: body.port,
        identity_file: body.identity_file,
        auth_socket: body.auth_socket,
        inject_mode: body.inject_mode,
        auto_connect: body.auto_connect,
        remote_socket_path: existing.as_ref().and_then(|t| t.remote_socket_path.clone()),
        status: existing
            .as_ref()
            .map(|t| t.status)
            .unwrap_or(TargetStatus::Disconnected),
        last_error: existing.as_ref().and_then(|t| t.last_error.clone()),
        capabilities: existing
            .as_ref()
            .map(|t| t.capabilities.clone())
            .unwrap_or_default(),
        created_at: existing.as_ref().map(|t| t.created_at).unwrap_or(now),
        updated_at: now,
    };
    ctx.store.upsert_target(&target).map_err(ApiError::internal)?;
    if target.auto_connect && target.status != TargetStatus::Connected {
        let _ = ctx.ssh.connect_tunnel(&target).await;
    }
    Ok(Json(serde_json::json!({ "ok": true, "target": target })))
}

async fn delete_target(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    if let Ok(Some(t)) = ctx.store.get_target(&id) {
        ctx.ssh.disconnect_tunnel(&t.id);
    }
    let deleted = ctx.store.delete_target(&id).map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "deleted": deleted })))
}

async fn probe_target(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let target = ctx
        .store
        .get_target(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("target '{id}' not found")))?;
    let caps = ctx.injector.probe(&target).await.map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "capabilities": caps })))
}

#[derive(Deserialize, Default)]
struct InjectBody {
    #[serde(default)]
    global: bool,
}

async fn inject_target(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    body: Option<Json<InjectBody>>,
) -> ApiResult<serde_json::Value> {
    let target = ctx
        .store
        .get_target(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("target '{id}' not found")))?;

    let remote_sock = if target.kind == TargetKind::Ssh {
        ctx.ssh
            .connect_tunnel(&target)
            .await
            .map_err(ApiError::internal)?
    } else {
        ctx.config.hook_socket_path.to_string_lossy().to_string()
    };

    let global = body.map(|b| b.global).unwrap_or(false)
        || matches!(target.inject_mode, InjectMode::HostWide | InjectMode::Both);

    let result = if global {
        ctx.injector
            .install_global_hooks(&target, &remote_sock)
            .await
            .map_err(ApiError::internal)?
    } else {
        ctx.injector
            .upload_remote_kit(&target)
            .await
            .map_err(ApiError::internal)?;
        serde_json::json!({"ok": true, "mode": "scoped_kit_uploaded"})
    };

    Ok(Json(serde_json::json!({
        "ok": true,
        "remote_socket": remote_sock,
        "global_hooks": global,
        "result": result,
    })))
}

async fn uninject_target(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let target = ctx
        .store
        .get_target(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("target '{id}' not found")))?;
    let res = ctx
        .injector
        .uninstall_global_hooks(&target)
        .await
        .map_err(ApiError::internal)?;
    ctx.ssh.disconnect_tunnel(&target.id);
    Ok(Json(serde_json::json!({ "ok": true, "result": res })))
}

async fn connect_target(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let target = ctx
        .store
        .get_target(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("target '{id}' not found")))?;
    let remote_sock = ctx
        .ssh
        .connect_tunnel(&target)
        .await
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "remote_socket": remote_sock })))
}

async fn disconnect_target(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    if let Ok(Some(t)) = ctx.store.get_target(&id) {
        ctx.ssh.disconnect_tunnel(&t.id);
    }
    Ok(Json(serde_json::json!({ "ok": true })))
}

async fn test_target_tunnel(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let target = ctx
        .store
        .get_target(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("target '{id}' not found")))?;
    let socket_path = if target.kind == TargetKind::Ssh {
        match ctx.ssh.active_remote_socket(&target.id) {
            Some(s) => s,
            None => {
                let s = ctx
                    .ssh
                    .connect_tunnel(&target)
                    .await
                    .map_err(ApiError::internal)?;
                // Give the fresh ssh -N -R process a brief moment to bind the remote UDS.
                tokio::time::sleep(Duration::from_millis(800)).await;
                s
            }
        }
    } else {
        ctx.config.hook_socket_path.to_string_lossy().to_string()
    };
    let ping = ctx
        .injector
        .test_tunnel(&target, &socket_path)
        .await
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "ping": ping })))
}

#[derive(Deserialize)]
struct PassiveQuery {
    target_id: Option<String>,
}

async fn list_passive_sessions(
    State(ctx): State<AppContext>,
    Query(q): Query<PassiveQuery>,
) -> ApiResult<serde_json::Value> {
    let items = ctx
        .store
        .list_passive_host_sessions(q.target_id.as_deref())
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "sessions": items })))
}

#[derive(Deserialize)]
struct IngestHookBody {
    event: String,
    #[serde(default = "default_hook_source")]
    source: String,
    cli_session_id: String,
    #[serde(default)]
    cwd: String,
    #[serde(default = "default_target_local")]
    target_id: String,
    #[serde(default)]
    target_name: Option<String>,
    #[serde(default)]
    tool_name: Option<String>,
    #[serde(default)]
    tty: Option<String>,
}

fn default_hook_source() -> String {
    "unknown".to_string()
}

fn default_target_local() -> String {
    "local".to_string()
}

/// Unified status ingestion endpoint bridged from Adeck's `HookServer` so the
/// always-on `adeck-daemon` engine tracks every local and remote SSH CLI session
/// without installing duplicate remote hooks or duplicate SSH tunnels.
async fn ingest_hook_event(
    State(ctx): State<AppContext>,
    Json(body): Json<IngestHookBody>,
) -> ApiResult<serde_json::Value> {
    let session_id = body.cli_session_id.trim();
    if session_id.is_empty() {
        return Err(ApiError::bad_request("cli_session_id is required"));
    }
    let event = body.event.trim();
    let status = match event {
        "PermissionRequest" => "waiting_permission",
        "Stop" | "StopFailure" | "stop_failure" | "TaskCancel" | "Interrupted" => "idle",
        "SessionEnd" => "ended",
        _ => "running",
    };
    let target_id = if body.target_id.trim().is_empty() {
        "local".to_string()
    } else {
        body.target_id.trim().to_string()
    };
    let target_name = body
        .target_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .unwrap_or_else(|| target_id.clone());

    let passive = adeck_daemon_core::PassiveHostSession {
        cli_session_id: session_id.to_string(),
        target_id: target_id.clone(),
        target_name: target_name.clone(),
        source: body.source.trim().to_string(),
        cwd: body.cwd.trim().to_string(),
        status: status.to_string(),
        last_event: event.to_string(),
        current_tool: body
            .tool_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string),
        tty: body
            .tty
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string),
        updated_at: Utc::now(),
    };
    ctx.store
        .upsert_passive_host_session(&passive)
        .map_err(ApiError::internal)?;
    let _ = ctx.events.emit(
        "passive_session.updated",
        None,
        None,
        Some(&target_id),
        serde_json::to_value(&passive).unwrap_or_default(),
    );
    let _ = ctx.events.emit(
        "hook.event",
        None,
        None,
        Some(&target_id),
        serde_json::json!({
            "event": passive.last_event,
            "source": passive.source,
            "cli_session_id": passive.cli_session_id,
            "cwd": passive.cwd,
            "tool_name": passive.current_tool,
        }),
    );
    Ok(Json(serde_json::json!({ "ok": true, "session": passive })))
}

// -----------------------------------------------------------------------------
// Mounted External Agent & Terminal Providers + Remote Host
// -----------------------------------------------------------------------------

async fn attach_provider_ws(
    ws: WebSocketUpgrade,
    State(ctx): State<AppContext>,
) -> impl IntoResponse {
    let providers = std::sync::Arc::clone(&ctx.providers);
    ws.on_upgrade(move |socket| async move {
        crate::provider_registry::serve_provider_socket(providers, socket).await;
    })
}

async fn list_mounted_providers(State(ctx): State<AppContext>) -> Json<serde_json::Value> {
    Json(serde_json::json!({
        "providers": ctx.providers.list_providers(),
    }))
}

async fn get_mounted_agents_snapshot(State(ctx): State<AppContext>) -> Json<serde_json::Value> {
    let snap = ctx.providers.aggregated_agent_snapshot();
    Json(serde_json::json!({
        "revision": snap.revision,
        "agents": snap.agents,
        "prompts": snap.prompts,
        "catalog": snap.catalog,
    }))
}

#[derive(Deserialize)]
struct MountedAgentActionBody {
    #[serde(default)]
    operation_id: Option<String>,
    #[serde(default)]
    provider_id: Option<String>,
    action: String,
    #[serde(default)]
    payload: serde_json::Value,
}

async fn perform_mounted_agent_action(
    State(ctx): State<AppContext>,
    Json(body): Json<MountedAgentActionBody>,
) -> ApiResult<serde_json::Value> {
    let action = body.action.trim();
    if action.is_empty() {
        return Err(ApiError::bad_request("action is required"));
    }
    let op_id = body
        .operation_id
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| Uuid::new_v4().to_string());
    let payload = if body.payload.is_object() {
        body.payload
    } else {
        serde_json::json!({})
    };
    let result = ctx
        .providers
        .forward_agent_action(&op_id, action, payload, body.provider_id.as_deref())
        .await;
    if let Some(err) = result.get("error").and_then(serde_json::Value::as_str) {
        return Err(ApiError::bad_request(err));
    }
    Ok(Json(result))
}

async fn get_mounted_agent_detail(
    State(ctx): State<AppContext>,
    Json(body): Json<serde_json::Value>,
) -> ApiResult<serde_json::Value> {
    let Some(mut map) = body.as_object().cloned() else {
        return Err(ApiError::bad_request("JSON object required"));
    };
    let provider_id = map
        .remove("provider_id")
        .and_then(|v| v.as_str().map(ToString::to_string));
    let is_encrypted_device_rpc = map
        .remove("is_encrypted_device_rpc")
        .and_then(|v| v.as_bool())
        .unwrap_or(true);
    let params = serde_json::Value::Object(map);
    let result = crate::remote_host::resolve_agent_detail_packet(
        &ctx.providers,
        &ctx.agent_core,
        &ctx.config.data_dir,
        &params,
        provider_id.as_deref(),
        is_encrypted_device_rpc,
    )
    .await;
    if result.get("ok").and_then(serde_json::Value::as_bool) != Some(true) {
        let err = result
            .get("error")
            .and_then(serde_json::Value::as_str)
            .unwrap_or("agent_detail_failed");
        return Err(ApiError::bad_request(err));
    }
    Ok(Json(result))
}

async fn get_mounted_agent_history(
    State(ctx): State<AppContext>,
    Json(body): Json<serde_json::Value>,
) -> ApiResult<serde_json::Value> {
    let params = if body.is_object() {
        body
    } else {
        serde_json::json!({})
    };
    let result = crate::remote_host::resolve_agent_history_packet(
        &ctx.agent_core,
        &ctx.store,
        &ctx.config.data_dir,
        &params,
    )
    .await;
    if result.get("ok").and_then(serde_json::Value::as_bool) != Some(true) {
        let err = result
            .get("error")
            .and_then(serde_json::Value::as_str)
            .unwrap_or("agent_history_failed");
        return Err(ApiError::bad_request(err));
    }
    Ok(Json(result))
}

async fn get_mounted_agent_sessions(
    State(ctx): State<AppContext>,
    Json(body): Json<serde_json::Value>,
) -> ApiResult<serde_json::Value> {
    let Some(mut map) = body.as_object().cloned() else {
        return Err(ApiError::bad_request("JSON object required"));
    };
    let provider_id = map
        .remove("provider_id")
        .and_then(|v| v.as_str().map(ToString::to_string));
    let requested_cwd = map
        .get("cwd")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let home_dir = std::path::PathBuf::from(std::env::var("HOME").unwrap_or_default());
    let exclusion = crate::agent_api::BotExecutionExclusionFilter::from_store(
        &ctx.store,
        &ctx.config.data_dir,
        &home_dir,
    );
    if exclusion.is_managed_bot_path(&requested_cwd) {
        return Ok(Json(serde_json::json!({ "ok": true, "sessions": [] })));
    }
    map.insert(
        "type".to_string(),
        serde_json::Value::String("agent_sessions_command".to_string()),
    );
    let mut result = ctx
        .providers
        .forward_command_packet("agents", map, provider_id.as_deref(), None, None)
        .await;
    if let Some(arr) = result
        .get_mut("sessions")
        .and_then(serde_json::Value::as_array_mut)
    {
        arr.retain(|entry| {
            let sid = entry.get("id").and_then(|v| v.as_str()).unwrap_or("");
            let title = entry.get("title").and_then(|v| v.as_str()).unwrap_or("");
            !exclusion.matches(sid, &requested_cwd, "", title)
        });
    }
    if result.get("ok").and_then(serde_json::Value::as_bool) != Some(true) {
        let err = result
            .get("error")
            .and_then(serde_json::Value::as_str)
            .unwrap_or("agent_sessions_failed");
        return Err(ApiError::bad_request(err));
    }
    Ok(Json(result))
}

async fn list_mounted_terminals(State(ctx): State<AppContext>) -> Json<serde_json::Value> {
    Json(serde_json::json!({
        "items": ctx.providers.aggregated_terminals(),
    }))
}

#[derive(Deserialize)]
struct MountedTerminalOpBody {
    #[serde(default)]
    operation_id: Option<String>,
    #[serde(default)]
    provider_id: Option<String>,
    #[serde(default)]
    terminal_id: Option<String>,
}

async fn create_mounted_terminal(
    State(ctx): State<AppContext>,
    Json(body): Json<MountedTerminalOpBody>,
) -> ApiResult<serde_json::Value> {
    let op_id = body
        .operation_id
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| Uuid::new_v4().to_string());
    let result = ctx
        .providers
        .forward_terminal_command("create", &op_id, None, body.provider_id.as_deref())
        .await;
    if let Some(err) = result.get("error").and_then(serde_json::Value::as_str) {
        return Err(ApiError::bad_request(err));
    }
    Ok(Json(result))
}

async fn close_mounted_terminal(
    State(ctx): State<AppContext>,
    Json(body): Json<MountedTerminalOpBody>,
) -> ApiResult<serde_json::Value> {
    let Some(tid) = body.terminal_id.filter(|s| !s.trim().is_empty()) else {
        return Err(ApiError::bad_request("terminal_id is required"));
    };
    let op_id = body
        .operation_id
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| Uuid::new_v4().to_string());
    let result = ctx
        .providers
        .forward_terminal_command("close", &op_id, Some(&tid), body.provider_id.as_deref())
        .await;
    if let Some(err) = result.get("error").and_then(serde_json::Value::as_str) {
        return Err(ApiError::bad_request(err));
    }
    Ok(Json(result))
}

async fn remote_host_status(State(ctx): State<AppContext>) -> Json<serde_json::Value> {
    Json(serde_json::to_value(ctx.remote_host.status()).unwrap_or_default())
}

async fn reload_remote_host_auth(State(ctx): State<AppContext>) -> Json<serde_json::Value> {
    ctx.events.emit_ephemeral(
        "remote.auth_changed",
        None,
        None,
        None,
        serde_json::json!({ "source": "remote_reload" }),
    );
    Json(serde_json::json!({
        "ok": true,
        "remote_host": ctx.remote_host.status(),
    }))
}

async fn update_remote_host_config(
    State(ctx): State<AppContext>,
    Json(patch): Json<crate::remote_host::RemoteHostConfigPatch>,
) -> ApiResult<serde_json::Value> {
    let status = ctx
        .remote_host
        .apply_config(patch)
        .await
        .map_err(|e| ApiError::bad_request(e.to_string()))?;
    Ok(Json(serde_json::json!({
        "ok": true,
        "remote_host": status,
    })))
}

async fn get_remote_host_credentials(State(ctx): State<AppContext>) -> Json<serde_json::Value> {
    Json(ctx.remote_host.redacted_credentials_info().await)
}

#[derive(Deserialize)]
struct SaveRemoteHostCredentialsRequest {
    server_url: String,
    username: String,
    #[serde(default)]
    user_id: Option<String>,
    #[serde(default)]
    auth_session_id: Option<String>,
    token: String,
    #[serde(default)]
    platform: Option<String>,
    #[serde(default)]
    device_id: Option<String>,
    #[serde(default)]
    installation_id: Option<String>,
    #[serde(default)]
    device_name: Option<String>,
    #[serde(default)]
    e2ee_secret_key_b64: Option<String>,
}

async fn save_remote_host_credentials(
    State(ctx): State<AppContext>,
    Json(body): Json<SaveRemoteHostCredentialsRequest>,
) -> ApiResult<serde_json::Value> {
    let installation_id = body
        .installation_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .unwrap_or_else(|| Uuid::new_v4().to_string());
    let device_id = body
        .device_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .unwrap_or_else(|| installation_id.clone());
    let device_name = body
        .device_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .unwrap_or_else(crate::standalone_remote::default_device_name);
    let platform = body
        .platform
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .unwrap_or_else(|| crate::standalone_remote::default_platform().to_string());

    let creds = adeck_daemon_core::CloudSessionCredentials {
        server_url: body.server_url,
        username: body.username,
        user_id: body.user_id,
        auth_session_id: body.auth_session_id,
        token: body.token,
        platform,
        device_id,
        installation_id: Some(installation_id),
        device_name,
    };
    let status = ctx
        .remote_host
        .save_standalone_credentials(creds, body.e2ee_secret_key_b64)
        .await
        .map_err(|e| ApiError::bad_request(e.to_string()))?;
    Ok(Json(serde_json::json!({
        "ok": true,
        "remote_host": status,
    })))
}

async fn delete_remote_host_credentials(
    State(ctx): State<AppContext>,
) -> ApiResult<serde_json::Value> {
    let status = ctx
        .remote_host
        .clear_standalone_credentials()
        .await
        .map_err(|e| ApiError::internal(e.to_string()))?;
    Ok(Json(serde_json::json!({
        "ok": true,
        "remote_host": status,
    })))
}

// -----------------------------------------------------------------------------
// Sessions & Turns
// -----------------------------------------------------------------------------

#[derive(Deserialize)]
struct SessionsQuery {
    channel_id: Option<String>,
    #[serde(default = "default_limit")]
    limit: usize,
}

fn default_limit() -> usize {
    50
}

#[derive(Serialize)]
struct SessionWire {
    #[serde(flatten)]
    session: adeck_daemon_core::Session,
    has_active_run: bool,
    active_run_state: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    transcript_agent_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    transcript_path: Option<String>,
}

fn enrich_session_wire(
    session: adeck_daemon_core::Session,
    active_session_ids: &std::collections::HashSet<String>,
) -> SessionWire {
    let is_running = active_session_ids.contains(&session.id);
    SessionWire {
        session,
        has_active_run: is_running,
        active_run_state: is_running.then_some("running"),
        transcript_agent_id: None,
        transcript_path: None,
    }
}

async fn list_sessions(
    State(ctx): State<AppContext>,
    Query(q): Query<SessionsQuery>,
) -> ApiResult<serde_json::Value> {
    let sessions = ctx
        .store
        .list_sessions(q.channel_id.as_deref(), q.limit)
        .map_err(ApiError::internal)?;
    let active_ids = ctx.active_running_session_ids();
    let enriched: Vec<SessionWire> = sessions
        .into_iter()
        .map(|s| enrich_session_wire(s, &active_ids))
        .collect();
    Ok(Json(serde_json::json!({ "ok": true, "sessions": enriched })))
}

#[derive(Deserialize)]
struct CreateSessionBody {
    #[serde(default)]
    session_key: Option<String>,
    #[serde(default = "default_channel_kind")]
    channel_kind: ChannelKind,
    #[serde(default)]
    agent_id: Option<String>,
    #[serde(default)]
    title: Option<String>,
    #[serde(default)]
    default_target_id: Option<String>,
    #[serde(default)]
    default_workspace: Option<String>,
    #[serde(default)]
    default_executor: Option<String>,
}

fn default_channel_kind() -> ChannelKind {
    ChannelKind::MacClient
}

async fn create_session(
    State(ctx): State<AppContext>,
    Json(body): Json<CreateSessionBody>,
) -> ApiResult<serde_json::Value> {
    let key = body
        .session_key
        .filter(|s| !s.trim().is_empty())
        .unwrap_or_else(|| SessionKey::mac_client(&Uuid::new_v4().to_string()));
    let (mut session, created) = ctx
        .store
        .resolve_or_create_session(
            &key,
            &[],
            None,
            body.channel_kind,
            &serde_json::json!({}),
            body.title.as_deref(),
            body.default_target_id.as_deref(),
            body.default_workspace.as_deref(),
            body.default_executor.as_deref(),
        )
        .map_err(ApiError::internal)?;
    if let Some(ref agent_id) = body.agent_id
        && !agent_id.trim().is_empty()
    {
        ctx.store
            .set_session_agent(&session.id, Some(agent_id.trim()))
            .map_err(ApiError::internal)?;
        session.agent_id = Some(agent_id.trim().to_string());
    }
    if created && session.default_workspace.as_deref().map(str::trim).unwrap_or("").is_empty() {
        let _ = ctx.store.ensure_session_workspace(
            &ctx.config,
            &mut session,
            body.default_workspace.as_deref(),
            body.agent_id.as_deref(),
        );
    }
    Ok(Json(serde_json::json!({
        "ok": true,
        "created": created,
        "session": session,
    })))
}

#[derive(Deserialize)]
struct SearchQuery {
    q: String,
    #[serde(default)]
    agent_id: Option<String>,
    #[serde(default = "default_search_limit")]
    limit: usize,
}

fn default_search_limit() -> usize {
    20
}

async fn search_sessions(
    State(ctx): State<AppContext>,
    Query(q): Query<SearchQuery>,
) -> ApiResult<serde_json::Value> {
    let hits = ctx
        .store
        .search_sessions(&q.q, q.limit)
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "hits": hits })))
}

#[derive(Deserialize)]
struct UnifiedSearchHttpQuery {
    #[serde(default)]
    q: String,
    #[serde(default)]
    scope: Option<String>,
    #[serde(default)]
    limit: Option<usize>,
}

async fn unified_search_sessions(
    State(ctx): State<AppContext>,
    Query(q): Query<UnifiedSearchHttpQuery>,
) -> ApiResult<serde_json::Value> {
    let params = crate::session_search::UnifiedSearchParams {
        query: q.q.trim().to_string(),
        scope: q.scope.unwrap_or_else(|| "all".to_string()),
        limit: q.limit.unwrap_or(30),
    };
    let data = crate::session_search::execute_unified_session_search(
        &ctx.providers,
        &ctx.agent_core,
        &ctx.store,
        &ctx.config.data_dir,
        params,
    )
    .await;
    Ok(Json(serde_json::json!({ "ok": true, "data": data })))
}

#[derive(Deserialize)]
struct SessionMessagesQuery {
    limit: Option<usize>,
}

async fn get_session_detail(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Query(query): Query<SessionMessagesQuery>,
) -> ApiResult<serde_json::Value> {
    let session = ctx
        .store
        .get_session(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("session '{id}' not found")))?;
    let limit = query.limit.unwrap_or(500).clamp(1, 2000);
    let raw_messages = ctx
        .store
        .list_messages(&session.id, limit)
        .map_err(ApiError::internal)?;
    let active_ids = ctx.active_running_session_ids();
    let is_running = active_ids.contains(&session.id);
    let enrichment =
        crate::bot_transcript::enrich_bot_session(&ctx, &session, raw_messages, is_running).await;
    let mut enriched = enrich_session_wire(session, &active_ids);
    if let Some(ref res) = enrichment.resolution {
        enriched.transcript_agent_id = Some(res.agent_id.clone());
        enriched.transcript_path = Some(res.transcript_path.clone());
    }
    let mut response = serde_json::json!({
        "ok": true,
        "session": enriched,
        "messages": enrichment.messages,
    });
    if let Some(live_turn) = enrichment.live_transcript_turn {
        response["live_transcript_turn"] = live_turn;
    }
    Ok(Json(response))
}

#[derive(Deserialize)]
struct UpdateSessionBody {
    title: String,
}

async fn update_session_detail(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Json(body): Json<UpdateSessionBody>,
) -> ApiResult<serde_json::Value> {
    let session = ctx
        .store
        .update_session_title(&id, &body.title)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("session '{id}' not found")))?;
    Ok(Json(serde_json::json!({ "ok": true, "session": session })))
}

async fn delete_session_by_id(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let existing = ctx.store.get_session(&id).ok().flatten();
    ctx.broker.evict_acp_session(&id);
    if let Ok(active) = ctx.store.list_dispatches(Some(&id), true, 50) {
        for disp in active {
            let _ = ctx.broker.stop(&disp.id).await;
        }
    }
    let deleted = ctx.store.delete_session(&id).map_err(ApiError::internal)?;
    if deleted
        && let Some(ws) = existing.and_then(|s| s.default_workspace)
    {
        let runtime_defaults = ctx.store.load_runtime_defaults().unwrap_or_default();
        let bot_root = runtime_defaults
            .default_workspace
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| ctx.config.bot_root_dir());
        let _ = adeck_daemon_core::cleanup_empty_bot_session_workspace(
            &bot_root,
            std::path::Path::new(&ws),
        );
    }
    Ok(Json(serde_json::json!({ "ok": true, "deleted": deleted })))
}

async fn list_session_messages(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Query(query): Query<SessionMessagesQuery>,
) -> ApiResult<serde_json::Value> {
    let limit = query.limit.unwrap_or(500).clamp(1, 2000);
    let raw_msgs = ctx
        .store
        .list_messages(&id, limit)
        .map_err(ApiError::internal)?;
    let msgs = if let Ok(Some(session)) = ctx.store.get_session(&id) {
        let is_running = ctx.active_running_session_ids().contains(&session.id);
        crate::bot_transcript::enrich_bot_session(&ctx, &session, raw_msgs, is_running)
            .await
            .messages
    } else {
        raw_msgs
    };
    Ok(Json(serde_json::json!({ "ok": true, "messages": msgs })))
}

#[derive(Deserialize)]
struct RunTurnBody {
    prompt: String,
    #[serde(default)]
    agent_id: Option<String>,
    #[serde(default)]
    coordinator_cli: Option<String>,
    #[serde(default)]
    model: Option<String>,
    #[serde(default)]
    reasoning_effort: Option<String>,
    #[serde(default)]
    permission_mode: Option<String>,
    #[serde(default)]
    workspace_path: Option<String>,
    #[serde(default)]
    client_operation_id: Option<String>,
    #[serde(default)]
    detach_on_disconnect: bool,
}

fn build_api_user_message_meta(client_operation_id: Option<&str>) -> serde_json::Value {
    let mut meta = serde_json::json!({"source": "api"});
    if let Some(op_id) = client_operation_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        meta["client_operation_id"] = serde_json::Value::String(op_id.to_string());
    }
    meta
}

async fn run_session_turn(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Json(body): Json<RunTurnBody>,
) -> ApiResult<serde_json::Value> {
    let session = ctx
        .store
        .get_session(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("session '{id}' not found")))?;
    let user_meta = build_api_user_message_meta(body.client_operation_id.as_deref());
    ctx.store
        .append_message(&session.id, None, "user", &body.prompt, &user_meta)
        .map_err(ApiError::internal)?;

    ctx.ingress
        .set_session_permission_mode(&session.id, body.permission_mode.as_deref());

    let res = ctx
        .broker
        .run_coordinator_turn(CoordinatorTurnRequest {
            session_id: session.id.clone(),
            prompt: body.prompt,
            agent_id: body.agent_id.or(session.agent_id.clone()),
            coordinator_cli: body.coordinator_cli,
            model: body.model,
            reasoning_effort: body.reasoning_effort,
            permission_mode: body.permission_mode,
            workspace_path: body.workspace_path,
            bridge_control_socket: ctx.bridge_control_socket.clone(),
            bridge_base_url: ctx.bridge_base_url.clone(),
            adeck_daemon_bin: ctx.adeck_daemon_bin.clone(),
        })
        .await
        .map_err(ApiError::internal)?;

    let mut assistant_meta = serde_json::json!({
        "coordinator_cli": res.coordinator_cli,
        "exit_code": res.exit_code,
    });
    if !res.activities.is_empty() {
        assistant_meta["activities"] = serde_json::json!(&res.activities);
    }
    if let Some(ref usage) = res.usage {
        assistant_meta["usage"] = serde_json::json!(usage);
    }
    let _ = ctx.store.append_message(
        &session.id,
        None,
        "assistant",
        &res.reply,
        &assistant_meta,
    );

    Ok(Json(serde_json::json!({ "ok": true, "turn": res })))
}

struct AbortOnDrop(Option<tokio::task::JoinHandle<()>>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        if let Some(handle) = self.0.take() {
            handle.abort();
        }
    }
}

struct SessionTurnAbortUnregister {
    broker: std::sync::Arc<adeck_daemon_runtime::ExecutionBroker>,
    session_id: String,
    token: u64,
}

impl Drop for SessionTurnAbortUnregister {
    fn drop(&mut self) {
        self.broker
            .unregister_session_turn_abort(&self.session_id, self.token);
    }
}

struct AbortableReceiverStream {
    inner: UnboundedReceiverStream<std::result::Result<Event, Infallible>>,
    _guard: AbortOnDrop,
}

impl tokio_stream::Stream for AbortableReceiverStream {
    type Item = std::result::Result<Event, Infallible>;

    fn poll_next(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Self::Item>> {
        std::pin::Pin::new(&mut self.inner).poll_next(cx)
    }
}

async fn run_session_turn_stream(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Json(body): Json<RunTurnBody>,
) -> std::result::Result<Sse<impl tokio_stream::Stream<Item = std::result::Result<Event, Infallible>>>, ApiError> {
    let session = ctx
        .store
        .get_session(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("session '{id}' not found")))?;
    let user_meta = build_api_user_message_meta(body.client_operation_id.as_deref());
    ctx.store
        .append_message(&session.id, None, "user", &body.prompt, &user_meta)
        .map_err(ApiError::internal)?;

    ctx.ingress
        .set_session_permission_mode(&session.id, body.permission_mode.as_deref());

    let (tx, rx) = tokio::sync::mpsc::unbounded_channel::<std::result::Result<Event, Infallible>>();
    let session_id = session.id.clone();
    let req = CoordinatorTurnRequest {
        session_id: session.id.clone(),
        prompt: body.prompt,
        agent_id: body.agent_id.or(session.agent_id.clone()),
        coordinator_cli: body.coordinator_cli,
        model: body.model,
        reasoning_effort: body.reasoning_effort,
        permission_mode: body.permission_mode,
        workspace_path: body.workspace_path,
        bridge_control_socket: ctx.bridge_control_socket.clone(),
        bridge_base_url: ctx.bridge_base_url.clone(),
        adeck_daemon_bin: ctx.adeck_daemon_bin.clone(),
    };

    let detach_on_disconnect = body.detach_on_disconnect;
    let broker_for_abort = std::sync::Arc::clone(&ctx.broker);
    let session_id_for_abort = session.id.clone();
    let (token_tx, token_rx) = tokio::sync::oneshot::channel::<u64>();

    let task = tokio::spawn(async move {
        let _unregister_guard = if detach_on_disconnect {
            token_rx.await.ok().map(|token| SessionTurnAbortUnregister {
                broker: std::sync::Arc::clone(&ctx.broker),
                session_id: session_id.clone(),
                token,
            })
        } else {
            None
        };
        let tx_events = tx.clone();
        let res = ctx
            .broker
            .run_coordinator_turn_streaming(req, move |ev| {
                let (event_name, payload) = match &ev {
                    CoordinatorTurnStreamEvent::Started { .. } => ("turn.started", &ev),
                    CoordinatorTurnStreamEvent::Delta { .. } => ("turn.delta", &ev),
                    CoordinatorTurnStreamEvent::Status { .. } => ("turn.status", &ev),
                    CoordinatorTurnStreamEvent::Activity { .. } => ("turn.activity", &ev),
                    CoordinatorTurnStreamEvent::Usage { .. } => ("turn.usage", &ev),
                    CoordinatorTurnStreamEvent::Reset { .. } => ("turn.reset", &ev),
                };
                if let Ok(data) = serde_json::to_string(payload) {
                    let _ = tx_events.send(Ok(Event::default().event(event_name).data(data)));
                }
            })
            .await;

        match res {
            Ok(turn) => {
                let mut assistant_meta = serde_json::json!({
                    "coordinator_cli": turn.coordinator_cli,
                    "exit_code": turn.exit_code,
                });
                if !turn.activities.is_empty() {
                    assistant_meta["activities"] = serde_json::json!(&turn.activities);
                }
                if let Some(ref usage) = turn.usage {
                    assistant_meta["usage"] = serde_json::json!(usage);
                }
                let _ = ctx.store.append_message(
                    &session_id,
                    None,
                    "assistant",
                    &turn.reply,
                    &assistant_meta,
                );
                let data = serde_json::json!({ "ok": true, "turn": turn }).to_string();
                let _ = tx.send(Ok(Event::default().event("turn.completed").data(data)));
            }
            Err(err) => {
                if is_coordinator_turn_canceled(&err) {
                    let data = serde_json::json!({
                        "ok": true,
                        "session_id": session_id,
                        "stopped": true,
                    })
                    .to_string();
                    let _ = tx.send(Ok(Event::default().event("turn.stopped").data(data)));
                } else {
                    let data = serde_json::json!({
                        "ok": false,
                        "session_id": session_id,
                        "error": err.to_string(),
                    })
                    .to_string();
                    let _ = tx.send(Ok(Event::default().event("turn.error").data(data)));
                }
            }
        }
    });

    let guard = if detach_on_disconnect {
        let token = broker_for_abort.register_session_turn_abort(
            &session_id_for_abort,
            task.abort_handle(),
        );
        let _ = token_tx.send(token);
        AbortOnDrop(None)
    } else {
        AbortOnDrop(Some(task))
    };

    let stream = AbortableReceiverStream {
        inner: UnboundedReceiverStream::new(rx),
        _guard: guard,
    };

    Ok(Sse::new(stream).keep_alive(
        KeepAlive::new()
            .interval(Duration::from_secs(10))
            .text("ping"),
    ))
}

#[derive(Deserialize)]
struct StopDirectTurnBody {
    session_id: String,
}

async fn run_direct_agent_turn_stream(
    State(ctx): State<AppContext>,
    Json(body): Json<DirectStreamTurnRequest>,
) -> std::result::Result<Sse<impl tokio_stream::Stream<Item = std::result::Result<Event, Infallible>>>, ApiError> {
    let session_id = body.session_id.trim().to_string();
    if session_id.is_empty() {
        return Err(ApiError::bad_request("session_id must not be empty"));
    }
    if body.workspace_path.trim().is_empty() {
        return Err(ApiError::bad_request("workspace_path must not be empty"));
    }
    if body.agent_id.trim().is_empty() {
        return Err(ApiError::bad_request("agent_id must not be empty"));
    }

    let (tx, rx) = tokio::sync::mpsc::unbounded_channel::<std::result::Result<Event, Infallible>>();
    let session_id_for_task = session_id.clone();
    let broker_for_abort = std::sync::Arc::clone(&ctx.broker);
    let (token_tx, token_rx) = tokio::sync::oneshot::channel::<u64>();

    let task = tokio::spawn(async move {
        let _unregister_guard = token_rx.await.ok().map(|token| SessionTurnAbortUnregister {
            broker: std::sync::Arc::clone(&ctx.broker),
            session_id: session_id_for_task.clone(),
            token,
        });
        let tx_events = tx.clone();
        let res = ctx
            .broker
            .run_direct_streaming_turn(body, move |ev| {
                let (event_name, payload) = match &ev {
                    CoordinatorTurnStreamEvent::Started { .. } => ("turn.started", &ev),
                    CoordinatorTurnStreamEvent::Delta { .. } => ("turn.delta", &ev),
                    CoordinatorTurnStreamEvent::Status { .. } => ("turn.status", &ev),
                    CoordinatorTurnStreamEvent::Activity { .. } => ("turn.activity", &ev),
                    CoordinatorTurnStreamEvent::Usage { .. } => ("turn.usage", &ev),
                    CoordinatorTurnStreamEvent::Reset { .. } => ("turn.reset", &ev),
                };
                if let Ok(data) = serde_json::to_string(payload) {
                    let _ = tx_events.send(Ok(Event::default().event(event_name).data(data)));
                }
            })
            .await;

        match res {
            Ok(turn) => {
                let data = serde_json::json!({ "ok": true, "turn": turn }).to_string();
                let _ = tx.send(Ok(Event::default().event("turn.completed").data(data)));
            }
            Err(err) => {
                if is_coordinator_turn_canceled(&err) {
                    let data = serde_json::json!({
                        "ok": true,
                        "session_id": session_id_for_task,
                        "stopped": true,
                    })
                    .to_string();
                    let _ = tx.send(Ok(Event::default().event("turn.stopped").data(data)));
                } else {
                    let data = serde_json::json!({
                        "ok": false,
                        "session_id": session_id_for_task,
                        "error": err.to_string(),
                    })
                    .to_string();
                    let _ = tx.send(Ok(Event::default().event("turn.error").data(data)));
                }
            }
        }
    });

    // Abort and clean up the subprocess cleanly if the tab closes its SSE connection.
    let token = broker_for_abort.register_session_turn_abort(&session_id, task.abort_handle());
    let _ = token_tx.send(token);
    let stream = AbortableReceiverStream {
        inner: UnboundedReceiverStream::new(rx),
        _guard: AbortOnDrop(Some(task)),
    };

    Ok(Sse::new(stream).keep_alive(
        KeepAlive::new()
            .interval(Duration::from_secs(10))
            .text("ping"),
    ))
}

async fn stop_direct_agent_turn(
    State(ctx): State<AppContext>,
    Json(body): Json<StopDirectTurnBody>,
) -> ApiResult<serde_json::Value> {
    let session_id = body.session_id.trim();
    if session_id.is_empty() {
        return Err(ApiError::bad_request("session_id must not be empty"));
    }
    let stopped = ctx.broker.stop_session_turn(session_id);
    Ok(Json(serde_json::json!({
        "ok": true,
        "session_id": session_id,
        "stopped": stopped,
    })))
}

// -----------------------------------------------------------------------------
// Dispatches & DAG Orchestration
// -----------------------------------------------------------------------------

#[derive(Deserialize)]
struct DispatchesQuery {
    session_id: Option<String>,
    #[serde(default)]
    active_only: bool,
    #[serde(default = "default_limit")]
    limit: usize,
}

async fn list_dispatches(
    State(ctx): State<AppContext>,
    Query(q): Query<DispatchesQuery>,
) -> ApiResult<serde_json::Value> {
    let items = ctx
        .store
        .list_dispatches(q.session_id.as_deref(), q.active_only, q.limit)
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "dispatches": items })))
}

async fn create_dispatch(
    State(ctx): State<AppContext>,
    Json(req): Json<DispatchRequest>,
) -> ApiResult<serde_json::Value> {
    let disp = ctx.broker.dispatch(req).await.map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "dispatch": disp })))
}

async fn get_dispatch(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let mut disp = ctx
        .store
        .get_dispatch(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("dispatch '{id}' not found")))?;
    if let Ok(tail) = ctx.broker.inspect_tail(&id, 80).await
        && !tail.is_empty()
    {
        disp.tail_output = Some(tail);
    }
    Ok(Json(serde_json::json!({ "ok": true, "dispatch": disp })))
}

#[derive(Deserialize)]
struct MessageBody {
    message: String,
}

async fn steer_dispatch(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Json(body): Json<MessageBody>,
) -> ApiResult<serde_json::Value> {
    let res = ctx
        .broker
        .steer(&id, &body.message)
        .await
        .map_err(ApiError::internal)?;
    Ok(Json(res))
}

#[derive(Deserialize)]
struct PromptBody {
    prompt: String,
}

async fn followup_dispatch(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Json(body): Json<PromptBody>,
) -> ApiResult<serde_json::Value> {
    let disp = ctx
        .broker
        .followup(&id, &body.prompt)
        .await
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "dispatch": disp })))
}

async fn stop_dispatch(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let stopped = ctx.broker.stop(&id).await.map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "stopped": stopped })))
}

async fn attach_dispatch(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let cmd = ctx
        .broker
        .attach_command(&id)
        .map_err(ApiError::bad_request_from_err)?;
    Ok(Json(serde_json::json!({ "ok": true, "command": cmd })))
}

impl ApiError {
    fn bad_request_from_err(err: impl std::fmt::Display) -> Self {
        Self {
            status: StatusCode::BAD_REQUEST,
            message: err.to_string(),
            code: None,
        }
    }
}

#[derive(Deserialize)]
struct CreateProjectBody {
    session_id: String,
    title: String,
    objective: String,
    workspace_path: String,
    tickets: Vec<TicketSpec>,
    #[serde(default = "default_true")]
    auto_start: bool,
}

fn default_true() -> bool {
    true
}

async fn create_project(
    State(ctx): State<AppContext>,
    Json(body): Json<CreateProjectBody>,
) -> ApiResult<serde_json::Value> {
    let snap = ctx
        .broker
        .create_orchestration(
            &body.session_id,
            &body.title,
            &body.objective,
            &body.workspace_path,
            &body.tickets,
            body.auto_start,
        )
        .await
        .map_err(ApiError::bad_request_from_err)?;
    Ok(Json(serde_json::json!({ "ok": true, "project": snap })))
}

async fn get_project(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let snap = ctx
        .store
        .get_project_snapshot(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("project '{id}' not found")))?;
    Ok(Json(serde_json::json!({ "ok": true, "project": snap })))
}

// -----------------------------------------------------------------------------
// Attentions (Permission & Worker Ask)
// -----------------------------------------------------------------------------

#[derive(Deserialize)]
struct AttentionsQuery {
    #[serde(default = "default_true")]
    open_only: bool,
}

async fn list_attentions(
    State(ctx): State<AppContext>,
    Query(q): Query<AttentionsQuery>,
) -> ApiResult<serde_json::Value> {
    let items = ctx
        .store
        .list_attentions(q.open_only)
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "attentions": items })))
}

#[derive(Deserialize)]
struct ResolveAttentionBody {
    #[serde(default = "default_resolved")]
    state: AttentionState,
    #[serde(default)]
    decision: Option<String>,
    #[serde(default)]
    answer: Option<String>,
}

fn default_resolved() -> AttentionState {
    AttentionState::Resolved
}

async fn resolve_attention(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Json(body): Json<ResolveAttentionBody>,
) -> ApiResult<serde_json::Value> {
    let resolution = serde_json::json!({
        "decision": body.decision.as_deref().unwrap_or(if body.state == AttentionState::Resolved { "allow" } else { "deny" }),
        "answer": body.answer.or(body.decision).unwrap_or_default(),
    });
    let updated = ctx
        .ingress
        .resolve_attention(&id, body.state, resolution)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("attention '{id}' not found")))?;
    Ok(Json(serde_json::json!({ "ok": true, "attention": updated })))
}

// -----------------------------------------------------------------------------
// Logical Agents (Multi-Role Profiles)
// -----------------------------------------------------------------------------

async fn list_agents(State(ctx): State<AppContext>) -> ApiResult<serde_json::Value> {
    let agents = ctx.store.list_agents().map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "agents": agents })))
}

async fn get_default_bots_config(State(ctx): State<AppContext>) -> ApiResult<serde_json::Value> {
    let (config, source) = tokio::task::spawn_blocking(move || ctx.load_default_bots_config())
        .await
        .map_err(|err| ApiError::internal(anyhow::anyhow!("load default bots config failed: {err}")))?;
    Ok(Json(serde_json::json!({
        "ok": true,
        "source": source,
        "config": config,
    })))
}

async fn get_recommended_agent_models(
    State(ctx): State<AppContext>,
) -> ApiResult<serde_json::Value> {
    let (config_source, environment, plan) =
        tokio::task::spawn_blocking(move || ctx.recommend_default_bot_models())
            .await
            .map_err(|err| {
                ApiError::internal(anyhow::anyhow!("recommend models task failed: {err}"))
            })?;
    Ok(Json(serde_json::json!({
        "ok": true,
        "config_source": config_source,
        "environment": environment,
        "plan": plan,
    })))
}

#[derive(Deserialize, Default)]
struct AutoAssignModelsBody {
    #[serde(default)]
    force: bool,
}

async fn auto_assign_agent_models(
    State(ctx): State<AppContext>,
    body: Option<Json<AutoAssignModelsBody>>,
) -> ApiResult<serde_json::Value> {
    let force = body.map(|b| b.force).unwrap_or(false);
    let ctx_bg = ctx.clone();
    let (config_source, environment, plan, updated) =
        tokio::task::spawn_blocking(move || ctx_bg.auto_assign_default_bot_models(force))
            .await
            .map_err(|err| {
                ApiError::internal(anyhow::anyhow!("auto-assign models task failed: {err}"))
            })?
            .map_err(ApiError::internal)?;
    let agents = ctx.store.list_agents().map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({
        "ok": true,
        "config_source": config_source,
        "updated": updated,
        "plan": plan,
        "environment": environment,
        "agents": agents,
    })))
}

async fn get_agent(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let agent = ctx
        .store
        .get_agent(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("agent '{id}' not found")))?;
    Ok(Json(serde_json::json!({ "ok": true, "agent": agent })))
}

#[derive(Deserialize)]
struct UpsertAgentBody {
    name: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    description: String,
    #[serde(default)]
    system_prompt: String,
    #[serde(default)]
    soul: String,
    #[serde(default)]
    default_target_id: Option<String>,
    #[serde(default)]
    default_executor: Option<String>,
    #[serde(default)]
    default_model: Option<String>,
    #[serde(default)]
    default_reasoning_effort: Option<String>,
    #[serde(default)]
    default_permission_mode: Option<String>,
    #[serde(default)]
    default_workspace: Option<String>,
    #[serde(default)]
    delegation_rules: Option<Vec<BotDelegationRule>>,
    #[serde(default = "default_true")]
    enabled: bool,
}

fn sanitize_delegation_rules(rules: Vec<BotDelegationRule>) -> Vec<BotDelegationRule> {
    let mut out = Vec::new();
    for (idx, rule) in rules.into_iter().enumerate() {
        let target_bot_id = rule
            .target_bot_id
            .trim()
            .strip_prefix('@')
            .unwrap_or(rule.target_bot_id.trim())
            .trim()
            .to_ascii_lowercase();
        let when = rule.when.trim().to_string();
        if target_bot_id.is_empty() || when.is_empty() {
            continue;
        }
        let id = {
            let trimmed = rule.id.trim();
            if trimmed.is_empty() {
                format!("rule-{}-{target_bot_id}", idx + 1)
            } else {
                trimmed.to_string()
            }
        };
        out.push(BotDelegationRule {
            id,
            target_bot_id,
            when,
            instructions: rule.instructions.trim().to_string(),
            enabled: rule.enabled,
        });
    }
    out
}

async fn upsert_agent(
    State(ctx): State<AppContext>,
    Json(body): Json<UpsertAgentBody>,
) -> ApiResult<serde_json::Value> {
    let name = body.name.trim().to_ascii_lowercase();
    if name.is_empty() {
        return Err(ApiError::bad_request("agent name is required"));
    }
    let existing = ctx.store.get_agent(&name).map_err(ApiError::internal)?;
    let now = Utc::now();
    let delegation_rules = match body.delegation_rules {
        Some(rules) => sanitize_delegation_rules(rules),
        None => existing
            .as_ref()
            .map(|a| a.delegation_rules.clone())
            .unwrap_or_default(),
    };
    let agent = LogicalAgent {
        id: existing
            .as_ref()
            .map(|a| a.id.clone())
            .unwrap_or_else(|| name.clone()),
        name: name.clone(),
        title: if body.title.trim().is_empty() {
            name
        } else {
            body.title.trim().to_string()
        },
        description: body.description.trim().to_string(),
        system_prompt: body.system_prompt,
        soul: body.soul,
        default_target_id: body.default_target_id.filter(|s| !s.trim().is_empty()),
        default_executor: body.default_executor.filter(|s| !s.trim().is_empty()),
        default_model: body.default_model.filter(|s| !s.trim().is_empty()),
        default_reasoning_effort: adeck_agent_core::transcript_signals::normalize_effort(
            body.default_reasoning_effort.as_deref(),
        ),
        default_permission_mode: adeck_agent_core::transcript_signals::normalize_permission_mode(
            body.default_permission_mode.as_deref(),
        ),
        default_workspace: body.default_workspace.filter(|s| !s.trim().is_empty()),
        delegation_rules,
        enabled: body.enabled,
        created_at: existing.map(|a| a.created_at).unwrap_or(now),
        updated_at: now,
    };
    ctx.store.upsert_agent(&agent).map_err(ApiError::internal)?;
    ctx.ingress.sync_agent_permission_mode(&agent.id);
    let _ = ctx.events.emit(
        "agent.updated",
        None,
        None,
        None,
        serde_json::json!({ "agent_id": agent.id, "name": agent.name }),
    );
    Ok(Json(serde_json::json!({ "ok": true, "agent": agent })))
}

async fn delete_agent(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let deleted = ctx
        .store
        .delete_agent(&id)
        .map_err(ApiError::bad_request_from_err)?;
    if deleted {
        let _ = ctx.events.emit(
            "agent.deleted",
            None,
            None,
            None,
            serde_json::json!({ "agent_id": id }),
        );
        // Deleting a Bot reassigns its bound scheduled tasks back to "assistant".
        let _ = ctx.events.emit(
            "cron.updated",
            None,
            None,
            None,
            serde_json::json!({ "reassigned_from_agent_id": id, "agent_id": "assistant" }),
        );
    }
    Ok(Json(serde_json::json!({ "ok": true, "deleted": deleted })))
}

// -----------------------------------------------------------------------------
// Long-Term Memories (SQLite FTS5)
// -----------------------------------------------------------------------------

#[derive(Deserialize)]
struct ListMemoriesQuery {
    agent_id: Option<String>,
    #[serde(default = "default_limit")]
    limit: usize,
}

async fn list_memories(
    State(ctx): State<AppContext>,
    Query(q): Query<ListMemoriesQuery>,
) -> ApiResult<serde_json::Value> {
    let memories = ctx
        .store
        .list_memories(q.agent_id.as_deref(), q.limit)
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "memories": memories })))
}

#[derive(Deserialize)]
struct CreateMemoryBody {
    #[serde(default = "default_mem_scope")]
    scope: String,
    #[serde(default)]
    agent_id: Option<String>,
    #[serde(default = "default_mem_layer")]
    layer: String,
    #[serde(default = "default_mem_status")]
    status: String,
    summary: String,
    #[serde(default)]
    content: String,
    #[serde(default)]
    tags: Vec<String>,
    #[serde(default)]
    source_agent: Option<String>,
    #[serde(default)]
    source_session_id: Option<String>,
    #[serde(default)]
    pinned: bool,
}

fn default_mem_scope() -> String {
    "global".to_string()
}

fn default_mem_layer() -> String {
    "context".to_string()
}

fn default_mem_status() -> String {
    "active".to_string()
}

async fn create_memory(
    State(ctx): State<AppContext>,
    Json(body): Json<CreateMemoryBody>,
) -> ApiResult<serde_json::Value> {
    if body.summary.trim().is_empty() && body.content.trim().is_empty() {
        return Err(ApiError::bad_request("summary or content is required"));
    }
    let summary = if body.summary.trim().is_empty() {
        body.content.chars().take(120).collect::<String>()
    } else {
        body.summary
    };
    let content = if body.content.trim().is_empty() {
        summary.clone()
    } else {
        body.content
    };
    let mem = ctx
        .store
        .add_memory_full(
            &body.scope,
            body.agent_id.as_deref().filter(|s| !s.trim().is_empty()),
            &body.layer,
            &body.status,
            &summary,
            &content,
            &body.tags,
            body.source_agent.as_deref(),
            None,
            body.source_session_id.as_deref(),
            body.pinned,
        )
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "memory": mem })))
}

async fn approve_memory(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let mem = ctx
        .store
        .approve_memory(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("memory '{id}' not found")))?;
    Ok(Json(serde_json::json!({ "ok": true, "memory": mem })))
}

#[derive(Deserialize)]
struct PinMemoryBody {
    pinned: bool,
}

async fn pin_memory(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Json(body): Json<PinMemoryBody>,
) -> ApiResult<serde_json::Value> {
    let mem = ctx
        .store
        .set_memory_pinned(&id, body.pinned)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("memory '{id}' not found")))?;
    Ok(Json(serde_json::json!({ "ok": true, "memory": mem })))
}

// -----------------------------------------------------------------------------
// Cloud Extension Fallback Handlers & Portable Vault Config Assets
// -----------------------------------------------------------------------------

async fn cloud_status_unavailable(State(ctx): State<AppContext>) -> ApiResult<serde_json::Value> {
    Ok(Json(serde_json::json!({ "ok": true, "cloud": ctx.cloud.status_json() })))
}

async fn cloud_session_unavailable(State(ctx): State<AppContext>) -> ApiResult<serde_json::Value> {
    Ok(Json(serde_json::json!({
        "ok": true,
        "authenticated": false,
        "session": serde_json::Value::Null,
        "cloud": ctx.cloud.status_json(),
    })))
}

#[derive(Deserialize)]
struct ListVaultConfigsQuery {
    kind: Option<String>,
}

async fn list_vault_configs(
    State(ctx): State<AppContext>,
    Query(q): Query<ListVaultConfigsQuery>,
) -> ApiResult<serde_json::Value> {
    let items = ctx
        .store
        .list_vault_configs(q.kind.as_deref(), false)
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "configs": items })))
}

#[derive(Deserialize)]
struct UpsertVaultConfigBody {
    kind: String,
    slug: String,
    #[serde(default)]
    title: String,
    #[serde(default)]
    description: String,
    #[serde(default)]
    payload: serde_json::Value,
    #[serde(default = "default_true")]
    enabled: bool,
}

async fn upsert_vault_config(
    State(ctx): State<AppContext>,
    Json(body): Json<UpsertVaultConfigBody>,
) -> ApiResult<serde_json::Value> {
    let kind = body.kind.trim().to_ascii_lowercase();
    let slug = body.slug.trim().to_string();
    if kind.is_empty() || slug.is_empty() {
        return Err(ApiError::bad_request("kind and slug are required"));
    }
    let now = Utc::now();
    let item = VaultConfigItem {
        id: Uuid::new_v4().to_string(),
        kind,
        slug: slug.clone(),
        title: if body.title.trim().is_empty() {
            slug
        } else {
            body.title.trim().to_string()
        },
        description: body.description.trim().to_string(),
        payload: if body.payload.is_null() {
            serde_json::json!({})
        } else {
            body.payload
        },
        secret_redacted: true,
        enabled: body.enabled,
        created_at: now,
        updated_at: now,
        deleted_at: None,
    };
    ctx.store
        .upsert_vault_config(&item, false)
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "config": item })))
}

async fn delete_vault_config(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let deleted = ctx
        .store
        .delete_vault_config(&id)
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "deleted": deleted })))
}

async fn search_memories(
    State(ctx): State<AppContext>,
    Query(q): Query<SearchQuery>,
) -> ApiResult<serde_json::Value> {
    let query_text = q.q;
    let agent_id = q.agent_id;
    let limit = q.limit;
    let memories = ctx
        .with_store_blocking(move |store| store.search_memories(&query_text, agent_id.as_deref(), limit))
        .await
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "memories": memories })))
}

async fn delete_memory(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let deleted = ctx.store.delete_memory(&id).map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "deleted": deleted })))
}

// -----------------------------------------------------------------------------
// Channels (WeChat Claw & Feishu CLI fresh binding) & Unified Bot Send
// -----------------------------------------------------------------------------

async fn list_channels(State(ctx): State<AppContext>) -> ApiResult<serde_json::Value> {
    let channels = ctx.store.list_channels().map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "channels": channels })))
}

async fn list_channel_capabilities() -> ApiResult<serde_json::Value> {
    Ok(Json(serde_json::json!({
        "ok": true,
        "profiles": adeck_daemon_core::all_channel_capability_profiles(),
    })))
}

#[derive(Deserialize)]
struct CreateChannelBody {
    name: String,
    kind: ChannelKind,
    #[serde(default = "default_true")]
    enabled: bool,
    #[serde(default)]
    config: serde_json::Value,
    #[serde(default)]
    agent_id: Option<String>,
    #[serde(default)]
    default_target_id: Option<String>,
    #[serde(default)]
    default_executor: Option<String>,
}

async fn create_channel(
    State(ctx): State<AppContext>,
    Json(body): Json<CreateChannelBody>,
) -> ApiResult<serde_json::Value> {
    let now = Utc::now();
    let ch = Channel {
        id: Uuid::new_v4().to_string(),
        name: body.name.trim().to_string(),
        kind: body.kind,
        enabled: body.enabled,
        config: if body.config.is_null() {
            serde_json::json!({})
        } else {
            body.config
        },
        agent_id: body.agent_id.filter(|s| !s.trim().is_empty()),
        default_target_id: body.default_target_id,
        default_executor: body.default_executor,
        status: "configured".to_string(),
        capabilities: body.kind.capabilities().clone(),
        created_at: now,
        updated_at: now,
    };
    ctx.store.upsert_channel(&ch).map_err(ApiError::internal)?;
    if ch.enabled {
        ctx.channels.start_channel(ch.clone());
    }
    let _ = ctx.events.emit(
        "channel.updated",
        None,
        None,
        None,
        serde_json::json!({ "channel_id": ch.id, "agent_id": ch.agent_id }),
    );
    Ok(Json(serde_json::json!({ "ok": true, "channel": ch })))
}

#[derive(Deserialize)]
struct BotSendBody {
    channel_id: String,
    #[serde(default)]
    target_id: Option<String>,
    #[serde(default)]
    target_type: Option<String>,
    text: String,
}

async fn send_bot_message(
    State(ctx): State<AppContext>,
    Json(body): Json<BotSendBody>,
) -> ApiResult<serde_json::Value> {
    if body.channel_id.trim().is_empty() || body.text.trim().is_empty() {
        return Err(ApiError::bad_request("channel_id and text are required"));
    }
    let res = ctx
        .channels
        .send_bot_message(
            body.channel_id.trim(),
            body.target_id.as_deref(),
            body.target_type.as_deref(),
            &body.text,
        )
        .await
        .map_err(ApiError::bad_request_from_err)?;
    Ok(Json(res))
}

async fn delete_channel(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    if let Ok(Some(ch)) = ctx.store.get_channel(&id) {
        ctx.channels.stop_channel(&ch.id);
    }
    let deleted = ctx.store.delete_channel(&id).map_err(ApiError::internal)?;
    if deleted {
        let _ = ctx.events.emit(
            "channel.deleted",
            None,
            None,
            None,
            serde_json::json!({ "channel_id": id }),
        );
    }
    Ok(Json(serde_json::json!({ "ok": true, "deleted": deleted })))
}

#[derive(Deserialize)]
struct UpdateChannelBody {
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    enabled: Option<bool>,
    #[serde(default)]
    config: Option<serde_json::Value>,
    #[serde(default)]
    agent_id: Option<String>,
    #[serde(default)]
    default_target_id: Option<String>,
    #[serde(default)]
    default_executor: Option<String>,
}

async fn update_channel(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Json(body): Json<UpdateChannelBody>,
) -> ApiResult<serde_json::Value> {
    let mut ch = ctx
        .store
        .get_channel(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("channel '{id}' not found")))?;

    if let Some(name) = body.name {
        let trimmed = name.trim();
        if !trimmed.is_empty() {
            ch.name = trimmed.to_string();
        }
    }
    if let Some(enabled) = body.enabled {
        ch.enabled = enabled;
    }
    if let Some(config) = body.config
        && !config.is_null()
    {
        ch.config = config;
    }
    if let Some(agent_id) = body.agent_id {
        ch.agent_id = if agent_id.trim().is_empty() {
            None
        } else {
            Some(agent_id)
        };
    }
    if let Some(target_id) = body.default_target_id {
        ch.default_target_id = if target_id.trim().is_empty() {
            None
        } else {
            Some(target_id)
        };
    }
    if let Some(executor) = body.default_executor {
        ch.default_executor = if executor.trim().is_empty() {
            None
        } else {
            Some(executor)
        };
    }
    ch.status = if ch.enabled {
        "configured".to_string()
    } else {
        "disabled".to_string()
    };
    ch.updated_at = Utc::now();

    ctx.channels.stop_channel(&ch.id);
    ctx.store.upsert_channel(&ch).map_err(ApiError::internal)?;
    if ch.enabled {
        ctx.channels.start_channel(ch.clone());
    }
    let _ = ctx.events.emit(
        "channel.updated",
        None,
        None,
        None,
        serde_json::json!({ "channel_id": ch.id, "agent_id": ch.agent_id }),
    );
    Ok(Json(serde_json::json!({ "ok": true, "channel": ch })))
}

#[derive(Deserialize, Default)]
struct WeChatQrBody {
    base_url: Option<String>,
}

async fn wechat_request_qr(
    body: Option<Json<WeChatQrBody>>,
) -> ApiResult<serde_json::Value> {
    let base_url = body.and_then(|b| b.base_url.clone());
    let qr = wechat_claw::request_qr_code(base_url.as_deref())
        .await
        .map_err(|err| {
            tracing::warn!(error = %err, "WeChat Claw QR code request failed");
            ApiError::internal(err)
        })?;
    Ok(Json(serde_json::json!({ "ok": true, "qr": qr })))
}

#[derive(Deserialize)]
struct WeChatPollBody {
    base_url: String,
    qrcode: String,
}

async fn wechat_poll_qr(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Json(body): Json<WeChatPollBody>,
) -> ApiResult<serde_json::Value> {
    let ch = ctx
        .store
        .get_channel(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("channel '{id}' not found")))?;
    let res = wechat_claw::poll_qr_status(&body.base_url, &body.qrcode)
        .await
        .map_err(|err| {
            tracing::warn!(
                channel_id = %ch.id,
                channel = %ch.name,
                error = %err,
                "WeChat Claw QR status poll failed"
            );
            ApiError::internal(err)
        })?;
    match res.status.as_str() {
        "scanned" => {
            tracing::info!(
                channel_id = %ch.id,
                channel = %ch.name,
                "WeChat Claw QR scanned; awaiting phone confirmation"
            );
        }
        "expired" => {
            tracing::info!(
                channel_id = %ch.id,
                channel = %ch.name,
                "WeChat Claw QR expired before confirmation"
            );
        }
        "confirmed" => {
            let Some(ref token) = res.bot_token else {
                tracing::warn!(
                    channel_id = %ch.id,
                    channel = %ch.name,
                    "WeChat Claw QR confirmed response missing bot_token"
                );
                return Err(ApiError::internal(
                    "WeChat QR confirmed response missing bot_token",
                ));
            };
            let cfg = WeChatClawConfig {
                base_url: res
                    .base_url
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&body.base_url)
                    .to_string(),
                bot_token: token.clone(),
                account_id: res.account_id.clone().unwrap_or_default(),
                user_id: res.user_id.clone().unwrap_or_default(),
                get_updates_buf: String::new(),
                active_session_slots: Default::default(),
                last_context_tokens: Default::default(),
            };
            let val = serde_json::to_value(&cfg).map_err(ApiError::internal)?;
            ctx.store
                .update_channel_config_and_status(&ch.id, &val, "connected")
                .map_err(ApiError::internal)?;
            tracing::info!(
                channel_id = %ch.id,
                channel = %ch.name,
                account_id = %cfg.account_id,
                "WeChat Claw QR confirmed; activating channel"
            );
            if let Ok(Some(updated)) = ctx.store.get_channel(&ch.id)
                && updated.enabled
            {
                ctx.channels.start_channel(updated);
            }
            let _ = ctx.events.emit(
                "channel.updated",
                None,
                None,
                None,
                serde_json::json!({
                    "channel_id": ch.id,
                    "agent_id": ch.agent_id,
                    "status": "connected",
                }),
            );
        }
        _ => {}
    }
    Ok(Json(serde_json::json!({ "ok": true, "poll": res })))
}

// -----------------------------------------------------------------------------
// Cron v2 Scheduled Jobs & Run History (Bot-Bound)
// -----------------------------------------------------------------------------

#[derive(Deserialize, Default)]
struct ListCronQuery {
    agent_id: Option<String>,
}

async fn list_cron_jobs(
    State(ctx): State<AppContext>,
    Query(q): Query<ListCronQuery>,
) -> ApiResult<serde_json::Value> {
    let jobs = match q.agent_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        Some(agent_id) => ctx
            .store
            .list_cron_jobs_for_agent(agent_id)
            .map_err(ApiError::internal)?,
        None => ctx.store.list_cron_jobs().map_err(ApiError::internal)?,
    };
    Ok(Json(serde_json::json!({ "ok": true, "jobs": jobs })))
}

async fn get_cron_job(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let job = ctx
        .store
        .get_cron_job(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("cron job '{id}' not found")))?;
    Ok(Json(serde_json::json!({ "ok": true, "job": job })))
}

#[derive(Deserialize)]
struct CreateCronBody {
    name: String,
    #[serde(default)]
    schedule_kind: Option<CronScheduleKind>,
    #[serde(default = "default_interval_secs")]
    interval_secs: u64,
    #[serde(default)]
    cron_expr: Option<String>,
    #[serde(default)]
    run_at: Option<DateTime<Utc>>,
    #[serde(default = "default_timezone")]
    timezone: String,
    #[serde(default)]
    delete_after_run: bool,
    #[serde(default = "default_retry_attempts")]
    retry_max_attempts: u32,
    #[serde(default)]
    mode: Option<CronMode>,
    #[serde(default)]
    agent_id: Option<String>,
    #[serde(default)]
    target_id: Option<String>,
    #[serde(default)]
    executor: Option<String>,
    #[serde(default)]
    workspace_path: Option<String>,
    prompt: String,
    #[serde(default)]
    delivery_channel_id: Option<String>,
    #[serde(default)]
    delivery_target_id: Option<String>,
    #[serde(default)]
    delivery_target_type: Option<String>,
    #[serde(default = "default_true")]
    enabled: bool,
}

fn deserialize_double_option<'de, T, D>(deserializer: D) -> Result<Option<Option<T>>, D::Error>
where
    T: Deserialize<'de>,
    D: serde::Deserializer<'de>,
{
    Deserialize::deserialize(deserializer).map(Some)
}

#[derive(Deserialize)]
struct UpdateCronBody {
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    enabled: Option<bool>,
    #[serde(default)]
    schedule_kind: Option<CronScheduleKind>,
    #[serde(default)]
    interval_secs: Option<u64>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    cron_expr: Option<Option<String>>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    run_at: Option<Option<DateTime<Utc>>>,
    #[serde(default)]
    timezone: Option<String>,
    #[serde(default)]
    delete_after_run: Option<bool>,
    #[serde(default)]
    retry_max_attempts: Option<u32>,
    #[serde(default)]
    mode: Option<CronMode>,
    #[serde(default)]
    agent_id: Option<String>,
    #[serde(default)]
    target_id: Option<String>,
    #[serde(default)]
    executor: Option<String>,
    #[serde(default)]
    workspace_path: Option<String>,
    #[serde(default)]
    prompt: Option<String>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    delivery_channel_id: Option<Option<String>>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    delivery_target_id: Option<Option<String>>,
    #[serde(default, deserialize_with = "deserialize_double_option")]
    delivery_target_type: Option<Option<String>>,
}

fn default_interval_secs() -> u64 {
    3600
}

fn default_timezone() -> String {
    "local".to_string()
}

fn default_retry_attempts() -> u32 {
    1
}

fn compute_next_run_at(
    schedule_kind: CronScheduleKind,
    interval_secs: u64,
    cron_expr: Option<&str>,
    run_at: Option<DateTime<Utc>>,
    timezone: &str,
    now: DateTime<Utc>,
) -> std::result::Result<DateTime<Utc>, ApiError> {
    match schedule_kind {
        CronScheduleKind::Interval => Ok(now + chrono::Duration::seconds(interval_secs.max(10) as i64)),
        CronScheduleKind::Cron => {
            let expr = cron_expr
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| ApiError::bad_request("cron_expr is required for cron schedule"))?;
            let sched = CronSchedule::parse(expr).map_err(ApiError::bad_request_from_err)?;
            let offset_mins = parse_tz_offset_minutes(timezone);
            sched
                .next_after(now, offset_mins)
                .map_err(ApiError::bad_request_from_err)
        }
        CronScheduleKind::Once => run_at
            .ok_or_else(|| ApiError::bad_request("run_at (RFC3339) is required for once schedule")),
    }
}

fn resolve_bound_bot(
    ctx: &AppContext,
    raw_agent_id: Option<&str>,
) -> std::result::Result<(String, Option<LogicalAgent>), ApiError> {
    let requested = raw_agent_id
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let bot_id = requested.unwrap_or("assistant").to_string();
    let bot = ctx.store.get_agent(&bot_id).map_err(ApiError::internal)?;
    if requested.is_some() && bot_id != "assistant" && bot.is_none() {
        return Err(ApiError::bad_request(format!("bot '{bot_id}' not found")));
    }
    Ok((bot_id, bot))
}

fn build_cron_job(ctx: &AppContext, body: CreateCronBody) -> std::result::Result<CronJob, ApiError> {
    if body.name.trim().is_empty() || body.prompt.trim().is_empty() {
        return Err(ApiError::bad_request("name and prompt are required"));
    }
    let (bot_id, _bot) = resolve_bound_bot(ctx, body.agent_id.as_deref())?;
    let now = Utc::now();
    let cron_expr = body
        .cron_expr
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let schedule_kind = body.schedule_kind.unwrap_or_else(|| {
        if cron_expr.is_some() {
            CronScheduleKind::Cron
        } else if body.run_at.is_some() {
            CronScheduleKind::Once
        } else {
            CronScheduleKind::Interval
        }
    });
    let interval = body.interval_secs.max(10);
    let tz = if body.timezone.trim().is_empty() {
        "local".to_string()
    } else {
        body.timezone.trim().to_string()
    };

    let next_run_at = compute_next_run_at(
        schedule_kind,
        interval,
        cron_expr.as_deref(),
        body.run_at,
        &tz,
        now,
    )?;

    // Empty strings preserve dynamic inheritance from the bound Bot (and global
    // runtime defaults) at execution time instead of freezing a point-in-time snapshot.
    let target_id = body
        .target_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_default();
    let executor = body
        .executor
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_default();
    let workspace_path = body
        .workspace_path
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_default();

    let delivery_channel_id = body
        .delivery_channel_id
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    validate_cron_delivery_channel(ctx, delivery_channel_id.as_deref())?;

    Ok(CronJob {
        id: Uuid::new_v4().to_string(),
        name: body.name.trim().to_string(),
        enabled: body.enabled,
        schedule_kind,
        interval_secs: interval,
        cron_expr,
        run_at: body.run_at,
        timezone: tz,
        delete_after_run: body.delete_after_run || schedule_kind == CronScheduleKind::Once,
        retry_max_attempts: body.retry_max_attempts.clamp(1, 5),
        mode: body.mode.unwrap_or(CronMode::Coordinator),
        agent_id: Some(bot_id),
        target_id,
        executor,
        workspace_path,
        prompt: body.prompt,
        delivery_channel_id,
        delivery_target_id: body.delivery_target_id.filter(|s| !s.trim().is_empty()),
        delivery_target_type: body.delivery_target_type.filter(|s| !s.trim().is_empty()),
        last_run_at: None,
        next_run_at,
        last_status: None,
        last_error: None,
        created_at: now,
        updated_at: now,
    })
}

fn apply_cron_job_update(
    ctx: &AppContext,
    existing: CronJob,
    body: UpdateCronBody,
) -> std::result::Result<CronJob, ApiError> {
    let now = Utc::now();
    let mut updated = existing;
    let was_enabled = updated.enabled;
    let mut schedule_changed = false;

    if let Some(name) = body.name {
        let trimmed = name.trim();
        if trimmed.is_empty() {
            return Err(ApiError::bad_request("name cannot be empty"));
        }
        updated.name = trimmed.to_string();
    }
    if let Some(prompt) = body.prompt {
        if prompt.trim().is_empty() {
            return Err(ApiError::bad_request("prompt cannot be empty"));
        }
        updated.prompt = prompt;
    }
    if let Some(enabled) = body.enabled {
        updated.enabled = enabled;
    }
    if let Some(kind) = body.schedule_kind {
        updated.schedule_kind = kind;
        schedule_changed = true;
    }
    if let Some(interval) = body.interval_secs {
        updated.interval_secs = interval.max(10);
        schedule_changed = true;
    }
    if let Some(expr_opt) = body.cron_expr {
        updated.cron_expr = expr_opt
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        schedule_changed = true;
    }
    if let Some(run_at_opt) = body.run_at {
        updated.run_at = run_at_opt;
        schedule_changed = true;
    }
    if let Some(tz) = body.timezone {
        updated.timezone = if tz.trim().is_empty() {
            "local".to_string()
        } else {
            tz.trim().to_string()
        };
        schedule_changed = true;
    }
    if let Some(delete_after) = body.delete_after_run {
        updated.delete_after_run = delete_after;
    }
    if let Some(retry) = body.retry_max_attempts {
        updated.retry_max_attempts = retry.clamp(1, 5);
    }
    if let Some(mode) = body.mode {
        updated.mode = mode;
    }

    // Resolve bound Bot (either newly assigned or current canonical Bot).
    let (bot_id, _bot) = if let Some(ref raw_agent_id) = body.agent_id {
        resolve_bound_bot(ctx, Some(raw_agent_id.as_str()))?
    } else {
        let current = updated.effective_agent_id().to_string();
        let found = ctx.store.get_agent(&current).map_err(ApiError::internal)?;
        (current, found)
    };
    updated.agent_id = Some(bot_id);

    // Clearing target_id / executor / workspace_path to "" restores dynamic
    // inheritance from the bound Bot and global defaults.
    if let Some(target_id) = body.target_id {
        updated.target_id = target_id.trim().to_string();
    }
    if let Some(executor) = body.executor {
        updated.executor = executor.trim().to_string();
    }
    if let Some(workspace_path) = body.workspace_path {
        updated.workspace_path = workspace_path.trim().to_string();
    }
    if let Some(delivery_channel_id) = body.delivery_channel_id {
        let normalized = delivery_channel_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        validate_cron_delivery_channel(ctx, normalized.as_deref())?;
        updated.delivery_channel_id = normalized;
    }
    if let Some(delivery_target_id) = body.delivery_target_id {
        updated.delivery_target_id = delivery_target_id
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
    }
    if let Some(delivery_target_type) = body.delivery_target_type {
        updated.delivery_target_type = delivery_target_type
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
    }

    if schedule_changed || (!was_enabled && updated.enabled && updated.next_run_at <= now) {
        updated.next_run_at = compute_next_run_at(
            updated.schedule_kind,
            updated.interval_secs,
            updated.cron_expr.as_deref(),
            updated.run_at,
            &updated.timezone,
            now,
        )?;
    }

    updated.updated_at = now;
    Ok(updated)
}

fn validate_cron_delivery_channel(
    ctx: &AppContext,
    delivery_channel_id: Option<&str>,
) -> Result<(), ApiError> {
    let Some(cid) = delivery_channel_id.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(());
    };
    let Some(ch) = ctx.store.get_channel(cid).map_err(ApiError::internal)? else {
        return Err(ApiError::bad_request(format!(
            "delivery channel '{cid}' not found"
        )));
    };
    let caps = ch.kind.capabilities();
    if !caps.cron_delivery {
        return Err(ApiError::bad_request(format!(
            "channel '{}' ({}) does not support scheduled notifications: {}",
            ch.name,
            ch.kind.as_str(),
            caps.unsupported_delivery_reason(ch.kind)
        )));
    }
    Ok(())
}

async fn create_cron_job(
    State(ctx): State<AppContext>,
    Json(body): Json<CreateCronBody>,
) -> ApiResult<serde_json::Value> {
    let job = build_cron_job(&ctx, body)?;
    ctx.store.upsert_cron_job(&job).map_err(ApiError::internal)?;
    let event_target = (!job.target_id.is_empty()).then_some(job.target_id.as_str());
    let _ = ctx.events.emit(
        "cron.created",
        None,
        None,
        event_target,
        serde_json::json!({
            "job_id": job.id,
            "name": job.name,
            "agent_id": job.effective_agent_id(),
        }),
    );
    Ok(Json(serde_json::json!({ "ok": true, "job": job })))
}

async fn update_cron_job(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Json(body): Json<UpdateCronBody>,
) -> ApiResult<serde_json::Value> {
    let existing = ctx
        .store
        .get_cron_job(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("cron job '{id}' not found")))?;
    let updated = apply_cron_job_update(&ctx, existing, body)?;
    ctx.store
        .upsert_cron_job(&updated)
        .map_err(ApiError::internal)?;
    let event_target = (!updated.target_id.is_empty()).then_some(updated.target_id.as_str());
    let _ = ctx.events.emit(
        "cron.updated",
        None,
        None,
        event_target,
        serde_json::json!({
            "job_id": updated.id,
            "name": updated.name,
            "agent_id": updated.effective_agent_id(),
            "enabled": updated.enabled,
        }),
    );
    Ok(Json(serde_json::json!({ "ok": true, "job": updated })))
}

async fn list_cron_runs(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let job = ctx
        .store
        .get_cron_job(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("cron job '{id}' not found")))?;
    let runs = ctx
        .store
        .list_cron_runs(&job.id, 30)
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "runs": runs })))
}

async fn get_cron_run(
    State(ctx): State<AppContext>,
    Path(run_id): Path<i64>,
) -> ApiResult<serde_json::Value> {
    let run = ctx
        .store
        .get_cron_run(run_id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("cron run '{run_id}' not found")))?;
    Ok(Json(serde_json::json!({ "ok": true, "run": run })))
}

async fn run_cron_job_now(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let job = ctx
        .store
        .get_cron_job(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("cron job '{id}' not found")))?;
    let res = ctx
        .broker
        .execute_cron_job(
            &job,
            &ctx.adeck_daemon_bin,
            &ctx.bridge_control_socket,
            ctx.bridge_base_url.as_deref(),
        )
        .await
        .map_err(ApiError::internal)?;
    Ok(Json(serde_json::json!({ "ok": true, "run": res })))
}

async fn stop_cron_job(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let job = ctx
        .store
        .get_cron_job(&id)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("cron job '{id}' not found")))?;

    let mut session_ids: Vec<String> = ctx.broker.active_cron_session_ids(&job.id);
    if let Ok(runs) = ctx.store.list_cron_runs(&job.id, 10) {
        for run in runs {
            if run.status.eq_ignore_ascii_case("running")
                && let Some(sid) = run.session_id
                && !session_ids.contains(&sid)
            {
                session_ids.push(sid);
            }
        }
    }

    let mut any_stopped = false;
    for sid in &session_ids {
        let report = ctx.stop_session_execution(sid).await;
        if report.any_stopped() {
            any_stopped = true;
        }
    }

    // Reconcile stale "running" status when no live task remained in memory.
    if !any_stopped && job.last_status.as_deref().is_some_and(|s| s.eq_ignore_ascii_case("running")) {
        let _ = ctx.store.record_cron_run(
            &job.id,
            "canceled",
            Some("Stopped by user"),
            job.next_run_at,
            false,
        );
        if let Ok(runs) = ctx.store.list_cron_runs(&job.id, 10) {
            for run in runs {
                if run.status.eq_ignore_ascii_case("running") {
                    let _ = ctx.store.finish_cron_run(
                        run.id,
                        "canceled",
                        0,
                        None,
                        Some("Stopped by user"),
                    );
                }
            }
        }
        let _ = ctx.events.emit(
            "cron.finished",
            session_ids.first().map(String::as_str),
            None,
            Some(&job.target_id),
            serde_json::json!({
                "job_id": job.id,
                "status": "canceled",
            }),
        );
        any_stopped = true;
    }

    Ok(Json(serde_json::json!({
        "ok": true,
        "stopped": any_stopped,
        "session_ids": session_ids,
    })))
}

#[derive(Deserialize)]
struct ToggleCronBody {
    enabled: bool,
}

async fn toggle_cron_job(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
    Json(body): Json<ToggleCronBody>,
) -> ApiResult<serde_json::Value> {
    let job = ctx
        .store
        .toggle_cron_job(&id, body.enabled)
        .map_err(ApiError::internal)?
        .ok_or_else(|| ApiError::not_found(format!("cron job '{id}' not found")))?;
    let _ = ctx.events.emit(
        "cron.updated",
        None,
        None,
        Some(&job.target_id),
        serde_json::json!({
            "job_id": job.id,
            "name": job.name,
            "agent_id": job.effective_agent_id(),
            "enabled": job.enabled,
        }),
    );
    Ok(Json(serde_json::json!({ "ok": true, "job": job })))
}

async fn delete_cron_job(
    State(ctx): State<AppContext>,
    Path(id): Path<String>,
) -> ApiResult<serde_json::Value> {
    let deleted = ctx.store.delete_cron_job(&id).map_err(ApiError::internal)?;
    if deleted {
        let _ = ctx.events.emit(
            "cron.deleted",
            None,
            None,
            None,
            serde_json::json!({ "job_id": id }),
        );
    }
    Ok(Json(serde_json::json!({ "ok": true, "deleted": deleted })))
}

// -----------------------------------------------------------------------------
// Projected Bridge Endpoint (Coordinator CLI Agent -> Engine)
// -----------------------------------------------------------------------------

async fn invoke_bridge_tool(
    State(ctx): State<AppContext>,
    Path(tool): Path<String>,
    Json(args): Json<serde_json::Value>,
) -> ApiResult<serde_json::Value> {
    match tool.as_str() {
        "list_targets" => {
            let targets = ctx.store.list_targets().map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "targets": targets })))
        }
        "probe_target" => {
            let tid = args["target_id"]
                .as_str()
                .ok_or_else(|| ApiError::bad_request("target_id is required"))?;
            let target = ctx
                .store
                .get_target(tid)
                .map_err(ApiError::internal)?
                .ok_or_else(|| ApiError::not_found(format!("target '{tid}' not found")))?;
            let caps = ctx.injector.probe(&target).await.map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "capabilities": caps })))
        }
        "dispatch_agent" => {
            let req: DispatchRequest =
                serde_json::from_value(args).map_err(ApiError::bad_request_from_err)?;
            let disp = ctx.broker.dispatch(req).await.map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "dispatch": disp })))
        }
        "create_orchestration" => {
            let body: CreateProjectBody =
                serde_json::from_value(args).map_err(ApiError::bad_request_from_err)?;
            let snap = ctx
                .broker
                .create_orchestration(
                    &body.session_id,
                    &body.title,
                    &body.objective,
                    &body.workspace_path,
                    &body.tickets,
                    body.auto_start,
                )
                .await
                .map_err(ApiError::bad_request_from_err)?;
            Ok(Json(serde_json::json!({ "ok": true, "project": snap })))
        }
        "inspect_dispatch" => {
            let did = args["dispatch_id"]
                .as_str()
                .ok_or_else(|| ApiError::bad_request("dispatch_id is required"))?;
            let mut disp = ctx
                .store
                .get_dispatch(did)
                .map_err(ApiError::internal)?
                .ok_or_else(|| ApiError::not_found(format!("dispatch '{did}' not found")))?;
            if let Ok(tail) = ctx.broker.inspect_tail(did, 80).await
                && !tail.is_empty()
            {
                disp.tail_output = Some(tail);
            }
            Ok(Json(serde_json::json!({ "ok": true, "dispatch": disp })))
        }
        "steer_dispatch" => {
            let did = args["dispatch_id"]
                .as_str()
                .ok_or_else(|| ApiError::bad_request("dispatch_id is required"))?;
            let message = args["message"]
                .as_str()
                .ok_or_else(|| ApiError::bad_request("message is required"))?;
            let res = ctx
                .broker
                .steer(did, message)
                .await
                .map_err(ApiError::internal)?;
            Ok(Json(res))
        }
        "followup_dispatch" => {
            let did = args["dispatch_id"]
                .as_str()
                .ok_or_else(|| ApiError::bad_request("dispatch_id is required"))?;
            let prompt = args["prompt"]
                .as_str()
                .ok_or_else(|| ApiError::bad_request("prompt is required"))?;
            let disp = ctx
                .broker
                .followup(did, prompt)
                .await
                .map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "dispatch": disp })))
        }
        "stop_dispatch" => {
            let did = args["dispatch_id"]
                .as_str()
                .ok_or_else(|| ApiError::bad_request("dispatch_id is required"))?;
            let stopped = ctx.broker.stop(did).await.map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "stopped": stopped })))
        }
        "list_attentions" => {
            let open_only = args["open_only"].as_bool().unwrap_or(true);
            let items = ctx
                .store
                .list_attentions(open_only)
                .map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "attentions": items })))
        }
        "respond_attention" => {
            let aid = args["attention_id"]
                .as_str()
                .ok_or_else(|| ApiError::bad_request("attention_id is required"))?;
            let decision = args["decision"].as_str().unwrap_or("allow");
            let answer = args["answer"].as_str().unwrap_or(decision);
            let state = if decision == "deny" {
                AttentionState::Dismissed
            } else {
                AttentionState::Resolved
            };
            let updated = ctx
                .ingress
                .resolve_attention(
                    aid,
                    state,
                    serde_json::json!({"decision": decision, "answer": answer}),
                )
                .map_err(ApiError::internal)?
                .ok_or_else(|| ApiError::not_found(format!("attention '{aid}' not found")))?;
            Ok(Json(serde_json::json!({ "ok": true, "attention": updated })))
        }
        "list_sessions" => {
            let sessions = ctx
                .store
                .list_sessions(args["channel_id"].as_str(), 50)
                .map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "sessions": sessions })))
        }
        "list_agents" => {
            let agents = ctx.store.list_agents().map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "agents": agents })))
        }
        "cron_list_jobs" => {
            let jobs = match args["agent_id"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(agent_id) => ctx
                    .store
                    .list_cron_jobs_for_agent(agent_id)
                    .map_err(ApiError::internal)?,
                None => ctx.store.list_cron_jobs().map_err(ApiError::internal)?,
            };
            Ok(Json(serde_json::json!({ "ok": true, "jobs": jobs })))
        }
        "cron_manage" => {
            let action = args["action"].as_str().unwrap_or("list");
            match action {
                "list" => {
                    let jobs = match args["agent_id"]
                        .as_str()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        Some(agent_id) => ctx
                            .store
                            .list_cron_jobs_for_agent(agent_id)
                            .map_err(ApiError::internal)?,
                        None => ctx.store.list_cron_jobs().map_err(ApiError::internal)?,
                    };
                    Ok(Json(serde_json::json!({ "ok": true, "jobs": jobs })))
                }
                "add" => {
                    let body: CreateCronBody =
                        serde_json::from_value(args).map_err(ApiError::bad_request_from_err)?;
                    let job = build_cron_job(&ctx, body)?;
                    ctx.store.upsert_cron_job(&job).map_err(ApiError::internal)?;
                    let _ = ctx.events.emit(
                        "cron.created",
                        None,
                        None,
                        Some(&job.target_id),
                        serde_json::json!({
                            "job_id": job.id,
                            "name": job.name,
                            "agent_id": job.effective_agent_id(),
                        }),
                    );
                    Ok(Json(serde_json::json!({ "ok": true, "job": job })))
                }
                "update" => {
                    let jid = args["job_id"]
                        .as_str()
                        .or_else(|| args["id"].as_str())
                        .or_else(|| args["name"].as_str())
                        .ok_or_else(|| ApiError::bad_request("job_id or name is required"))?
                        .to_string();
                    let existing = ctx
                        .store
                        .get_cron_job(&jid)
                        .map_err(ApiError::internal)?
                        .ok_or_else(|| ApiError::not_found(format!("cron job '{jid}' not found")))?;
                    let body: UpdateCronBody =
                        serde_json::from_value(args).map_err(ApiError::bad_request_from_err)?;
                    let updated = apply_cron_job_update(&ctx, existing, body)?;
                    ctx.store
                        .upsert_cron_job(&updated)
                        .map_err(ApiError::internal)?;
                    let _ = ctx.events.emit(
                        "cron.updated",
                        None,
                        None,
                        Some(&updated.target_id),
                        serde_json::json!({
                            "job_id": updated.id,
                            "name": updated.name,
                            "agent_id": updated.effective_agent_id(),
                            "enabled": updated.enabled,
                        }),
                    );
                    Ok(Json(serde_json::json!({ "ok": true, "job": updated })))
                }
                "remove" | "delete" => {
                    let jid = args["job_id"]
                        .as_str()
                        .or_else(|| args["name"].as_str())
                        .ok_or_else(|| ApiError::bad_request("job_id or name is required"))?;
                    let deleted = ctx.store.delete_cron_job(jid).map_err(ApiError::internal)?;
                    if deleted {
                        let _ = ctx.events.emit(
                            "cron.deleted",
                            None,
                            None,
                            None,
                            serde_json::json!({ "job_id": jid }),
                        );
                    }
                    Ok(Json(serde_json::json!({ "ok": true, "deleted": deleted })))
                }
                "toggle" => {
                    let jid = args["job_id"]
                        .as_str()
                        .or_else(|| args["name"].as_str())
                        .ok_or_else(|| ApiError::bad_request("job_id or name is required"))?;
                    let enabled = args["enabled"].as_bool().unwrap_or(true);
                    let job = ctx
                        .store
                        .toggle_cron_job(jid, enabled)
                        .map_err(ApiError::internal)?
                        .ok_or_else(|| ApiError::not_found(format!("cron job '{jid}' not found")))?;
                    let _ = ctx.events.emit(
                        "cron.updated",
                        None,
                        None,
                        Some(&job.target_id),
                        serde_json::json!({
                            "job_id": job.id,
                            "name": job.name,
                            "agent_id": job.effective_agent_id(),
                            "enabled": job.enabled,
                        }),
                    );
                    Ok(Json(serde_json::json!({ "ok": true, "job": job })))
                }
                "run" => {
                    let jid = args["job_id"]
                        .as_str()
                        .or_else(|| args["name"].as_str())
                        .ok_or_else(|| ApiError::bad_request("job_id or name is required"))?;
                    let job = ctx
                        .store
                        .get_cron_job(jid)
                        .map_err(ApiError::internal)?
                        .ok_or_else(|| ApiError::not_found(format!("cron job '{jid}' not found")))?;
                    let res = ctx
                        .broker
                        .execute_cron_job(
                            &job,
                            &ctx.adeck_daemon_bin,
                            &ctx.bridge_control_socket,
                            ctx.bridge_base_url.as_deref(),
                        )
                        .await
                        .map_err(ApiError::internal)?;
                    Ok(Json(serde_json::json!({ "ok": true, "run": res })))
                }
                "stop" => {
                    let jid = args["job_id"]
                        .as_str()
                        .or_else(|| args["name"].as_str())
                        .ok_or_else(|| ApiError::bad_request("job_id or name is required"))?
                        .to_string();
                    stop_cron_job(State(ctx), Path(jid)).await
                }
                other => Err(ApiError::bad_request(format!(
                    "unknown cron_manage action '{other}'"
                ))),
            }
        }
        "cron_list_runs" => {
            let jid = args["job_id"]
                .as_str()
                .or_else(|| args["name"].as_str())
                .ok_or_else(|| ApiError::bad_request("job_id is required"))?;
            let job = ctx
                .store
                .get_cron_job(jid)
                .map_err(ApiError::internal)?
                .ok_or_else(|| ApiError::not_found(format!("cron job '{jid}' not found")))?;
            let limit = args["limit"].as_u64().unwrap_or(20) as usize;
            let runs = ctx
                .store
                .list_cron_runs(&job.id, limit)
                .map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "runs": runs })))
        }
        "cron_get_run" => {
            let run_id = args["run_id"]
                .as_i64()
                .ok_or_else(|| ApiError::bad_request("run_id (integer) is required"))?;
            let run = ctx
                .store
                .get_cron_run(run_id)
                .map_err(ApiError::internal)?
                .ok_or_else(|| ApiError::not_found(format!("cron run '{run_id}' not found")))?;
            Ok(Json(serde_json::json!({ "ok": true, "run": run })))
        }
        "memory_add" | "memory_propose" => {
            let scope = args["scope"].as_str().unwrap_or("global");
            let agent_id = args["agent_id"].as_str().filter(|s| !s.trim().is_empty());
            let layer = args["layer"].as_str().unwrap_or("context");
            let status = if tool == "memory_propose" {
                "proposed"
            } else {
                args["status"].as_str().unwrap_or("active")
            };
            let summary = args["summary"].as_str().unwrap_or("");
            let content = args["content"].as_str().unwrap_or(summary);
            if summary.trim().is_empty() && content.trim().is_empty() {
                return Err(ApiError::bad_request("summary or content is required"));
            }
            let sum_final = if summary.trim().is_empty() {
                content.chars().take(120).collect::<String>()
            } else {
                summary.to_string()
            };
            let mem = ctx
                .store
                .add_memory_full(
                    scope,
                    agent_id,
                    layer,
                    status,
                    &sum_final,
                    content,
                    &[],
                    args["source_agent"].as_str(),
                    None,
                    args["source_session_id"].as_str(),
                    args["pinned"].as_bool().unwrap_or(false),
                )
                .map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "memory": mem })))
        }
        "memory_search" => {
            let query = args["query"].as_str().unwrap_or("");
            let agent_id = args["agent_id"].as_str().filter(|s| !s.trim().is_empty());
            let limit = args["limit"].as_u64().unwrap_or(10) as usize;
            let memories = ctx
                .store
                .search_memories(query, agent_id, limit)
                .map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "memories": memories })))
        }
        "memory_remove" => {
            let mid = args["id"]
                .as_str()
                .ok_or_else(|| ApiError::bad_request("id is required"))?;
            let deleted = ctx.store.delete_memory(mid).map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "deleted": deleted })))
        }
        "session_search" => {
            let query = args["query"]
                .as_str()
                .ok_or_else(|| ApiError::bad_request("query is required"))?;
            let limit = args["limit"].as_u64().unwrap_or(10) as usize;
            let hits = ctx
                .store
                .search_sessions(query, limit)
                .map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "hits": hits })))
        }
        "bot_list_channels" => {
            let channels = ctx.store.list_channels().map_err(ApiError::internal)?;
            Ok(Json(serde_json::json!({ "ok": true, "channels": channels })))
        }
        "bot_send" => {
            let ch = args["channel_id"]
                .as_str()
                .ok_or_else(|| ApiError::bad_request("channel_id is required"))?;
            let text = args["text"]
                .as_str()
                .ok_or_else(|| ApiError::bad_request("text is required"))?;
            let res = ctx
                .channels
                .send_bot_message(
                    ch,
                    args["target_id"].as_str(),
                    args["target_type"].as_str(),
                    text,
                )
                .await
                .map_err(ApiError::bad_request_from_err)?;
            Ok(Json(res))
        }
        "delegate_to_bot" | "bot_delegate" => {
            const MAX_DELEGATION_DEPTH: u64 = 2;

            let raw_bot = args["bot_id"]
                .as_str()
                .or_else(|| args["agent_id"].as_str())
                .or_else(|| args["bot"].as_str())
                .map(str::trim)
                .map(|s| s.strip_prefix('@').unwrap_or(s).trim())
                .filter(|s| !s.is_empty())
                .ok_or_else(|| ApiError::bad_request("bot_id is required"))?;

            let prompt = args["prompt"]
                .as_str()
                .or_else(|| args["task"].as_str())
                .or_else(|| args["message"].as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| ApiError::bad_request("prompt is required"))?
                .to_string();

            let target_bot = ctx
                .store
                .get_agent(raw_bot)
                .map_err(ApiError::internal)?
                .ok_or_else(|| ApiError::not_found(format!("bot '{raw_bot}' not found")))?;
            if !target_bot.enabled {
                return Err(ApiError::bad_request(format!(
                    "bot '{}' is disabled",
                    target_bot.id
                )));
            }

            let caller_session_id = args["session_id"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string);
            let caller_session = match caller_session_id.as_deref() {
                Some(sid) => ctx.store.get_session(sid).map_err(ApiError::internal)?,
                None => None,
            };
            let caller_agent_id = caller_session
                .as_ref()
                .and_then(|s| s.agent_id.clone());
            if caller_agent_id
                .as_deref()
                .is_some_and(|id| id.eq_ignore_ascii_case(&target_bot.id))
            {
                return Err(ApiError::bad_request(format!(
                    "bot '{}' cannot delegate to itself",
                    target_bot.id
                )));
            }
            let caller_depth = caller_session
                .as_ref()
                .and_then(|s| s.reply_target.get("delegation_depth"))
                .and_then(|v| v.as_u64())
                .unwrap_or(0);
            if caller_depth >= MAX_DELEGATION_DEPTH {
                return Err(ApiError::bad_request(format!(
                    "bot delegation depth limit ({MAX_DELEGATION_DEPTH}) reached; complete the task directly"
                )));
            }

            let bot_root_dir = ctx.config.bot_root_dir();
            let effective_workspace = args["workspace_path"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(ToString::to_string)
                .or_else(|| {
                    target_bot
                        .default_workspace
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(ToString::to_string)
                })
                .or_else(|| {
                    // Inherit the caller session's workspace only when it points
                    // at a real repository/directory outside Adeck's private
                    // per-bot scratch root.
                    caller_session
                        .as_ref()
                        .and_then(|s| s.default_workspace.as_deref())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .filter(|ws| !std::path::Path::new(ws).starts_with(&bot_root_dir))
                        .map(ToString::to_string)
                });

            let new_session = args["new_session"].as_bool().unwrap_or(false);
            let explicit_target_sid = args["target_session_id"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty());

            let target_session = if let Some(tid) = explicit_target_sid {
                let sess = ctx
                    .store
                    .get_session(tid)
                    .map_err(ApiError::internal)?
                    .ok_or_else(|| ApiError::not_found(format!("target session '{tid}' not found")))?;
                if sess.agent_id.as_deref() != Some(target_bot.id.as_str()) {
                    let _ = ctx.store.set_session_agent(&sess.id, Some(&target_bot.id));
                }
                sess
            } else {
                let session_key = if !new_session
                    && let Some(ref csid) = caller_session_id
                {
                    format!("delegate:{csid}:{}", target_bot.id)
                } else {
                    format!("delegate:{}:{}", target_bot.id, Uuid::new_v4().simple())
                };
                let title = args["title"]
                    .as_str()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string)
                    .unwrap_or_else(|| {
                        let snippet: String = prompt
                            .lines()
                            .next()
                            .unwrap_or("")
                            .trim()
                            .chars()
                            .take(56)
                            .collect();
                        if snippet.is_empty() {
                            format!("Delegated to {}", target_bot.title)
                        } else {
                            format!("Delegated: {snippet}")
                        }
                    });
                let reply_target = serde_json::json!({
                    "source": "bot_delegation",
                    "delegated_from_session_id": caller_session_id,
                    "delegated_from_agent_id": caller_agent_id,
                    "delegation_depth": caller_depth + 1,
                });
                let (sess, _) = ctx
                    .store
                    .resolve_or_create_session(
                        &session_key,
                        &[],
                        None,
                        ChannelKind::Cli,
                        &reply_target,
                        Some(&title),
                        target_bot.default_target_id.as_deref(),
                        effective_workspace.as_deref(),
                        None,
                    )
                    .map_err(ApiError::internal)?;
                let _ = ctx.store.set_session_agent(&sess.id, Some(&target_bot.id));
                sess
            };

            let user_meta = serde_json::json!({
                "source": "bot_delegation",
                "from_session_id": caller_session_id,
                "from_agent_id": caller_agent_id,
                "target_bot_id": target_bot.id,
            });
            ctx.store
                .append_message(&target_session.id, None, "user", &prompt, &user_meta)
                .map_err(ApiError::internal)?;

            let _ = ctx.events.emit(
                "bot.delegated",
                Some(&target_session.id),
                None,
                target_bot.default_target_id.as_deref(),
                serde_json::json!({
                    "from_session_id": caller_session_id,
                    "from_agent_id": caller_agent_id,
                    "to_bot_id": target_bot.id,
                    "target_session_id": target_session.id,
                }),
            );

            // Leave coordinator_cli / model / reasoning_effort / permission_mode
            // unset so ExecutionBroker strictly resolves the target Bot's own
            // assigned executor, model, reasoning effort, and persona.
            let turn_req = CoordinatorTurnRequest {
                session_id: target_session.id.clone(),
                prompt,
                agent_id: Some(target_bot.id.clone()),
                coordinator_cli: None,
                model: None,
                reasoning_effort: None,
                permission_mode: None,
                workspace_path: effective_workspace,
                bridge_control_socket: ctx.bridge_control_socket.clone(),
                bridge_base_url: ctx.bridge_base_url.clone(),
                adeck_daemon_bin: ctx.adeck_daemon_bin.clone(),
            };

            let wait = args["wait"].as_bool().unwrap_or(true);
            if !wait {
                let ctx_bg = ctx.clone();
                let target_sid_bg = target_session.id.clone();
                tokio::spawn(async move {
                    match ctx_bg.broker.run_coordinator_turn(turn_req).await {
                        Ok(res) => {
                            let mut assistant_meta = serde_json::json!({
                                "source": "bot_delegation",
                                "coordinator_cli": res.coordinator_cli,
                                "exit_code": res.exit_code,
                            });
                            if !res.activities.is_empty() {
                                assistant_meta["activities"] = serde_json::json!(&res.activities);
                            }
                            if let Some(ref usage) = res.usage {
                                assistant_meta["usage"] = serde_json::json!(usage);
                            }
                            let _ = ctx_bg.store.append_message(
                                &target_sid_bg,
                                None,
                                "assistant",
                                &res.reply,
                                &assistant_meta,
                            );
                        }
                        Err(err) => {
                            let _ = ctx_bg.store.append_message(
                                &target_sid_bg,
                                None,
                                "assistant",
                                &format!("Delegated turn failed: {err}"),
                                &serde_json::json!({
                                    "source": "bot_delegation",
                                    "error": err.to_string(),
                                }),
                            );
                        }
                    }
                });
                return Ok(Json(serde_json::json!({
                    "ok": true,
                    "status": "submitted",
                    "bot_id": target_bot.id,
                    "bot_title": target_bot.title,
                    "session_id": target_session.id,
                })));
            }

            let res = ctx
                .broker
                .run_coordinator_turn(turn_req)
                .await
                .map_err(ApiError::internal)?;

            let mut assistant_meta = serde_json::json!({
                "source": "bot_delegation",
                "coordinator_cli": res.coordinator_cli,
                "exit_code": res.exit_code,
            });
            if !res.activities.is_empty() {
                assistant_meta["activities"] = serde_json::json!(&res.activities);
            }
            if let Some(ref usage) = res.usage {
                assistant_meta["usage"] = serde_json::json!(usage);
            }
            let _ = ctx.store.append_message(
                &target_session.id,
                None,
                "assistant",
                &res.reply,
                &assistant_meta,
            );

            Ok(Json(serde_json::json!({
                "ok": true,
                "status": "completed",
                "bot_id": target_bot.id,
                "bot_title": target_bot.title,
                "session_id": target_session.id,
                "coordinator_cli": res.coordinator_cli,
                "exit_code": res.exit_code,
                "reply": res.reply,
                "activities": res.activities,
                "usage": res.usage,
            })))
        }
        _ => Err(ApiError::bad_request(format!("unknown bridge tool '{tool}'"))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use adeck_daemon_core::EngineConfig;
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn http_api_health_session_and_bridge_roundtrip() {
        let tmp = std::env::temp_dir().join(format!("sa-api-{}", Uuid::new_v4().simple()));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let ctx = AppContext::initialize(cfg).unwrap();
        let app = build_router(ctx.clone());

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let client = reqwest::Client::new();
        let base = format!("http://{addr}");

        let health: serde_json::Value = client
            .get(format!("{base}/v1/health"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(health["ok"], true);
        assert_eq!(health["service"], "adeck-daemon");

        // Pure headless engine: GET / must NOT serve a standalone browser Web UI.
        let root_resp = client.get(format!("{base}/")).send().await.unwrap();
        assert_eq!(root_resp.status(), StatusCode::NOT_FOUND);

        // Runtime config endpoint for CLI & Adeck Mac client.
        let cfg_resp: serde_json::Value = client
            .get(format!("{base}/v1/config"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(cfg_resp["ok"], true);
        assert_eq!(cfg_resp["config"]["default_coordinator_cli"], "claude");

        // Logical Agents seeded from default-bots.json (ONLY assistant & coder) with structured delegation_rules.
        let agents: serde_json::Value = client
            .get(format!("{base}/v1/agents"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let seeded_agents = agents["agents"].as_array().unwrap();
        assert_eq!(seeded_agents.len(), 2);
        let seeded_ids: Vec<&str> = seeded_agents
            .iter()
            .filter_map(|a| a["id"].as_str())
            .collect();
        assert_eq!(seeded_ids, vec!["assistant", "coder"]);
        let assistant_rules = seeded_agents[0]["delegation_rules"].as_array().unwrap();
        assert_eq!(assistant_rules.len(), 1);
        assert_eq!(assistant_rules[0]["target_bot_id"], "coder");
        assert_eq!(assistant_rules[0]["enabled"], true);

        // Active default-bots.json config is inspectable via REST API.
        let default_cfg_resp: serde_json::Value = client
            .get(format!("{base}/v1/agents/default-config"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(default_cfg_resp["ok"], true);
        assert_eq!(default_cfg_resp["config"]["bots"].as_array().unwrap().len(), 2);

        // Recommended models endpoint returns config-driven user-aware plan.
        let rec_resp: serde_json::Value = client
            .get(format!("{base}/v1/agents/recommended-models"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(rec_resp["ok"], true);
        assert!(rec_resp["plan"]["assignments"].is_object());

        // Inter-bot delegation guardrails: rejects self-delegation & unknown bot,
        // and accepts async delegation from assistant session to coder.
        let (assistant_sess, _) = ctx
            .store
            .resolve_or_create_session(
                "cli:assistant-delegate-test",
                &[],
                None,
                ChannelKind::Cli,
                &serde_json::json!({}),
                Some("Assistant Chat"),
                Some("local"),
                Some("/tmp"),
                None,
            )
            .unwrap();
        let _ = ctx
            .store
            .set_session_agent(&assistant_sess.id, Some("assistant"));

        let self_delegate_status = client
            .post(format!("{base}/v1/bridge/delegate_to_bot"))
            .json(&serde_json::json!({
                "bot_id": "assistant",
                "prompt": "loop test",
                "session_id": assistant_sess.id,
                "wait": false
            }))
            .send()
            .await
            .unwrap()
            .status();
        assert_eq!(self_delegate_status, reqwest::StatusCode::BAD_REQUEST);

        let missing_bot_status = client
            .post(format!("{base}/v1/bridge/delegate_to_bot"))
            .json(&serde_json::json!({
                "bot_id": "nonexistent-bot",
                "prompt": "hello",
                "wait": false
            }))
            .send()
            .await
            .unwrap()
            .status();
        assert_eq!(missing_bot_status, reqwest::StatusCode::NOT_FOUND);

        // Exercise async delegation & depth guard using an isolated test bot whose
        // executor points at a non-existent CLI so unit tests never spawn real CLIs.
        let dummy_coder: serde_json::Value = client
            .post(format!("{base}/v1/agents"))
            .json(&serde_json::json!({
                "name": "test-coder",
                "title": "Test Coder",
                "default_executor": "__nonexistent_test_cli__"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(dummy_coder["ok"], true);

        let delegate_resp: serde_json::Value = client
            .post(format!("{base}/v1/bridge/delegate_to_bot"))
            .json(&serde_json::json!({
                "bot_id": "@test-coder",
                "prompt": "Fix the unit test in src/lib.rs",
                "session_id": assistant_sess.id,
                "wait": false
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(delegate_resp["ok"], true);
        assert_eq!(delegate_resp["status"], "submitted");
        assert_eq!(delegate_resp["bot_id"], "test-coder");
        let delegated_sid = delegate_resp["session_id"].as_str().unwrap();
        let delegated_sess = ctx.store.get_session(delegated_sid).unwrap().unwrap();
        assert_eq!(delegated_sess.agent_id.as_deref(), Some("test-coder"));
        assert_eq!(delegated_sess.reply_target["delegation_depth"], 1);

        // Depth-2 session must be blocked from delegating further.
        let (depth2_sess, _) = ctx
            .store
            .resolve_or_create_session(
                "delegate:depth2-guard-test",
                &[],
                None,
                ChannelKind::Cli,
                &serde_json::json!({ "delegation_depth": 2 }),
                Some("Depth 2"),
                Some("local"),
                Some("/tmp"),
                None,
            )
            .unwrap();
        let _ = ctx
            .store
            .set_session_agent(&depth2_sess.id, Some("test-coder"));
        let depth_limit_status = client
            .post(format!("{base}/v1/bridge/delegate_to_bot"))
            .json(&serde_json::json!({
                "bot_id": "assistant",
                "prompt": "bounce back",
                "session_id": depth2_sess.id,
                "wait": false
            }))
            .send()
            .await
            .unwrap()
            .status();
        assert_eq!(depth_limit_status, reqwest::StatusCode::BAD_REQUEST);

        let _ = client
            .delete(format!("{base}/v1/agents/test-coder"))
            .send()
            .await
            .unwrap();

        // Long-term memory & FTS5 search via REST and Bridge.
        let mem_resp: serde_json::Value = client
            .post(format!("{base}/v1/bridge/memory_add"))
            .json(&serde_json::json!({
                "scope": "global",
                "layer": "preference",
                "summary": "Prefer concise Rust output",
                "content": "每日巡检结果请直接推送飞书群"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(mem_resp["ok"], true);

        let mem_search: serde_json::Value = client
            .post(format!("{base}/v1/bridge/memory_search"))
            .json(&serde_json::json!({ "query": "巡检" }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(mem_search["memories"].as_array().unwrap().len(), 1);

        // Create a custom "devops" Bot to exercise multi-bot cron filtering & reassignment.
        let devops_bot: serde_json::Value = client
            .post(format!("{base}/v1/agents"))
            .json(&serde_json::json!({
                "name": "devops",
                "title": "DevOps",
                "description": "Custom ops bot"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(devops_bot["ok"], true);

        // Cron v2 5-field expression creation, Bot filtering, update, and Bot reassignment.
        let cron_resp: serde_json::Value = client
            .post(format!("{base}/v1/cron"))
            .json(&serde_json::json!({
                "name": "weekday-9am",
                "schedule_kind": "cron",
                "cron_expr": "0 9 * * 1-5",
                "timezone": "Asia/Shanghai",
                "agent_id": "devops",
                "prompt": "Check system status"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(cron_resp["ok"], true);
        assert_eq!(cron_resp["job"]["schedule_kind"], "cron");
        assert_eq!(cron_resp["job"]["mode"], "coordinator");
        assert_eq!(cron_resp["job"]["agent_id"], "devops");
        let cron_id = cron_resp["job"]["id"].as_str().unwrap().to_string();

        // Filter cron jobs by bound Bot id.
        let devops_jobs: serde_json::Value = client
            .get(format!("{base}/v1/cron?agent_id=devops"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(devops_jobs["jobs"].as_array().unwrap().len(), 1);
        let coder_jobs: serde_json::Value = client
            .get(format!("{base}/v1/cron?agent_id=coder"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(coder_jobs["jobs"].as_array().unwrap().len(), 0);

        // Update cron job schedule & reassign to another Bot via PUT /v1/cron/{id}.
        let updated_cron: serde_json::Value = client
            .put(format!("{base}/v1/cron/{cron_id}"))
            .json(&serde_json::json!({
                "name": "weekday-10am",
                "cron_expr": "0 10 * * 1-5",
                "agent_id": "coder"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(updated_cron["ok"], true);
        assert_eq!(updated_cron["job"]["name"], "weekday-10am");
        assert_eq!(updated_cron["job"]["agent_id"], "coder");
        assert_eq!(updated_cron["job"]["cron_expr"], "0 10 * * 1-5");

        // Reassigning back to devops so subsequent assertions see 1 job cleanly.
        let _ = client
            .patch(format!("{base}/v1/cron/{cron_id}"))
            .json(&serde_json::json!({ "agent_id": "devops" }))
            .send()
            .await
            .unwrap();

        let bridge_cron: serde_json::Value = client
            .post(format!("{base}/v1/bridge/cron_list_jobs"))
            .json(&serde_json::json!({ "agent_id": "devops" }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(bridge_cron["jobs"].as_array().unwrap().len(), 1);

        // Deleting a custom Bot reassigns its bound cron jobs back to "assistant".
        let custom_bot: serde_json::Value = client
            .post(format!("{base}/v1/agents"))
            .json(&serde_json::json!({
                "name": "ops-temp-bot",
                "title": "Ops Temp Bot",
                "default_executor": "codex",
                "default_workspace": "/var/tmp"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(custom_bot["ok"], true);
        let temp_cron: serde_json::Value = client
            .post(format!("{base}/v1/cron"))
            .json(&serde_json::json!({
                "name": "temp-bot-job",
                "interval_secs": 300,
                "agent_id": "ops-temp-bot",
                "prompt": "Report status"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(temp_cron["ok"], true);
        // Omitting executor / workspace_path stores "" so the job dynamically
        // inherits its bound Bot's current defaults instead of freezing a snapshot.
        assert_eq!(temp_cron["job"]["executor"], "");
        assert_eq!(temp_cron["job"]["workspace_path"], "");
        let temp_cron_id = temp_cron["job"]["id"].as_str().unwrap().to_string();

        // Setting an explicit executor override and then clearing it back to ""
        // cleanly restores dynamic inheritance.
        let overridden_cron: serde_json::Value = client
            .patch(format!("{base}/v1/cron/{temp_cron_id}"))
            .json(&serde_json::json!({
                "executor": "claude",
                "workspace_path": "/var/tmp/custom"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(overridden_cron["job"]["executor"], "claude");
        assert_eq!(overridden_cron["job"]["workspace_path"], "/var/tmp/custom");

        let cleared_cron: serde_json::Value = client
            .patch(format!("{base}/v1/cron/{temp_cron_id}"))
            .json(&serde_json::json!({
                "executor": "",
                "workspace_path": ""
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(cleared_cron["job"]["executor"], "");
        assert_eq!(cleared_cron["job"]["workspace_path"], "");

        let del_bot: serde_json::Value = client
            .delete(format!("{base}/v1/agents/ops-temp-bot"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(del_bot["deleted"], true);
        let reassigned: serde_json::Value = client
            .get(format!("{base}/v1/cron/{temp_cron_id}"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(reassigned["job"]["agent_id"], "assistant");
        let _ = client
            .delete(format!("{base}/v1/cron/{temp_cron_id}"))
            .send()
            .await
            .unwrap();

        // Create an isolated Mac session with an agent and test session search.
        let sess_resp: serde_json::Value = client
            .post(format!("{base}/v1/sessions"))
            .json(&serde_json::json!({
                "title": "API test session",
                "agent_id": "coder",
                "channel_kind": "mac_client"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(sess_resp["ok"], true);
        assert_eq!(sess_resp["created"], true);
        assert_eq!(sess_resp["session"]["agent_id"], "coder");

        let sid = sess_resp["session"]["id"].as_str().unwrap();
        ctx.store
            .append_message(sid, None, "user", "Deploy rust backend to devbox", &serde_json::json!({}))
            .unwrap();
        let sess_search: serde_json::Value = client
            .get(format!("{base}/v1/sessions/search?q=devbox"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(sess_search["hits"].as_array().unwrap().len(), 1);

        // Export portable AI asset snapshot & verify idempotent import.
        let snap_resp: serde_json::Value = client
            .get(format!("{base}/v1/sync/snapshot"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(snap_resp["ok"], true);
        assert_eq!(snap_resp["snapshot"]["schema_version"], 1);
        assert!(snap_resp["snapshot"]["agents"].as_array().unwrap().len() >= 3);
        assert_eq!(snap_resp["snapshot"]["memories"].as_array().unwrap().len(), 1);
        assert_eq!(snap_resp["snapshot"]["cron_jobs"].as_array().unwrap().len(), 1);

        let import_resp: serde_json::Value = client
            .post(format!("{base}/v1/sync/import"))
            .json(&snap_resp["snapshot"])
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(import_resp["ok"], true);
        assert_eq!(import_resp["imported"]["memories"], 0); // deduplicated

        // Call Projected Bridge list_targets.
        let bridge_resp: serde_json::Value = client
            .post(format!("{base}/v1/bridge/list_targets"))
            .json(&serde_json::json!({}))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(bridge_resp["ok"], true);
        assert!(bridge_resp["targets"].as_array().unwrap().len() >= 1);

        // Create and PATCH a Feishu CLI channel with bot metadata and disabled state.
        let ch_create: serde_json::Value = client
            .post(format!("{base}/v1/channels"))
            .json(&serde_json::json!({
                "name": "Adeck Feishu Bot",
                "kind": "feishu_cli",
                "enabled": false,
                "config": {
                    "cli_path": "/usr/local/bin/lark-cli",
                    "profile": "adeck-adeck-daemon-feishu",
                    "brand": "feishu",
                    "app_id": "cli_test123",
                    "bot_name": "Adeck Feishu Bot",
                    "group_enabled": true,
                    "group_mention_only": true
                }
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(ch_create["ok"], true);
        let ch_id = ch_create["channel"]["id"].as_str().unwrap();

        let ch_patch: serde_json::Value = client
            .patch(format!("{base}/v1/channels/{ch_id}"))
            .json(&serde_json::json!({
                "name": "Renamed Bot",
                "enabled": false,
                "config": {
                    "cli_path": "/opt/homebrew/bin/lark-cli",
                    "profile": "adeck-adeck-daemon-feishu",
                    "brand": "lark",
                    "app_id": "cli_test123",
                    "bot_name": "Renamed Bot",
                    "group_enabled": false,
                    "group_mention_only": true
                }
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(ch_patch["ok"], true);
        assert_eq!(ch_patch["channel"]["name"], "Renamed Bot");
        assert_eq!(ch_patch["channel"]["status"], "disabled");
        assert_eq!(ch_patch["channel"]["config"]["bot_name"], "Renamed Bot");
        assert_eq!(ch_patch["channel"]["config"]["group_enabled"], false);

        server_task.abort();
        ctx.shutdown();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn uds_control_socket_and_config_patch_roundtrip() {
        let tmp = std::env::temp_dir().join(format!("sa-uds-{}", &Uuid::new_v4().simple().to_string()[..8]));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        assert!(cfg.http_bind.is_none());
        let ctx = AppContext::initialize(cfg.clone()).unwrap();
        let app = build_uds_router(ctx.clone());

        let uds_listener = tokio::net::UnixListener::bind(&cfg.control_socket_path).unwrap();
        let server_task = tokio::spawn(async move {
            axum::serve(uds_listener, app).await.unwrap();
        });

        let client = reqwest::Client::builder()
            .unix_socket(cfg.control_socket_path.clone())
            .build()
            .unwrap();

        // Verify /v1/cloud/session is served over the local UDS socket.
        let unauth_session: serde_json::Value = client
            .get("http://localhost/v1/cloud/session")
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(unauth_session["ok"], true);
        assert_eq!(unauth_session["authenticated"], false);

        // In open-source builds (NoopCloudExtension), /v1/cloud/configure is not mounted,
        // while /v1/hub/overview is always available.
        let configure_status = client
            .post("http://localhost/v1/cloud/configure")
            .json(&serde_json::json!({}))
            .send()
            .await
            .unwrap()
            .status();
        assert_eq!(configure_status, reqwest::StatusCode::NOT_FOUND);

        let hub_overview: serde_json::Value = client
            .get("http://localhost/v1/hub/overview")
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(hub_overview["ok"], true);
        assert_eq!(hub_overview["overview"]["cloud_capabilities"]["available"], false);

        // Verify /v1/cloud/session is NOT exposed on the TCP router.
        let tcp_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let tcp_addr = tcp_listener.local_addr().unwrap();
        let tcp_app = build_router(ctx.clone());
        let tcp_task = tokio::spawn(async move {
            axum::serve(tcp_listener, tcp_app).await.unwrap();
        });
        let tcp_status = reqwest::Client::new()
            .get(format!("http://{tcp_addr}/v1/cloud/session"))
            .send()
            .await
            .unwrap()
            .status();
        assert_eq!(tcp_status, StatusCode::NOT_FOUND);
        tcp_task.abort();

        let health: serde_json::Value = client
            .get("http://localhost/v1/health")
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(health["ok"], true);
        assert!(health["http_bind"].is_null());
        assert_eq!(health["permission_policy"], "ask");
        assert_eq!(health["turn_timeout_minutes"], 30);
        assert_eq!(health["runtime_home_auto_cleanup_enabled"], false);
        assert_eq!(health["runtime_home_ttl_days"], 7);
        assert_eq!(
            health["default_workspace"],
            cfg.default_workspace_dir().to_string_lossy().as_ref()
        );

        let patched: serde_json::Value = client
            .patch("http://localhost/v1/config")
            .json(&serde_json::json!({
                "default_coordinator_cli": "agy",
                "default_model": "gemini-4-neon",
                "default_reasoning_effort": "xhigh",
                "default_permission_mode": "fullAccess",
                "default_workspace": tmp.join("custom-ws").to_string_lossy(),
                "permission_policy": "auto_allow_read",
                "turn_timeout_minutes": 0,
                "runtime_home_auto_cleanup_enabled": true,
                "runtime_home_ttl_days": 14
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(patched["ok"], true);
        assert_eq!(patched["config"]["default_coordinator_cli"], "agy");
        assert_eq!(patched["config"]["default_model"], "gemini-4-neon");
        assert_eq!(patched["config"]["default_reasoning_effort"], "xhigh");
        assert_eq!(patched["config"]["default_permission_mode"], "fullAccess");
        assert_eq!(patched["config"]["permission_policy"], "auto_allow_read");
        assert_eq!(patched["config"]["turn_timeout_minutes"], 0);
        assert_eq!(patched["config"]["runtime_home_auto_cleanup_enabled"], true);
        assert_eq!(patched["config"]["runtime_home_ttl_days"], 14);

        // Verify disk usage & safe manual cleanup API.
        let idle_home = ctx
            .broker
            .runtime_homes()
            .materialize("cli:disk-test", "claude", "local")
            .unwrap();
        std::fs::write(idle_home.join("state").join("t.jsonl"), vec![b'x'; 512]).unwrap();
        std::fs::create_dir_all(cfg.logs_dir()).unwrap();
        std::fs::write(cfg.log_file_path(), vec![b'l'; 256]).unwrap();

        let usage_resp: serde_json::Value = client
            .get("http://localhost/v1/disk-usage")
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(usage_resp["ok"], true);
        assert!(usage_resp["usage"]["total_bytes"].as_u64().unwrap() >= 768);
        assert_eq!(
            usage_resp["usage"]["runtime_home_auto_cleanup_enabled"],
            true
        );

        let idle_digest = adeck_daemon_core::session_home_digest("cli:disk-test");
        let cleanup_resp: serde_json::Value = client
            .post("http://localhost/v1/disk-usage/cleanup")
            .json(&serde_json::json!({
                "targets": [
                    { "category": "runtime_homes", "id": idle_digest },
                    { "category": "logs", "id": "daemon.log" },
                    { "category": "database", "id": "state.db" },
                    { "category": "runtime_homes", "id": "../escape" }
                ]
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(cleanup_resp["ok"], true);
        assert_eq!(cleanup_resp["removed_count"], 2);
        assert!(cleanup_resp["freed_bytes"].as_u64().unwrap() >= 768);
        assert_eq!(cleanup_resp["skipped"].as_array().unwrap().len(), 2);
        assert!(!idle_home.exists());
        assert_eq!(std::fs::metadata(cfg.log_file_path()).unwrap().len(), 0);
        assert!(cfg.db_path().exists());
        assert_eq!(
            ctx.ingress.permission_policy(),
            adeck_daemon_core::PermissionPolicy::AutoAllowRead
        );
        assert_eq!(ctx.ingress.permission_mode().as_deref(), Some("fullAccess"));

        // Verify per-Bot default_reasoning_effort and default_permission_mode persist via /v1/agents.
        let saved_agent: serde_json::Value = client
            .post("http://localhost/v1/agents")
            .json(&serde_json::json!({
                "name": "researcher",
                "title": "Researcher",
                "default_executor": "agy",
                "default_model": "gemini-4-neon",
                "default_reasoning_effort": "high",
                "default_permission_mode": "acceptEdits"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(saved_agent["ok"], true);
        assert_eq!(saved_agent["agent"]["default_reasoning_effort"], "high");
        assert_eq!(saved_agent["agent"]["default_permission_mode"], "acceptEdits");

        // Upsert SSH target by stable RemoteHost ID + ingest unified hook status.
        let target_resp: serde_json::Value = client
            .post("http://localhost/v1/targets")
            .json(&serde_json::json!({
                "id": "remote-host-1",
                "name": "devbox",
                "host": "devbox_198.51.100.15",
                "inject_mode": "scoped",
                "auto_connect": false
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(target_resp["ok"], true);
        assert_eq!(target_resp["target"]["id"], "remote-host-1");

        let ingest_resp: serde_json::Value = client
            .post("http://localhost/v1/hooks/ingest")
            .json(&serde_json::json!({
                "event": "PreToolUse",
                "source": "claude",
                "cli_session_id": "sess-remote-1",
                "cwd": "/workspace/app",
                "target_id": "remote-host-1",
                "target_name": "devbox",
                "tool_name": "Bash"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(ingest_resp["ok"], true);
        assert_eq!(ingest_resp["session"]["status"], "running");

        let passive: serde_json::Value = client
            .get("http://localhost/v1/passive-sessions?target_id=remote-host-1")
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(passive["sessions"].as_array().unwrap().len(), 1);
        assert_eq!(passive["sessions"][0]["cli_session_id"], "sess-remote-1");

        server_task.abort();
        ctx.shutdown();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn debug_snapshot_rehydrates_coordinator_turns_and_filters_passive_events() {
        let tmp = std::env::temp_dir().join(format!(
            "sa-debug-snap-{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());

        // Seed persisted events into the Cache rotating event log before broker startup:
        // passive noise + a Feishu coordinator turn.
        {
            let events = adeck_daemon_runtime::EventBus::with_cache_dir(cfg.events_cache_dir());
            events
                .emit(
                    "passive_session.updated",
                    None,
                    None,
                    Some("local"),
                    serde_json::json!({"status": "running"}),
                )
                .unwrap();
            events
                .emit(
                    "hook.event",
                    None,
                    None,
                    Some("local"),
                    serde_json::json!({"tool_name": "Read"}),
                )
                .unwrap();
            events
                .emit(
                    "channel.inbound",
                    Some("sess-feishu-1"),
                    None,
                    Some("local"),
                    serde_json::json!({"channel_kind": "feishu_cli"}),
                )
                .unwrap();
            let turn_payload = serde_json::json!({
                "run_id": "run-feishu-1",
                "session_id": "sess-feishu-1",
                "session_key": "feishu:bot:p2p:chat1:root:m1",
                "session_title": "hi",
                "channel_kind": "feishu_cli",
                "channel_id": "ch-1",
                "agent_id": null,
                "coordinator_cli": "agy",
                "model": "gemini-4-neon-high",
                "workspace_path": "/tmp/ws",
                "pid": null,
                "resumed": false,
                "phase": "completed",
                "status_text": null,
                "prompt_preview": "hi",
                "last_error": null,
                "output_char_count": 28,
                "exit_code": 0,
                "started_at": "2026-12-18T11:16:37Z",
                "updated_at": "2026-12-18T11:16:46Z",
                "finished_at": "2026-12-18T11:16:46Z"
            });
            events
                .emit(
                    "turn.completed",
                    Some("sess-feishu-1"),
                    None,
                    Some("local"),
                    turn_payload,
                )
                .unwrap();

            // Verify latest_events returns tail chronologically.
            let tail = events.list_latest_events(2);
            assert_eq!(tail.len(), 2);
            assert_eq!(tail[0].event_type, "channel.inbound");
            assert_eq!(tail[1].event_type, "turn.completed");
        }

        // Also seed legacy SQLite `events` rows to verify startup prunes them cleanly.
        {
            let store = adeck_daemon_core::StateStore::open(&cfg.db_path()).unwrap();
            store
                .append_event(
                    "passive_session.updated",
                    None,
                    None,
                    Some("local"),
                    serde_json::json!({"legacy": true}),
                )
                .unwrap();
        }

        let ctx = AppContext::initialize(cfg.clone()).unwrap();
        // Legacy SQLite events rows must be pruned on startup and stay empty after new emits.
        assert!(ctx.store.list_latest_events(10).unwrap().is_empty());
        let _ = ctx.events.emit(
            "hook.event",
            None,
            None,
            Some("local"),
            serde_json::json!({"tool_name": "Bash"}),
        );
        assert!(ctx.store.list_latest_events(10).unwrap().is_empty());

        let app = build_router(ctx.clone());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        let base = format!("http://{addr}");
        let client = reqwest::Client::new();

        let snap: serde_json::Value = client
            .get(format!("{base}/v1/debug/snapshot"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(snap["ok"], true);
        let turns = snap["coordinator_turns"].as_array().unwrap();
        assert_eq!(turns.len(), 1);
        assert_eq!(turns[0]["run_id"], "run-feishu-1");
        assert_eq!(turns[0]["channel_kind"], "feishu_cli");
        assert_eq!(turns[0]["coordinator_cli"], "agy");
        assert_eq!(turns[0]["phase"], "completed");

        let events = snap["recent_events"].as_array().unwrap();
        assert_eq!(events.len(), 2);
        assert_eq!(events[0]["event_type"], "turn.completed");
        assert_eq!(events[1]["event_type"], "channel.inbound");

        // Verify Disk Usage surfaces the Cache rotating event log and Disk Cleanup can clear it.
        let usage: serde_json::Value = client
            .get(format!("{base}/v1/disk-usage"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let logs_cat = usage["usage"]["categories"]
            .as_array()
            .unwrap()
            .iter()
            .find(|c| c["id"] == "logs")
            .expect("logs category present");
        assert!(
            logs_cat["items"]
                .as_array()
                .unwrap()
                .iter()
                .any(|item| item["id"] == "events.log"),
            "expected events.log in logs disk usage category: {logs_cat}"
        );

        let cleaned: serde_json::Value = client
            .post(format!("{base}/v1/disk-usage/cleanup"))
            .json(&serde_json::json!({
                "targets": [{ "category": "logs", "id": "events.log" }]
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(cleaned["ok"], true);
        assert_eq!(cleaned["removed_count"], 1);
        assert!(cleaned["freed_bytes"].as_u64().unwrap_or(0) > 0);
        assert!(!cfg.events_cache_dir().join("events.log").exists());

        // Subsequent emits recreate events.log cleanly after cache cleanup.
        let _ = ctx.events.emit(
            "hook.event",
            None,
            None,
            Some("local"),
            serde_json::json!({"tool_name": "Read"}),
        );
        assert!(cfg.events_cache_dir().join("events.log").exists());

        let turns_ep: serde_json::Value = client
            .get(format!("{base}/v1/coordinator/turns?session_id=sess-feishu-1"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(turns_ep["coordinator_turns"].as_array().unwrap().len(), 1);

        server_task.abort();
        ctx.shutdown();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn events_stream_skip_backlog_omits_historical_events_and_streams_live_only() {
        let tmp = std::env::temp_dir().join(format!(
            "sa-sse-skip-{}",
            &Uuid::new_v4().simple().to_string()[..8]
        ));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());

        let ctx = AppContext::initialize(cfg).unwrap();
        let _ = ctx.events.emit(
            "turn.started",
            Some("sess-old"),
            None,
            Some("local"),
            serde_json::json!({"session_id": "sess-old"}),
        );
        let _ = ctx.events.emit(
            "turn.stopped",
            Some("sess-old"),
            None,
            Some("local"),
            serde_json::json!({"session_id": "sess-old"}),
        );

        let app = build_router(ctx.clone());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let client = reqwest::Client::new();
        let mut resp = client
            .get(format!("http://{addr}/v1/events/stream?since_seq=0&skip_backlog=true"))
            .send()
            .await
            .unwrap();
        assert!(resp.status().is_success());

        let ctx_emit = ctx.clone();
        let emitter = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(60)).await;
            let _ = ctx_emit.events.emit(
                "turn.completed",
                Some("sess-live"),
                None,
                Some("local"),
                serde_json::json!({"session_id": "sess-live"}),
            );
        });

        let first_chunk = tokio::time::timeout(Duration::from_secs(3), resp.chunk())
            .await
            .expect("expected live SSE chunk")
            .expect("chunk ok")
            .expect("stream yielded bytes");
        let text = String::from_utf8_lossy(&first_chunk);
        assert!(
            text.contains("sess-live") && text.contains("turn.completed"),
            "expected live event first, got: {text}"
        );
        assert!(
            !text.contains("sess-old"),
            "historical backlog event leaked into skip_backlog stream: {text}"
        );

        let _ = emitter.await;
        server_task.abort();
        ctx.shutdown();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn create_session_allocates_isolated_bot_workspace_directories() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-daemon-bot-ws-api-{}",
            Uuid::new_v4().simple()
        ));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let ctx = AppContext::initialize(cfg.clone()).unwrap();
        let app = build_router(ctx.clone());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let client = reqwest::Client::new();
        let r1: serde_json::Value = client
            .post(format!("http://{addr}/v1/sessions"))
            .json(&serde_json::json!({ "agent_id": "assistant" }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let r2: serde_json::Value = client
            .post(format!("http://{addr}/v1/sessions"))
            .json(&serde_json::json!({ "agent_id": "assistant" }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();

        let ws1 = r1["session"]["default_workspace"].as_str().unwrap().to_string();
        let ws2 = r2["session"]["default_workspace"].as_str().unwrap().to_string();
        let bot_assistant = cfg.bot_root_dir().join("Assistant");
        assert!(std::path::Path::new(&ws1).starts_with(&bot_assistant));
        assert!(std::path::Path::new(&ws2).starts_with(&bot_assistant));
        assert_ne!(ws1, ws2);
        assert!(std::path::Path::new(&ws1).is_dir());
        assert!(std::path::Path::new(&ws2).is_dir());
        assert!(
            std::path::Path::new(&ws1)
                .file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("Session1-")
        );
        assert!(
            std::path::Path::new(&ws2)
                .file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("Session2-")
        );

        // Deleting an empty session cleans up its empty folder, while non-empty is preserved.
        let s1_id = r1["session"]["id"].as_str().unwrap();
        let s2_id = r2["session"]["id"].as_str().unwrap();
        std::fs::write(std::path::Path::new(&ws2).join("artifact.txt"), b"hello").unwrap();
        let _ = client
            .delete(format!("http://{addr}/v1/sessions/{s1_id}"))
            .send()
            .await
            .unwrap();
        let _ = client
            .delete(format!("http://{addr}/v1/sessions/{s2_id}"))
            .send()
            .await
            .unwrap();
        assert!(!std::path::Path::new(&ws1).exists());
        assert!(std::path::Path::new(&ws2).exists());

        server_task.abort();
        ctx.shutdown();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn health_exposes_binary_sha256_and_interrupted_turns_reconcile_once() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-daemon-interrupted-{}",
            Uuid::new_v4().simple()
        ));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());

        // Seed an orphaned running turn in SQLite as if a previous daemon crashed/restarted.
        let now_iso = Utc::now().to_rfc3339();
        {
            let ctx1 = AppContext::initialize(cfg.clone()).unwrap();
            let orphaned = adeck_daemon_runtime::CoordinatorTurnSnapshot {
                run_id: "run-orphan-1".into(),
                session_id: "sess-bot-1".into(),
                session_key: "desktop:bot-1".into(),
                session_title: "Bot Task".into(),
                channel_kind: "desktop".into(),
                channel_id: None,
                agent_id: Some("assistant".into()),
                coordinator_cli: "claude".into(),
                model: None,
                workspace_path: tmp.to_string_lossy().to_string(),
                pid: Some(99999),
                resumed: false,
                phase: adeck_daemon_runtime::CoordinatorTurnPhase::Running,
                interrupted_by_restart: false,
                status_text: Some("Working…".into()),
                prompt_preview: "Refactor billing module".into(),
                last_error: None,
                output_char_count: 42,
                exit_code: None,
                started_at: now_iso.clone(),
                updated_at: now_iso.clone(),
                finished_at: None,
            };
            let _ = ctx1.events.emit(
                "turn.started",
                Some("sess-bot-1"),
                None,
                Some("local"),
                serde_json::to_value(&orphaned).unwrap(),
            );
            ctx1.shutdown();
        }

        // Second daemon startup detects & reconciles the orphaned turn once.
        let ctx2 = AppContext::initialize(cfg.clone()).unwrap();
        let mut rx = ctx2.events.subscribe();
        ctx2.broker.reconcile_interrupted_coordinator_turns().await;

        let mut saw_stopped = false;
        let mut saw_interrupted = false;
        while let Ok(ev) = rx.try_recv() {
            if ev.event_type == "turn.stopped" {
                saw_stopped = true;
            }
            if ev.event_type == "turn.interrupted_by_restart" {
                saw_interrupted = true;
            }
        }
        assert!(saw_stopped, "reconcile should persist terminal turn.stopped");
        assert!(saw_interrupted, "reconcile should emit turn.interrupted_by_restart");

        let app = build_router(ctx2.clone());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let client = reqwest::Client::new();
        let health: serde_json::Value = client
            .get(format!("http://{addr}/v1/health"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(health["ok"], true);
        let sha = health["binary_sha256"].as_str().unwrap_or("");
        assert_eq!(sha.len(), 64, "expected 64-char hex sha256 in /v1/health");
        assert_eq!(health["interrupted_coordinator_turns"], 1);

        let listed: serde_json::Value = client
            .get(format!("http://{addr}/v1/coordinator/turns/interrupted"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let arr = listed["interrupted_turns"].as_array().unwrap();
        assert_eq!(arr.len(), 1);
        assert_eq!(arr[0]["run_id"], "run-orphan-1");
        assert_eq!(arr[0]["interrupted_by_restart"], true);

        // Dismiss clears it from the unresolved list.
        let dismissed: serde_json::Value = client
            .post(format!("http://{addr}/v1/coordinator/turns/run-orphan-1/dismiss"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(dismissed["dismissed"], true);
        assert!(ctx2.broker.list_interrupted_turns(None).is_empty());

        server_task.abort();
        ctx2.shutdown();

        // A third daemon startup must NOT re-emit the same interrupted turn.
        let ctx3 = AppContext::initialize(cfg).unwrap();
        assert!(ctx3.broker.list_interrupted_turns(None).is_empty());
        ctx3.shutdown();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn noop_cloud_extension_reports_unavailable() {
        use crate::cloud_ext::CloudExtension;
        let noop = crate::cloud_ext::NoopCloudExtension;
        assert!(!noop.is_available());
        assert_eq!(noop.status_json()["available"], false);
        assert!(noop.session_credentials().is_none());
    }

    #[tokio::test]
    async fn wechat_poll_qr_persists_credentials_and_emits_channel_updated() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};

        // Local mock WeChat iLink server returning "confirmed" with empty baseurl.
        let wx_listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let wx_addr = wx_listener.local_addr().unwrap();
        let wx_base = format!("http://{wx_addr}");
        let wx_task = tokio::spawn(async move {
            let Ok((mut stream, _)) = wx_listener.accept().await else {
                return;
            };
            let mut buf = vec![0u8; 4096];
            let _ = stream.read(&mut buf).await;
            let body = r#"{"ret":0,"status":"confirmed","bot_token":"tok-confirmed","ilink_bot_id":"bot1@im.bot","ilink_user_id":"user1@im.wechat","baseurl":""}"#;
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(resp.as_bytes()).await;
            let _ = stream.shutdown().await;
        });

        let tmp = std::env::temp_dir().join(format!(
            "adeck-daemon-wechat-poll-{}",
            Uuid::new_v4().simple()
        ));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let ctx = AppContext::initialize(cfg).unwrap();
        let mut rx = ctx.events.subscribe();

        let app = build_router(ctx.clone());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let client = reqwest::Client::new();
        let created: serde_json::Value = client
            .post(format!("http://{addr}/v1/channels"))
            .json(&serde_json::json!({
                "name": "Assistant · WeChat",
                "kind": "wechat_claw",
                "enabled": false,
                "config": {},
                "agent_id": "assistant"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let ch_id = created["channel"]["id"].as_str().unwrap().to_string();

        let polled: serde_json::Value = client
            .post(format!("http://{addr}/v1/channels/{ch_id}/wechat/poll-qr"))
            .json(&serde_json::json!({
                "base_url": wx_base,
                "qrcode": "qr-test-1"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(polled["ok"], true);
        assert_eq!(polled["poll"]["status"], "confirmed");

        let stored = ctx.store.get_channel(&ch_id).unwrap().unwrap();
        assert_eq!(stored.status, "connected");
        assert_eq!(stored.config["bot_token"], "tok-confirmed");
        assert_eq!(stored.config["account_id"], "bot1@im.bot");
        assert_eq!(stored.config["user_id"], "user1@im.wechat");
        assert_eq!(stored.config["base_url"], wx_base);

        let mut saw_connected_event = false;
        while let Ok(ev) = rx.try_recv() {
            if ev.event_type == "channel.updated"
                && ev.payload["channel_id"] == ch_id
                && ev.payload["status"] == "connected"
            {
                saw_connected_event = true;
            }
        }
        assert!(
            saw_connected_event,
            "expected channel.updated event with status=connected on QR confirmation"
        );

        server_task.abort();
        wx_task.abort();
        ctx.shutdown();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn stop_session_turn_and_cron_cancels_dispatches_and_dismisses_attentions() {
        let tmp = std::env::temp_dir().join(format!("sa-stop-{}", Uuid::new_v4().simple()));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let ctx = AppContext::initialize(cfg).unwrap();
        let app = build_router(ctx.clone());

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let client = reqwest::Client::new();
        let base = format!("http://{addr}");

        // 1. Create a session, spawn a sleeping local headless dispatch (with a child subshell),
        //    and open a blocking permission attention on the same session.
        let sess_resp: serde_json::Value = client
            .post(format!("{base}/v1/sessions"))
            .json(&serde_json::json!({
                "title": "Cron: Daily Check",
                "agent_id": "assistant",
                "channel_kind": "cli"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let sid = sess_resp["session"]["id"].as_str().unwrap().to_string();

        let disp = ctx
            .broker
            .dispatch(DispatchRequest {
                session_id: sid.clone(),
                project_id: None,
                ticket_id: None,
                target_id: "local".to_string(),
                executor: "claude".to_string(),
                model: None,
                reasoning_effort: None,
                permission_mode: None,
                surface: adeck_daemon_core::ExecutionSurface::Headless,
                workspace_path: tmp.to_string_lossy().to_string(),
                worktree_policy: adeck_daemon_core::WorktreePolicy::Never,
                prompt: "long running check".to_string(),
                resume_session_id: None,
                bypass_permissions: false,
                raw_command_override: Some(vec![
                    "/bin/sh".to_string(),
                    "-c".to_string(),
                    "sleep 30".to_string(),
                ]),
            })
            .await
            .unwrap();

        let att = ctx
            .store
            .create_attention(
                Some(&sid),
                Some(&disp.id),
                "local",
                adeck_daemon_core::AttentionKind::PermissionRequest,
                "Permission requested: Bash",
                "{\"command\":\"echo hi\"}",
                &[],
                &serde_json::json!({}),
            )
            .unwrap();

        // 2. Call POST /v1/sessions/{sid}/turns/stop and verify it stops BOTH the dispatch AND attention.
        let stop_resp: serde_json::Value = client
            .post(format!("{base}/v1/sessions/{sid}/turns/stop"))
            .json(&serde_json::json!({}))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(stop_resp["ok"], true);
        assert_eq!(stop_resp["stopped"], true);
        assert_eq!(stop_resp["report"]["stopped_dispatches"], 1);
        assert_eq!(stop_resp["report"]["dismissed_attentions"], 1);

        let updated_disp = ctx.store.get_dispatch(&disp.id).unwrap().unwrap();
        assert_eq!(updated_disp.state, adeck_daemon_core::DispatchState::Canceled);

        let open_attentions = ctx.store.list_attentions(true).unwrap();
        assert!(
            open_attentions.iter().all(|a| a.id != att.id),
            "expected permission attention to be dismissed on stop"
        );

        // 3. Create a Cron job marked "running" with an active run row and stop it via POST /v1/cron/{id}/stop.
        let cron_resp: serde_json::Value = client
            .post(format!("{base}/v1/cron"))
            .json(&serde_json::json!({
                "name": "daily-check-stop",
                "interval_secs": 3600,
                "agent_id": "assistant",
                "prompt": "Check status"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let cron_id = cron_resp["job"]["id"].as_str().unwrap().to_string();
        let run_id = ctx.store.insert_cron_run(&cron_id, Some(&sid), 1).unwrap();
        ctx.store
            .record_cron_run(&cron_id, "running", None, Utc::now() + chrono::Duration::hours(1), false)
            .unwrap();

        let cron_stop: serde_json::Value = client
            .post(format!("{base}/v1/cron/{cron_id}/stop"))
            .json(&serde_json::json!({}))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(cron_stop["ok"], true);
        assert_eq!(cron_stop["stopped"], true);

        let stopped_job = ctx.store.get_cron_job(&cron_id).unwrap().unwrap();
        assert_eq!(stopped_job.last_status.as_deref(), Some("canceled"));
        let stopped_run = ctx.store.get_cron_run(run_id).unwrap().unwrap();
        assert_eq!(stopped_run.status, "canceled");

        server_task.abort();
        ctx.shutdown();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn updating_bot_or_global_permission_mode_auto_resolves_open_permission_attentions() {
        let tmp = std::env::temp_dir().join(format!("sa-perm-sync-{}", Uuid::new_v4().simple()));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let ctx = AppContext::initialize(cfg).unwrap();
        ctx.ingress.set_permission_mode(Some("defaultMode".into()));
        let app = build_router(ctx.clone());

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let client = reqwest::Client::new();
        let base = format!("http://{addr}");

        // Create a session bound to `assistant` and open a pending Bash PermissionRequest.
        let sess_resp: serde_json::Value = client
            .post(format!("{base}/v1/sessions"))
            .json(&serde_json::json!({
                "title": "Cron: Daily Check",
                "agent_id": "assistant",
                "channel_kind": "cli"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let sid = sess_resp["session"]["id"].as_str().unwrap().to_string();

        let att = ctx
            .store
            .create_attention(
                Some(&sid),
                None,
                "local",
                adeck_daemon_core::AttentionKind::PermissionRequest,
                "[local/claude] Permission requested: Bash",
                "{\"command\":\"git status\"}",
                &["allow".into(), "deny".into()],
                &serde_json::json!({"tool_name": "Bash"}),
            )
            .unwrap();
        assert_eq!(ctx.store.list_attentions(true).unwrap().len(), 1);

        // Switching the Bot to fullAccess via POST /v1/agents immediately resolves
        // the open Bash permission attention.
        let saved: serde_json::Value = client
            .post(format!("{base}/v1/agents"))
            .json(&serde_json::json!({
                "name": "assistant",
                "title": "Assistant",
                "default_permission_mode": "fullAccess"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(saved["ok"], true);
        assert!(ctx.store.list_attentions(true).unwrap().is_empty());
        let resolved_att = ctx
            .store
            .list_attentions(false)
            .unwrap()
            .into_iter()
            .find(|a| a.id == att.id)
            .unwrap();
        assert_eq!(resolved_att.state, adeck_daemon_core::AttentionState::Resolved);

        // Create a session bound to `coder` (no Bot override -> inherits global default)
        // and verify PATCH /v1/config with fullAccess resolves its open attention.
        let coder_sess_resp: serde_json::Value = client
            .post(format!("{base}/v1/sessions"))
            .json(&serde_json::json!({
                "title": "Coder Task",
                "agent_id": "coder",
                "channel_kind": "cli"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let coder_sid = coder_sess_resp["session"]["id"].as_str().unwrap().to_string();
        ctx.ingress
            .set_session_permission_mode(&coder_sid, Some("defaultMode"));
        let coder_att = ctx
            .store
            .create_attention(
                Some(&coder_sid),
                None,
                "local",
                adeck_daemon_core::AttentionKind::PermissionRequest,
                "[local/claude] Permission requested: Bash",
                "{\"command\":\"ls\"}",
                &["allow".into(), "deny".into()],
                &serde_json::json!({"tool_name": "Bash"}),
            )
            .unwrap();

        let patched: serde_json::Value = client
            .patch(format!("{base}/v1/config"))
            .json(&serde_json::json!({ "default_permission_mode": "fullAccess" }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(patched["ok"], true);
        assert!(ctx.store.list_attentions(true).unwrap().is_empty());
        let resolved_coder_att = ctx
            .store
            .list_attentions(false)
            .unwrap()
            .into_iter()
            .find(|a| a.id == coder_att.id)
            .unwrap();
        assert_eq!(
            resolved_coder_att.state,
            adeck_daemon_core::AttentionState::Resolved
        );

        server_task.abort();
        ctx.shutdown();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn sessions_endpoints_report_live_active_run_state() {
        let tmp = std::env::temp_dir().join(format!("sa-sess-live-{}", Uuid::new_v4().simple()));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let ctx = AppContext::initialize(cfg).unwrap();
        let app = build_router(ctx.clone());

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let server_task = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });

        let client = reqwest::Client::new();
        let base = format!("http://{addr}");

        let sess_resp: serde_json::Value = client
            .post(format!("{base}/v1/sessions"))
            .json(&serde_json::json!({
                "title": "Cron: Daily Check",
                "agent_id": "assistant",
                "channel_kind": "cli"
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let sid = sess_resp["session"]["id"].as_str().unwrap().to_string();

        // Idle session initially reports has_active_run = false.
        let list_idle: serde_json::Value = client
            .get(format!("{base}/v1/sessions"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let idle_item = list_idle["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"].as_str() == Some(sid.as_str()))
            .unwrap();
        assert_eq!(idle_item["has_active_run"], false);
        assert!(idle_item["active_run_state"].is_null());

        // Start a live dispatch on the session and verify both list & detail report running.
        let _disp = ctx
            .broker
            .dispatch(DispatchRequest {
                session_id: sid.clone(),
                project_id: None,
                ticket_id: None,
                target_id: "local".to_string(),
                executor: "claude".to_string(),
                model: None,
                reasoning_effort: None,
                permission_mode: None,
                surface: adeck_daemon_core::ExecutionSurface::Headless,
                workspace_path: tmp.to_string_lossy().to_string(),
                worktree_policy: adeck_daemon_core::WorktreePolicy::Never,
                prompt: "cron live check".to_string(),
                resume_session_id: None,
                bypass_permissions: false,
                raw_command_override: Some(vec![
                    "/bin/sh".to_string(),
                    "-c".to_string(),
                    "sleep 30".to_string(),
                ]),
            })
            .await
            .unwrap();

        let list_running: serde_json::Value = client
            .get(format!("{base}/v1/sessions"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let running_item = list_running["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"].as_str() == Some(sid.as_str()))
            .unwrap();
        assert_eq!(running_item["has_active_run"], true);
        assert_eq!(running_item["active_run_state"], "running");

        let detail_running: serde_json::Value = client
            .get(format!("{base}/v1/sessions/{sid}"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(detail_running["session"]["has_active_run"], true);
        assert_eq!(detail_running["session"]["active_run_state"], "running");

        // Stop the session and verify both endpoints return idle again.
        let _ = client
            .post(format!("{base}/v1/sessions/{sid}/turns/stop"))
            .json(&serde_json::json!({}))
            .send()
            .await
            .unwrap();

        let list_after_stop: serde_json::Value = client
            .get(format!("{base}/v1/sessions"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let stopped_item = list_after_stop["sessions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"].as_str() == Some(sid.as_str()))
            .unwrap();
        assert_eq!(stopped_item["has_active_run"], false);
        assert!(stopped_item["active_run_state"].is_null());

        server_task.abort();
        ctx.shutdown();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn build_api_user_message_meta_records_client_operation_id_when_present() {
        let with_op = build_api_user_message_meta(Some("  op-123  "));
        assert_eq!(with_op["source"], "api");
        assert_eq!(with_op["client_operation_id"], "op-123");

        let without_op = build_api_user_message_meta(Some("   "));
        assert_eq!(without_op["source"], "api");
        assert!(without_op.get("client_operation_id").is_none());

        let none_op = build_api_user_message_meta(None);
        assert_eq!(none_op["source"], "api");
        assert!(none_op.get("client_operation_id").is_none());
    }

    #[tokio::test]
    async fn channel_capabilities_and_cron_delivery_enforcement() {
        let tmp = std::env::temp_dir().join(format!("sa-chcaps-{}", Uuid::new_v4().simple()));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let ctx = AppContext::initialize(cfg).unwrap();
        let app = build_router(ctx.clone());
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let base = format!("http://{addr}");
        let server_task = tokio::spawn(async move {
            axum::serve(listener, app).await.unwrap();
        });
        let client = reqwest::Client::new();

        // 1. Canonical capability catalog endpoint exposes all ChannelKinds.
        let caps_resp: serde_json::Value = client
            .get(format!("{base}/v1/channels/capabilities"))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        assert_eq!(caps_resp["ok"], true);
        let profiles = caps_resp["profiles"].as_array().unwrap();
        let wechat_profile = profiles
            .iter()
            .find(|p| p["kind"] == "wechat_claw")
            .expect("wechat_claw profile present");
        assert_eq!(wechat_profile["capabilities"]["cron_delivery"], false);
        assert_eq!(wechat_profile["capabilities"]["proactive_push"], false);
        assert_eq!(
            wechat_profile["capabilities"]["proactive_push_policy"],
            "session_window_only"
        );
        let feishu_profile = profiles
            .iter()
            .find(|p| p["kind"] == "feishu_cli")
            .expect("feishu_cli profile present");
        assert_eq!(feishu_profile["capabilities"]["cron_delivery"], true);
        assert_eq!(feishu_profile["capabilities"]["proactive_push"], true);

        // 2. Create a WeChat channel and a Feishu channel; verify inline capabilities on /v1/channels.
        let wechat_created: serde_json::Value = client
            .post(format!("{base}/v1/channels"))
            .json(&serde_json::json!({
                "name": "Assistant · WeChat",
                "kind": "wechat_claw",
                "enabled": false,
                "config": {}
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let wechat_id = wechat_created["channel"]["id"].as_str().unwrap().to_string();
        assert_eq!(
            wechat_created["channel"]["capabilities"]["cron_delivery"],
            false
        );

        let feishu_created: serde_json::Value = client
            .post(format!("{base}/v1/channels"))
            .json(&serde_json::json!({
                "name": "Assistant · Feishu",
                "kind": "feishu_cli",
                "enabled": false,
                "config": {}
            }))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let feishu_id = feishu_created["channel"]["id"].as_str().unwrap().to_string();
        assert_eq!(
            feishu_created["channel"]["capabilities"]["cron_delivery"],
            true
        );

        // 3. Creating a cron job delivering to WeChat must fail with 400 Bad Request.
        let bad_create = client
            .post(format!("{base}/v1/cron"))
            .json(&serde_json::json!({
                "name": "Daily Check",
                "schedule_kind": "cron",
                "cron_expr": "0 3 * * *",
                "prompt": "Run health check",
                "delivery_channel_id": wechat_id,
            }))
            .send()
            .await
            .unwrap();
        assert_eq!(bad_create.status(), reqwest::StatusCode::BAD_REQUEST);
        let bad_create_body: serde_json::Value = bad_create.json().await.unwrap();
        assert!(
            bad_create_body["error"]
                .as_str()
                .unwrap_or("")
                .contains("does not support scheduled notifications")
        );

        // 4. Creating a cron job delivering to Feishu succeeds, and updating it to WeChat is rejected.
        let ok_create = client
            .post(format!("{base}/v1/cron"))
            .json(&serde_json::json!({
                "name": "Daily Check",
                "schedule_kind": "cron",
                "cron_expr": "0 3 * * *",
                "prompt": "Run health check",
                "delivery_channel_id": feishu_id,
            }))
            .send()
            .await
            .unwrap();
        assert_eq!(ok_create.status(), reqwest::StatusCode::OK);
        let ok_create_body: serde_json::Value = ok_create.json().await.unwrap();
        let job_id = ok_create_body["job"]["id"].as_str().unwrap().to_string();

        let bad_update = client
            .patch(format!("{base}/v1/cron/{job_id}"))
            .json(&serde_json::json!({
                "delivery_channel_id": wechat_id,
            }))
            .send()
            .await
            .unwrap();
        assert_eq!(bad_update.status(), reqwest::StatusCode::BAD_REQUEST);

        // 5. Proactive /v1/bot/send to WeChat is rejected by capability guard.
        let bad_send = client
            .post(format!("{base}/v1/bot/send"))
            .json(&serde_json::json!({
                "channel_id": wechat_id,
                "text": "hello"
            }))
            .send()
            .await
            .unwrap();
        assert_eq!(bad_send.status(), reqwest::StatusCode::BAD_REQUEST);

        server_task.abort();
        ctx.shutdown();
        let _ = std::fs::remove_dir_all(&tmp);
    }
}
