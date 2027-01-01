use std::collections::{HashMap, HashSet, VecDeque};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use chrono::Utc;
use serde::{Deserialize, Serialize};
use adeck_daemon_core::{
    ChannelKind, CliAdapterRegistry, CronJob, CronMode, CronSchedule, CronScheduleKind, Dispatch,
    DispatchState, EngineConfig, ExecutionSurface, LogicalAgent, ProjectSnapshot,
    RuntimeHomeManager, SessionKey, StateStore, Target, TargetKind, Ticket, TicketSpec,
    TicketState, TurnContextDocument, WorkerLease, WorktreePolicy, parse_tz_offset_minutes,
};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::process::Command;
use tokio::sync::watch;
use tracing::{info, warn};
use uuid::Uuid;

use crate::events::EventBus;
use crate::injector::SshInjector;
use crate::ssh::{SshManager, shell_quote};

const DEFAULT_COORDINATOR_IDLE_TIMEOUT_SECS: u64 = 300;
const DEFAULT_COORDINATOR_MAX_TIMEOUT_SECS: u64 =
    adeck_daemon_core::store::DEFAULT_TURN_TIMEOUT_MINUTES * 60;

/// Typed error returned when an in-flight Coordinator turn is explicitly
/// stopped by the user (from macOS, iOS, Feishu/WeChat, Cron stop, or API).
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("coordinator turn stopped by user")]
pub struct CoordinatorTurnCanceledError;

/// Returns `true` when `err` represents an explicit user cancellation rather
/// than an execution timeout or CLI failure.
pub fn is_coordinator_turn_canceled(err: &anyhow::Error) -> bool {
    err.downcast_ref::<CoordinatorTurnCanceledError>().is_some()
}

#[cfg(unix)]
fn terminate_process_group(pid: Option<u32>) {
    let Some(pid) = pid.filter(|&p| p > 0) else {
        return;
    };
    // Negative PID signals the entire process group created via `process_group(0)`,
    // preventing orphaned child shells or blocking hook scripts from surviving cancel.
    unsafe {
        let _ = libc::kill(-(pid as libc::pid_t), libc::SIGKILL);
    }
}

#[cfg(not(unix))]
fn terminate_process_group(_pid: Option<u32>) {}

/// Ensures a spawned child's process group is terminated even if the surrounding
/// Tokio task is aborted directly via `JoinHandle::abort()`.
struct ProcessGroupGuard {
    pid: Option<u32>,
    armed: bool,
}

impl ProcessGroupGuard {
    fn new(pid: Option<u32>) -> Self {
        Self { pid, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for ProcessGroupGuard {
    fn drop(&mut self) {
        if self.armed {
            terminate_process_group(self.pid);
        }
    }
}

async fn wait_for_cancel(cancel_rx: &mut watch::Receiver<bool>) {
    if *cancel_rx.borrow() {
        return;
    }
    while cancel_rx.changed().await.is_ok() {
        if *cancel_rx.borrow() {
            return;
        }
    }
    std::future::pending::<()>().await;
}

struct SessionTurnCancelGuard {
    broker: Arc<ExecutionBroker>,
    session_id: String,
    token: u64,
}

impl Drop for SessionTurnCancelGuard {
    fn drop(&mut self) {
        self.broker
            .unregister_session_turn_cancel(&self.session_id, self.token);
    }
}

struct ActiveCronSessionGuard {
    broker: Arc<ExecutionBroker>,
    job_id: String,
    session_id: String,
}

impl Drop for ActiveCronSessionGuard {
    fn drop(&mut self) {
        self.broker
            .unregister_active_cron_session(&self.job_id, &self.session_id);
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct CoordinatorTurnTimeouts {
    idle: Option<Duration>,
    max_total: Option<Duration>,
}

fn parse_optional_timeout_env(key: &str) -> Option<Option<Duration>> {
    let raw = std::env::var(key).ok()?;
    let secs = raw.trim().parse::<u64>().ok()?;
    if secs == 0 {
        Some(None)
    } else {
        Some(Some(Duration::from_secs(secs.max(10))))
    }
}

fn coordinator_turn_timeouts_for(
    runtime_defaults: &adeck_daemon_core::RuntimeDefaults,
) -> CoordinatorTurnTimeouts {
    // Explicit persisted user preference takes precedence: 0 = no timeout.
    if let Some(minutes) = runtime_defaults.turn_timeout_minutes {
        if minutes == 0 {
            return CoordinatorTurnTimeouts {
                idle: None,
                max_total: None,
            };
        }
        let max_total = Duration::from_secs(minutes.saturating_mul(60));
        let idle = match parse_optional_timeout_env("ADECK_DAEMON_COORDINATOR_IDLE_TIMEOUT_SECS") {
            Some(override_idle) => override_idle.map(|d| d.min(max_total)),
            None => Some(Duration::from_secs(DEFAULT_COORDINATOR_IDLE_TIMEOUT_SECS).min(max_total)),
        };
        return CoordinatorTurnTimeouts {
            idle,
            max_total: Some(max_total),
        };
    }

    let max_total = match parse_optional_timeout_env("ADECK_DAEMON_COORDINATOR_MAX_TIMEOUT_SECS") {
        Some(override_max) => override_max,
        None => Some(Duration::from_secs(DEFAULT_COORDINATOR_MAX_TIMEOUT_SECS)),
    };
    let idle = match parse_optional_timeout_env("ADECK_DAEMON_COORDINATOR_IDLE_TIMEOUT_SECS") {
        Some(override_idle) => override_idle,
        None => max_total.map(|limit| {
            Duration::from_secs(DEFAULT_COORDINATOR_IDLE_TIMEOUT_SECS).min(limit)
        }),
    };
    CoordinatorTurnTimeouts { idle, max_total }
}

async fn wait_optional_deadline(deadline: Option<tokio::time::Instant>) {
    match deadline {
        Some(target) => tokio::time::sleep_until(target).await,
        None => std::future::pending::<()>().await,
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DispatchRequest {
    pub session_id: String,
    #[serde(default)]
    pub project_id: Option<String>,
    #[serde(default)]
    pub ticket_id: Option<String>,
    #[serde(default = "default_target_id")]
    pub target_id: String,
    pub executor: String,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub reasoning_effort: Option<String>,
    #[serde(default)]
    pub permission_mode: Option<String>,
    #[serde(default = "default_surface")]
    pub surface: ExecutionSurface,
    pub workspace_path: String,
    #[serde(default = "default_worktree_policy")]
    pub worktree_policy: WorktreePolicy,
    pub prompt: String,
    #[serde(default)]
    pub resume_session_id: Option<String>,
    #[serde(default)]
    pub bypass_permissions: bool,
    /// Optional explicit command override (primarily for tests or custom runners).
    #[serde(default)]
    pub raw_command_override: Option<Vec<String>>,
}

fn default_target_id() -> String {
    "local".to_string()
}

fn default_surface() -> ExecutionSurface {
    ExecutionSurface::Headless
}

fn default_worktree_policy() -> WorktreePolicy {
    WorktreePolicy::Auto
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CoordinatorTurnRequest {
    pub session_id: String,
    pub prompt: String,
    #[serde(default)]
    pub agent_id: Option<String>,
    #[serde(default)]
    pub coordinator_cli: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub reasoning_effort: Option<String>,
    #[serde(default)]
    pub permission_mode: Option<String>,
    #[serde(default)]
    pub workspace_path: Option<String>,
    /// Unix domain socket path for `adeck-daemon bridge` callbacks back to the daemon.
    pub bridge_control_socket: String,
    /// Optional HTTP API URL when TCP HTTP binding is explicitly enabled.
    #[serde(default)]
    pub bridge_base_url: Option<String>,
    pub adeck_daemon_bin: String,
}

/// Request for a direct headless streaming CLI turn (e.g. Visual Agent tab with
/// streaming output enabled). Unlike `CoordinatorTurnRequest`, this does NOT
/// inject the Bot Coordinator system prompt, does NOT isolate `runtime_home_env`,
/// and does NOT persist rows into the Bot `sessions`/`messages` SQLite tables.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DirectStreamTurnRequest {
    pub session_id: String,
    pub agent_id: String,
    pub prompt: String,
    pub workspace_path: String,
    #[serde(default)]
    pub resume_session_id: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub reasoning_effort: Option<String>,
    #[serde(default)]
    pub permission_mode: Option<String>,
}

pub const MAX_COORDINATOR_ACTIVITIES: usize = adeck_agent_core::MAX_ACTIVITIES;

/// Compact structured tool-call or thinking step emitted during a Coordinator turn
/// and persisted in assistant message metadata for rich graphical rendering.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
pub struct CoordinatorActivity {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub input: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub output: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub has_output: Option<bool>,
    pub status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp_secs: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub checklist_meta: Option<adeck_agent_core::checklist::ChecklistToolMeta>,
}

impl From<adeck_agent_core::ActivityItem> for CoordinatorActivity {
    fn from(item: adeck_agent_core::ActivityItem) -> Self {
        let has_output = item.output.as_ref().map(|s| !s.is_empty());
        let checklist_meta =
            adeck_agent_core::checklist::summarize_checklist_tool(&item.name, &item.input);
        Self {
            id: item.id,
            name: item.name,
            input: item.input,
            output: item.output,
            has_output,
            status: item.status,
            timestamp_secs: None,
            checklist_meta,
        }
    }
}

/// Structured token and context-window usage captured from a Coordinator turn.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct CoordinatorUsage {
    #[serde(default)]
    pub input_tokens: u64,
    #[serde(default)]
    pub output_tokens: u64,
    #[serde(default)]
    pub cached_input_tokens: u64,
    #[serde(default)]
    pub cache_write_tokens: u64,
    #[serde(default)]
    pub last_turn_input_tokens: u64,
    #[serde(default)]
    pub last_turn_cached_input_tokens: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default)]
    pub reports_cache: bool,
}

impl From<adeck_agent_core::TokenUsage> for CoordinatorUsage {
    fn from(u: adeck_agent_core::TokenUsage) -> Self {
        Self {
            input_tokens: u.input_tokens,
            output_tokens: u.output_tokens,
            cached_input_tokens: u.cached_input_tokens,
            cache_write_tokens: u.cache_write_tokens,
            last_turn_input_tokens: u.last_turn_input_tokens,
            last_turn_cached_input_tokens: u.last_turn_cached_input_tokens,
            context_window: u.context_window,
            model: u.model,
            reports_cache: u.reports_cache,
        }
    }
}

impl CoordinatorUsage {
    pub fn has_data(&self) -> bool {
        self.input_tokens > 0
            || self.output_tokens > 0
            || self.last_turn_input_tokens > 0
            || self.cached_input_tokens > 0
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CoordinatorTurnResult {
    pub session_id: String,
    pub coordinator_cli: String,
    pub cli_session_id: Option<String>,
    pub resumed: bool,
    pub reply: String,
    pub exit_code: i32,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub activities: Vec<CoordinatorActivity>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage: Option<CoordinatorUsage>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum CoordinatorTurnStreamEvent {
    Started {
        session_id: String,
        coordinator_cli: String,
        resumed: bool,
    },
    Delta {
        session_id: String,
        delta: String,
        accumulated_len: usize,
    },
    Status {
        session_id: String,
        status: String,
    },
    Activity {
        session_id: String,
        activity: CoordinatorActivity,
    },
    Usage {
        session_id: String,
        usage: CoordinatorUsage,
    },
    Reset {
        session_id: String,
    },
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum CoordinatorTurnPhase {
    Running,
    Completed,
    Failed,
    Stopped,
}

/// Canonical continuation prompt sent when a user explicitly clicks Continue or
/// replies `/continue` after a Bot turn was interrupted by a daemon restart.
pub const INTERRUPTED_TURN_CONTINUE_PROMPT: &str = "The previous turn was interrupted due to an Adeck service restart. Please check the current workspace state (such as `git status` and any partial changes) and continue completing the interrupted task.";

/// Maximum age (seconds) for an orphaned `running` coordinator turn from a prior
/// daemon process to be surfaced as an actionable interrupted task on startup.
const INTERRUPTED_TURN_FRESHNESS_SECS: i64 = 6 * 3600;

/// Canonical point-in-time snapshot of a Coordinator turn executed by the Rust engine,
/// shared uniformly across macOS UI, Feishu, WeChat, Cron, and CLI callers.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct CoordinatorTurnSnapshot {
    pub run_id: String,
    pub session_id: String,
    pub session_key: String,
    pub session_title: String,
    pub channel_kind: String,
    pub channel_id: Option<String>,
    pub agent_id: Option<String>,
    pub coordinator_cli: String,
    pub model: Option<String>,
    pub workspace_path: String,
    pub pid: Option<u32>,
    pub resumed: bool,
    pub phase: CoordinatorTurnPhase,
    #[serde(default)]
    pub interrupted_by_restart: bool,
    pub status_text: Option<String>,
    pub prompt_preview: String,
    pub last_error: Option<String>,
    pub output_char_count: usize,
    pub exit_code: Option<i32>,
    pub started_at: String,
    pub updated_at: String,
    pub finished_at: Option<String>,
}

const MAX_RETAINED_COORDINATOR_TURNS: usize = 50;

/// Decoupled execution broker managing local and SSH child agents across both
/// `headless` streaming and detached `tmux` execution surfaces, plus automatic
/// DAG progression, startup reconciliation, watchdog supervision, cron jobs,
/// canonical coordinator turn telemetry, and four-dimensional RuntimeHome/Worktree isolation.
pub struct ExecutionBroker {
    config: EngineConfig,
    store: Arc<StateStore>,
    events: EventBus,
    adapters: CliAdapterRegistry,
    runtime_homes: RuntimeHomeManager,
    ssh: Arc<SshManager>,
    injector: Arc<SshInjector>,
    cancel_handles: Mutex<HashMap<String, watch::Sender<bool>>>,
    coordinator_turns: Mutex<VecDeque<CoordinatorTurnSnapshot>>,
    interrupted_turns: Mutex<Vec<CoordinatorTurnSnapshot>>,
    pending_interrupted_reconcile: Mutex<Vec<CoordinatorTurnSnapshot>>,
    session_turn_aborts: Mutex<HashMap<String, Vec<(u64, tokio::task::AbortHandle)>>>,
    session_turn_cancels: Mutex<HashMap<String, Vec<(u64, watch::Sender<bool>)>>>,
    active_cron_sessions: Mutex<HashMap<String, Vec<String>>>,
    acp_pool: Arc<crate::acp_session::AcpProcessPool>,
    next_abort_token: std::sync::atomic::AtomicU64,
}

impl ExecutionBroker {
    pub fn new(
        config: EngineConfig,
        store: Arc<StateStore>,
        events: EventBus,
        adapters: CliAdapterRegistry,
        ssh: Arc<SshManager>,
        injector: Arc<SshInjector>,
    ) -> Arc<Self> {
        let runtime_homes = RuntimeHomeManager::new(config.runtime_homes_dir());
        let (seeded_turns, freshly_interrupted) = seed_coordinator_turns(&events, &store);
        Arc::new(Self {
            config,
            store,
            events,
            adapters,
            runtime_homes,
            ssh,
            injector,
            cancel_handles: Mutex::new(HashMap::new()),
            coordinator_turns: Mutex::new(seeded_turns),
            interrupted_turns: Mutex::new(freshly_interrupted.clone()),
            pending_interrupted_reconcile: Mutex::new(freshly_interrupted),
            session_turn_aborts: Mutex::new(HashMap::new()),
            session_turn_cancels: Mutex::new(HashMap::new()),
            active_cron_sessions: Mutex::new(HashMap::new()),
            acp_pool: Arc::new(crate::acp_session::AcpProcessPool::new()),
            next_abort_token: std::sync::atomic::AtomicU64::new(1),
        })
    }

    /// Resolve a CLI executor ID or alias against built-in manifest adapters first,
    /// falling back to user-registered supplemental ACP agents stored in SQLite.
    pub fn resolve_executor_binary(
        &self,
        cli_id: &str,
    ) -> Option<(adeck_daemon_core::CliAdapter, String)> {
        if let Some(found) = self.adapters.resolve_local_binary(cli_id) {
            return Some(found);
        }
        if let Ok(Some(cfg)) = self.store.get_acp_agent(cli_id) {
            return self.adapters.resolve_custom_acp(&cfg);
        }
        None
    }

    /// Evict any warm ACP subprocess pooled for `session_id`.
    pub fn evict_acp_session(&self, session_id: &str) {
        self.acp_pool.evict_session(session_id);
    }

    pub fn config(&self) -> &EngineConfig {
        &self.config
    }

    /// Returns canonical coordinator turn snapshots (running first, then newest updated).
    pub fn list_coordinator_turns(
        &self,
        session_id: Option<&str>,
        active_only: bool,
        limit: usize,
    ) -> Vec<CoordinatorTurnSnapshot> {
        let guard = self.coordinator_turns.lock().unwrap();
        let mut items: Vec<CoordinatorTurnSnapshot> = guard
            .iter()
            .filter(|turn| {
                if active_only && turn.phase != CoordinatorTurnPhase::Running {
                    return false;
                }
                if let Some(sid) = session_id.filter(|s| !s.trim().is_empty())
                    && turn.session_id != sid
                {
                    return false;
                }
                true
            })
            .cloned()
            .collect();
        items.sort_by(|lhs, rhs| {
            let lhs_active = lhs.phase == CoordinatorTurnPhase::Running;
            let rhs_active = rhs.phase == CoordinatorTurnPhase::Running;
            rhs_active
                .cmp(&lhs_active)
                .then_with(|| rhs.updated_at.cmp(&lhs.updated_at))
                .then_with(|| rhs.run_id.cmp(&lhs.run_id))
        });
        items.truncate(limit.clamp(1, MAX_RETAINED_COORDINATOR_TURNS));
        items
    }

    /// Returns unresolved coordinator turns that were interrupted by a daemon
    /// restart so Mac UI and channels can surface a one-click Continue action.
    pub fn list_interrupted_turns(&self, session_id: Option<&str>) -> Vec<CoordinatorTurnSnapshot> {
        let guard = self.interrupted_turns.lock().unwrap();
        guard
            .iter()
            .filter(|turn| {
                if let Some(sid) = session_id.filter(|s| !s.trim().is_empty()) {
                    turn.session_id == sid
                } else {
                    true
                }
            })
            .cloned()
            .collect()
    }

    /// Dismiss a restart-interrupted coordinator turn notification by `run_id`.
    pub fn dismiss_interrupted_turn(&self, run_id: &str) -> bool {
        let removed = {
            let mut guard = self.interrupted_turns.lock().unwrap();
            if let Some(idx) = guard.iter().position(|t| t.run_id == run_id) {
                Some(guard.remove(idx))
            } else {
                None
            }
        };
        if let Some(turn) = removed {
            let _ = self.events.emit(
                "turn.interrupted_dismissed",
                Some(&turn.session_id),
                None,
                Some("local"),
                serde_json::json!({
                    "run_id": turn.run_id,
                    "session_id": turn.session_id,
                }),
            );
            return true;
        }
        false
    }

    /// Clear any pending restart-interrupted markers for a session (for example
    /// once a new turn starts in that session).
    pub fn clear_interrupted_turns_for_session(&self, session_id: &str) {
        let mut guard = self.interrupted_turns.lock().unwrap();
        guard.retain(|t| t.session_id != session_id);
    }

    /// Persist terminal `turn.stopped` records and emit `turn.interrupted_by_restart`
    /// notifications once per orphaned running turn after daemon startup.
    pub async fn reconcile_interrupted_coordinator_turns(self: &Arc<Self>) {
        let pending = {
            let mut guard = self.pending_interrupted_reconcile.lock().unwrap();
            std::mem::take(&mut *guard)
        };
        for snap in pending {
            info!(
                run_id = %snap.run_id,
                session_id = %snap.session_id,
                "reconciling coordinator turn interrupted by daemon restart"
            );
            let payload = serde_json::to_value(&snap).unwrap_or_else(|_| serde_json::json!({}));
            // Persist terminal `turn.stopped` so a subsequent daemon restart never
            // re-emits duplicate interruption alerts for the same `run_id`.
            let _ = self.events.emit(
                "turn.stopped",
                Some(&snap.session_id),
                None,
                Some("local"),
                payload.clone(),
            );
            let _ = self.events.emit(
                "turn.interrupted_by_restart",
                Some(&snap.session_id),
                None,
                Some("local"),
                payload,
            );
        }
    }

    /// Register an abort handle for an active detached session turn so explicit
    /// user Stop requests can cancel it even after the original SSE client detached.
    pub fn register_session_turn_abort(
        &self,
        session_id: &str,
        handle: tokio::task::AbortHandle,
    ) -> u64 {
        let token = self
            .next_abort_token
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let mut guard = self.session_turn_aborts.lock().unwrap();
        guard
            .entry(session_id.to_string())
            .or_default()
            .push((token, handle));
        token
    }

    pub fn unregister_session_turn_abort(&self, session_id: &str, token: u64) {
        let mut guard = self.session_turn_aborts.lock().unwrap();
        if let Some(list) = guard.get_mut(session_id) {
            list.retain(|(t, _)| *t != token);
            if list.is_empty() {
                guard.remove(session_id);
            }
        }
    }

    fn register_session_turn_cancel(
        &self,
        session_id: &str,
    ) -> (u64, watch::Receiver<bool>) {
        let token = self
            .next_abort_token
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let (tx, rx) = watch::channel(false);
        let mut guard = self.session_turn_cancels.lock().unwrap();
        guard
            .entry(session_id.to_string())
            .or_default()
            .push((token, tx));
        (token, rx)
    }

    fn unregister_session_turn_cancel(&self, session_id: &str, token: u64) {
        let mut guard = self.session_turn_cancels.lock().unwrap();
        if let Some(list) = guard.get_mut(session_id) {
            list.retain(|(t, _)| *t != token);
            if list.is_empty() {
                guard.remove(session_id);
            }
        }
    }

    fn register_active_cron_session(&self, job_id: &str, session_id: &str) {
        let mut guard = self.active_cron_sessions.lock().unwrap();
        let entry = guard.entry(job_id.to_string()).or_default();
        if !entry.iter().any(|s| s == session_id) {
            entry.push(session_id.to_string());
        }
    }

    fn unregister_active_cron_session(&self, job_id: &str, session_id: &str) {
        let mut guard = self.active_cron_sessions.lock().unwrap();
        if let Some(list) = guard.get_mut(job_id) {
            list.retain(|s| s != session_id);
            if list.is_empty() {
                guard.remove(job_id);
            }
        }
    }

    /// Returns session IDs currently executing for `job_id`.
    pub fn active_cron_session_ids(&self, job_id: &str) -> Vec<String> {
        self.active_cron_sessions
            .lock()
            .unwrap()
            .get(job_id)
            .cloned()
            .unwrap_or_default()
    }

    /// Returns every `session_id` currently executing a live Coordinator turn
    /// or an in-flight scheduled Cron run inside this broker.
    pub fn active_running_session_ids(&self) -> HashSet<String> {
        let mut ids = HashSet::new();
        for turn in self.coordinator_turns.lock().unwrap().iter() {
            if turn.phase == CoordinatorTurnPhase::Running {
                ids.insert(turn.session_id.clone());
            }
        }
        for session_ids in self.active_cron_sessions.lock().unwrap().values() {
            for sid in session_ids {
                ids.insert(sid.clone());
            }
        }
        ids
    }

    /// Cancel and abort any active coordinator turns running for `session_id`
    /// across all entry points (Mac streaming/non-streaming, Cron, Feishu,
    /// WeChat, Webhook, Remote Host / Mobile, and CLI).
    pub fn stop_session_turn(&self, session_id: &str) -> bool {
        let cancels = {
            let mut guard = self.session_turn_cancels.lock().unwrap();
            guard.remove(session_id).unwrap_or_default()
        };
        let handles = {
            let mut guard = self.session_turn_aborts.lock().unwrap();
            guard.remove(session_id).unwrap_or_default()
        };
        let running_pids: Vec<u32> = {
            let guard = self.coordinator_turns.lock().unwrap();
            guard
                .iter()
                .filter(|t| t.session_id == session_id && t.phase == CoordinatorTurnPhase::Running)
                .filter_map(|t| t.pid)
                .collect()
        };

        let stopped = !cancels.is_empty() || !handles.is_empty() || !running_pids.is_empty();
        // Signal cooperative cancellation channels first so turns record clean
        // `CoordinatorTurnPhase::Stopped`, kill their process groups, and skip retries.
        for (_, tx) in cancels {
            let _ = tx.send(true);
        }
        for pid in running_pids {
            terminate_process_group(Some(pid));
        }
        for (_, handle) in handles {
            handle.abort();
        }
        self.acp_pool.evict_session(session_id);
        stopped
    }

    fn record_coordinator_turn_started(&self, snapshot: CoordinatorTurnSnapshot) {
        self.clear_interrupted_turns_for_session(&snapshot.session_id);
        {
            let mut turns = self.coordinator_turns.lock().unwrap();
            turns.push_front(snapshot.clone());
            trim_coordinator_turns(&mut turns);
        }
        let payload = serde_json::to_value(&snapshot).unwrap_or_else(|_| serde_json::json!({}));
        let _ = self.events.emit(
            "turn.started",
            Some(&snapshot.session_id),
            None,
            Some("local"),
            payload,
        );
    }

    fn update_coordinator_turn<F>(&self, run_id: &str, mutator: F) -> Option<CoordinatorTurnSnapshot>
    where
        F: FnOnce(&mut CoordinatorTurnSnapshot),
    {
        let mut turns = self.coordinator_turns.lock().unwrap();
        let turn = turns.iter_mut().find(|t| t.run_id == run_id)?;
        mutator(turn);
        turn.updated_at = Utc::now().to_rfc3339();
        Some(turn.clone())
    }

    fn finish_coordinator_turn(
        &self,
        run_id: &str,
        phase: CoordinatorTurnPhase,
        exit_code: Option<i32>,
        final_output_chars: Option<usize>,
        last_error: Option<String>,
    ) {
        let now = Utc::now().to_rfc3339();
        let updated = self.update_coordinator_turn(run_id, |turn| {
            turn.phase = phase;
            turn.pid = None;
            turn.exit_code = exit_code;
            if let Some(chars) = final_output_chars {
                turn.output_char_count = turn.output_char_count.max(chars);
            }
            turn.last_error = last_error.clone();
            if last_error.is_none() {
                turn.status_text = None;
            }
            turn.updated_at = now.clone();
            turn.finished_at = Some(now.clone());
        });
        if let Some(snapshot) = updated {
            let event_type = match phase {
                CoordinatorTurnPhase::Completed => "turn.completed",
                CoordinatorTurnPhase::Failed => "turn.error",
                CoordinatorTurnPhase::Stopped => "turn.stopped",
                CoordinatorTurnPhase::Running => "turn.started",
            };
            let payload =
                serde_json::to_value(&snapshot).unwrap_or_else(|_| serde_json::json!({}));
            let _ = self.events.emit(
                event_type,
                Some(&snapshot.session_id),
                None,
                Some("local"),
                payload,
            );
        }
    }

    pub fn adapters(&self) -> &CliAdapterRegistry {
        &self.adapters
    }

    fn canonical_executor_matches(&self, candidate: Option<&str>, target_adapter_id: &str) -> bool {
        let Some(raw) = candidate.map(str::trim).filter(|s| !s.is_empty()) else {
            return true;
        };
        let resolved = self
            .adapters
            .get(raw)
            .map(|a| a.id.as_str())
            .unwrap_or(raw);
        resolved.eq_ignore_ascii_case(target_adapter_id)
    }

    pub fn runtime_homes(&self) -> &RuntimeHomeManager {
        &self.runtime_homes
    }

    /// Reconcile non-terminal dispatches persisted before a daemon restart.
    /// Live tmux sessions are preserved; dead headless/tmux ghosts are finalized.
    pub async fn reconcile_on_startup(self: &Arc<Self>) {
        let active = match self.store.list_dispatches(None, true, 200) {
            Ok(list) => list,
            Err(_) => return,
        };
        for disp in active {
            let Ok(Some(target)) = self.store.get_target(&disp.target_id) else {
                continue;
            };
            let alive = if let Some(ref tmux_name) = disp.tmux_session {
                let cmd = format!("tmux has-session -t {}", shell_quote(tmux_name));
                self.ssh
                    .run_command(&target, &cmd, Duration::from_secs(6))
                    .await
                    .map(|o| o.ok())
                    .unwrap_or(false)
            } else if target.kind == TargetKind::Local
                && let Some(pid) = disp.pid
            {
                let cmd = format!("kill -0 {pid}");
                self.ssh
                    .run_command(&target, &cmd, Duration::from_secs(3))
                    .await
                    .map(|o| o.ok())
                    .unwrap_or(false)
            } else {
                // Non-tmux SSH headless dispatch cannot survive daemon restart.
                false
            };

            if !alive {
                info!(dispatch_id = %disp.id, "reconciling dead dispatch after restart");
                let _ = self.finalize_and_advance(
                    &disp,
                    DispatchState::ExitedUnexpectedly,
                    Some("daemon_restart_reconcile"),
                    None,
                    Some("Process was no longer alive on daemon startup"),
                    None,
                );
            }
        }
    }

    /// Spawn background supervisors:
    /// 1. DAG auto-dispatcher on `project.advanced`;
    /// 2. 30s Watchdog checking live tmux sessions & heartbeat staleness;
    /// 3. 15s Cron job scheduler;
    /// 4. Hourly RuntimeHome TTL garbage collector.
    pub fn start_background_loops(
        self: &Arc<Self>,
        adeck_daemon_bin: String,
        bridge_control_socket: String,
        bridge_base_url: Option<String>,
    ) {
        // 1. Auto-dispatch newly ready DAG tickets on `project.advanced`.
        let broker = Arc::clone(self);
        let mut rx = self.events.subscribe();
        tokio::spawn(async move {
            loop {
                match rx.recv().await {
                    Ok(ev) if ev.event_type == "project.advanced" => {
                        if let Some(pid) = ev.payload.get("project_id").and_then(|v| v.as_str())
                            && let Err(e) = broker.dispatch_ready_tickets(pid).await
                        {
                            warn!(project_id = %pid, error = %e, "failed to auto-dispatch ready DAG tickets");
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                    _ => {}
                }
            }
        });

        // 2. Watchdog loop (30s): monitor tmux liveness + detect stalled dispatches.
        let wd_broker = Arc::clone(self);
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(30));
            interval.tick().await;
            loop {
                interval.tick().await;
                let Ok(active) = wd_broker.store.list_dispatches(None, true, 100) else {
                    continue;
                };
                let now = Utc::now();
                for disp in active {
                    if let Some(ref tmux_name) = disp.tmux_session
                        && let Ok(Some(target)) = wd_broker.store.get_target(&disp.target_id)
                    {
                        let check_cmd = format!("tmux has-session -t {}", shell_quote(tmux_name));
                        let alive = wd_broker
                            .ssh
                            .run_command(&target, &check_cmd, Duration::from_secs(6))
                            .await
                            .map(|o| o.ok())
                            .unwrap_or(true);
                        if !alive {
                            let diff = wd_broker
                                .capture_git_diff_stat(
                                    &target,
                                    disp.worktree_path.as_deref().unwrap_or(&disp.workspace_path),
                                )
                                .await
                                .unwrap_or(None);
                            let _ = wd_broker.finalize_and_advance(
                                &disp,
                                DispatchState::Completed,
                                Some("tmux_session_exited"),
                                Some(0),
                                Some("tmux session exited"),
                                diff.as_deref(),
                            );
                            continue;
                        } else {
                            let _ = wd_broker.inspect_tail(&disp.id, 60).await;
                        }
                    }

                    // Mark running dispatches with >10m silence as stalled.
                    if disp.state == DispatchState::Running
                        && (now - disp.last_heartbeat_at).num_seconds() > 600
                    {
                        let _ = wd_broker.store.update_dispatch_progress(
                            &disp.id,
                            Some(DispatchState::Stalled),
                            None,
                            None,
                            None,
                            Some("no heartbeat or hook event for >10 minutes"),
                            None,
                        );
                        let _ = wd_broker.events.emit(
                            "dispatch.stalled",
                            Some(&disp.session_id),
                            Some(&disp.id),
                            Some(&disp.target_id),
                            serde_json::json!({"dispatch_id": disp.id}),
                        );
                    }
                }
            }
        });

        // 3. Cron scheduler loop (15s).
        let cron_broker = Arc::clone(self);
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(15));
            loop {
                interval.tick().await;
                let now = Utc::now();
                let Ok(due) = cron_broker.store.due_cron_jobs(now) else {
                    continue;
                };
                for job in due {
                    let b = Arc::clone(&cron_broker);
                    let bin = adeck_daemon_bin.clone();
                    let sock = bridge_control_socket.clone();
                    let url = bridge_base_url.clone();
                    tokio::spawn(async move {
                        let _ = b.execute_cron_job(&job, &bin, &sock, url.as_deref()).await;
                    });
                }
            }
        });

        // 4. Periodic RuntimeHome TTL garbage collector (hourly; OFF by default).
        let gc_broker = Arc::clone(self);
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(3600));
            interval.tick().await;
            loop {
                interval.tick().await;
                let defaults = gc_broker.store.load_runtime_defaults().unwrap_or_default();
                let enabled = defaults
                    .runtime_home_auto_cleanup_enabled
                    .unwrap_or(adeck_daemon_core::store::DEFAULT_RUNTIME_HOME_AUTO_CLEANUP_ENABLED);
                if !enabled {
                    continue;
                }
                let ttl_days = defaults
                    .runtime_home_ttl_days
                    .unwrap_or(gc_broker.config.runtime_home_ttl_days);
                if ttl_days == 0 {
                    continue;
                }
                let ttl = Duration::from_secs(ttl_days * 86_400);
                if let Ok(mut active) = gc_broker.store.active_runtime_home_digests() {
                    for turn in gc_broker.list_coordinator_turns(None, true, usize::MAX) {
                        let d = adeck_daemon_core::session_home_digest(&turn.session_key);
                        if !active.contains(&d) {
                            active.push(d);
                        }
                    }
                    let _ = gc_broker.runtime_homes.gc_stale(ttl, &active);
                }
            }
        });
    }

    /// Execute one Bot-bound CronJob inside a freshly isolated `cron:<job_id>:run:<run_id>` session,
    /// inheriting the bound Bot's persona, model, reasoning effort, permission mode, target,
    /// executor, and workspace defaults when not explicitly overridden on the job.
    /// Records full run history in `cron_runs`, handles retries, computes next fire time
    /// for Interval / 5-field Cron / One-Shot (`Once`), and emits `cron.deliver` if a
    /// delivery Bot channel is configured.
    pub async fn execute_cron_job(
        self: &Arc<Self>,
        job: &CronJob,
        adeck_daemon_bin: &str,
        bridge_control_socket: &str,
        bridge_base_url: Option<&str>,
    ) -> Result<serde_json::Value> {
        let now = Utc::now();
        let (next_run_at, disable_after) = compute_next_cron_run(job, now);
        self.store
            .record_cron_run(&job.id, "running", None, next_run_at, false)?;

        let runtime_defaults = self.store.load_runtime_defaults().unwrap_or_default();
        let bot_id = job.effective_agent_id().to_string();
        let bot = self.store.get_agent(&bot_id).ok().flatten();
        let effective_target_id = if !job.target_id.trim().is_empty() {
            job.target_id.trim().to_string()
        } else {
            bot.as_ref()
                .and_then(|b| b.default_target_id.as_deref())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("local")
                .to_string()
        };
        let effective_executor = if !job.executor.trim().is_empty() {
            job.executor.trim().to_string()
        } else {
            bot.as_ref()
                .and_then(|b| b.default_executor.as_deref())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .or_else(|| {
                    runtime_defaults
                        .default_coordinator_cli
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                })
                .unwrap_or(&self.config.default_coordinator_cli)
                .to_string()
        };
        let effective_workspace = {
            let trimmed = job.workspace_path.trim();
            if !trimmed.is_empty() && trimmed != "/tmp" {
                trimmed.to_string()
            } else {
                bot.as_ref()
                    .and_then(|b| b.default_workspace.as_deref())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .or_else(|| {
                        runtime_defaults
                            .default_workspace
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                    })
                    .map(ToString::to_string)
                    .unwrap_or_else(|| {
                        self.config
                            .default_workspace_dir()
                            .to_string_lossy()
                            .to_string()
                    })
            }
        };
        let effective_executor_canonical = self
            .adapters
            .get(&effective_executor)
            .map(|a| a.id.as_str())
            .unwrap_or(effective_executor.as_str());
        let bot_effective_executor = bot
            .as_ref()
            .and_then(|b| b.default_executor.as_deref())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                runtime_defaults
                    .default_coordinator_cli
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            });
        // Only inherit the bound Bot's default model when the effective CLI matches
        // the Bot's configured CLI, preventing cross-CLI model mismatches (e.g.
        // passing an Antigravity model ID to an explicit Claude override).
        let effective_model =
            if self.canonical_executor_matches(bot_effective_executor, effective_executor_canonical) {
                bot.as_ref()
                    .and_then(|b| b.default_model.as_deref())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(ToString::to_string)
            } else {
                None
            };
        let effective_reasoning = bot
            .as_ref()
            .and_then(|b| b.default_reasoning_effort.as_deref())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                runtime_defaults
                    .default_reasoning_effort
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
            .map(ToString::to_string);
        let effective_permission = bot
            .as_ref()
            .and_then(|b| b.default_permission_mode.as_deref())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                runtime_defaults
                    .default_permission_mode
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
            .map(ToString::to_string);

        let run_tag = Uuid::new_v4().simple().to_string()[..10].to_string();
        let session_key = SessionKey::cron_run(&job.id, &run_tag);
        let (session, _) = self.store.resolve_or_create_session(
            &session_key,
            &[],
            None,
            ChannelKind::Cli,
            &serde_json::json!({
                "cron_job_id": job.id,
                "run_tag": run_tag,
                "agent_id": bot_id,
            }),
            Some(&format!("Cron: {}", job.name)),
            Some(&effective_target_id),
            Some(&effective_workspace),
            Some(&effective_executor),
        )?;
        let _ = self.store.set_session_agent(&session.id, Some(&bot_id));
        // Persist the scheduled task prompt as the opening user message so opening
        // a cron run session always shows the task prompt and allows transcript enrichment.
        let _ = self.store.append_message(
            &session.id,
            None,
            "user",
            &job.prompt,
            &serde_json::json!({
                "source": "cron",
                "cron_job_id": job.id,
                "cron_job_name": job.name,
                "run_tag": run_tag,
            }),
        );
        self.register_active_cron_session(&job.id, &session.id);
        let _cron_session_guard = ActiveCronSessionGuard {
            broker: Arc::clone(self),
            job_id: job.id.clone(),
            session_id: session.id.clone(),
        };

        let _ = self.events.emit(
            "cron.fired",
            Some(&session.id),
            None,
            Some(&effective_target_id),
            serde_json::json!({
                "job_id": job.id,
                "name": job.name,
                "agent_id": bot_id,
                "run_tag": run_tag,
            }),
        );

        let max_attempts = job.retry_max_attempts.clamp(1, 5);
        let mut last_err: Option<String> = None;
        let mut was_canceled = false;
        let mut final_payload: Option<serde_json::Value> = None;
        let mut delivery_text: Option<String> = None;

        for attempt in 1..=max_attempts {
            let started = std::time::Instant::now();
            let cron_run_id = self
                .store
                .insert_cron_run(&job.id, Some(&session.id), attempt)?;

            let attempt_res = match job.mode {
                CronMode::Coordinator => {
                    let res = self
                        .run_coordinator_turn(CoordinatorTurnRequest {
                            session_id: session.id.clone(),
                            prompt: job.prompt.clone(),
                            agent_id: Some(bot_id.clone()),
                            coordinator_cli: Some(effective_executor.clone()),
                            model: effective_model.clone(),
                            reasoning_effort: effective_reasoning.clone(),
                            permission_mode: effective_permission.clone(),
                            workspace_path: Some(effective_workspace.clone()),
                            bridge_control_socket: bridge_control_socket.to_string(),
                            bridge_base_url: bridge_base_url.map(ToString::to_string),
                            adeck_daemon_bin: adeck_daemon_bin.to_string(),
                        })
                        .await;
                    match res {
                        Ok(turn) if turn.exit_code == 0 => {
                            delivery_text = Some(turn.reply.clone());
                            let mut assistant_meta = serde_json::json!({
                                "source": "cron",
                                "cron_job_id": job.id,
                                "cron_run_id": cron_run_id,
                                "cron_attempt": attempt,
                                "coordinator_cli": turn.coordinator_cli,
                                "exit_code": turn.exit_code,
                            });
                            if !turn.activities.is_empty() {
                                assistant_meta["activities"] = serde_json::json!(&turn.activities);
                            }
                            if let Some(ref usage) = turn.usage {
                                assistant_meta["usage"] = serde_json::json!(usage);
                            }
                            Ok((
                                turn.reply.clone(),
                                serde_json::json!({
                                    "mode": "coordinator",
                                    "agent_id": bot_id,
                                    "run_id": cron_run_id,
                                    "session_id": session.id,
                                    "exit_code": turn.exit_code,
                                    "reply": turn.reply,
                                }),
                                assistant_meta,
                            ))
                        }
                        Ok(turn) => Err(anyhow::anyhow!(
                            "coordinator exited with code {}: {}",
                            turn.exit_code,
                            turn.reply
                        )),
                        Err(e) => Err(e),
                    }
                }
                CronMode::Dispatch => {
                    let res = self
                        .dispatch(DispatchRequest {
                            session_id: session.id.clone(),
                            project_id: None,
                            ticket_id: None,
                            target_id: effective_target_id.clone(),
                            executor: effective_executor.clone(),
                            model: effective_model.clone(),
                            reasoning_effort: effective_reasoning.clone(),
                            permission_mode: effective_permission.clone(),
                            surface: ExecutionSurface::Headless,
                            workspace_path: effective_workspace.clone(),
                            worktree_policy: WorktreePolicy::Never,
                            prompt: job.prompt.clone(),
                            resume_session_id: None,
                            bypass_permissions: false,
                            raw_command_override: None,
                        })
                        .await;
                    match res {
                        Ok(disp) => {
                            let summary = format!("Dispatched {} on {}", disp.id, disp.target_id);
                            delivery_text = Some(summary.clone());
                            let assistant_meta = serde_json::json!({
                                "source": "cron",
                                "mode": "dispatch",
                                "cron_job_id": job.id,
                                "cron_run_id": cron_run_id,
                                "cron_attempt": attempt,
                                "dispatch_id": disp.id,
                            });
                            Ok((
                                summary,
                                serde_json::json!({
                                    "mode": "dispatch",
                                    "agent_id": bot_id,
                                    "run_id": cron_run_id,
                                    "session_id": session.id,
                                    "dispatch_id": disp.id,
                                }),
                                assistant_meta,
                            ))
                        }
                        Err(e) => Err(e),
                    }
                }
            };

            let duration_ms = started.elapsed().as_millis() as i64;
            match attempt_res {
                Ok((output_text, payload, assistant_meta)) => {
                    let _ = self.store.append_message(
                        &session.id,
                        None,
                        "assistant",
                        &output_text,
                        &assistant_meta,
                    );
                    let _ = self.store.finish_cron_run(
                        cron_run_id,
                        "ok",
                        duration_ms,
                        Some(&output_text),
                        None,
                    );
                    final_payload = Some(payload);
                    last_err = None;
                    break;
                }
                Err(e) => {
                    if is_coordinator_turn_canceled(&e) {
                        let _ = self.store.append_message(
                            &session.id,
                            None,
                            "assistant",
                            "Stopped by user.",
                            &serde_json::json!({
                                "source": "cron",
                                "cron_job_id": job.id,
                                "cron_run_id": cron_run_id,
                                "cron_attempt": attempt,
                                "cron_status": "canceled",
                                "coordinator_cli": effective_executor_canonical,
                            }),
                        );
                        let _ = self.store.finish_cron_run(
                            cron_run_id,
                            "canceled",
                            duration_ms,
                            None,
                            Some("Stopped by user"),
                        );
                        was_canceled = true;
                        last_err = Some("Stopped by user".to_string());
                        break;
                    }
                    let msg = e.to_string();
                    if attempt == max_attempts {
                        let _ = self.store.append_message(
                            &session.id,
                            None,
                            "assistant",
                            &format!("Scheduled task failed: {msg}"),
                            &serde_json::json!({
                                "source": "cron",
                                "cron_job_id": job.id,
                                "cron_run_id": cron_run_id,
                                "cron_attempt": attempt,
                                "cron_status": "failed",
                                "error": msg,
                                "coordinator_cli": effective_executor_canonical,
                            }),
                        );
                    }
                    let _ = self.store.finish_cron_run(
                        cron_run_id,
                        "failed",
                        duration_ms,
                        None,
                        Some(&msg),
                    );
                    last_err = Some(msg);
                }
            }
        }

        if was_canceled {
            let _ = self.store.record_cron_run(
                &job.id,
                "canceled",
                Some("Stopped by user"),
                next_run_at,
                disable_after,
            );
            let _ = self.events.emit(
                "cron.finished",
                Some(&session.id),
                None,
                Some(&effective_target_id),
                serde_json::json!({
                    "job_id": job.id,
                    "status": "canceled",
                    "session_id": session.id,
                }),
            );
            return Ok(serde_json::json!({
                "canceled": true,
                "job_id": job.id,
                "session_id": session.id,
            }));
        }

        if let Some(payload) = final_payload {
            if job.delete_after_run && job.schedule_kind == CronScheduleKind::Once {
                let _ = self.store.delete_cron_job(&job.id);
            } else {
                let _ = self.store.record_cron_run(
                    &job.id,
                    "ok",
                    None,
                    next_run_at,
                    disable_after,
                );
            }
            let _ = self.events.emit(
                "cron.finished",
                Some(&session.id),
                None,
                Some(&effective_target_id),
                serde_json::json!({"job_id": job.id, "status": "ok", "result": payload}),
            );
            if let Some(ref ch_id) = job.delivery_channel_id
                && !ch_id.trim().is_empty()
                && let Some(text) = delivery_text
            {
                let _ = self.events.emit(
                    "cron.deliver",
                    Some(&session.id),
                    None,
                    Some(&effective_target_id),
                    serde_json::json!({
                        "job_id": job.id,
                        "job_name": job.name,
                        "channel_id": ch_id,
                        "target_id": job.delivery_target_id,
                        "target_type": job.delivery_target_type,
                        "text": format!("[Cron: {}]\n{}", job.name, text),
                    }),
                );
            }
            Ok(payload)
        } else {
            let msg = last_err.unwrap_or_else(|| "unknown cron error".to_string());
            let _ = self.store.record_cron_run(
                &job.id,
                "failed",
                Some(&msg),
                next_run_at,
                disable_after,
            );
            let _ = self.events.emit(
                "cron.finished",
                Some(&session.id),
                None,
                Some(&effective_target_id),
                serde_json::json!({"job_id": job.id, "status": "failed", "error": msg}),
            );
            bail!("{msg}")
        }
    }

    /// Create a persistent DAG orchestration and immediately dispatch all ready root tickets.
    pub async fn create_orchestration(
        self: &Arc<Self>,
        session_id: &str,
        title: &str,
        objective: &str,
        workspace_path: &str,
        specs: &[TicketSpec],
        auto_start: bool,
    ) -> Result<ProjectSnapshot> {
        let snapshot =
            self.store
                .create_project_dag(session_id, title, objective, workspace_path, specs)?;
        let _ = self.events.emit(
            "project.created",
            Some(session_id),
            None,
            None,
            serde_json::to_value(&snapshot)?,
        );
        if auto_start {
            self.dispatch_ready_tickets(&snapshot.project.id).await?;
        }
        Ok(self
            .store
            .get_project_snapshot(&snapshot.project.id)?
            .unwrap_or(snapshot))
    }

    pub async fn dispatch_ready_tickets(self: &Arc<Self>, project_id: &str) -> Result<Vec<Dispatch>> {
        let Some(snap) = self.store.get_project_snapshot(project_id)? else {
            return Ok(vec![]);
        };
        let mut launched = Vec::new();
        for ticket in snap.tickets {
            if ticket.state != TicketState::Ready {
                continue;
            }
            let req = DispatchRequest {
                session_id: snap.project.session_id.clone(),
                project_id: Some(snap.project.id.clone()),
                ticket_id: Some(ticket.id.clone()),
                target_id: ticket.target_id.clone(),
                executor: ticket.executor.clone(),
                model: ticket.model.clone(),
                reasoning_effort: None,
                permission_mode: None,
                surface: ticket.surface,
                workspace_path: snap.project.workspace_path.clone(),
                worktree_policy: ticket.worktree_policy,
                prompt: build_worker_prompt(&ticket),
                resume_session_id: None,
                bypass_permissions: false,
                raw_command_override: None,
            };
            match self.dispatch(req).await {
                Ok(d) => {
                    let _ = self.store.mark_ticket_running(&ticket.id, &d.id);
                    launched.push(d);
                }
                Err(e) => {
                    warn!(ticket_id = %ticket.id, error = %e, "failed to dispatch ready ticket");
                    let _ = self.store.advance_ticket_and_project(
                        &snap.project.id,
                        &ticket.id,
                        TicketState::Failed,
                        Some(&e.to_string()),
                    );
                }
            }
        }
        Ok(launched)
    }

    /// Launch a single isolated agent dispatch on a local or SSH target.
    pub async fn dispatch(self: &Arc<Self>, req: DispatchRequest) -> Result<Dispatch> {
        let session = self
            .store
            .get_session(&req.session_id)?
            .with_context(|| format!("session '{}' not found", req.session_id))?;
        let target = self
            .store
            .get_target(&req.target_id)?
            .with_context(|| format!("target '{}' not found", req.target_id))?;

        let adapter = if req.raw_command_override.is_none() {
            Some(
                self.adapters
                    .get(&req.executor)
                    .with_context(|| format!("unknown CLI executor '{}'", req.executor))?
                    .clone(),
            )
        } else {
            self.adapters.get(&req.executor).cloned()
        };

        let dispatch_id = Uuid::new_v4().to_string();
        let lease = WorkerLease::mint(&dispatch_id, &session.id, 1);

        // Ensure tunnel + remote socket if SSH target.
        let hook_socket_for_target = if target.kind == TargetKind::Ssh {
            if let Some(existing) = self.ssh.active_remote_socket(&target.id) {
                existing
            } else {
                self.ssh.connect_tunnel(&target).await?
            }
        } else {
            self.injector.ensure_local_scripts()?;
            self.ssh.local_hook_socket().to_string_lossy().to_string()
        };

        let turn_ctx = TurnContextDocument {
            version: 1,
            session_id: session.id.clone(),
            session_key: session.session_key.clone(),
            dispatch_id: dispatch_id.clone(),
            attempt: 1,
            target_id: target.id.clone(),
            target_name: target.name.clone(),
            executor: req.executor.clone(),
            socket_path: hook_socket_for_target.clone(),
            lease_token: lease.token.clone(),
            issued_at: Utc::now(),
        };

        // Materialize isolated RuntimeHome WITH safe credential projection and scoped hooks.
        let materialized = self
            .injector
            .materialize_runtime_home(
                &target,
                &session.session_key,
                &req.executor,
                Some(&turn_ctx),
            )
            .await?;

        // Provision isolated git worktree if policy requests it.
        let worktree_path = self
            .maybe_provision_worktree(
                &target,
                &req.workspace_path,
                &dispatch_id,
                req.worktree_policy,
            )
            .await;
        let effective_cwd = worktree_path
            .clone()
            .unwrap_or_else(|| req.workspace_path.clone());

        // Gracefully downgrade tmux -> headless when tmux is unavailable on the target host.
        let mut effective_surface = req.surface;
        let mut surface_note: Option<String> = None;
        if effective_surface == ExecutionSurface::Tmux {
            let has_tmux = if target.capabilities.has_tmux {
                true
            } else {
                self.ssh
                    .run_command(&target, "command -v tmux >/dev/null 2>&1", Duration::from_secs(5))
                    .await
                    .map(|o| o.ok())
                    .unwrap_or(false)
            };
            if !has_tmux {
                effective_surface = ExecutionSurface::Headless;
                surface_note = Some("tmux unavailable on target; fell back to headless".to_string());
            }
        }

        let tmux_session = if effective_surface == ExecutionSurface::Tmux {
            Some(format!("sa-{}", &dispatch_id[..8]))
        } else {
            None
        };

        let now = Utc::now();
        let dispatch = Dispatch {
            id: dispatch_id.clone(),
            session_id: session.id.clone(),
            project_id: req.project_id.clone(),
            ticket_id: req.ticket_id.clone(),
            target_id: target.id.clone(),
            executor: req.executor.clone(),
            model: req.model.clone(),
            surface: effective_surface,
            workspace_path: req.workspace_path.clone(),
            worktree_path: worktree_path.clone(),
            runtime_home_path: materialized.runtime_home.clone(),
            tmux_session: tmux_session.clone(),
            cli_session_id: req.resume_session_id.clone(),
            pid: None,
            prompt: req.prompt.clone(),
            attempt: 1,
            state: DispatchState::Launching,
            current_tool: None,
            progress_note: surface_note,
            stop_reason: None,
            exit_code: None,
            summary: None,
            diff_stat: None,
            modified_files: vec![],
            tail_output: None,
            last_heartbeat_at: now,
            created_at: now,
            updated_at: now,
        };
        self.store.insert_dispatch(&dispatch, &lease.token_hash)?;
        let _ = self.events.emit(
            "dispatch.launched",
            Some(&dispatch.session_id),
            Some(&dispatch.id),
            Some(&dispatch.target_id),
            serde_json::to_value(&dispatch)?,
        );

        let worker_bin = if target.kind == TargetKind::Local {
            self.config
                .local_engine_scripts_dir()
                .join("adeck-daemon-worker.py")
                .to_string_lossy()
                .to_string()
        } else {
            "$HOME/.adeck/adeck-daemon/engine/adeck-daemon-worker.py".to_string()
        };

        let mut env_pairs: Vec<(String, String)> = vec![
            (
                "ADECK_DAEMON_TURN_CONTEXT_FILE".into(),
                materialized.turn_context_file.clone(),
            ),
            ("ADECK_DAEMON_HOOK_SOCKET_PATH".into(), hook_socket_for_target),
            ("ADECK_DAEMON_DISPATCH_ID".into(), dispatch_id.clone()),
            ("ADECK_DAEMON_SESSION_ID".into(), session.id.clone()),
            ("ADECK_DAEMON_LEASE_TOKEN".into(), lease.token.clone()),
            ("ADECK_DAEMON_TARGET_ID".into(), target.id.clone()),
            ("ADECK_DAEMON_TARGET_NAME".into(), target.name.clone()),
            ("ADECK_DAEMON_WORKER_CLI".into(), worker_bin),
        ];
        if let Some(ref adp) = adapter {
            env_pairs.push((adp.runtime_home_env.clone(), materialized.state_dir.clone()));
        }

        let runtime_defaults = self.store.load_runtime_defaults().unwrap_or_default();
        let mut effective_req = req;
        effective_req.surface = effective_surface;
        if effective_req.reasoning_effort.is_none() {
            effective_req.reasoning_effort = runtime_defaults.default_reasoning_effort.clone();
        }
        if effective_req.permission_mode.is_none() && !effective_req.bypass_permissions {
            if let Some(mode) = runtime_defaults.default_permission_mode.clone() {
                effective_req.permission_mode = Some(mode);
            } else if runtime_defaults.permission_policy.as_deref() == Some("auto_allow_all") {
                effective_req.bypass_permissions = true;
            }
        }
        let argv = build_executor_argv(&effective_req, adapter.as_ref());

        match effective_surface {
            ExecutionSurface::Headless => {
                self.spawn_headless(
                    dispatch.clone(),
                    target,
                    effective_cwd,
                    env_pairs,
                    argv,
                );
            }
            ExecutionSurface::Tmux => {
                let tmux_name = tmux_session.clone().unwrap();
                self.spawn_tmux(
                    &dispatch,
                    &target,
                    &tmux_name,
                    &effective_cwd,
                    &env_pairs,
                    &argv,
                )
                .await?;
            }
        }

        Ok(self
            .store
            .get_dispatch(&dispatch_id)?
            .unwrap_or(dispatch))
    }

    fn spawn_headless(
        self: &Arc<Self>,
        dispatch: Dispatch,
        target: Target,
        cwd: String,
        env_pairs: Vec<(String, String)>,
        argv: Vec<String>,
    ) {
        let (cancel_tx, mut cancel_rx) = watch::channel(false);
        self.cancel_handles
            .lock()
            .unwrap()
            .insert(dispatch.id.clone(), cancel_tx);

        let broker = Arc::clone(self);
        tokio::spawn(async move {
            let mut cmd = if target.kind == TargetKind::Local {
                let mut c = Command::new(&argv[0]);
                c.args(&argv[1..]);
                c.current_dir(&cwd);
                for (k, v) in &env_pairs {
                    c.env(k, v);
                }
                c
            } else {
                let inner = build_remote_shell_command(&cwd, &env_pairs, &argv);
                let login_wrapped = wrap_remote_login_shell(&inner);
                let cp = broker.ssh.control_socket_path_for(&target);
                let mut c = Command::new("/usr/bin/ssh");
                c.args(SshManager::base_ssh_args(&target, Some(&cp)));
                c.arg(target.ssh_destination());
                c.arg(login_wrapped);
                c
            };

            cmd.stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .kill_on_drop(true);
            #[cfg(unix)]
            cmd.process_group(0);

            let mut child = match cmd.spawn() {
                Ok(c) => c,
                Err(e) => {
                    let msg = format!("failed to spawn executor: {e}");
                    let _ = broker.finalize_and_advance(
                        &dispatch,
                        DispatchState::Failed,
                        Some("spawn_failed"),
                        Some(-1),
                        Some(&msg),
                        None,
                    );
                    broker.cancel_handles.lock().unwrap().remove(&dispatch.id);
                    return;
                }
            };

            let pid = child.id();
            let mut pg_guard = ProcessGroupGuard::new(pid);
            let _ = broker.store.update_dispatch_progress(
                &dispatch.id,
                Some(DispatchState::Running),
                pid,
                None,
                None,
                None,
                None,
            );

            let stdout = child.stdout.take();
            let stderr = child.stderr.take();
            let tail_buf = Arc::new(Mutex::new(Vec::<String>::new()));

            let out_task = stdout.map(|s| {
                let buf = Arc::clone(&tail_buf);
                let store = Arc::clone(&broker.store);
                let did = dispatch.id.clone();
                tokio::spawn(async move {
                    let mut lines = BufReader::new(s).lines();
                    while let Ok(Some(line)) = lines.next_line().await {
                        if let Some(csid) = extract_cli_session_id(&line) {
                            let _ = store.update_dispatch_progress(
                                &did,
                                None,
                                None,
                                Some(&csid),
                                None,
                                None,
                                None,
                            );
                        }
                        push_tail_line(&buf, line);
                    }
                })
            });

            let err_task = stderr.map(|s| {
                let buf = Arc::clone(&tail_buf);
                tokio::spawn(async move {
                    let mut lines = BufReader::new(s).lines();
                    while let Ok(Some(line)) = lines.next_line().await {
                        push_tail_line(&buf, format!("[stderr] {line}"));
                    }
                })
            });

            let canceled = tokio::select! {
                _ = wait_for_cancel(&mut cancel_rx) => {
                    terminate_process_group(pid);
                    let _ = child.kill().await;
                    true
                }
                _ = child.wait() => false,
            };

            let status = child.wait().await.ok();
            pg_guard.disarm();
            if canceled {
                if let Some(t) = out_task {
                    t.abort();
                }
                if let Some(t) = err_task {
                    t.abort();
                }
            } else {
                if let Some(t) = out_task {
                    let _ = t.await;
                }
                if let Some(t) = err_task {
                    let _ = t.await;
                }
            }
            broker.cancel_handles.lock().unwrap().remove(&dispatch.id);

            let tail = tail_buf.lock().unwrap().join("\n");
            let current = broker.store.get_dispatch(&dispatch.id).ok().flatten();
            if current.as_ref().is_some_and(|d| d.state.is_terminal()) {
                return;
            }

            let exit_code = status.and_then(|s| s.code()).unwrap_or(-1);
            let final_state = if canceled {
                DispatchState::Canceled
            } else if exit_code == 0 {
                DispatchState::Completed
            } else {
                DispatchState::Failed
            };
            let stop_reason = if canceled {
                "canceled"
            } else if exit_code == 0 {
                "process_exit_ok"
            } else {
                "process_exit_nonzero"
            };
            let summary = extract_best_summary(&tail);
            let diff_stat = broker
                .capture_git_diff_stat(&target, &cwd)
                .await
                .unwrap_or(None);

            let _ = broker.finalize_and_advance(
                &dispatch,
                final_state,
                Some(stop_reason),
                Some(exit_code),
                summary.as_deref(),
                diff_stat.as_deref(),
            );
            let _ = broker.store.update_dispatch_progress(
                &dispatch.id,
                None,
                None,
                None,
                None,
                None,
                Some(&tail),
            );
        });
    }

    async fn spawn_tmux(
        &self,
        dispatch: &Dispatch,
        target: &Target,
        tmux_name: &str,
        cwd: &str,
        env_pairs: &[(String, String)],
        argv: &[String],
    ) -> Result<()> {
        let inner = build_remote_shell_command(cwd, env_pairs, argv);
        let wrapped = wrap_remote_login_shell(&inner);
        let tmux_cmd = format!(
            "tmux new-session -d -s {} -c {} {}",
            shell_quote(tmux_name),
            shell_quote(cwd),
            shell_quote(&wrapped),
        );
        let out = self
            .ssh
            .run_command(target, &tmux_cmd, Duration::from_secs(15))
            .await?;
        if !out.ok() {
            let _ = self.store.finalize_dispatch(
                &dispatch.id,
                DispatchState::Failed,
                Some("tmux_spawn_failed"),
                Some(out.exit_code),
                Some(out.stderr.trim()),
                None,
                None,
                None,
            );
            bail!("tmux spawn failed on '{}': {}", target.name, out.stderr.trim());
        }
        self.store.update_dispatch_progress(
            &dispatch.id,
            Some(DispatchState::Running),
            None,
            None,
            None,
            Some(&format!("running in tmux session {tmux_name}")),
            None,
        )?;
        info!(dispatch_id = %dispatch.id, tmux = %tmux_name, target = %target.name, "launched detached tmux agent");
        Ok(())
    }

    pub async fn steer(&self, dispatch_id: &str, message: &str) -> Result<serde_json::Value> {
        let disp = self
            .store
            .get_dispatch(dispatch_id)?
            .with_context(|| format!("dispatch '{dispatch_id}' not found"))?;
        let target = self
            .store
            .get_target(&disp.target_id)?
            .with_context(|| format!("target '{}' not found", disp.target_id))?;

        let Some(tmux_name) = disp.tmux_session.as_deref() else {
            bail!("dispatch '{dispatch_id}' is not running on tmux surface; use followup instead");
        };
        let cmd = format!(
            "tmux send-keys -t {} -l {} && tmux send-keys -t {} Enter",
            shell_quote(tmux_name),
            shell_quote(message),
            shell_quote(tmux_name),
        );
        let out = self
            .ssh
            .run_command(&target, &cmd, Duration::from_secs(10))
            .await?;
        if !out.ok() {
            bail!("tmux steer failed: {}", out.stderr.trim());
        }
        let _ = self.events.emit(
            "dispatch.steered",
            Some(&disp.session_id),
            Some(&disp.id),
            Some(&disp.target_id),
            serde_json::json!({"dispatch_id": disp.id, "message": message}),
        );
        Ok(serde_json::json!({"ok": true, "dispatch_id": disp.id}))
    }

    pub async fn followup(self: &Arc<Self>, dispatch_id: &str, prompt: &str) -> Result<Dispatch> {
        let prev = self
            .store
            .get_dispatch(dispatch_id)?
            .with_context(|| format!("dispatch '{dispatch_id}' not found"))?;
        let req = DispatchRequest {
            session_id: prev.session_id,
            project_id: prev.project_id,
            ticket_id: prev.ticket_id,
            target_id: prev.target_id,
            executor: prev.executor,
            model: prev.model,
            reasoning_effort: None,
            permission_mode: None,
            surface: prev.surface,
            workspace_path: prev.worktree_path.unwrap_or(prev.workspace_path),
            worktree_policy: WorktreePolicy::Never,
            prompt: prompt.to_string(),
            resume_session_id: prev.cli_session_id,
            bypass_permissions: false,
            raw_command_override: None,
        };
        self.dispatch(req).await
    }

    pub async fn inspect_tail(&self, dispatch_id: &str, lines: usize) -> Result<String> {
        let disp = self
            .store
            .get_dispatch(dispatch_id)?
            .with_context(|| format!("dispatch '{dispatch_id}' not found"))?;
        if let Some(tmux_name) = disp.tmux_session.as_deref()
            && !disp.state.is_terminal()
            && let Some(target) = self.store.get_target(&disp.target_id)?
        {
            let cmd = format!(
                "tmux capture-pane -pt {} -S -{}",
                shell_quote(tmux_name),
                lines.clamp(10, 500)
            );
            if let Ok(out) = self.ssh.run_command(&target, &cmd, Duration::from_secs(8)).await
                && out.ok()
            {
                let _ = self.store.update_dispatch_progress(
                    dispatch_id,
                    None,
                    None,
                    None,
                    None,
                    None,
                    Some(&out.stdout),
                );
                return Ok(out.stdout);
            }
        }
        Ok(disp.tail_output.unwrap_or_default())
    }

    pub async fn stop(&self, dispatch_id: &str) -> Result<bool> {
        if let Some(tx) = self.cancel_handles.lock().unwrap().remove(dispatch_id) {
            let _ = tx.send(true);
        }
        let Some(disp) = self.store.get_dispatch(dispatch_id)? else {
            return Ok(false);
        };
        if let Some(tmux_name) = disp.tmux_session.as_deref()
            && let Some(target) = self.store.get_target(&disp.target_id)?
        {
            let cmd = format!("tmux kill-session -t {}", shell_quote(tmux_name));
            let _ = self
                .ssh
                .run_command(&target, &cmd, Duration::from_secs(8))
                .await;
        }
        if !disp.state.is_terminal() {
            let _ = self.finalize_and_advance(
                &disp,
                DispatchState::Canceled,
                Some("stopped_by_user"),
                None,
                Some("Stopped by user"),
                None,
            );
        }
        Ok(true)
    }

    pub fn attach_command(&self, dispatch_id: &str) -> Result<String> {
        let disp = self
            .store
            .get_dispatch(dispatch_id)?
            .with_context(|| format!("dispatch '{dispatch_id}' not found"))?;
        let tmux_name = disp
            .tmux_session
            .as_deref()
            .context("dispatch does not have an attachable tmux session")?;
        let target = self
            .store
            .get_target(&disp.target_id)?
            .with_context(|| format!("target '{}' not found", disp.target_id))?;

        if target.kind == TargetKind::Local {
            Ok(format!("tmux attach -t {}", shell_quote(tmux_name)))
        } else {
            let mut parts = vec!["ssh".to_string(), "-t".to_string()];
            if let Some(port) = target.port {
                parts.push("-p".to_string());
                parts.push(port.to_string());
            }
            if let Some(id) = target
                .identity_file
                .as_deref()
                .filter(|s| !s.trim().is_empty())
            {
                parts.push("-i".to_string());
                parts.push(shell_quote(id));
            }
            parts.push(shell_quote(&target.ssh_destination()));
            parts.push(shell_quote(&format!(
                "tmux attach -t {}",
                shell_quote(tmux_name)
            )));
            Ok(parts.join(" "))
        }
    }

    /// Run one Coordinator (AdeckDaemon brain) turn using a locally installed CLI
    /// Execute a Coordinator turn by invoking the configured CLI
    /// agent (`claude` / `codex` / `agy` / etc.) inside the session's isolated RuntimeHome
    /// (with auth projection!), persisting and natively resuming `coordinator_cli_session_id`.
    pub async fn run_coordinator_turn(
        self: &Arc<Self>,
        req: CoordinatorTurnRequest,
    ) -> Result<CoordinatorTurnResult> {
        self.run_coordinator_turn_streaming(req, |_| {}).await
    }

    /// Execute a Coordinator turn while streaming real-time incremental deltas
    /// and status updates through both `on_event` and the daemon's ephemeral event bus.
    pub async fn run_coordinator_turn_streaming<F>(
        self: &Arc<Self>,
        req: CoordinatorTurnRequest,
        mut on_event: F,
    ) -> Result<CoordinatorTurnResult>
    where
        F: FnMut(CoordinatorTurnStreamEvent) + Send,
    {
        let mut session = self
            .store
            .get_session(&req.session_id)?
            .with_context(|| format!("session '{}' not found", req.session_id))?;
        let local_target = self
            .store
            .get_target("local")?
            .context("built-in local target missing")?;

        let agent_ref = req
            .agent_id
            .as_deref()
            .or(session.agent_id.as_deref())
            .unwrap_or("assistant");
        let logical_agent: Option<LogicalAgent> = self.store.get_agent(agent_ref).ok().flatten();

        let runtime_defaults = self.store.load_runtime_defaults().unwrap_or_default();

        let cli_id = req
            .coordinator_cli
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .or_else(|| session.default_executor.as_deref().filter(|s| !s.trim().is_empty()))
            .or_else(|| {
                logical_agent
                    .as_ref()
                    .and_then(|a| a.default_executor.as_deref())
                    .filter(|s| !s.trim().is_empty())
            })
            .or_else(|| {
                runtime_defaults
                    .default_coordinator_cli
                    .as_deref()
                    .filter(|s| !s.trim().is_empty())
            })
            .unwrap_or(&self.config.default_coordinator_cli);

        let (adapter, binary) = self
            .resolve_executor_binary(cli_id)
            .with_context(|| {
                format!(
                    "coordinator CLI '{cli_id}' is not installed on local PATH; install it or set ADECK_DAEMON_COORDINATOR_CLI"
                )
            })?;

        let materialized = self
            .injector
            .materialize_runtime_home(
                &local_target,
                &session.session_key,
                &format!("coord-{}", adapter.id),
                None,
            )
            .await?;

        let cwd = self.store.ensure_session_workspace(
            &self.config,
            &mut session,
            req.workspace_path.as_deref(),
            req.agent_id.as_deref(),
        )?;

        let existing_cli_sid = session.coordinator_cli_session_id.clone();
        let global_executor = runtime_defaults
            .default_coordinator_cli
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let bot_effective_executor = logical_agent
            .as_ref()
            .and_then(|a| a.default_executor.as_deref())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or(global_executor);
        let effective_model = req
            .model
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                if self.canonical_executor_matches(bot_effective_executor, &adapter.id) {
                    logical_agent
                        .as_ref()
                        .and_then(|a| a.default_model.as_deref())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                } else {
                    None
                }
            })
            .or_else(|| {
                if self.canonical_executor_matches(global_executor, &adapter.id) {
                    runtime_defaults
                        .default_model
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                } else {
                    None
                }
            })
            .map(ToString::to_string);

        let effective_reasoning_effort = req
            .reasoning_effort
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                logical_agent
                    .as_ref()
                    .and_then(|a| a.default_reasoning_effort.as_deref())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
            .or_else(|| {
                runtime_defaults
                    .default_reasoning_effort
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
            .map(ToString::to_string);

        let effective_permission_mode = req
            .permission_mode
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                logical_agent
                    .as_ref()
                    .and_then(|a| a.default_permission_mode.as_deref())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
            .or_else(|| {
                runtime_defaults
                    .default_permission_mode
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            })
            .map(ToString::to_string)
            .or_else(|| {
                if runtime_defaults.permission_policy.as_deref() == Some("auto_allow_all") {
                    Some("fullAccess".to_string())
                } else {
                    None
                }
            });

        let channel_kind = if session.session_key.starts_with("cron:") {
            "cron".to_string()
        } else {
            session.channel_kind.as_str().to_string()
        };
        let run_id = Uuid::new_v4().to_string();
        let started_at = Utc::now().to_rfc3339();
        self.record_coordinator_turn_started(CoordinatorTurnSnapshot {
            run_id: run_id.clone(),
            session_id: session.id.clone(),
            session_key: session.session_key.clone(),
            session_title: session.title.clone(),
            channel_kind,
            channel_id: session.channel_id.clone(),
            agent_id: req.agent_id.clone().or_else(|| session.agent_id.clone()),
            coordinator_cli: adapter.id.clone(),
            model: effective_model.clone(),
            workspace_path: cwd.clone(),
            pid: None,
            resumed: existing_cli_sid.is_some() && adapter.supports_resume,
            phase: CoordinatorTurnPhase::Running,
            interrupted_by_restart: false,
            status_text: Some("Starting turn…".to_string()),
            prompt_preview: compact_single_line(&req.prompt, 160),
            last_error: None,
            output_char_count: 0,
            exit_code: None,
            started_at: started_at.clone(),
            updated_at: started_at,
            finished_at: None,
        });
        let mut turn_guard = CoordinatorTurnGuard::new(Arc::clone(self), run_id.clone());
        let (cancel_token, mut cancel_rx) = self.register_session_turn_cancel(&session.id);
        let _cancel_guard = SessionTurnCancelGuard {
            broker: Arc::clone(self),
            session_id: session.id.clone(),
            token: cancel_token,
        };

        let turn_timeouts = coordinator_turn_timeouts_for(&runtime_defaults);

        // Try native --resume first when we already have a stored CLI session ID.
        if let Some(ref resume_id) = existing_cli_sid
            && adapter.supports_resume
        {
            let mut emitted_any_progress = false;
            let resume_attempt = self
                .invoke_coordinator_cli_streaming(
                    &run_id,
                    &adapter,
                    &binary,
                    &materialized.state_dir,
                    &cwd,
                    &session,
                    logical_agent.as_ref(),
                    effective_model.as_deref(),
                    effective_reasoning_effort.as_deref(),
                    effective_permission_mode.as_deref(),
                    &req,
                    Some(resume_id.as_str()),
                    turn_timeouts,
                    &mut cancel_rx,
                    |ev| {
                        if matches!(
                            ev,
                            CoordinatorTurnStreamEvent::Delta { .. }
                                | CoordinatorTurnStreamEvent::Activity { .. }
                        ) {
                            emitted_any_progress = true;
                        }
                        on_event(ev);
                    },
                )
                .await;

            match resume_attempt {
                Ok(res) if res.exit_code == 0 => {
                    if let Some(ref new_sid) = res.cli_session_id {
                        let _ = self
                            .store
                            .update_session_coordinator_cli_session_id(&session.id, Some(new_sid));
                    }
                    self.finish_coordinator_turn(
                        &run_id,
                        CoordinatorTurnPhase::Completed,
                        Some(res.exit_code),
                        Some(res.reply.chars().count()),
                        None,
                    );
                    turn_guard.disarm();
                    return Ok(res);
                }
                Ok(_) if !emitted_any_progress && !*cancel_rx.borrow() => {
                    // Fast non-zero exit before any streamed progress typically means
                    // the stored CLI session ID expired or was evicted; fall back to
                    // a fresh turn below.
                }
                Ok(_) if *cancel_rx.borrow() => {
                    self.finish_coordinator_turn(
                        &run_id,
                        CoordinatorTurnPhase::Stopped,
                        None,
                        None,
                        Some("Stopped by user".to_string()),
                    );
                    turn_guard.disarm();
                    return Err(CoordinatorTurnCanceledError.into());
                }
                Ok(res) => {
                    // The resumed turn already made progress before exiting non-zero;
                    // do not silently replay the entire prompt from scratch.
                    self.finish_coordinator_turn(
                        &run_id,
                        CoordinatorTurnPhase::Failed,
                        Some(res.exit_code),
                        Some(res.reply.chars().count()),
                        Some(format!("Coordinator CLI exited with code {}", res.exit_code)),
                    );
                    turn_guard.disarm();
                    return Ok(res);
                }
                Err(err) => {
                    // Never silently launch a second full turn after a user cancel,
                    // timeout, or process failure during resume.
                    let phase = if is_coordinator_turn_canceled(&err) {
                        CoordinatorTurnPhase::Stopped
                    } else {
                        CoordinatorTurnPhase::Failed
                    };
                    self.finish_coordinator_turn(
                        &run_id,
                        phase,
                        None,
                        None,
                        Some(err.to_string()),
                    );
                    turn_guard.disarm();
                    return Err(err);
                }
            }
        }

        // Fresh turn (first turn or fallback after expired resume session).
        let res = match self
            .invoke_coordinator_cli_streaming(
                &run_id,
                &adapter,
                &binary,
                &materialized.state_dir,
                &cwd,
                &session,
                logical_agent.as_ref(),
                effective_model.as_deref(),
                effective_reasoning_effort.as_deref(),
                effective_permission_mode.as_deref(),
                &req,
                None,
                turn_timeouts,
                &mut cancel_rx,
                &mut on_event,
            )
            .await
        {
            Ok(res) => res,
            Err(err) => {
                let phase = if is_coordinator_turn_canceled(&err) {
                    CoordinatorTurnPhase::Stopped
                } else {
                    CoordinatorTurnPhase::Failed
                };
                self.finish_coordinator_turn(
                    &run_id,
                    phase,
                    None,
                    None,
                    Some(err.to_string()),
                );
                turn_guard.disarm();
                return Err(err);
            }
        };

        if res.exit_code == 0
            && let Some(ref new_sid) = res.cli_session_id
        {
            let _ = self
                .store
                .update_session_coordinator_cli_session_id(&session.id, Some(new_sid));
        }
        let (phase, last_error) = if res.exit_code == 0 {
            (CoordinatorTurnPhase::Completed, None)
        } else {
            (
                CoordinatorTurnPhase::Failed,
                Some(format!("Coordinator CLI exited with code {}", res.exit_code)),
            )
        };
        self.finish_coordinator_turn(
            &run_id,
            phase,
            Some(res.exit_code),
            Some(res.reply.chars().count()),
            last_error,
        );
        turn_guard.disarm();
        Ok(res)
    }

    fn emit_turn_stream_event(&self, run_id: &str, event: &CoordinatorTurnStreamEvent) {
        match event {
            CoordinatorTurnStreamEvent::Started {
                session_id,
                coordinator_cli,
                resumed,
            } => {
                let _ = self.update_coordinator_turn(run_id, |turn| {
                    turn.coordinator_cli = coordinator_cli.clone();
                    turn.resumed = *resumed;
                    turn.status_text = Some("Thinking…".to_string());
                });
                self.events.emit_ephemeral(
                    "turn.status",
                    Some(session_id),
                    None,
                    Some("local"),
                    serde_json::json!({
                        "run_id": run_id,
                        "session_id": session_id,
                        "coordinator_cli": coordinator_cli,
                        "resumed": resumed,
                        "status": "Thinking…",
                    }),
                );
            }
            CoordinatorTurnStreamEvent::Delta {
                session_id,
                delta,
                accumulated_len,
            } => {
                let _ = self.update_coordinator_turn(run_id, |turn| {
                    turn.output_char_count = *accumulated_len;
                });
                self.events.emit_ephemeral(
                    "turn.delta",
                    Some(session_id),
                    None,
                    Some("local"),
                    serde_json::json!({
                        "run_id": run_id,
                        "session_id": session_id,
                        "delta": delta,
                        "accumulated_len": accumulated_len,
                    }),
                );
            }
            CoordinatorTurnStreamEvent::Status { session_id, status } => {
                let _ = self.update_coordinator_turn(run_id, |turn| {
                    turn.status_text = Some(status.clone());
                });
                self.events.emit_ephemeral(
                    "turn.status",
                    Some(session_id),
                    None,
                    Some("local"),
                    serde_json::json!({
                        "run_id": run_id,
                        "session_id": session_id,
                        "status": status,
                    }),
                );
            }
            CoordinatorTurnStreamEvent::Activity {
                session_id,
                activity,
            } => {
                self.events.emit_ephemeral(
                    "turn.activity",
                    Some(session_id),
                    None,
                    Some("local"),
                    serde_json::json!({
                        "run_id": run_id,
                        "session_id": session_id,
                        "activity": activity,
                    }),
                );
            }
            CoordinatorTurnStreamEvent::Usage { session_id, usage } => {
                self.events.emit_ephemeral(
                    "turn.usage",
                    Some(session_id),
                    None,
                    Some("local"),
                    serde_json::json!({
                        "run_id": run_id,
                        "session_id": session_id,
                        "usage": usage,
                    }),
                );
            }
            CoordinatorTurnStreamEvent::Reset { session_id } => {
                let _ = self.update_coordinator_turn(run_id, |turn| {
                    turn.output_char_count = 0;
                });
                self.events.emit_ephemeral(
                    "turn.reset",
                    Some(session_id),
                    None,
                    Some("local"),
                    serde_json::json!({
                        "run_id": run_id,
                        "session_id": session_id,
                    }),
                );
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    async fn invoke_coordinator_cli_streaming<F>(
        &self,
        run_id: &str,
        adapter: &adeck_daemon_core::CliAdapter,
        binary: &str,
        state_dir: &str,
        cwd: &str,
        session: &adeck_daemon_core::Session,
        logical_agent: Option<&LogicalAgent>,
        effective_model: Option<&str>,
        effective_reasoning_effort: Option<&str>,
        effective_permission_mode: Option<&str>,
        req: &CoordinatorTurnRequest,
        resume_id: Option<&str>,
        timeouts: CoordinatorTurnTimeouts,
        cancel_rx: &mut watch::Receiver<bool>,
        mut on_event: F,
    ) -> Result<CoordinatorTurnResult>
    where
        F: FnMut(CoordinatorTurnStreamEvent) + Send,
    {
        if *cancel_rx.borrow() {
            return Err(CoordinatorTurnCanceledError.into());
        }
        let prompt_text = if resume_id.is_some() {
            // Native resume already holds full session history & system instructions.
            req.prompt.clone()
        } else {
            let targets = self.store.list_targets().unwrap_or_default();
            let target_summary: Vec<String> = targets
                .iter()
                .map(|t| {
                    format!(
                        "- {} ({:?}, status={:?}, clis={:?})",
                        t.name, t.kind, t.status, t.capabilities.installed_clis
                    )
                })
                .collect();
            let recent_msgs = self.store.list_messages(&session.id, 12).unwrap_or_default();
            let history_block: String = recent_msgs
                .iter()
                .map(|m| format!("[{}] {}", m.role, m.content))
                .collect::<Vec<_>>()
                .join("\n");

            let agent_id_opt = logical_agent.map(|a| a.id.as_str());
            let memories = self
                .store
                .list_active_memories_for_projection(agent_id_opt, 10)
                .unwrap_or_default();
            let memory_block = if memories.is_empty() {
                "(none)".to_string()
            } else {
                memories
                    .iter()
                    .map(|m| {
                        let pin_tag = if m.pinned { "[pinned] " } else { "" };
                        format!("- {pin_tag}[{}] {}: {}", m.layer, m.summary, m.content)
                    })
                    .collect::<Vec<_>>()
                    .join("\n")
            };

            let rules = self
                .store
                .list_vault_configs(Some("rule"), false)
                .unwrap_or_default();
            let rules_block = rules
                .iter()
                .filter(|r| r.enabled)
                .take(8)
                .map(|r| {
                    let body = r
                        .payload
                        .get("markdown")
                        .or_else(|| r.payload.get("content"))
                        .and_then(|v| v.as_str())
                        .unwrap_or(&r.description);
                    format!("- {}: {}", r.title, body.chars().take(280).collect::<String>())
                })
                .collect::<Vec<_>>()
                .join("\n");
            let rules_section = if rules_block.is_empty() {
                String::new()
            } else {
                format!("User personal rules (synced across all Agents):\n{rules_block}\n\n")
            };

            let persona_block = match logical_agent {
                Some(a) => format!(
                    "Role: {} ({})\nInstructions: {}\nStyle: {}\n",
                    a.title, a.name, a.system_prompt, a.soul
                ),
                None => String::new(),
            };

            let all_agents = self.store.list_agents().unwrap_or_default();
            let enabled_agent_ids: std::collections::HashSet<&str> = all_agents
                .iter()
                .filter(|a| a.enabled)
                .map(|a| a.id.as_str())
                .collect();

            let delegation_rules_block: String = logical_agent
                .map(|a| {
                    a.delegation_rules
                        .iter()
                        .filter(|r| {
                            r.enabled
                                && !r.target_bot_id.trim().is_empty()
                                && !r.when.trim().is_empty()
                                && r.target_bot_id != a.id
                                && enabled_agent_ids.contains(r.target_bot_id.as_str())
                        })
                        .map(|r| {
                            let extra = if r.instructions.trim().is_empty() {
                                String::new()
                            } else {
                                format!(" Instructions: {}", r.instructions.trim())
                            };
                            format!(
                                "- When: {} -> Delegate to `{}` (`{bin} bridge delegate_to_bot --payload '{{\"bot_id\":\"{}\",\"prompt\":\"<self-contained task>\",\"session_id\":\"{session_id}\",\"workspace_path\":\"<optional repo path>\"}}'`).{extra}",
                                r.when.trim(),
                                r.target_bot_id.trim(),
                                r.target_bot_id.trim(),
                                bin = req.adeck_daemon_bin,
                                session_id = session.id,
                            )
                        })
                        .collect::<Vec<_>>()
                        .join("\n")
                })
                .unwrap_or_default();
            let delegation_rules_section = if delegation_rules_block.is_empty() {
                String::new()
            } else {
                format!(
                    "Configured task delegation rules (follow these routing rules instead of implementing matched tasks directly):\n{delegation_rules_block}\n\n"
                )
            };

            let peer_bots_block: String = all_agents
                .iter()
                .filter(|peer| peer.enabled && Some(peer.id.as_str()) != agent_id_opt)
                .take(12)
                .map(|peer| {
                    let mut meta_parts = Vec::new();
                    if let Some(exec) = peer.default_executor.as_deref().filter(|s| !s.trim().is_empty()) {
                        meta_parts.push(format!("executor={exec}"));
                    }
                    if let Some(model) = peer.default_model.as_deref().filter(|s| !s.trim().is_empty()) {
                        meta_parts.push(format!("model={model}"));
                    }
                    let meta_suffix = if meta_parts.is_empty() {
                        String::new()
                    } else {
                        format!(" [{}]", meta_parts.join(", "))
                    };
                    format!("- {} ({}): {}{}", peer.id, peer.title, peer.description, meta_suffix)
                })
                .collect::<Vec<_>>()
                .join("\n");
            let peer_bots_section = if peer_bots_block.is_empty() {
                String::new()
            } else {
                format!(
                    "Available peer Bots (delegate specialized tasks via `delegate_to_bot`):\n{peer_bots_block}\n\n"
                )
            };

            format!(
                "You are AdeckDaemon Coordinator for isolated session `{session_id}` (key: `{session_key}`).\n\
                 {persona_block}\
                 {delegation_rules_section}\
                 {peer_bots_section}\
                 Available execution targets:\n{targets}\n\n\
                 {rules_section}\
                 Relevant long-term memories (active, user-confirmed):\n{memories}\n\n\
                 To orchestrate targets, delegate to peer Bots, manage scheduled cron jobs, long-term memory, cross-session search, or proactive channel messages, \
                 invoke the AdeckDaemon Projected Bridge command:\n\
                   {bin} bridge <tool> --payload '<JSON>'\n\
                 Available bridge tools:\n\
                 - Targets & Execution: list_targets, probe_target, dispatch_agent, create_orchestration, inspect_dispatch, steer_dispatch, followup_dispatch, stop_dispatch\n\
                 - Approvals: list_attentions, respond_attention\n\
                 - Cron & Reminders: cron_list_jobs, cron_manage, cron_list_runs, cron_get_run\n\
                 - Memory & History: memory_add, memory_propose, memory_search, memory_remove, session_search\n\
                 - Bots & Agents: list_agents, delegate_to_bot, list_sessions, bot_list_channels, bot_send\n\
                 Always pass session_id=\"{session_id}\" when dispatching, delegating to peer Bots, or creating orchestrations.\n\
                 To delegate a task to a peer Bot (for example routing a coding task to `coder`), run:\n\
                   {bin} bridge delegate_to_bot --payload '{{\"bot_id\":\"coder\",\"prompt\":\"<self-contained task>\",\"session_id\":\"{session_id}\",\"workspace_path\":\"<optional repo path>\"}}'\n\n\
                 Execution efficiency rules:\n\
                 - Converge to a helpful answer promptly; avoid spiraling into dozens of sequential exploratory tool calls.\n\
                 - Batch related local inspections into a single shell command/script instead of running many tiny sequential Bash calls, and sample the most recent high-signal files/records rather than exhaustively crawling every log or transcript on disk.\n\
                 - For conversational, reflective, or creative requests, rely primarily on the provided memories/history plus at most 1-3 fast targeted lookups before writing your reply.\n\n\
                 Recent session conversation:\n{history}\n\n\
                 User request:\n{user_prompt}",
                session_id = session.id,
                session_key = session.session_key,
                persona_block = persona_block,
                delegation_rules_section = delegation_rules_section,
                peer_bots_section = peer_bots_section,
                targets = target_summary.join("\n"),
                memories = memory_block,
                bin = req.adeck_daemon_bin,
                history = history_block,
                user_prompt = req.prompt,
            )
        };

        if adapter.protocol == adeck_daemon_core::DriverProtocol::Acp {
            let mut extra_env = std::collections::BTreeMap::new();
            extra_env.insert(
                "ADECK_DAEMON_CONTROL_SOCKET".to_string(),
                req.bridge_control_socket.clone(),
            );
            if let Some(ref api_url) = req.bridge_base_url
                && !api_url.trim().is_empty()
            {
                extra_env.insert("ADECK_DAEMON_API_URL".to_string(), api_url.clone());
            }
            extra_env.insert("ADECK_DAEMON_SESSION_ID".to_string(), session.id.clone());

            return crate::acp_session::invoke_acp_turn_streaming(
                crate::acp_session::AcpTurnOptions {
                    pool: &self.acp_pool,
                    adapter,
                    binary,
                    state_dir: Some(state_dir),
                    cwd,
                    session_id: &session.id,
                    prompt: &prompt_text,
                    resume_id,
                    permission_mode: effective_permission_mode,
                    extra_env,
                    idle_timeout: timeouts.idle,
                    max_total_timeout: timeouts.max_total,
                },
                cancel_rx,
                |child_pid, was_resumed| {
                    let _ = self.update_coordinator_turn(run_id, |turn| {
                        turn.pid = child_pid;
                        turn.resumed = was_resumed;
                    });
                },
                |ev| {
                    self.emit_turn_stream_event(run_id, &ev);
                    on_event(ev);
                },
            )
            .await;
        }

        let mut cmd = Command::new(binary);
        cmd.current_dir(cwd);
        cmd.env(&adapter.runtime_home_env, state_dir);
        cmd.env("ADECK_DAEMON_CONTROL_SOCKET", &req.bridge_control_socket);
        if let Some(ref api_url) = req.bridge_base_url
            && !api_url.trim().is_empty()
        {
            cmd.env("ADECK_DAEMON_API_URL", api_url);
        }
        cmd.env("ADECK_DAEMON_SESSION_ID", &session.id);
        if adapter.id == "claude" && std::env::var_os("CLAUDE_CODE_ENABLE_TODO_TOOLS").is_none() {
            cmd.env("CLAUDE_CODE_ENABLE_TODO_TOOLS", "1");
        }

        cmd.args(build_coordinator_argv_with_options(
            adapter,
            effective_model,
            effective_reasoning_effort,
            effective_permission_mode,
            resume_id,
            &prompt_text,
        ));

        cmd.stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        #[cfg(unix)]
        cmd.process_group(0);

        let mut child = cmd
            .spawn()
            .with_context(|| format!("failed to launch coordinator CLI '{binary}'"))?;
        let child_pid = child.id();
        let mut pg_guard = ProcessGroupGuard::new(child_pid);
        let _ = self.update_coordinator_turn(run_id, |turn| {
            turn.pid = child_pid;
            turn.resumed = resume_id.is_some();
        });

        let started_ev = CoordinatorTurnStreamEvent::Started {
            session_id: session.id.clone(),
            coordinator_cli: adapter.id.clone(),
            resumed: resume_id.is_some(),
        };
        self.emit_turn_stream_event(run_id, &started_ev);
        on_event(started_ev);

        let stdout = child.stdout.take();
        let stderr = child.stderr.take();

        let stderr_task = tokio::spawn(async move {
            let mut collected = Vec::new();
            if let Some(mut err_stream) = stderr {
                let _ = err_stream.read_to_end(&mut collected).await;
            }
            String::from_utf8_lossy(&collected).trim().to_string()
        });

        let mut parser = self
            .adapters
            .driver(&adapter.id)
            .map(|d| CoordinatorStreamParser::from_driver(d.as_ref()))
            .unwrap_or_else(|| CoordinatorStreamParser::new(adapter.coordinator_output_format));
        let session_id = session.id.clone();
        let turn_started_at = tokio::time::Instant::now();
        let hard_deadline = timeouts.max_total.map(|d| turn_started_at + d);
        let mut idle_deadline = timeouts.idle.map(|d| turn_started_at + d);

        let (exit_code, stderr_text) = {
            if let Some(mut out_stream) = stdout {
                if adapter.coordinator_output_format
                    == adeck_daemon_core::CoordinatorOutputFormat::PlainText
                {
                    let mut buf = [0u8; 2048];
                    let mut pending_utf8 = Vec::<u8>::new();
                    loop {
                        let read_res = tokio::select! {
                            biased;
                            _ = wait_for_cancel(cancel_rx) => {
                                terminate_process_group(child_pid);
                                let _ = child.start_kill();
                                stderr_task.abort();
                                return Err(CoordinatorTurnCanceledError.into());
                            }
                            res = out_stream.read(&mut buf) => res?,
                            _ = wait_optional_deadline(idle_deadline) => {
                                terminate_process_group(child_pid);
                                let _ = child.start_kill();
                                stderr_task.abort();
                                anyhow::bail!(
                                    "coordinator CLI turn timed out after {}s with no output ({} steps completed)",
                                    timeouts.idle.map_or(0, |d| d.as_secs()),
                                    parser.activity_count()
                                );
                            }
                            _ = wait_optional_deadline(hard_deadline) => {
                                terminate_process_group(child_pid);
                                let _ = child.start_kill();
                                stderr_task.abort();
                                anyhow::bail!(
                                    "coordinator CLI turn exceeded max duration of {}m ({} steps completed)",
                                    timeouts.max_total.map_or(0, |d| d.as_secs() / 60),
                                    parser.activity_count()
                                );
                            }
                        };
                        if read_res == 0 {
                            if !pending_utf8.is_empty() {
                                let tail = String::from_utf8_lossy(&pending_utf8).into_owned();
                                pending_utf8.clear();
                                for parsed in parser.push_chunk(&tail) {
                                    emit_parsed_stream_update(
                                        self,
                                        run_id,
                                        &session_id,
                                        parsed,
                                        parser.accumulated_len(),
                                        &mut on_event,
                                    );
                                }
                            }
                            break;
                        }
                        if let Some(idle_dur) = timeouts.idle {
                            idle_deadline = Some(tokio::time::Instant::now() + idle_dur);
                        }
                        pending_utf8.extend_from_slice(&buf[..read_res]);
                        let valid_chunk = drain_valid_utf8_prefix(&mut pending_utf8);
                        if !valid_chunk.is_empty() {
                            for parsed in parser.push_chunk(&valid_chunk) {
                                emit_parsed_stream_update(
                                    self,
                                    run_id,
                                    &session_id,
                                    parsed,
                                    parser.accumulated_len(),
                                    &mut on_event,
                                );
                            }
                        }
                    }
                } else {
                    let mut lines = BufReader::new(out_stream).lines();
                    loop {
                        let next_line = tokio::select! {
                            biased;
                            _ = wait_for_cancel(cancel_rx) => {
                                terminate_process_group(child_pid);
                                let _ = child.start_kill();
                                stderr_task.abort();
                                return Err(CoordinatorTurnCanceledError.into());
                            }
                            res = lines.next_line() => res?,
                            _ = wait_optional_deadline(idle_deadline) => {
                                terminate_process_group(child_pid);
                                let _ = child.start_kill();
                                stderr_task.abort();
                                anyhow::bail!(
                                    "coordinator CLI turn timed out after {}s with no output ({} steps completed)",
                                    timeouts.idle.map_or(0, |d| d.as_secs()),
                                    parser.activity_count()
                                );
                            }
                            _ = wait_optional_deadline(hard_deadline) => {
                                terminate_process_group(child_pid);
                                let _ = child.start_kill();
                                stderr_task.abort();
                                anyhow::bail!(
                                    "coordinator CLI turn exceeded max duration of {}m ({} steps completed)",
                                    timeouts.max_total.map_or(0, |d| d.as_secs() / 60),
                                    parser.activity_count()
                                );
                            }
                        };
                        let Some(line) = next_line else {
                            break;
                        };
                        if let Some(idle_dur) = timeouts.idle {
                            idle_deadline = Some(tokio::time::Instant::now() + idle_dur);
                        }
                        for parsed in parser.push_line(&line) {
                            emit_parsed_stream_update(
                                self,
                                run_id,
                                &session_id,
                                parsed,
                                parser.accumulated_len(),
                                &mut on_event,
                            );
                        }
                    }
                }
            }

            let mut wait_deadline = tokio::time::Instant::now() + Duration::from_secs(30);
            if let Some(idle_dl) = idle_deadline {
                wait_deadline = wait_deadline.min(idle_dl);
            }
            if let Some(hard_dl) = hard_deadline {
                wait_deadline = wait_deadline.min(hard_dl);
            }
            let status = tokio::select! {
                biased;
                _ = wait_for_cancel(cancel_rx) => {
                    terminate_process_group(child_pid);
                    let _ = child.start_kill();
                    stderr_task.abort();
                    return Err(CoordinatorTurnCanceledError.into());
                }
                res = child.wait() => res?,
                _ = tokio::time::sleep_until(wait_deadline) => {
                    terminate_process_group(child_pid);
                    let _ = child.start_kill();
                    stderr_task.abort();
                    anyhow::bail!(
                        "coordinator CLI process did not exit after closing stdout ({} steps completed)",
                        parser.activity_count()
                    );
                }
            };
            pg_guard.disarm();
            let stderr_text = stderr_task.await.unwrap_or_default();
            (status.code().unwrap_or(-1), stderr_text)
        };

        let (reply, parsed_sid, activities, usage) = parser.finish(&stderr_text);

        Ok(CoordinatorTurnResult {
            session_id: session.id.clone(),
            coordinator_cli: adapter.id.clone(),
            cli_session_id: parsed_sid.or_else(|| resume_id.map(ToString::to_string)),
            resumed: resume_id.is_some(),
            reply,
            exit_code,
            activities,
            usage,
        })
    }

    /// Runs a single direct headless streaming turn for a CLI Agent inside the
    /// user's real workspace directory and normal CLI home/auth environment.
    /// Streams structured `CoordinatorTurnStreamEvent` updates (deltas, tool
    /// activities, thinking, usage) via `on_event` without touching Bot SQLite
    /// sessions or injecting the Bot Coordinator prompt.
    pub async fn run_direct_streaming_turn<F>(
        &self,
        req: DirectStreamTurnRequest,
        mut on_event: F,
    ) -> Result<CoordinatorTurnResult>
    where
        F: FnMut(CoordinatorTurnStreamEvent) + Send,
    {
        let session_id = req.session_id.trim().to_string();
        if session_id.is_empty() {
            anyhow::bail!("session_id must not be empty");
        }
        let workspace = req.workspace_path.trim().to_string();
        let workspace_path = std::path::Path::new(&workspace);
        if workspace.is_empty() || !workspace_path.is_dir() {
            anyhow::bail!("workspace directory does not exist: '{workspace}'");
        }
        let (adapter, binary) = self
            .resolve_executor_binary(&req.agent_id)
            .with_context(|| {
                format!("CLI agent '{}' is not installed on local PATH", req.agent_id)
            })?;
        let resume_id = req
            .resume_session_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && adapter.supports_resume);
        let model = req
            .model
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("default"));
        let effort = req
            .reasoning_effort
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty());
        let permission_mode = req
            .permission_mode
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty() && !s.eq_ignore_ascii_case("defaultMode"));

        let runtime_defaults = self.store.load_runtime_defaults().unwrap_or_default();
        let timeouts = coordinator_turn_timeouts_for(&runtime_defaults);

        let (cancel_token, mut cancel_rx) = self.register_session_turn_cancel(&session_id);
        let _cancel_guard = DirectTurnCancelGuard {
            broker: self,
            session_id: session_id.clone(),
            token: cancel_token,
        };
        if *cancel_rx.borrow() {
            return Err(CoordinatorTurnCanceledError.into());
        }

        if adapter.protocol == adeck_daemon_core::DriverProtocol::Acp {
            return crate::acp_session::invoke_acp_turn_streaming(
                crate::acp_session::AcpTurnOptions {
                    pool: &self.acp_pool,
                    adapter: &adapter,
                    binary: &binary,
                    state_dir: None,
                    cwd: &workspace,
                    session_id: &session_id,
                    prompt: &req.prompt,
                    resume_id,
                    permission_mode,
                    extra_env: std::collections::BTreeMap::new(),
                    idle_timeout: timeouts.idle,
                    max_total_timeout: timeouts.max_total,
                },
                &mut cancel_rx,
                |_, _| {},
                on_event,
            )
            .await;
        }

        let mut cmd = Command::new(&binary);
        cmd.current_dir(workspace_path);
        if adapter.id == "claude" && std::env::var_os("CLAUDE_CODE_ENABLE_TODO_TOOLS").is_none() {
            cmd.env("CLAUDE_CODE_ENABLE_TODO_TOOLS", "1");
        }
        cmd.args(build_coordinator_argv_with_options(
            &adapter,
            model,
            effort,
            permission_mode,
            resume_id,
            &req.prompt,
        ));
        cmd.stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        #[cfg(unix)]
        cmd.process_group(0);

        let mut child = cmd
            .spawn()
            .with_context(|| format!("failed to launch streaming CLI '{binary}'"))?;
        let child_pid = child.id();
        let mut pg_guard = ProcessGroupGuard::new(child_pid);

        on_event(CoordinatorTurnStreamEvent::Started {
            session_id: session_id.clone(),
            coordinator_cli: adapter.id.clone(),
            resumed: resume_id.is_some(),
        });

        let stdout = child.stdout.take();
        let stderr = child.stderr.take();
        let stderr_task = tokio::spawn(async move {
            let mut collected = Vec::new();
            if let Some(mut err_stream) = stderr {
                let _ = err_stream.read_to_end(&mut collected).await;
            }
            String::from_utf8_lossy(&collected).trim().to_string()
        });

        let mut parser = self
            .adapters
            .driver(&adapter.id)
            .map(|d| CoordinatorStreamParser::from_driver(d.as_ref()))
            .unwrap_or_else(|| CoordinatorStreamParser::new(adapter.coordinator_output_format));
        let turn_started_at = tokio::time::Instant::now();
        let hard_deadline = timeouts.max_total.map(|d| turn_started_at + d);
        let mut idle_deadline = timeouts.idle.map(|d| turn_started_at + d);

        let (exit_code, stderr_text) = {
            if let Some(mut out_stream) = stdout {
                if adapter.coordinator_output_format
                    == adeck_daemon_core::CoordinatorOutputFormat::PlainText
                {
                    let mut buf = [0u8; 2048];
                    let mut pending_utf8 = Vec::<u8>::new();
                    loop {
                        let read_res = tokio::select! {
                            biased;
                            _ = wait_for_cancel(&mut cancel_rx) => {
                                terminate_process_group(child_pid);
                                let _ = child.start_kill();
                                stderr_task.abort();
                                return Err(CoordinatorTurnCanceledError.into());
                            }
                            res = out_stream.read(&mut buf) => res?,
                            _ = wait_optional_deadline(idle_deadline) => {
                                terminate_process_group(child_pid);
                                let _ = child.start_kill();
                                stderr_task.abort();
                                anyhow::bail!(
                                    "streaming CLI turn timed out after {}s with no output ({} steps completed)",
                                    timeouts.idle.map_or(0, |d| d.as_secs()),
                                    parser.activity_count()
                                );
                            }
                            _ = wait_optional_deadline(hard_deadline) => {
                                terminate_process_group(child_pid);
                                let _ = child.start_kill();
                                stderr_task.abort();
                                anyhow::bail!(
                                    "streaming CLI turn exceeded max duration of {}m ({} steps completed)",
                                    timeouts.max_total.map_or(0, |d| d.as_secs() / 60),
                                    parser.activity_count()
                                );
                            }
                        };
                        if read_res == 0 {
                            if !pending_utf8.is_empty() {
                                let tail = String::from_utf8_lossy(&pending_utf8).into_owned();
                                pending_utf8.clear();
                                for parsed in parser.push_chunk(&tail) {
                                    emit_direct_stream_update(
                                        &session_id,
                                        parsed,
                                        parser.accumulated_len(),
                                        &mut on_event,
                                    );
                                }
                            }
                            break;
                        }
                        if let Some(idle_dur) = timeouts.idle {
                            idle_deadline = Some(tokio::time::Instant::now() + idle_dur);
                        }
                        pending_utf8.extend_from_slice(&buf[..read_res]);
                        let valid_chunk = drain_valid_utf8_prefix(&mut pending_utf8);
                        if !valid_chunk.is_empty() {
                            for parsed in parser.push_chunk(&valid_chunk) {
                                emit_direct_stream_update(
                                    &session_id,
                                    parsed,
                                    parser.accumulated_len(),
                                    &mut on_event,
                                );
                            }
                        }
                    }
                } else {
                    let mut lines = BufReader::new(out_stream).lines();
                    loop {
                        let next_line = tokio::select! {
                            biased;
                            _ = wait_for_cancel(&mut cancel_rx) => {
                                terminate_process_group(child_pid);
                                let _ = child.start_kill();
                                stderr_task.abort();
                                return Err(CoordinatorTurnCanceledError.into());
                            }
                            res = lines.next_line() => res?,
                            _ = wait_optional_deadline(idle_deadline) => {
                                terminate_process_group(child_pid);
                                let _ = child.start_kill();
                                stderr_task.abort();
                                anyhow::bail!(
                                    "streaming CLI turn timed out after {}s with no output ({} steps completed)",
                                    timeouts.idle.map_or(0, |d| d.as_secs()),
                                    parser.activity_count()
                                );
                            }
                            _ = wait_optional_deadline(hard_deadline) => {
                                terminate_process_group(child_pid);
                                let _ = child.start_kill();
                                stderr_task.abort();
                                anyhow::bail!(
                                    "streaming CLI turn exceeded max duration of {}m ({} steps completed)",
                                    timeouts.max_total.map_or(0, |d| d.as_secs() / 60),
                                    parser.activity_count()
                                );
                            }
                        };
                        let Some(line) = next_line else {
                            break;
                        };
                        if let Some(idle_dur) = timeouts.idle {
                            idle_deadline = Some(tokio::time::Instant::now() + idle_dur);
                        }
                        for parsed in parser.push_line(&line) {
                            emit_direct_stream_update(
                                &session_id,
                                parsed,
                                parser.accumulated_len(),
                                &mut on_event,
                            );
                        }
                    }
                }
            }

            let mut wait_deadline = tokio::time::Instant::now() + Duration::from_secs(30);
            if let Some(idle_dl) = idle_deadline {
                wait_deadline = wait_deadline.min(idle_dl);
            }
            if let Some(hard_dl) = hard_deadline {
                wait_deadline = wait_deadline.min(hard_dl);
            }
            let status = tokio::select! {
                biased;
                _ = wait_for_cancel(&mut cancel_rx) => {
                    terminate_process_group(child_pid);
                    let _ = child.start_kill();
                    stderr_task.abort();
                    return Err(CoordinatorTurnCanceledError.into());
                }
                res = child.wait() => res?,
                _ = tokio::time::sleep_until(wait_deadline) => {
                    terminate_process_group(child_pid);
                    let _ = child.start_kill();
                    stderr_task.abort();
                    anyhow::bail!(
                        "streaming CLI process did not exit after closing stdout ({} steps completed)",
                        parser.activity_count()
                    );
                }
            };
            pg_guard.disarm();
            let stderr_text = stderr_task.await.unwrap_or_default();
            (status.code().unwrap_or(-1), stderr_text)
        };

        let (reply, parsed_sid, activities, usage) = parser.finish(&stderr_text);
        Ok(CoordinatorTurnResult {
            session_id,
            coordinator_cli: adapter.id.clone(),
            cli_session_id: parsed_sid.or_else(|| resume_id.map(ToString::to_string)),
            resumed: resume_id.is_some(),
            reply,
            exit_code,
            activities,
            usage,
        })
    }

    fn finalize_and_advance(
        &self,
        dispatch: &Dispatch,
        state: DispatchState,
        stop_reason: Option<&str>,
        exit_code: Option<i32>,
        summary: Option<&str>,
        diff_stat: Option<&str>,
    ) -> Result<()> {
        let updated = self.store.finalize_dispatch(
            &dispatch.id,
            state,
            stop_reason,
            exit_code,
            summary,
            diff_stat,
            None,
            None,
        )?;
        let _ = self.events.emit(
            "dispatch.finished",
            Some(&dispatch.session_id),
            Some(&dispatch.id),
            Some(&dispatch.target_id),
            serde_json::json!({
                "dispatch_id": dispatch.id,
                "state": state,
                "stop_reason": stop_reason,
                "exit_code": exit_code,
                "summary": summary,
            }),
        );

        if let Some(d) = updated
            && let (Some(pid), Some(tid)) = (d.project_id, d.ticket_id)
        {
            let tstate = match state {
                DispatchState::Completed => TicketState::Succeeded,
                DispatchState::Canceled => TicketState::Canceled,
                _ => TicketState::Failed,
            };
            if let Ok((pstate, newly_ready)) =
                self.store
                    .advance_ticket_and_project(&pid, &tid, tstate, summary)
            {
                let _ = self.events.emit(
                    "project.advanced",
                    Some(&d.session_id),
                    Some(&d.id),
                    Some(&d.target_id),
                    serde_json::json!({
                        "project_id": pid,
                        "project_state": pstate,
                        "ready_ticket_ids": newly_ready.iter().map(|t| &t.id).collect::<Vec<_>>(),
                    }),
                );
            }
        }
        Ok(())
    }

    async fn maybe_provision_worktree(
        &self,
        target: &Target,
        workspace_path: &str,
        dispatch_id: &str,
        policy: WorktreePolicy,
    ) -> Option<String> {
        if matches!(policy, WorktreePolicy::Never) {
            return None;
        }
        let check_cmd = format!(
            "git -C {} rev-parse --is-inside-work-tree",
            shell_quote(workspace_path)
        );
        let check = self
            .ssh
            .run_command(target, &check_cmd, Duration::from_secs(6))
            .await
            .ok()?;
        if !check.ok() || check.stdout.trim() != "true" {
            return None;
        }
        let short = &dispatch_id[..8];
        let wt_dir = if target.kind == TargetKind::Local {
            self.config
                .worktrees_dir()
                .join(format!("wt-{short}"))
                .to_string_lossy()
                .to_string()
        } else {
            format!("$HOME/.adeck/adeck-daemon/worktrees/wt-{short}")
        };
        let branch = format!("adeck-daemon/{short}");
        let add_cmd = format!(
            "mkdir -p \"$(dirname {wt})\" && git -C {repo} worktree add -b {branch} {wt} HEAD",
            wt = if target.kind == TargetKind::Local {
                shell_quote(&wt_dir)
            } else {
                format!("\"{wt_dir}\"")
            },
            repo = shell_quote(workspace_path),
            branch = shell_quote(&branch),
        );
        let res = self
            .ssh
            .run_command(target, &add_cmd, Duration::from_secs(20))
            .await
            .ok()?;
        if res.ok() {
            if target.kind == TargetKind::Ssh {
                let pwd = self
                    .ssh
                    .run_command(
                        target,
                        &format!("cd \"{wt_dir}\" && pwd"),
                        Duration::from_secs(5),
                    )
                    .await
                    .ok()
                    .filter(|o| o.ok())
                    .map(|o| o.stdout.trim().to_string());
                return pwd.or(Some(wt_dir));
            }
            Some(wt_dir)
        } else {
            None
        }
    }

    async fn capture_git_diff_stat(&self, target: &Target, cwd: &str) -> Result<Option<String>> {
        let cmd = format!("git -C {} diff --stat", shell_quote(cwd));
        let out = self
            .ssh
            .run_command(target, &cmd, Duration::from_secs(6))
            .await?;
        let trimmed = out.stdout.trim();
        if out.ok() && !trimmed.is_empty() {
            Ok(Some(trimmed.to_string()))
        } else {
            Ok(None)
        }
    }
}

fn compute_next_cron_run(job: &CronJob, now: chrono::DateTime<Utc>) -> (chrono::DateTime<Utc>, bool) {
    match job.schedule_kind {
        CronScheduleKind::Once => (now + chrono::Duration::days(3650), true),
        CronScheduleKind::Cron => {
            if let Some(ref expr) = job.cron_expr
                && let Ok(sched) = CronSchedule::parse(expr)
            {
                let tz_offset = parse_tz_offset_minutes(&job.timezone);
                if let Ok(next) = sched.next_after(now, tz_offset) {
                    return (next, false);
                }
            }
            (now + chrono::Duration::seconds(job.interval_secs.max(60) as i64), false)
        }
        CronScheduleKind::Interval => (
            now + chrono::Duration::seconds(job.interval_secs.max(10) as i64),
            false,
        ),
    }
}

fn wrap_remote_login_shell(inner_cmd: &str) -> String {
    let with_path = format!(
        "export PATH=\"$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$PATH\"; {inner_cmd}"
    );
    format!("\"${{SHELL:-/bin/sh}}\" -lc {}", shell_quote(&with_path))
}

#[cfg_attr(not(test), allow(dead_code))]
fn build_coordinator_argv(
    adapter: &adeck_daemon_core::CliAdapter,
    effective_model: Option<&str>,
    resume_id: Option<&str>,
    prompt_text: &str,
) -> Vec<String> {
    build_coordinator_argv_with_options(adapter, effective_model, None, None, resume_id, prompt_text)
}

fn build_coordinator_argv_with_options(
    adapter: &adeck_daemon_core::CliAdapter,
    effective_model: Option<&str>,
    reasoning_effort: Option<&str>,
    permission_mode: Option<&str>,
    resume_id: Option<&str>,
    prompt_text: &str,
) -> Vec<String> {
    let cli = adeck_agent_core::CliContract {
        runtime_home_env: adapter.runtime_home_env.clone(),
        headless_args: adapter.headless_args.clone(),
        coordinator_args: adapter.coordinator_args.clone(),
        prompt_mode: adapter.prompt_mode,
        prompt_flag: adapter.prompt_flag.clone(),
        prompt_separator: adapter.prompt_separator,
        resume_style: adapter.resume_style,
        resume_flag: adapter.resume_flag.clone(),
        model_flag: adapter.model_flag.clone(),
        permission_bypass_args: adapter.permission_bypass_args.clone(),
        protocol: adapter.protocol,
        coordinator_output_format: adapter.coordinator_output_format,
    };
    let mut args = Vec::new();
    let base = if cli.coordinator_args.is_empty() {
        cli.headless_args.as_slice()
    } else {
        cli.coordinator_args.as_slice()
    };
    let (pre_resume_flags, mut extra_flags) =
        adeck_agent_core::argv::permission_mode_flags(&adapter.id, permission_mode, false, &cli);
    let (resolved_model, effort_flags) =
        adeck_agent_core::argv::resolve_model_and_effort_flags(
            &adapter.id,
            effective_model,
            reasoning_effort,
        );
    extra_flags.extend(effort_flags);
    adeck_agent_core::argv::append_non_interactive_args_with_pre_resume(
        &mut args,
        base,
        &pre_resume_flags,
        &extra_flags,
        &cli,
        resolved_model.as_deref(),
        resume_id,
        prompt_text,
    );
    args
}

#[derive(Debug, Clone, PartialEq)]
enum ParsedStreamUpdate {
    Delta(String),
    Status(String),
    Activity(CoordinatorActivity),
    Usage(CoordinatorUsage),
}

struct CoordinatorTurnGuard {
    broker: Arc<ExecutionBroker>,
    run_id: String,
    armed: bool,
}

impl CoordinatorTurnGuard {
    fn new(broker: Arc<ExecutionBroker>, run_id: String) -> Self {
        Self {
            broker,
            run_id,
            armed: true,
        }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for CoordinatorTurnGuard {
    fn drop(&mut self) {
        if self.armed {
            self.broker.finish_coordinator_turn(
                &self.run_id,
                CoordinatorTurnPhase::Stopped,
                None,
                None,
                None,
            );
        }
    }
}

fn trim_coordinator_turns(turns: &mut VecDeque<CoordinatorTurnSnapshot>) {
    while turns.len() > MAX_RETAINED_COORDINATOR_TURNS {
        if let Some(pos) = turns
            .iter()
            .rposition(|t| t.phase != CoordinatorTurnPhase::Running)
        {
            turns.remove(pos);
        } else {
            break;
        }
    }
}

fn seed_coordinator_turns(
    event_bus: &EventBus,
    store: &StateStore,
) -> (VecDeque<CoordinatorTurnSnapshot>, Vec<CoordinatorTurnSnapshot>) {
    let mut out = VecDeque::new();
    let mut interrupted = Vec::new();
    let mut seen_runs = HashSet::new();
    let mut seen_interrupted_sessions = HashSet::new();
    let mut events = event_bus.list_recent_coordinator_turn_events(80);
    if events.is_empty()
        && let Ok(legacy) = store.list_recent_coordinator_turn_events(80)
    {
        events = legacy;
    }
    if events.is_empty() {
        return (out, interrupted);
    }
    let now = Utc::now();
    for ev in events {
        let Ok(mut snapshot) = serde_json::from_value::<CoordinatorTurnSnapshot>(ev.payload) else {
            continue;
        };
        if !seen_runs.insert(snapshot.run_id.clone()) {
            continue;
        }
        // Any turn left in `running` from a previous daemon process is no longer live.
        if snapshot.phase == CoordinatorTurnPhase::Running {
            let is_fresh = chrono::DateTime::parse_from_rfc3339(&snapshot.updated_at)
                .map(|dt| {
                    let age = now.signed_duration_since(dt.with_timezone(&Utc)).num_seconds();
                    age <= INTERRUPTED_TURN_FRESHNESS_SECS
                })
                .unwrap_or(true);
            snapshot.phase = CoordinatorTurnPhase::Stopped;
            snapshot.pid = None;
            snapshot.interrupted_by_restart = true;
            snapshot.status_text = Some("Interrupted by service restart".to_string());
            if snapshot.finished_at.is_none() {
                snapshot.finished_at = Some(now.to_rfc3339());
            }
            if is_fresh && seen_interrupted_sessions.insert(snapshot.session_id.clone()) {
                interrupted.push(snapshot.clone());
            }
        }
        out.push_back(snapshot);
        if out.len() >= MAX_RETAINED_COORDINATOR_TURNS {
            break;
        }
    }
    (out, interrupted)
}

fn compact_single_line(text: &str, max_chars: usize) -> String {
    let collapsed = text.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut iter = collapsed.chars();
    let prefix: String = iter.by_ref().take(max_chars).collect();
    if iter.next().is_some() {
        format!("{prefix}…")
    } else {
        prefix
    }
}

fn emit_direct_stream_update<F>(
    session_id: &str,
    update: ParsedStreamUpdate,
    accumulated_len: usize,
    on_event: &mut F,
) where
    F: FnMut(CoordinatorTurnStreamEvent),
{
    let ev = match update {
        ParsedStreamUpdate::Delta(delta) => CoordinatorTurnStreamEvent::Delta {
            session_id: session_id.to_string(),
            accumulated_len,
            delta,
        },
        ParsedStreamUpdate::Status(status) => CoordinatorTurnStreamEvent::Status {
            session_id: session_id.to_string(),
            status,
        },
        ParsedStreamUpdate::Activity(activity) => CoordinatorTurnStreamEvent::Activity {
            session_id: session_id.to_string(),
            activity,
        },
        ParsedStreamUpdate::Usage(usage) => CoordinatorTurnStreamEvent::Usage {
            session_id: session_id.to_string(),
            usage,
        },
    };
    on_event(ev);
}

struct DirectTurnCancelGuard<'a> {
    broker: &'a ExecutionBroker,
    session_id: String,
    token: u64,
}

impl Drop for DirectTurnCancelGuard<'_> {
    fn drop(&mut self) {
        self.broker
            .unregister_session_turn_cancel(&self.session_id, self.token);
    }
}

fn emit_parsed_stream_update<F>(
    broker: &ExecutionBroker,
    run_id: &str,
    session_id: &str,
    update: ParsedStreamUpdate,
    accumulated_len: usize,
    on_event: &mut F,
) where
    F: FnMut(CoordinatorTurnStreamEvent),
{
    let ev = match update {
        ParsedStreamUpdate::Delta(delta) => CoordinatorTurnStreamEvent::Delta {
            session_id: session_id.to_string(),
            accumulated_len,
            delta,
        },
        ParsedStreamUpdate::Status(status) => CoordinatorTurnStreamEvent::Status {
            session_id: session_id.to_string(),
            status,
        },
        ParsedStreamUpdate::Activity(activity) => CoordinatorTurnStreamEvent::Activity {
            session_id: session_id.to_string(),
            activity,
        },
        ParsedStreamUpdate::Usage(usage) => CoordinatorTurnStreamEvent::Usage {
            session_id: session_id.to_string(),
            usage,
        },
    };
    broker.emit_turn_stream_event(run_id, &ev);
    on_event(ev);
}

/// Drains the longest valid UTF-8 prefix from `pending`, leaving at most 3 trailing
/// incomplete multibyte UTF-8 bytes for the next read chunk.
fn drain_valid_utf8_prefix(pending: &mut Vec<u8>) -> String {
    match std::str::from_utf8(pending) {
        Ok(valid) => {
            let out = valid.to_string();
            pending.clear();
            out
        }
        Err(err) => {
            let valid_up_to = err.valid_up_to();
            if valid_up_to > 0 {
                let out = String::from_utf8_lossy(&pending[..valid_up_to]).into_owned();
                pending.drain(..valid_up_to);
                out
            } else if err.error_len().is_some() {
                // Invalid byte sequence (not an incomplete suffix): consume 1 byte lossily.
                let bad = pending.remove(0);
                String::from_utf8_lossy(&[bad]).into_owned()
            } else {
                String::new()
            }
        }
    }
}

struct CoordinatorStreamParser {
    decoder: Box<dyn adeck_agent_core::StreamDecoder>,
    seen_activity_ids: HashSet<String>,
    activity_timestamps: HashMap<String, f64>,
}

impl CoordinatorStreamParser {
    fn from_driver(driver: &dyn adeck_agent_core::AgentDriver) -> Self {
        Self {
            decoder: driver.create_stream_decoder(),
            seen_activity_ids: HashSet::new(),
            activity_timestamps: HashMap::new(),
        }
    }

    fn new(format: adeck_daemon_core::CoordinatorOutputFormat) -> Self {
        Self {
            decoder: adeck_agent_core::AgentRegistry::decoder_for_format(format),
            seen_activity_ids: HashSet::new(),
            activity_timestamps: HashMap::new(),
        }
    }

    fn now_epoch_secs() -> f64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs_f64())
            .unwrap_or(0.0)
    }

    fn stamp_activity(&mut self, mut activity: CoordinatorActivity) -> CoordinatorActivity {
        let ts = *self
            .activity_timestamps
            .entry(activity.id.clone())
            .or_insert_with(Self::now_epoch_secs);
        if activity.timestamp_secs.is_none() && ts > 0.0 {
            activity.timestamp_secs = Some(ts);
        }
        activity
    }

    fn activity_count(&self) -> usize {
        self.seen_activity_ids.len()
    }

    fn accumulated_len(&self) -> usize {
        self.decoder.accumulated_len()
    }

    fn map_events(
        &mut self,
        events: Vec<adeck_agent_core::CanonicalEvent>,
    ) -> Vec<ParsedStreamUpdate> {
        let mut out = Vec::new();
        for ev in events {
            match ev {
                adeck_agent_core::CanonicalEvent::Delta { text } => {
                    out.push(ParsedStreamUpdate::Delta(text));
                }
                adeck_agent_core::CanonicalEvent::Status { status } => {
                    out.push(ParsedStreamUpdate::Status(status));
                }
                adeck_agent_core::CanonicalEvent::Activity { activity } => {
                    self.seen_activity_ids.insert(activity.id.clone());
                    let stamped = self.stamp_activity(activity.into());
                    out.push(ParsedStreamUpdate::Activity(stamped));
                }
                adeck_agent_core::CanonicalEvent::Usage { usage } => {
                    out.push(ParsedStreamUpdate::Usage(usage.into()));
                }
                adeck_agent_core::CanonicalEvent::SessionId { .. }
                | adeck_agent_core::CanonicalEvent::Thinking { .. }
                | adeck_agent_core::CanonicalEvent::Subagent { .. }
                | adeck_agent_core::CanonicalEvent::AvailableTools { .. }
                | adeck_agent_core::CanonicalEvent::Error { .. } => {}
            }
        }
        out
    }

    fn push_chunk(&mut self, chunk: &str) -> Vec<ParsedStreamUpdate> {
        let events = self.decoder.push_chunk(chunk);
        self.map_events(events)
    }

    fn push_line(&mut self, line: &str) -> Vec<ParsedStreamUpdate> {
        let events = self.decoder.push_line(line);
        self.map_events(events)
    }

    fn finish(
        mut self,
        stderr: &str,
    ) -> (
        String,
        Option<String>,
        Vec<CoordinatorActivity>,
        Option<CoordinatorUsage>,
    ) {
        let finished = self.decoder.finish(stderr);
        let activities = finished
            .activities
            .into_iter()
            .map(|act| {
                let mut mapped: CoordinatorActivity = act.into();
                if mapped.timestamp_secs.is_none()
                    && let Some(&ts) = self.activity_timestamps.get(&mapped.id)
                    && ts > 0.0
                {
                    mapped.timestamp_secs = Some(ts);
                }
                mapped
            })
            .collect();
        self.activity_timestamps.clear();
        (
            finished.reply,
            finished.cli_session_id,
            activities,
            finished.usage.map(Into::into),
        )
    }
}

#[cfg(test)]
fn parse_coordinator_output(
    adapter: &adeck_daemon_core::CliAdapter,
    stdout: &str,
    stderr: &str,
) -> (String, Option<String>) {
    let mut parser = CoordinatorStreamParser::new(adapter.coordinator_output_format);
    for line in stdout.lines() {
        let _ = parser.push_line(line);
    }
    let (reply, sid, _, _) = parser.finish(stderr);
    (reply, sid)
}

#[cfg(test)]
fn parse_coordinator_output_with_activities(
    adapter: &adeck_daemon_core::CliAdapter,
    stdout: &str,
    stderr: &str,
) -> (
    String,
    Option<String>,
    Vec<CoordinatorActivity>,
    Option<CoordinatorUsage>,
) {
    let mut parser = CoordinatorStreamParser::new(adapter.coordinator_output_format);
    for line in stdout.lines() {
        let _ = parser.push_line(line);
    }
    parser.finish(stderr)
}

fn extract_best_summary(tail: &str) -> Option<String> {
    // Try extracting structured JSON result from Claude/Codex stream-json lines first.
    for line in tail.lines().rev() {
        let t = line.trim();
        if t.starts_with('{')
            && let Ok(v) = serde_json::from_str::<serde_json::Value>(t)
        {
            if let Some(r) = v.get("result").and_then(|x| x.as_str())
                && !r.trim().is_empty()
            {
                return Some(r.trim().chars().take(600).collect());
            }
            if let Some(r) = v
                .get("response")
                .or_else(|| v.get("result").and_then(|res| res.get("response")))
                .and_then(|x| x.as_str())
                && !r.trim().is_empty()
            {
                return Some(r.trim().chars().take(600).collect());
            }
            if v.get("type").and_then(|x| x.as_str()) == Some("item.completed")
                && let Some(text) = v
                    .get("item")
                    .and_then(|i| i.get("text"))
                    .and_then(|x| x.as_str())
                && !text.trim().is_empty()
            {
                return Some(text.trim().chars().take(600).collect());
            }
        }
    }
    tail.lines()
        .rev()
        .find(|l| !l.trim().is_empty())
        .map(|s| s.chars().take(400).collect::<String>())
}

fn build_worker_prompt(ticket: &Ticket) -> String {
    format!(
        "Task [{key}]: {title}\n\n{prompt}\n\n\
         When you finish, call `python3 \"$ADECK_DAEMON_WORKER_CLI\" done --outcome succeeded --summary \"<summary>\"`.\n\
         If you are blocked on a human decision, call `python3 \"$ADECK_DAEMON_WORKER_CLI\" ask --question \"<question>\"`.",
        key = ticket.ticket_key,
        title = ticket.title,
        prompt = ticket.prompt,
    )
}

fn build_executor_argv(
    req: &DispatchRequest,
    adapter: Option<&adeck_daemon_core::CliAdapter>,
) -> Vec<String> {
    if let Some(ref custom) = req.raw_command_override
        && !custom.is_empty()
    {
        return custom.clone();
    }
    let Some(adp) = adapter else {
        return vec![req.executor.clone(), req.prompt.clone()];
    };
    let bin = adp
        .binaries
        .first()
        .cloned()
        .unwrap_or_else(|| adp.id.clone());
    let mut argv = vec![bin];
    let resume_id = req
        .resume_session_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let model = req
        .model
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let cli = adeck_agent_core::CliContract {
        runtime_home_env: adp.runtime_home_env.clone(),
        headless_args: adp.headless_args.clone(),
        coordinator_args: adp.coordinator_args.clone(),
        prompt_mode: adp.prompt_mode,
        prompt_flag: adp.prompt_flag.clone(),
        prompt_separator: adp.prompt_separator,
        resume_style: adp.resume_style,
        resume_flag: adp.resume_flag.clone(),
        model_flag: adp.model_flag.clone(),
        permission_bypass_args: adp.permission_bypass_args.clone(),
        protocol: adp.protocol,
        coordinator_output_format: adp.coordinator_output_format,
    };
    let (pre_resume_flags, mut perm_flags) = adeck_agent_core::argv::permission_mode_flags(
        &adp.id,
        req.permission_mode.as_deref(),
        req.bypass_permissions,
        &cli,
    );
    let (resolved_model, effort_flags) = adeck_agent_core::argv::resolve_model_and_effort_flags(
        &adp.id,
        model,
        req.reasoning_effort.as_deref(),
    );
    perm_flags.extend(effort_flags);

    if req.surface == ExecutionSurface::Headless {
        adeck_agent_core::argv::append_non_interactive_args_with_pre_resume(
            &mut argv,
            &adp.headless_args,
            &pre_resume_flags,
            &perm_flags,
            &cli,
            resolved_model.as_deref(),
            resume_id,
            &req.prompt,
        );
        return argv;
    }

    argv.extend(pre_resume_flags);
    argv.extend(perm_flags);
    if let Some(m) = resolved_model.as_deref()
        && let Some(ref flag) = adp.model_flag
    {
        argv.push(flag.clone());
        argv.push(m.to_string());
    }
    if let Some(rid) = resume_id
        && let Some(ref flag) = adp.resume_flag
    {
        argv.push(flag.clone());
        argv.push(rid.to_string());
    }
    argv.push(req.prompt.clone());
    argv
}

fn build_remote_shell_command(cwd: &str, env_pairs: &[(String, String)], argv: &[String]) -> String {
    let mut parts = Vec::new();
    parts.push(format!("cd {} &&", shell_quote(cwd)));
    for (k, v) in env_pairs {
        if v.starts_with("$HOME/") {
            parts.push(format!("{k}=\"{v}\""));
        } else {
            parts.push(format!("{k}={}", shell_quote(v)));
        }
    }
    for arg in argv {
        parts.push(shell_quote(arg));
    }
    parts.join(" ")
}

fn push_tail_line(buf: &Mutex<Vec<String>>, line: String) {
    let mut guard = buf.lock().unwrap();
    guard.push(line);
    if guard.len() > 200 {
        let excess = guard.len() - 200;
        guard.drain(0..excess);
    }
}

fn extract_cli_session_id(line: &str) -> Option<String> {
    let trimmed = line.trim();
    if !trimmed.starts_with('{') {
        return None;
    }
    let val: serde_json::Value = serde_json::from_str(trimmed).ok()?;
    val.get("session_id")
        .or_else(|| val.get("sessionId"))
        .or_else(|| val.get("thread_id"))
        .or_else(|| val.get("conversation_id"))
        .or_else(|| val.get("result").and_then(|r| r.get("conversation_id")))
        .or_else(|| val.get("step_update").and_then(|u| u.get("conversation_id")))
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
}

#[cfg(test)]
mod tests {
    use super::*;
    use adeck_daemon_core::ChannelKind;

    #[tokio::test]
    async fn local_headless_dispatch_projects_auth_and_scoped_hooks() {
        let tmp = std::env::temp_dir().join(format!("sa-broker-{}", Uuid::new_v4().simple()));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        cfg.ensure_layout().unwrap();

        let store = Arc::new(StateStore::open(&cfg.db_path()).unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let adapters = CliAdapterRegistry::load_embedded().unwrap();
        let ssh = Arc::new(SshManager::new(
            Arc::clone(&store),
            events.clone(),
            cfg.hook_socket_path.clone(),
        ));
        let injector = Arc::new(SshInjector::new(
            cfg.clone(),
            Arc::clone(&store),
            Arc::clone(&ssh),
        ));
        let broker = ExecutionBroker::new(
            cfg.clone(),
            Arc::clone(&store),
            events.clone(),
            adapters,
            ssh,
            injector,
        );

        let (session, _) = store
            .resolve_or_create_session(
                "cli:broker-test",
                &[],
                None,
                ChannelKind::Cli,
                &serde_json::json!({}),
                None,
                None,
                None,
                None,
            )
            .unwrap();

        let mut rx = events.subscribe();
        let disp = broker
            .dispatch(DispatchRequest {
                session_id: session.id.clone(),
                project_id: None,
                ticket_id: None,
                target_id: "local".into(),
                executor: "claude".into(),
                model: None,
                reasoning_effort: None,
                permission_mode: None,
                surface: ExecutionSurface::Headless,
                workspace_path: tmp.to_string_lossy().to_string(),
                worktree_policy: WorktreePolicy::Never,
                prompt: "hello".into(),
                resume_session_id: None,
                bypass_permissions: false,
                raw_command_override: Some(vec![
                    "/bin/sh".into(),
                    "-c".into(),
                    "test -f \"$CLAUDE_CONFIG_DIR/settings.json\" && echo \"ok_scoped=$CLAUDE_CONFIG_DIR dispatch=$ADECK_DAEMON_DISPATCH_ID\"".into(),
                ]),
            })
            .await
            .unwrap();

        loop {
            let ev = tokio::time::timeout(Duration::from_secs(5), rx.recv())
                .await
                .unwrap()
                .unwrap();
            if ev.event_type == "dispatch.finished" && ev.dispatch_id.as_deref() == Some(&disp.id) {
                break;
            }
        }

        let finished = store.get_dispatch(&disp.id).unwrap().unwrap();
        assert_eq!(finished.state, DispatchState::Completed);
        assert_eq!(finished.exit_code, Some(0));
        let summary = finished.summary.unwrap_or_default();
        assert!(summary.contains("ok_scoped="), "summary was: {summary}");
        assert!(summary.contains(&disp.id), "summary was: {summary}");

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn parses_all_structured_coordinator_json_outputs() {
        let reg = CliAdapterRegistry::load_embedded().unwrap();

        let claude_json = r#"{"type":"result","result":"All done!","session_id":"cl-sess-123"}"#;
        let (reply, sid) = parse_coordinator_output(reg.get("claude").unwrap(), claude_json, "");
        assert_eq!(reply, "All done!");
        assert_eq!(sid.as_deref(), Some("cl-sess-123"));

        let cursor_json = "warning line\n{\"type\":\"result\",\"result\":\"Cursor done!\",\"session_id\":\"cur-sess-7\"}";
        let (reply_cur, sid_cur) =
            parse_coordinator_output(reg.get("cursor").unwrap(), cursor_json, "");
        assert_eq!(reply_cur, "Cursor done!");
        assert_eq!(sid_cur.as_deref(), Some("cur-sess-7"));

        let codex_jsonl = "{\"type\":\"thread.started\",\"thread_id\":\"th-999\"}\n{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"Fixed bug.\"}}";
        let (reply2, sid2) = parse_coordinator_output(reg.get("codex").unwrap(), codex_jsonl, "");
        assert_eq!(reply2, "Fixed bug.");
        assert_eq!(sid2.as_deref(), Some("th-999"));

        let (reply_trae, sid_trae) =
            parse_coordinator_output(reg.get("traecli").unwrap(), codex_jsonl, "");
        assert_eq!(reply_trae, "Fixed bug.");
        assert_eq!(sid_trae.as_deref(), Some("th-999"));

        let agy_json = r#"{"conversation_id":"conv-456","status":"SUCCESS","response":"你好！\n"}"#;
        let (reply3, sid3) = parse_coordinator_output(reg.get("agy").unwrap(), agy_json, "");
        assert_eq!(reply3, "你好！");
        assert_eq!(sid3.as_deref(), Some("conv-456"));

        let opencode_jsonl = "{\"type\":\"step_start\",\"sessionID\":\"oc-42\"}\n{\"type\":\"text\",\"sessionID\":\"oc-42\",\"part\":{\"text\":\"OpenCode reply\"}}";
        let (reply_oc, sid_oc) =
            parse_coordinator_output(reg.get("opencode").unwrap(), opencode_jsonl, "");
        assert_eq!(reply_oc, "OpenCode reply");
        assert_eq!(sid_oc.as_deref(), Some("oc-42"));
    }

    #[test]
    fn coordinator_and_executor_argv_cover_all_cli_contracts() {
        let reg = CliAdapterRegistry::load_embedded().unwrap();

        let claude = reg.get("claude").unwrap();
        assert_eq!(
            build_coordinator_argv(claude, Some("sonnet"), Some("s1"), "--dash-prompt"),
            vec![
                "-p",
                "--output-format",
                "stream-json",
                "--verbose",
                "--include-partial-messages",
                "--resume",
                "s1",
                "--model",
                "sonnet",
                "--",
                "--dash-prompt",
            ]
        );

        let cursor = reg.get("cursor").unwrap();
        assert_eq!(
            build_coordinator_argv(cursor, Some("gpt-5"), Some("c1"), "- list files"),
            vec![
                "-p",
                "--output-format",
                "stream-json",
                "--trust",
                "--resume",
                "c1",
                "--model",
                "gpt-5",
                "--",
                "- list files",
            ]
        );

        let agy = reg.get("agy").unwrap();
        assert_eq!(
            build_coordinator_argv(agy, Some("gemini-4-neon-high"), Some("conv-1"), "你好"),
            vec![
                "--output-format",
                "stream-json",
                "--resume",
                "conv-1",
                "--model",
                "gemini-4-neon-high",
                "-p=你好",
            ]
        );

        let opencode = reg.get("opencode").unwrap();
        assert_eq!(
            build_coordinator_argv(opencode, Some("o3"), Some("oc-1"), "--check"),
            vec![
                "run",
                "--format",
                "json",
                "--session",
                "oc-1",
                "--model",
                "o3",
                "--",
                "--check",
            ]
        );

        let gemini = reg.get("gemini").unwrap();
        assert_eq!(
            build_coordinator_argv(gemini, Some("gemini-2.5-pro"), None, "hello"),
            vec![
                "--output-format",
                "stream-json",
                "--model",
                "gemini-2.5-pro",
                "-p",
                "hello",
            ]
        );

        let agy_dispatch = build_executor_argv(
            &DispatchRequest {
                session_id: "s1".into(),
                project_id: None,
                ticket_id: None,
                target_id: "local".into(),
                executor: "antigravity".into(),
                model: Some("gemini-4-neon-high".into()),
                reasoning_effort: None,
                permission_mode: None,
                surface: ExecutionSurface::Headless,
                workspace_path: "/tmp".into(),
                worktree_policy: WorktreePolicy::Never,
                prompt: "--fix".into(),
                resume_session_id: Some("conv-2".into()),
                bypass_permissions: true,
                raw_command_override: None,
            },
            Some(agy),
        );
        assert_eq!(
            agy_dispatch,
            vec![
                "agy",
                "--output-format",
                "stream-json",
                "--dangerously-skip-permissions",
                "--resume",
                "conv-2",
                "--model",
                "gemini-4-neon-high",
                "-p=--fix",
            ]
        );

        let codex = reg.get("codex").unwrap();
        let codex_resume = build_executor_argv(
            &DispatchRequest {
                session_id: "s1".into(),
                project_id: None,
                ticket_id: None,
                target_id: "local".into(),
                executor: "codex".into(),
                model: Some("gpt-5".into()),
                reasoning_effort: None,
                permission_mode: None,
                surface: ExecutionSurface::Headless,
                workspace_path: "/tmp".into(),
                worktree_policy: WorktreePolicy::Never,
                prompt: "--continue".into(),
                resume_session_id: Some("th-1".into()),
                bypass_permissions: false,
                raw_command_override: None,
            },
            Some(codex),
        );
        assert_eq!(
            codex_resume,
            vec![
                "codex",
                "exec",
                "resume",
                "th-1",
                "--json",
                "--skip-git-repo-check",
                "--model",
                "gpt-5",
                "--",
                "--continue",
            ]
        );

        // Ensure NO adapter in the catalog ever places `--model` immediately after `-p`.
        for adapter in reg.all() {
            let argv = build_coordinator_argv(adapter, Some("test-model"), None, "hello");
            for pair in argv.windows(2) {
                assert!(
                    !(pair[0] == "-p" && pair[1] == "--model"),
                    "adapter '{}' placed --model directly after -p: {:?}",
                    adapter.id,
                    argv
                );
            }
        }
    }

    #[test]
    fn coordinator_argv_applies_reasoning_effort_and_permission_mode_across_all_clis() {
        let reg = CliAdapterRegistry::load_embedded().unwrap();

        // Antigravity: clean base model + effort + fullAccess, and legacy suffix stripping
        let agy = reg.get("agy").unwrap();
        assert_eq!(
            build_coordinator_argv_with_options(
                agy,
                Some("gemini-4-neon"),
                Some("xhigh"),
                Some("fullAccess"),
                Some("conv-1"),
                "ship it",
            ),
            vec![
                "--output-format",
                "stream-json",
                "--dangerously-skip-permissions",
                "--effort",
                "xhigh",
                "--resume",
                "conv-1",
                "--model",
                "gemini-4-neon",
                "-p=ship it",
            ]
        );
        // Legacy suffixed model ID strips suffix when explicit effort is provided, and acceptEdits maps to --mode accept-edits
        assert_eq!(
            build_coordinator_argv_with_options(
                agy,
                Some("gemini-4-neon-xhigh"),
                Some("low"),
                Some("acceptEdits"),
                None,
                "hi",
            ),
            vec![
                "--output-format",
                "stream-json",
                "--mode",
                "accept-edits",
                "--effort",
                "low",
                "--model",
                "gemini-4-neon",
                "-p=hi",
            ]
        );
        // Per-model clamping prevents invalid agy model/effort errors
        assert_eq!(
            build_coordinator_argv_with_options(
                agy,
                Some("claude-opus-5-5"),
                Some("xhigh"),
                Some("plan"),
                None,
                "plan",
            ),
            vec![
                "--output-format",
                "stream-json",
                "--mode",
                "plan",
                "--effort",
                "high",
                "--model",
                "claude-opus-5-5",
                "-p=plan",
            ]
        );

        // Claude: fullAccess / acceptEdits / plan + max effort
        let claude = reg.get("claude").unwrap();
        assert_eq!(
            build_coordinator_argv_with_options(
                claude,
                Some("opus"),
                Some("max"),
                Some("fullAccess"),
                Some("s-1"),
                "do it",
            ),
            vec![
                "-p",
                "--output-format",
                "stream-json",
                "--verbose",
                "--include-partial-messages",
                "--dangerously-skip-permissions",
                "--effort",
                "max",
                "--resume",
                "s-1",
                "--model",
                "opus",
                "--",
                "do it",
            ]
        );

        // Codex: --sandbox MUST precede `resume <id>`, plus -c model_reasoning_effort
        let codex = reg.get("codex").unwrap();
        assert_eq!(
            build_coordinator_argv_with_options(
                codex,
                Some("gpt-5.4"),
                Some("high"),
                Some("acceptEdits"),
                Some("th-9"),
                "edit",
            ),
            vec![
                "exec",
                "--sandbox",
                "workspace-write",
                "resume",
                "th-9",
                "--json",
                "--skip-git-repo-check",
                "-c",
                "model_reasoning_effort=\"high\"",
                "--model",
                "gpt-5.4",
                "--",
                "edit",
            ]
        );

        // TraeCLI: plan -> --sandbox read-only before resume, fullAccess -> bypass
        let trae = reg.get("traecli").unwrap();
        assert_eq!(
            build_coordinator_argv_with_options(
                trae,
                Some("Seed-2.1-Pro"),
                Some("medium"),
                Some("plan"),
                Some("tr-1"),
                "plan",
            ),
            vec![
                "exec",
                "--sandbox",
                "read-only",
                "resume",
                "tr-1",
                "--json",
                "--skip-git-repo-check",
                "-c",
                "model_reasoning_effort=\"medium\"",
                "--model",
                "Seed-2.1-Pro",
                "--",
                "plan",
            ]
        );

        // Cursor: encodes [effort=high] into --model and passes --force for fullAccess
        let cursor = reg.get("cursor").unwrap();
        assert_eq!(
            build_coordinator_argv_with_options(
                cursor,
                Some("gpt-5.2"),
                Some("high"),
                Some("fullAccess"),
                None,
                "run",
            ),
            vec![
                "-p",
                "--output-format",
                "stream-json",
                "--trust",
                "--force",
                "--model",
                "gpt-5.2[effort=high]",
                "--",
                "run",
            ]
        );

        // Gemini: fullAccess -> --yolo, unsupported effort silently omitted
        let gemini = reg.get("gemini").unwrap();
        assert_eq!(
            build_coordinator_argv_with_options(
                gemini,
                Some("gemini-2.5-pro"),
                Some("high"),
                Some("fullAccess"),
                None,
                "go",
            ),
            vec![
                "--output-format",
                "stream-json",
                "--yolo",
                "--model",
                "gemini-2.5-pro",
                "-p",
                "go",
            ]
        );
    }

    #[test]
    fn incremental_stream_parser_emits_deltas_without_duplication() {
        // Antigravity stream-json token deltas across steps
        let mut agy = CoordinatorStreamParser::new(
            adeck_daemon_core::CoordinatorOutputFormat::AntigravityJson,
        );
        assert!(agy.push_line(r#"{"event":"init","init":{"conversation_id":"conv-stream-1"}}"#).is_empty());
        assert_eq!(
            agy.push_line(r#"{"event":"step_update","step_update":{"step_index":0,"step_type":"agent_response","text_delta":"你好"}}"#),
            vec![ParsedStreamUpdate::Delta("你好".into())]
        );
        assert_eq!(
            agy.push_line(r#"{"event":"step_update","step_update":{"step_index":0,"step_type":"agent_response","text_delta":"，世界！"}}"#),
            vec![ParsedStreamUpdate::Delta("，世界！".into())]
        );
        assert!(agy.push_line(r#"{"event":"result","result":{"status":"SUCCESS","response":"你好，世界！"}}"#).is_empty());
        let (reply, sid, _, _) = agy.finish("");
        assert_eq!(reply, "你好，世界！");
        assert_eq!(sid.as_deref(), Some("conv-stream-1"));

        // Claude stream-json partial deltas deduplicated against assistant + result
        let mut claude = CoordinatorStreamParser::new(
            adeck_daemon_core::CoordinatorOutputFormat::ClaudeJson,
        );
        assert!(claude.push_line(r#"{"type":"stream_event","session_id":"cl-1","event":{"type":"message_start"}}"#).is_empty());
        assert_eq!(
            claude.push_line(r#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hello "}}}"#),
            vec![ParsedStreamUpdate::Delta("Hello ".into())]
        );
        assert_eq!(
            claude.push_line(r#"{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"stream!"}}}"#),
            vec![ParsedStreamUpdate::Delta("stream!".into())]
        );
        // Complete assistant message repeats the exact text: must NOT duplicate
        assert!(claude.push_line(r#"{"type":"assistant","message":{"id":"m1","content":[{"type":"text","text":"Hello stream!"}]}}"#).is_empty());
        assert!(claude.push_line(r#"{"type":"result","session_id":"cl-1","result":"Hello stream!"}"#).is_empty());
        let (reply_c, sid_c, _, _) = claude.finish("");
        assert_eq!(reply_c, "Hello stream!");
        assert_eq!(sid_c.as_deref(), Some("cl-1"));

        // Gemini stream-json incremental deltas
        let mut gemini = CoordinatorStreamParser::new(
            adeck_daemon_core::CoordinatorOutputFormat::GeminiStreamJson,
        );
        assert_eq!(
            gemini.push_line(r#"{"type":"message","role":"assistant","content":"Hi ","delta":true,"session_id":"gem-1"}"#),
            vec![ParsedStreamUpdate::Delta("Hi ".into())]
        );
        assert_eq!(
            gemini.push_line(r#"{"type":"message","role":"assistant","content":"there","delta":true}"#),
            vec![ParsedStreamUpdate::Delta("there".into())]
        );
        let (reply_g, sid_g, _, _) = gemini.finish("");
        assert_eq!(reply_g, "Hi there");
        assert_eq!(sid_g.as_deref(), Some("gem-1"));

        // UTF-8 multibyte split safety for PlainText chunk streaming
        let full = "流式输出🚀".as_bytes();
        let mut pending = full[..5].to_vec(); // splits middle of 3-byte Chinese char
        assert_eq!(drain_valid_utf8_prefix(&mut pending), "流");
        assert_eq!(pending.len(), 2);
        pending.extend_from_slice(&full[5..]);
        assert_eq!(drain_valid_utf8_prefix(&mut pending), "式输出🚀");
        assert!(pending.is_empty());
    }

    #[test]
    fn extracts_structured_activities_for_claude_and_codex() {
        let reg = CliAdapterRegistry::load_embedded().unwrap();

        let claude_stream = [
            r#"{"type":"stream_event","session_id":"cl-act-1","event":{"type":"message_start","message":{"id":"msg_1","model":"claude-opus-4-6","usage":{"input_tokens":1200,"cache_read_input_tokens":80000,"cache_creation_input_tokens":3000,"output_tokens":10}}}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"Inspecting dialog code"}}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_stop","index":0}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"Read","input":{}}}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"file_path\":\"/tmp/Dialog.swift\"}"}}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_stop","index":1}}"#,
            r#"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"struct DialogView: View {}","is_error":false}]}}"#,
            r#"{"type":"stream_event","event":{"type":"content_block_delta","index":2,"delta":{"type":"text_delta","text":"Implemented with SwiftUI."}}}"#,
            r#"{"type":"result","session_id":"cl-act-1","result":"Implemented with SwiftUI.","usage":{"input_tokens":1500,"cache_read_input_tokens":82000,"cache_creation_input_tokens":3000,"output_tokens":450},"modelUsage":{"claude-opus-4-6":{"contextWindow":200000}}}"#,
        ]
        .join("\n");

        let (reply, sid, activities, usage) = parse_coordinator_output_with_activities(
            reg.get("claude").unwrap(),
            &claude_stream,
            "",
        );
        assert_eq!(reply, "Implemented with SwiftUI.");
        assert_eq!(sid.as_deref(), Some("cl-act-1"));
        assert_eq!(activities.len(), 2);
        assert_eq!(activities[0].name, "__thinking__");
        assert_eq!(activities[0].input, "Inspecting dialog code");
        assert_eq!(activities[0].status, "completed");
        assert_eq!(activities[1].id, "toolu_1");
        assert_eq!(activities[1].name, "Read");
        assert!(activities[1].input.contains("/tmp/Dialog.swift"));
        assert_eq!(
            activities[1].output.as_deref(),
            Some("struct DialogView: View {}")
        );
        assert_eq!(activities[1].status, "completed");
        let u = usage.expect("expected claude usage");
        assert_eq!(u.last_turn_input_tokens, 84_200);
        assert_eq!(u.last_turn_cached_input_tokens, 80_000);
        assert_eq!(u.context_window, Some(200_000));
        assert_eq!(u.model.as_deref(), Some("claude-opus-4-6"));
        assert!(u.reports_cache);

        let codex_stream = [
            r#"{"type":"thread.started","thread_id":"th-act-1"}"#,
            r#"{"type":"item.started","item":{"id":"cmd-1","type":"command_execution","command":"rg Dialog"}}"#,
            r#"{"type":"item.completed","item":{"id":"cmd-1","type":"command_execution","command":"rg Dialog","aggregated_output":"Dialog.swift:1","exit_code":0}}"#,
            r#"{"type":"item.completed","item":{"id":"msg-1","type":"agent_message","text":"Found Dialog.swift"}}"#,
            r#"{"type":"turn.completed","usage":{"input_tokens":54000,"cached_input_tokens":40000,"output_tokens":900}}"#,
        ]
        .join("\n");

        let (c_reply, c_sid, c_activities, c_usage) = parse_coordinator_output_with_activities(
            reg.get("codex").unwrap(),
            &codex_stream,
            "",
        );
        assert_eq!(c_reply, "Found Dialog.swift");
        assert_eq!(c_sid.as_deref(), Some("th-act-1"));
        assert_eq!(c_activities.len(), 1);
        assert_eq!(c_activities[0].name, "Bash");
        assert!(c_activities[0].input.contains("rg Dialog"));
        assert_eq!(c_activities[0].output.as_deref(), Some("Dialog.swift:1"));
        assert_eq!(c_activities[0].status, "completed");
        let cu = c_usage.expect("expected codex usage");
        assert_eq!(cu.last_turn_input_tokens, 54_000);
        assert_eq!(cu.last_turn_cached_input_tokens, 40_000);
        assert_eq!(cu.output_tokens, 900);
        assert!(cu.reports_cache);

        let cursor_stream = [
            r#"{"type":"system","subtype":"init","session_id":"cur-act-1","model":"Gemini Neon 300K High"}"#,
            r#"{"type":"thinking","subtype":"delta","text":"Inspecting cursor tool output"}"#,
            r#"{"type":"thinking","subtype":"completed"}"#,
            r#"{"type":"tool_call","subtype":"started","call_id":"call_1","tool_call":{"shellToolCall":{"args":{"command":"echo hi"}}}}"#,
            r#"{"type":"tool_call","subtype":"completed","call_id":"call_1","tool_call":{"shellToolCall":{"args":{"command":"echo hi"},"result":{"success":{"exitCode":0,"interleavedOutput":"hi\n"}}}}}"#,
            r#"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"OK"}]}}"#,
            r#"{"type":"result","session_id":"cur-act-1","result":"OK","usage":{"inputTokens":2000,"outputTokens":50,"cacheReadTokens":3000,"cacheWriteTokens":0,"reasoningTokens":25}}"#,
        ]
        .join("\n");

        let (cur_reply, cur_sid, cur_activities, cur_usage) =
            parse_coordinator_output_with_activities(
                reg.get("cursor").unwrap(),
                &cursor_stream,
                "",
            );
        assert_eq!(cur_reply, "OK");
        assert_eq!(cur_sid.as_deref(), Some("cur-act-1"));
        assert_eq!(cur_activities.len(), 2);
        assert_eq!(cur_activities[0].name, "__thinking__");
        assert_eq!(cur_activities[1].name, "Bash");
        assert!(cur_activities[1].input.contains("echo hi"));
        assert_eq!(cur_activities[1].output.as_deref(), Some("hi"));
        assert_eq!(cur_activities[1].status, "completed");
        let cur_u = cur_usage.expect("expected cursor usage");
        assert_eq!(cur_u.input_tokens, 5_000);
        assert_eq!(cur_u.cached_input_tokens, 3_000);
        assert_eq!(cur_u.output_tokens, 50);
        assert!(cur_u.reports_cache);
    }

    #[test]
    fn coordinator_turn_timeouts_honor_zero_and_minute_runtime_settings() {
        let defaults = adeck_daemon_core::RuntimeDefaults::default();
        let default_timeouts = coordinator_turn_timeouts_for(&defaults);
        assert_eq!(default_timeouts.idle, Some(Duration::from_secs(300)));
        assert_eq!(default_timeouts.max_total, Some(Duration::from_secs(1800)));

        // 0 minutes disables both idle and total timeout ("no timeout").
        let unlimited = adeck_daemon_core::RuntimeDefaults {
            turn_timeout_minutes: Some(0),
            ..Default::default()
        };
        let unlimited_timeouts = coordinator_turn_timeouts_for(&unlimited);
        assert_eq!(unlimited_timeouts.idle, None);
        assert_eq!(unlimited_timeouts.max_total, None);

        // Short timeout (2 min) caps idle timeout to the same 2 min ceiling.
        let short = adeck_daemon_core::RuntimeDefaults {
            turn_timeout_minutes: Some(2),
            ..Default::default()
        };
        let short_timeouts = coordinator_turn_timeouts_for(&short);
        assert_eq!(short_timeouts.idle, Some(Duration::from_secs(120)));
        assert_eq!(short_timeouts.max_total, Some(Duration::from_secs(120)));

        // Longer timeout (45 min) keeps 5-minute idle watchdog and 45-minute total cap.
        let long = adeck_daemon_core::RuntimeDefaults {
            turn_timeout_minutes: Some(45),
            ..Default::default()
        };
        let long_timeouts = coordinator_turn_timeouts_for(&long);
        assert_eq!(long_timeouts.idle, Some(Duration::from_secs(300)));
        assert_eq!(long_timeouts.max_total, Some(Duration::from_secs(2700)));
    }

    #[test]
    fn canonical_executor_matches_prevents_cross_cli_model_inheritance() {
        let tmp = std::env::temp_dir().join(format!(
            "sa-broker-exec-match-{}",
            Uuid::new_v4().simple()
        ));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let adapters = CliAdapterRegistry::load_embedded().unwrap();
        let ssh = Arc::new(SshManager::new(
            Arc::clone(&store),
            events.clone(),
            cfg.hook_socket_path.clone(),
        ));
        let injector = Arc::new(SshInjector::new(
            cfg.clone(),
            Arc::clone(&store),
            Arc::clone(&ssh),
        ));
        let broker = ExecutionBroker::new(cfg, store, events, adapters, ssh, injector);

        assert!(broker.canonical_executor_matches(Some("agy"), "antigravity"));
        assert!(broker.canonical_executor_matches(Some("antigravity"), "antigravity"));
        assert!(broker.canonical_executor_matches(None, "claude"));
        assert!(!broker.canonical_executor_matches(Some("agy"), "claude"));
        assert!(!broker.canonical_executor_matches(Some("claude"), "codex"));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn active_running_session_ids_tracks_cron_and_coordinator_turns() {
        let tmp = std::env::temp_dir().join(format!(
            "sa-broker-active-sessions-{}",
            Uuid::new_v4().simple()
        ));
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let adapters = CliAdapterRegistry::load_embedded().unwrap();
        let ssh = Arc::new(SshManager::new(
            Arc::clone(&store),
            events.clone(),
            cfg.hook_socket_path.clone(),
        ));
        let injector = Arc::new(SshInjector::new(
            cfg.clone(),
            Arc::clone(&store),
            Arc::clone(&ssh),
        ));
        let broker = ExecutionBroker::new(cfg, store, events, adapters, ssh, injector);

        assert!(broker.active_running_session_ids().is_empty());

        broker.register_active_cron_session("job-daily", "sess-cron-1");
        assert!(broker.active_running_session_ids().contains("sess-cron-1"));

        broker.unregister_active_cron_session("job-daily", "sess-cron-1");
        assert!(!broker.active_running_session_ids().contains("sess-cron-1"));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn direct_streaming_turn_validates_inputs_and_does_not_touch_bot_store() {
        let tmp = std::env::temp_dir().join(format!(
            "sa-broker-direct-stream-{}",
            Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&tmp).unwrap();
        let cfg = EngineConfig::with_data_dir(tmp.clone(), None, "claude".into());
        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let adapters = CliAdapterRegistry::load_embedded().unwrap();
        let ssh = Arc::new(SshManager::new(
            Arc::clone(&store),
            events.clone(),
            cfg.hook_socket_path.clone(),
        ));
        let injector = Arc::new(SshInjector::new(
            cfg.clone(),
            Arc::clone(&store),
            Arc::clone(&ssh),
        ));
        let broker = ExecutionBroker::new(cfg, Arc::clone(&store), events, adapters, ssh, injector);

        let err_empty = broker
            .run_direct_streaming_turn(
                DirectStreamTurnRequest {
                    session_id: "   ".into(),
                    agent_id: "claude".into(),
                    prompt: "hi".into(),
                    workspace_path: tmp.to_string_lossy().into_owned(),
                    resume_session_id: None,
                    model: None,
                    reasoning_effort: None,
                    permission_mode: None,
                },
                |_| {},
            )
            .await
            .unwrap_err();
        assert!(err_empty.to_string().contains("session_id"));

        let err_missing_dir = broker
            .run_direct_streaming_turn(
                DirectStreamTurnRequest {
                    session_id: "vs-missing-dir".into(),
                    agent_id: "claude".into(),
                    prompt: "hi".into(),
                    workspace_path: tmp.join("does-not-exist").to_string_lossy().into_owned(),
                    resume_session_id: None,
                    model: None,
                    reasoning_effort: None,
                    permission_mode: None,
                },
                |_| {},
            )
            .await
            .unwrap_err();
        assert!(err_missing_dir.to_string().contains("workspace directory"));
        assert!(store.list_sessions(None, 20).unwrap().is_empty());

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
