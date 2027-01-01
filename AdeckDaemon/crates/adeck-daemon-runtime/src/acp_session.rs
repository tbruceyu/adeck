use std::collections::{BTreeMap, HashMap, VecDeque};
use std::path::{Component, Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use adeck_agent_core::{CanonicalEvent, StreamDecoder};
use adeck_agent_core::drivers::acp::{
    AcpIncomingMessage, AcpStreamDecoder, build_fs_read_result, build_fs_write_result,
    build_initialize_request, build_permission_cancelled_response,
    build_permission_selected_response, build_rpc_error_response,
    build_session_cancel_notification, build_session_load_request, build_session_new_request,
    build_session_prompt_request, parse_acp_incoming_line,
};
use adeck_daemon_core::CliAdapter;
use anyhow::{Context, Result, bail};
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::watch;
use tracing::{debug, warn};

use crate::broker::{
    CoordinatorActivity, CoordinatorTurnCanceledError, CoordinatorTurnResult,
    CoordinatorTurnStreamEvent, CoordinatorUsage,
};

/// Maximum number of warm idle ACP agent subprocesses kept alive in the pool.
const MAX_POOLED_ACP_PROCESSES: usize = 8;
/// Idle timeout after which a pooled ACP subprocess is evicted and terminated.
const ACP_IDLE_TTL: Duration = Duration::from_secs(600);
/// Maximum number of stderr lines retained per ACP subprocess for diagnostics.
const MAX_STDERR_LINES: usize = 100;
/// Maximum text file size served to an ACP agent over `fs/read_text_file` (2 MiB).
const MAX_FS_READ_BYTES: u64 = 2 * 1024 * 1024;
/// Maximum text file size accepted from an ACP agent over `fs/write_text_file` (4 MiB).
const MAX_FS_WRITE_BYTES: usize = 4 * 1024 * 1024;
/// Grace period after sending `session/cancel` before hard-killing the process group.
const ACP_CANCEL_GRACE: Duration = Duration::from_millis(350);

#[cfg(unix)]
fn terminate_process_group(pid: Option<u32>) {
    let Some(pid) = pid.filter(|&p| p > 0) else {
        return;
    };
    unsafe {
        let _ = libc::kill(-(pid as libc::pid_t), libc::SIGKILL);
    }
}

#[cfg(not(unix))]
fn terminate_process_group(_pid: Option<u32>) {}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct AcpPoolKey {
    session_id: String,
    adapter_id: String,
    cwd: String,
}

struct WarmAcpProcess {
    child: Child,
    child_pid: Option<u32>,
    stdin: ChildStdin,
    stdout_lines: Lines<BufReader<ChildStdout>>,
    stderr_lines: Arc<Mutex<VecDeque<String>>>,
    stderr_task: tokio::task::JoinHandle<()>,
    acp_session_id: String,
    supports_load_session: bool,
    next_rpc_id: u64,
    last_used: Instant,
}

impl WarmAcpProcess {
    fn alloc_id(&mut self) -> u64 {
        let id = self.next_rpc_id;
        self.next_rpc_id = self.next_rpc_id.saturating_add(1);
        id
    }

    fn is_alive(&mut self) -> bool {
        matches!(self.child.try_wait(), Ok(None))
    }

    fn stderr_snapshot(&self) -> String {
        let guard = self.stderr_lines.lock().unwrap();
        guard.iter().cloned().collect::<Vec<_>>().join("\n")
    }

    async fn send_json(&mut self, msg: &Value) -> Result<()> {
        let mut line = serde_json::to_string(msg)?;
        line.push('\n');
        self.stdin
            .write_all(line.as_bytes())
            .await
            .context("failed to write JSON-RPC frame to ACP agent stdin")?;
        self.stdin
            .flush()
            .await
            .context("failed to flush ACP agent stdin")?;
        Ok(())
    }

    fn terminate_now(&mut self) {
        self.stderr_task.abort();
        terminate_process_group(self.child_pid);
        let _ = self.child.start_kill();
    }
}

impl Drop for WarmAcpProcess {
    fn drop(&mut self) {
        self.terminate_now();
    }
}

/// Bounded pool of warm ACP agent subprocesses so multi-turn Bot and direct
/// sessions reuse the initialized JSON-RPC connection instead of cold-starting
/// the agent on every message.
pub struct AcpProcessPool {
    entries: Mutex<HashMap<AcpPoolKey, WarmAcpProcess>>,
    max_entries: usize,
    idle_ttl: Duration,
}

impl Default for AcpProcessPool {
    fn default() -> Self {
        Self::new()
    }
}

impl AcpProcessPool {
    pub fn new() -> Self {
        Self {
            entries: Mutex::new(HashMap::new()),
            max_entries: MAX_POOLED_ACP_PROCESSES,
            idle_ttl: ACP_IDLE_TTL,
        }
    }

    fn take(&self, key: &AcpPoolKey) -> Option<WarmAcpProcess> {
        let mut guard = self.entries.lock().unwrap();
        self.evict_expired_locked(&mut guard);
        let mut proc = guard.remove(key)?;
        if proc.is_alive() {
            Some(proc)
        } else {
            drop(proc);
            None
        }
    }

    fn put(&self, key: AcpPoolKey, mut proc: WarmAcpProcess) {
        if !proc.is_alive() {
            return;
        }
        proc.last_used = Instant::now();
        let mut guard = self.entries.lock().unwrap();
        self.evict_expired_locked(&mut guard);
        while guard.len() >= self.max_entries && !guard.contains_key(&key) {
            let oldest_key = guard
                .iter()
                .min_by_key(|(_, v)| v.last_used)
                .map(|(k, _)| k.clone());
            if let Some(k) = oldest_key {
                guard.remove(&k);
            } else {
                break;
            }
        }
        guard.insert(key, proc);
    }

    /// Evict and terminate any warm ACP subprocesses associated with `session_id`.
    pub fn evict_session(&self, session_id: &str) {
        let mut guard = self.entries.lock().unwrap();
        guard.retain(|k, _| k.session_id != session_id);
    }

    /// Return the current number of warm pooled ACP subprocesses (for diagnostics/tests).
    pub fn active_count(&self) -> usize {
        let mut guard = self.entries.lock().unwrap();
        self.evict_expired_locked(&mut guard);
        guard.len()
    }

    fn evict_expired_locked(&self, map: &mut HashMap<AcpPoolKey, WarmAcpProcess>) {
        let now = Instant::now();
        map.retain(|_, proc| {
            now.saturating_duration_since(proc.last_used) < self.idle_ttl && proc.is_alive()
        });
    }
}

/// Parameters for executing a single streaming turn over ACP JSON-RPC 2.0 stdio.
pub struct AcpTurnOptions<'a> {
    pub pool: &'a AcpProcessPool,
    pub adapter: &'a CliAdapter,
    pub binary: &'a str,
    pub state_dir: Option<&'a str>,
    pub cwd: &'a str,
    pub session_id: &'a str,
    pub prompt: &'a str,
    pub resume_id: Option<&'a str>,
    pub permission_mode: Option<&'a str>,
    pub extra_env: BTreeMap<String, String>,
    pub idle_timeout: Option<Duration>,
    pub max_total_timeout: Option<Duration>,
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

async fn wait_optional_deadline(deadline: Option<tokio::time::Instant>) {
    match deadline {
        Some(target) => tokio::time::sleep_until(target).await,
        None => std::future::pending::<()>().await,
    }
}

/// Run a streaming turn against an ACP-compliant agent over bidirectional
/// newline-delimited JSON-RPC 2.0 stdio, reusing a warm pooled process when available.
pub async fn invoke_acp_turn_streaming<FPid, FEvent>(
    opts: AcpTurnOptions<'_>,
    cancel_rx: &mut watch::Receiver<bool>,
    mut on_pid: FPid,
    mut on_event: FEvent,
) -> Result<CoordinatorTurnResult>
where
    FPid: FnMut(Option<u32>, bool) + Send,
    FEvent: FnMut(CoordinatorTurnStreamEvent) + Send,
{
    if *cancel_rx.borrow() {
        return Err(CoordinatorTurnCanceledError.into());
    }

    let turn_started = tokio::time::Instant::now();
    let hard_deadline = opts.max_total_timeout.map(|d| turn_started + d);
    let mut idle_deadline = opts.idle_timeout.map(|d| turn_started + d);

    let pool_key = AcpPoolKey {
        session_id: opts.session_id.to_string(),
        adapter_id: opts.adapter.id.clone(),
        cwd: opts.cwd.to_string(),
    };

    let (mut proc, resumed) = match opts.pool.take(&pool_key) {
        Some(warm) => {
            debug!(
                session_id = opts.session_id,
                adapter = opts.adapter.id,
                pid = ?warm.child_pid,
                acp_session_id = %warm.acp_session_id,
                "reusing warm ACP subprocess"
            );
            (warm, true)
        }
        None => {
            let spawned = spawn_and_initialize_acp(
                &opts,
                cancel_rx,
                idle_deadline,
                hard_deadline,
            )
            .await?;
            let was_resumed = opts.resume_id.is_some()
                && opts.resume_id == Some(spawned.acp_session_id.as_str());
            (spawned, was_resumed)
        }
    };

    on_pid(proc.child_pid, resumed);
    on_event(CoordinatorTurnStreamEvent::Started {
        session_id: opts.session_id.to_string(),
        coordinator_cli: opts.adapter.id.clone(),
        resumed,
    });

    let prompt_rpc_id = proc.alloc_id();
    let prompt_req =
        build_session_prompt_request(prompt_rpc_id, &proc.acp_session_id, opts.prompt);
    if let Err(err) = proc.send_json(&prompt_req).await {
        let stderr = proc.stderr_snapshot();
        proc.terminate_now();
        bail!(
            "ACP agent '{}' closed stdin before prompt ({err}){}",
            opts.adapter.id,
            format_stderr_suffix(&stderr)
        );
    }

    let mut decoder = AcpStreamDecoder::new();
    let mut activity_timestamps: HashMap<String, f64> = HashMap::new();
    let mut rpc_error_message: Option<String> = None;

    loop {
        let next_line = tokio::select! {
            biased;
            _ = wait_for_cancel(cancel_rx) => {
                let cancel_notif = build_session_cancel_notification(&proc.acp_session_id);
                let _ = tokio::time::timeout(
                    Duration::from_millis(150),
                    proc.send_json(&cancel_notif),
                ).await;
                let _ = tokio::time::timeout(ACP_CANCEL_GRACE, proc.child.wait()).await;
                proc.terminate_now();
                return Err(CoordinatorTurnCanceledError.into());
            }
            res = proc.stdout_lines.next_line() => res?,
            _ = wait_optional_deadline(idle_deadline) => {
                let stderr = proc.stderr_snapshot();
                proc.terminate_now();
                bail!(
                    "ACP agent '{}' timed out after {}s with no output ({} steps completed){}",
                    opts.adapter.id,
                    opts.idle_timeout.map_or(0, |d| d.as_secs()),
                    decoder.activity_count(),
                    format_stderr_suffix(&stderr)
                );
            }
            _ = wait_optional_deadline(hard_deadline) => {
                let stderr = proc.stderr_snapshot();
                proc.terminate_now();
                bail!(
                    "ACP agent '{}' exceeded max duration of {}m ({} steps completed){}",
                    opts.adapter.id,
                    opts.max_total_timeout.map_or(0, |d| d.as_secs() / 60),
                    decoder.activity_count(),
                    format_stderr_suffix(&stderr)
                );
            }
        };

        let Some(line) = next_line else {
            if *cancel_rx.borrow() {
                proc.terminate_now();
                return Err(CoordinatorTurnCanceledError.into());
            }
            let stderr = proc.stderr_snapshot();
            proc.terminate_now();
            bail!(
                "ACP agent '{}' exited before completing session/prompt{}",
                opts.adapter.id,
                format_stderr_suffix(&stderr)
            );
        };

        if let Some(idle_dur) = opts.idle_timeout {
            idle_deadline = Some(tokio::time::Instant::now() + idle_dur);
        }

        match parse_acp_incoming_line(&line) {
            Some(AcpIncomingMessage::SessionUpdate { session_id, update }) => {
                let events = decoder.push_update(&session_id, &update);
                forward_canonical_events(
                    opts.session_id,
                    events,
                    &mut decoder,
                    &mut activity_timestamps,
                    &mut on_event,
                );
            }
            Some(AcpIncomingMessage::ServerRequest { id, method, params }) => {
                let response = handle_acp_server_request(
                    &id,
                    &method,
                    &params,
                    opts.cwd,
                    opts.permission_mode,
                )
                .await;
                if let Err(err) = proc.send_json(&response).await {
                    warn!(
                        adapter = opts.adapter.id,
                        method = %method,
                        error = %err,
                        "failed to send ACP client response"
                    );
                }
            }
            Some(AcpIncomingMessage::Response { id, result, error }) => {
                if id.as_u64() == Some(prompt_rpc_id) {
                    if let Some(err) = error {
                        let events = decoder.push_error(&err.message);
                        forward_canonical_events(
                            opts.session_id,
                            events,
                            &mut decoder,
                            &mut activity_timestamps,
                            &mut on_event,
                        );
                        rpc_error_message = Some(format!("ACP error ({}): {}", err.code, err.message));
                    } else if let Some(res) = result {
                        let events = decoder.push_result(&res);
                        forward_canonical_events(
                            opts.session_id,
                            events,
                            &mut decoder,
                            &mut activity_timestamps,
                            &mut on_event,
                        );
                    }
                    break;
                }
            }
            Some(AcpIncomingMessage::OtherNotification { .. }) | None => {}
        }
    }

    let acp_session_id = proc.acp_session_id.clone();
    let stderr_text = proc.stderr_snapshot();

    if let Some(err_msg) = rpc_error_message {
        proc.terminate_now();
        bail!("ACP agent '{}' failed: {err_msg}{}", opts.adapter.id, format_stderr_suffix(&stderr_text));
    }

    // Keep the healthy process warm in the bounded pool for fast multi-turn reuse.
    if proc.is_alive() {
        opts.pool.put(pool_key, proc);
    } else {
        proc.terminate_now();
    }

    let finished = Box::new(decoder).finish(&stderr_text);
    let activities = finished
        .activities
        .into_iter()
        .map(|act| {
            let mut mapped: CoordinatorActivity = act.into();
            if mapped.timestamp_secs.is_none()
                && let Some(&ts) = activity_timestamps.get(&mapped.id)
                && ts > 0.0
            {
                mapped.timestamp_secs = Some(ts);
            }
            mapped
        })
        .collect();
    let usage = finished
        .usage
        .filter(|u| u.has_data())
        .map(CoordinatorUsage::from);

    Ok(CoordinatorTurnResult {
        session_id: opts.session_id.to_string(),
        coordinator_cli: opts.adapter.id.clone(),
        cli_session_id: finished.cli_session_id.or(Some(acp_session_id)),
        resumed,
        reply: finished.reply,
        exit_code: 0,
        activities,
        usage,
    })
}

async fn spawn_and_initialize_acp(
    opts: &AcpTurnOptions<'_>,
    cancel_rx: &mut watch::Receiver<bool>,
    idle_deadline: Option<tokio::time::Instant>,
    hard_deadline: Option<tokio::time::Instant>,
) -> Result<WarmAcpProcess> {
    let mut cmd = Command::new(opts.binary);
    cmd.current_dir(opts.cwd);

    if let Some(state_dir) = opts.state_dir
        && !opts.adapter.runtime_home_env.trim().is_empty()
    {
        cmd.env(&opts.adapter.runtime_home_env, state_dir);
    }
    for (k, v) in &opts.adapter.custom_env {
        cmd.env(k, v);
    }
    for (k, v) in &opts.extra_env {
        cmd.env(k, v);
    }

    let args = if !opts.adapter.coordinator_args.is_empty() {
        &opts.adapter.coordinator_args
    } else {
        &opts.adapter.headless_args
    };
    cmd.args(args);

    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    #[cfg(unix)]
    cmd.process_group(0);

    let mut child = cmd
        .spawn()
        .with_context(|| format!("failed to launch ACP agent '{}'", opts.binary))?;
    let child_pid = child.id();
    let stdin = child
        .stdin
        .take()
        .context("ACP agent child missing stdin pipe")?;
    let stdout = child
        .stdout
        .take()
        .context("ACP agent child missing stdout pipe")?;
    let stderr = child.stderr.take();

    let stderr_lines = Arc::new(Mutex::new(VecDeque::with_capacity(MAX_STDERR_LINES)));
    let stderr_clone = Arc::clone(&stderr_lines);
    let stderr_task = tokio::spawn(async move {
        if let Some(err_stream) = stderr {
            let mut reader = BufReader::new(err_stream).lines();
            while let Ok(Some(line)) = reader.next_line().await {
                let mut guard = stderr_clone.lock().unwrap();
                if guard.len() >= MAX_STDERR_LINES {
                    guard.pop_front();
                }
                guard.push_back(line);
            }
        }
    });

    let mut proc = WarmAcpProcess {
        child,
        child_pid,
        stdin,
        stdout_lines: BufReader::new(stdout).lines(),
        stderr_lines,
        stderr_task,
        acp_session_id: String::new(),
        supports_load_session: false,
        next_rpc_id: 1,
        last_used: Instant::now(),
    };

    // 1. Handshake: `initialize`
    let init_id = proc.alloc_id();
    let init_req = build_initialize_request(init_id, "AdeckDaemon", env!("CARGO_PKG_VERSION"));
    proc.send_json(&init_req).await?;
    let init_result = wait_for_rpc_response(
        &mut proc,
        init_id,
        opts.cwd,
        opts.permission_mode,
        cancel_rx,
        idle_deadline,
        hard_deadline,
        &opts.adapter.id,
    )
    .await?;

    proc.supports_load_session = init_result
        .get("agentCapabilities")
        .and_then(|c| c.get("loadSession"))
        .and_then(Value::as_bool)
        .unwrap_or(false);

    // 2. Session creation or resumption: `session/load` (if supported) else `session/new`
    let mut loaded_session_id: Option<String> = None;
    if let Some(resume_sid) = opts.resume_id.filter(|s| !s.trim().is_empty())
        && proc.supports_load_session
    {
        let load_id = proc.alloc_id();
        let load_req = build_session_load_request(load_id, resume_sid, opts.cwd, &[]);
        proc.send_json(&load_req).await?;
        match wait_for_rpc_response(
            &mut proc,
            load_id,
            opts.cwd,
            opts.permission_mode,
            cancel_rx,
            idle_deadline,
            hard_deadline,
            &opts.adapter.id,
        )
        .await
        {
            Ok(res) => {
                let sid = res
                    .get("sessionId")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or(resume_sid);
                loaded_session_id = Some(sid.to_string());
            }
            Err(err) => {
                if err.downcast_ref::<CoordinatorTurnCanceledError>().is_some() {
                    return Err(err);
                }
                debug!(
                    adapter = opts.adapter.id,
                    resume_sid,
                    error = %err,
                    "ACP session/load failed; falling back to session/new"
                );
            }
        }
    }

    let acp_session_id = match loaded_session_id {
        Some(sid) => sid,
        None => {
            let new_id = proc.alloc_id();
            let new_req = build_session_new_request(new_id, opts.cwd, &[]);
            proc.send_json(&new_req).await?;
            let new_res = wait_for_rpc_response(
                &mut proc,
                new_id,
                opts.cwd,
                opts.permission_mode,
                cancel_rx,
                idle_deadline,
                hard_deadline,
                &opts.adapter.id,
            )
            .await?;
            new_res
                .get("sessionId")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
                .map(ToString::to_string)
                .with_context(|| {
                    format!(
                        "ACP agent '{}' returned session/new response without sessionId",
                        opts.adapter.id
                    )
                })?
        }
    };

    proc.acp_session_id = acp_session_id;
    Ok(proc)
}

#[allow(clippy::too_many_arguments)]
async fn wait_for_rpc_response(
    proc: &mut WarmAcpProcess,
    expected_id: u64,
    cwd: &str,
    permission_mode: Option<&str>,
    cancel_rx: &mut watch::Receiver<bool>,
    idle_deadline: Option<tokio::time::Instant>,
    hard_deadline: Option<tokio::time::Instant>,
    adapter_id: &str,
) -> Result<Value> {
    loop {
        let next_line = tokio::select! {
            biased;
            _ = wait_for_cancel(cancel_rx) => {
                proc.terminate_now();
                return Err(CoordinatorTurnCanceledError.into());
            }
            res = proc.stdout_lines.next_line() => res?,
            _ = wait_optional_deadline(idle_deadline) => {
                let stderr = proc.stderr_snapshot();
                proc.terminate_now();
                bail!("ACP agent '{adapter_id}' timed out during RPC handshake{}", format_stderr_suffix(&stderr));
            }
            _ = wait_optional_deadline(hard_deadline) => {
                let stderr = proc.stderr_snapshot();
                proc.terminate_now();
                bail!("ACP agent '{adapter_id}' exceeded max duration during RPC handshake{}", format_stderr_suffix(&stderr));
            }
        };

        let Some(line) = next_line else {
            if *cancel_rx.borrow() {
                proc.terminate_now();
                return Err(CoordinatorTurnCanceledError.into());
            }
            let stderr = proc.stderr_snapshot();
            proc.terminate_now();
            bail!(
                "ACP agent '{adapter_id}' closed stdout before responding to RPC id {expected_id}{}",
                format_stderr_suffix(&stderr)
            );
        };

        match parse_acp_incoming_line(&line) {
            Some(AcpIncomingMessage::Response { id, result, error })
                if id.as_u64() == Some(expected_id) =>
            {
                if let Some(err) = error {
                    bail!("ACP RPC error ({}): {}", err.code, err.message);
                }
                return Ok(result.unwrap_or_else(|| serde_json::json!({})));
            }
            Some(AcpIncomingMessage::ServerRequest { id, method, params }) => {
                let resp =
                    handle_acp_server_request(&id, &method, &params, cwd, permission_mode).await;
                let _ = proc.send_json(&resp).await;
            }
            _ => {}
        }
    }
}

fn forward_canonical_events<FEvent>(
    session_id: &str,
    events: Vec<CanonicalEvent>,
    decoder: &mut AcpStreamDecoder,
    activity_timestamps: &mut HashMap<String, f64>,
    on_event: &mut FEvent,
) where
    FEvent: FnMut(CoordinatorTurnStreamEvent),
{
    let accumulated_len = decoder.accumulated_len();
    for ev in events {
        match ev {
            CanonicalEvent::Delta { text } => {
                on_event(CoordinatorTurnStreamEvent::Delta {
                    session_id: session_id.to_string(),
                    delta: text,
                    accumulated_len,
                });
            }
            CanonicalEvent::Status { status } => {
                on_event(CoordinatorTurnStreamEvent::Status {
                    session_id: session_id.to_string(),
                    status,
                });
            }
            CanonicalEvent::Activity { activity } => {
                let mut mapped: CoordinatorActivity = activity.into();
                let ts = *activity_timestamps
                    .entry(mapped.id.clone())
                    .or_insert_with(now_epoch_secs);
                if mapped.timestamp_secs.is_none() && ts > 0.0 {
                    mapped.timestamp_secs = Some(ts);
                }
                on_event(CoordinatorTurnStreamEvent::Activity {
                    session_id: session_id.to_string(),
                    activity: mapped,
                });
            }
            CanonicalEvent::Usage { usage } => {
                on_event(CoordinatorTurnStreamEvent::Usage {
                    session_id: session_id.to_string(),
                    usage: usage.into(),
                });
            }
            CanonicalEvent::SessionId { .. }
            | CanonicalEvent::Thinking { .. }
            | CanonicalEvent::Subagent { .. }
            | CanonicalEvent::AvailableTools { .. }
            | CanonicalEvent::Error { .. } => {}
        }
    }
}

fn now_epoch_secs() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

fn format_stderr_suffix(stderr: &str) -> String {
    let trimmed = stderr.trim();
    if trimmed.is_empty() {
        String::new()
    } else {
        let preview: String = trimmed.chars().take(400).collect();
        format!(": {preview}")
    }
}

fn is_read_only_permission_mode(permission_mode: Option<&str>) -> bool {
    matches!(
        permission_mode
            .map(str::trim)
            .unwrap_or("")
            .to_ascii_lowercase()
            .as_str(),
        "plan" | "chat" | "readonly" | "read_only" | "read-only"
    )
}

/// Handle an Agent -> Client ACP JSON-RPC request without ever leaving the
/// agent blocked waiting for a response.
async fn handle_acp_server_request(
    id: &Value,
    method: &str,
    params: &Value,
    cwd: &str,
    permission_mode: Option<&str>,
) -> Value {
    match method {
        "session/request_permission" => {
            handle_permission_request(id, params, permission_mode)
        }
        "fs/read_text_file" => handle_fs_read_text_file(id, params, cwd).await,
        "fs/write_text_file" => {
            handle_fs_write_text_file(id, params, cwd, permission_mode).await
        }
        _ => build_rpc_error_response(id, -32601, &format!("method not supported: {method}")),
    }
}

fn handle_permission_request(id: &Value, params: &Value, permission_mode: Option<&str>) -> Value {
    let options = params
        .get("options")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();

    let read_only = is_read_only_permission_mode(permission_mode);
    let tool_kind = params
        .get("toolCall")
        .and_then(|tc| tc.get("kind"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_ascii_lowercase();
    let is_safe_read = matches!(tool_kind.as_str(), "read" | "search" | "fetch" | "think");

    if read_only && !is_safe_read {
        if let Some(reject_id) = find_permission_option(&options, &["reject_once", "reject_always"])
        {
            return build_permission_selected_response(id, &reject_id);
        }
        return build_permission_cancelled_response(id);
    }

    if let Some(allow_id) = find_permission_option(&options, &["allow_once", "allow_always"]) {
        return build_permission_selected_response(id, &allow_id);
    }
    if let Some(first_id) = options
        .first()
        .and_then(|o| o.get("optionId").and_then(Value::as_str))
    {
        return build_permission_selected_response(id, first_id);
    }
    build_permission_cancelled_response(id)
}

fn find_permission_option(options: &[Value], preferred_kinds: &[&str]) -> Option<String> {
    for kind in preferred_kinds {
        if let Some(opt_id) = options.iter().find_map(|o| {
            let k = o.get("kind").and_then(Value::as_str)?;
            if k == *kind {
                o.get("optionId").and_then(Value::as_str).map(ToString::to_string)
            } else {
                None
            }
        }) {
            return Some(opt_id);
        }
    }
    None
}

async fn handle_fs_read_text_file(id: &Value, params: &Value, cwd: &str) -> Value {
    let Some(raw_path) = params.get("path").and_then(Value::as_str) else {
        return build_rpc_error_response(id, -32602, "missing required 'path' parameter");
    };
    let resolved = match resolve_workspace_path(cwd, raw_path, false) {
        Ok(p) => p,
        Err(msg) => return build_rpc_error_response(id, -32602, &msg),
    };
    let meta = match tokio::fs::metadata(&resolved).await {
        Ok(m) => m,
        Err(err) => return build_rpc_error_response(id, -32000, &format!("read failed: {err}")),
    };
    if meta.len() > MAX_FS_READ_BYTES {
        return build_rpc_error_response(
            id,
            -32000,
            &format!("file exceeds max ACP read size ({MAX_FS_READ_BYTES} bytes)"),
        );
    }
    let content = match tokio::fs::read_to_string(&resolved).await {
        Ok(c) => c,
        Err(err) => return build_rpc_error_response(id, -32000, &format!("read failed: {err}")),
    };

    let line = params
        .get("line")
        .and_then(Value::as_u64)
        .map(|n| n.saturating_sub(1) as usize);
    let limit = params.get("limit").and_then(Value::as_u64).map(|n| n as usize);
    let sliced = if line.is_some() || limit.is_some() {
        let start = line.unwrap_or(0);
        let lines_iter = content.lines().skip(start);
        match limit {
            Some(l) => lines_iter.take(l).collect::<Vec<_>>().join("\n"),
            None => lines_iter.collect::<Vec<_>>().join("\n"),
        }
    } else {
        content
    };
    build_fs_read_result(id, &sliced)
}

async fn handle_fs_write_text_file(
    id: &Value,
    params: &Value,
    cwd: &str,
    permission_mode: Option<&str>,
) -> Value {
    if is_read_only_permission_mode(permission_mode) {
        return build_rpc_error_response(
            id,
            -32001,
            "fs/write_text_file denied in read-only/plan permission mode",
        );
    }
    let Some(raw_path) = params.get("path").and_then(Value::as_str) else {
        return build_rpc_error_response(id, -32602, "missing required 'path' parameter");
    };
    let Some(content) = params.get("content").and_then(Value::as_str) else {
        return build_rpc_error_response(id, -32602, "missing required 'content' parameter");
    };
    if content.len() > MAX_FS_WRITE_BYTES {
        return build_rpc_error_response(
            id,
            -32000,
            &format!("content exceeds max ACP write size ({MAX_FS_WRITE_BYTES} bytes)"),
        );
    }
    let resolved = match resolve_workspace_path(cwd, raw_path, true) {
        Ok(p) => p,
        Err(msg) => return build_rpc_error_response(id, -32602, &msg),
    };
    if let Some(parent) = resolved.parent()
        && let Err(err) = tokio::fs::create_dir_all(parent).await
    {
        return build_rpc_error_response(id, -32000, &format!("mkdir failed: {err}"));
    }
    match tokio::fs::write(&resolved, content.as_bytes()).await {
        Ok(()) => build_fs_write_result(id),
        Err(err) => build_rpc_error_response(id, -32000, &format!("write failed: {err}")),
    }
}

/// Resolve `raw_path` relative to `cwd` and ensure the canonical path stays strictly
/// inside the canonicalized workspace root (preventing directory traversal and
/// symlink escapes).
fn resolve_workspace_path(
    cwd: &str,
    raw_path: &str,
    allow_missing_leaf: bool,
) -> std::result::Result<PathBuf, String> {
    let trimmed = raw_path.trim();
    if trimmed.is_empty() || trimmed.contains('\0') {
        return Err("invalid empty or NUL-containing path".to_string());
    }
    let root = std::fs::canonicalize(cwd)
        .map_err(|e| format!("failed to canonicalize workspace root '{cwd}': {e}"))?;
    let candidate = {
        let p = Path::new(trimmed);
        if p.is_absolute() {
            p.to_path_buf()
        } else {
            root.join(p)
        }
    };

    if candidate.exists() {
        let canonical = std::fs::canonicalize(&candidate)
            .map_err(|e| format!("failed to resolve path '{trimmed}': {e}"))?;
        if !canonical.starts_with(&root) {
            return Err(format!("path '{trimmed}' is outside the active workspace"));
        }
        return Ok(canonical);
    }

    if !allow_missing_leaf {
        return Err(format!("path '{trimmed}' does not exist"));
    }

    // For writes creating a new file or nested subdir, canonicalize the deepest
    // existing ancestor and normalize the remaining relative segments without `..`.
    let mut existing_ancestor = candidate.as_path();
    let mut tail_segments: Vec<std::ffi::OsString> = Vec::new();
    while !existing_ancestor.exists() {
        let Some(name) = existing_ancestor.file_name() else {
            return Err(format!("path '{trimmed}' has no existing ancestor"));
        };
        tail_segments.push(name.to_os_string());
        let Some(parent) = existing_ancestor.parent() else {
            return Err(format!("path '{trimmed}' has no existing ancestor"));
        };
        existing_ancestor = parent;
    }
    let mut canonical = std::fs::canonicalize(existing_ancestor)
        .map_err(|e| format!("failed to resolve parent of '{trimmed}': {e}"))?;
    for seg in tail_segments.into_iter().rev() {
        let p = Path::new(&seg);
        if p.components().any(|c| matches!(c, Component::ParentDir)) {
            return Err(format!("path '{trimmed}' escapes workspace"));
        }
        canonical.push(seg);
    }
    if !canonical.starts_with(&root) {
        return Err(format!("path '{trimmed}' is outside the active workspace"));
    }
    Ok(canonical)
}

#[cfg(test)]
mod tests {
    use super::*;
    use adeck_daemon_core::AcpAgentConfig;
    use chrono::Utc;

    fn mock_acp_python_script() -> &'static str {
        r#"
import json, os, sys

pid = os.getpid()
session_counter = 0

def send(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

for raw in sys.stdin:
    line = raw.strip()
    if not line:
        continue
    msg = json.loads(line)
    method = msg.get("method")
    rpc_id = msg.get("id")

    if method == "initialize":
        send({
            "jsonrpc": "2.0",
            "id": rpc_id,
            "result": {
                "protocolVersion": 1,
                "agentCapabilities": {"loadSession": True},
                "agentInfo": {"name": "mock-acp", "version": "1.0.0"}
            }
        })
    elif method == "session/new":
        session_counter += 1
        send({
            "jsonrpc": "2.0",
            "id": rpc_id,
            "result": {"sessionId": f"mock-acp-sess-{pid}-{session_counter}"}
        })
    elif method == "session/load":
        sid = msg["params"]["sessionId"]
        send({
            "jsonrpc": "2.0",
            "id": rpc_id,
            "result": {"sessionId": sid}
        })
    elif method == "session/prompt":
        sid = msg["params"]["sessionId"]
        prompt_text = msg["params"]["prompt"][0]["text"]
        if "SLEEP_FOREVER" in prompt_text:
            send({
                "jsonrpc": "2.0",
                "method": "session/update",
                "params": {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "agent_thought_chunk",
                        "content": {"type": "text", "text": "Waiting for cancel"}
                    }
                }
            })
            # Wait for session/cancel notification from client
            for cancel_raw in sys.stdin:
                c = json.loads(cancel_raw)
                if c.get("method") == "session/cancel":
                    sys.exit(0)
            sys.exit(0)

        # Emit thinking + tool call + permission request + fs/read_text_file (in-workspace & escape)
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "agent_thought_chunk",
                    "content": {"type": "text", "text": "Inspecting workspace"}
                }
            }
        })
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "tool_call",
                    "toolCallId": "tc-1",
                    "title": "Read note.txt",
                    "kind": "read",
                    "status": "in_progress",
                    "rawInput": {"path": "note.txt"}
                }
            }
        })

        # 1) Ask client for permission
        send({
            "jsonrpc": "2.0",
            "id": 9001,
            "method": "session/request_permission",
            "params": {
                "sessionId": sid,
                "toolCall": {"toolCallId": "tc-1", "kind": "edit"},
                "options": [
                    {"optionId": "allow-1", "name": "Allow once", "kind": "allow_once"},
                    {"optionId": "deny-1", "name": "Reject", "kind": "reject_once"}
                ]
            }
        })
        perm_resp = json.loads(sys.stdin.readline())
        perm_choice = perm_resp["result"]["outcome"].get("optionId", "cancelled")

        # 2) Read in-workspace file
        send({
            "jsonrpc": "2.0",
            "id": 9002,
            "method": "fs/read_text_file",
            "params": {"sessionId": sid, "path": "note.txt"}
        })
        read_resp = json.loads(sys.stdin.readline())
        note_content = read_resp["result"]["content"].strip()

        # 3) Attempt out-of-workspace read (must be rejected with JSON-RPC error)
        send({
            "jsonrpc": "2.0",
            "id": 9003,
            "method": "fs/read_text_file",
            "params": {"sessionId": sid, "path": "../../etc/hosts"}
        })
        escape_resp = json.loads(sys.stdin.readline())
        escape_blocked = "error" in escape_resp

        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "tool_call_update",
                    "toolCallId": "tc-1",
                    "status": "completed",
                    "rawOutput": note_content
                }
            }
        })
        send({
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {
                        "type": "text",
                        "text": f"pid={pid} perm={perm_choice} note={note_content} blocked={escape_blocked} prompt={prompt_text}"
                    }
                }
            }
        })
        send({
            "jsonrpc": "2.0",
            "id": rpc_id,
            "result": {
                "stopReason": "end_turn",
                "usage": {"inputTokens": 42, "outputTokens": 18}
            }
        })
"#
    }

    #[tokio::test]
    async fn acp_e2e_streams_handles_callbacks_reuses_warm_pool_and_cancels() {
        let tmp = std::env::temp_dir().join(format!("adeck-acp-test-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&tmp).unwrap();
        let script_path = tmp.join("mock_acp.py");
        std::fs::write(&script_path, mock_acp_python_script()).unwrap();
        std::fs::write(tmp.join("note.txt"), "hello-from-workspace\n").unwrap();

        let now = Utc::now();
        let cfg = AcpAgentConfig {
            id: "mock-acp".to_string(),
            display_name: "Mock ACP".to_string(),
            command: "python3".to_string(),
            args: vec!["-u".to_string(), script_path.to_string_lossy().to_string()],
            env: BTreeMap::new(),
            runtime_home_env: None,
            enabled: true,
            created_at: now,
            updated_at: now,
        };
        let adapter = CliAdapter::from_custom_acp(&cfg);
        let pool = AcpProcessPool::new();
        let cwd = tmp.to_string_lossy().to_string();

        // Turn 1: full handshake, streaming updates, permission auto-allow, workspace fs read + escape block
        let (_cancel_tx, mut cancel_rx) = watch::channel(false);
        let mut events_1 = Vec::new();
        let mut pid_1 = None;
        let res1 = invoke_acp_turn_streaming(
            AcpTurnOptions {
                pool: &pool,
                adapter: &adapter,
                binary: "python3",
                state_dir: None,
                cwd: &cwd,
                session_id: "sess-acp-1",
                prompt: "turn-one",
                resume_id: None,
                permission_mode: None,
                extra_env: BTreeMap::new(),
                idle_timeout: Some(Duration::from_secs(15)),
                max_total_timeout: Some(Duration::from_secs(30)),
            },
            &mut cancel_rx,
            |pid, _resumed| pid_1 = pid,
            |ev| events_1.push(ev),
        )
        .await
        .expect("turn 1 should succeed");

        assert_eq!(res1.exit_code, 0);
        assert!(res1.reply.contains("perm=allow-1"), "reply={}", res1.reply);
        assert!(res1.reply.contains("note=hello-from-workspace"));
        assert!(res1.reply.contains("blocked=True"));
        assert!(res1.reply.contains("prompt=turn-one"));
        assert_eq!(res1.usage.as_ref().map(|u| u.input_tokens), Some(42));
        assert!(
            res1.activities
                .iter()
                .any(|a| a.name == "Read note.txt" && a.status == "completed")
        );
        assert!(events_1.iter().any(|e| matches!(e, CoordinatorTurnStreamEvent::Delta { .. })));
        assert_eq!(pool.active_count(), 1);

        // Turn 2: reuses the exact same warm pooled PID and denies mutating permission in plan mode
        let mut pid_2 = None;
        let res2 = invoke_acp_turn_streaming(
            AcpTurnOptions {
                pool: &pool,
                adapter: &adapter,
                binary: "python3",
                state_dir: None,
                cwd: &cwd,
                session_id: "sess-acp-1",
                prompt: "turn-two",
                resume_id: res1.cli_session_id.as_deref(),
                permission_mode: Some("plan"),
                extra_env: BTreeMap::new(),
                idle_timeout: Some(Duration::from_secs(15)),
                max_total_timeout: Some(Duration::from_secs(30)),
            },
            &mut cancel_rx,
            |pid, resumed| {
                pid_2 = pid;
                assert!(resumed, "second turn should reuse warm pooled process");
            },
            |_| {},
        )
        .await
        .expect("turn 2 should succeed");

        assert_eq!(pid_1, pid_2, "warm ACP process should be reused across turns");
        assert!(res2.reply.contains("perm=deny-1"), "plan mode must reject edit permission: {}", res2.reply);
        assert!(res2.reply.contains("prompt=turn-two"));
        assert_eq!(pool.active_count(), 1);

        // Turn 3: cooperative cancel sends session/cancel, returns CoordinatorTurnCanceledError, evicts process
        let (cancel_tx3, mut cancel_rx3) = watch::channel(false);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(180)).await;
            let _ = cancel_tx3.send(true);
        });
        let err3 = invoke_acp_turn_streaming(
            AcpTurnOptions {
                pool: &pool,
                adapter: &adapter,
                binary: "python3",
                state_dir: None,
                cwd: &cwd,
                session_id: "sess-acp-1",
                prompt: "SLEEP_FOREVER",
                resume_id: None,
                permission_mode: None,
                extra_env: BTreeMap::new(),
                idle_timeout: Some(Duration::from_secs(15)),
                max_total_timeout: Some(Duration::from_secs(30)),
            },
            &mut cancel_rx3,
            |_, _| {},
            |_| {},
        )
        .await
        .expect_err("canceled turn must return error");
        assert!(
            err3.downcast_ref::<CoordinatorTurnCanceledError>().is_some(),
            "expected CoordinatorTurnCanceledError, got: {err3:?}"
        );
        assert_eq!(pool.active_count(), 0);

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
