use std::collections::HashMap;
use std::convert::Infallible;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant};

use adeck_agent_core::side_chat::{
    SideChatHistoryTurn, SideChatPermissionMode, SideChatPlanInput,
    build_side_chat_plan, canonical_side_chat_agent_key,
};
use adeck_agent_core::{CanonicalEvent, CoordinatorOutputFormat, TranscriptMessage};
use axum::Json;
use axum::extract::State;
use axum::http::StatusCode;
use axum::response::sse::{Event as SseEvent, KeepAlive, Sse};
use axum::response::{IntoResponse, Response};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, BufReader};
use tokio::process::Command;
use tokio::sync::{Mutex, mpsc, watch};
use tokio_stream::wrappers::ReceiverStream;

use crate::state::AppContext;

const SIDE_CHAT_IDLE_TIMEOUT: Duration = Duration::from_secs(90);
const SIDE_CHAT_TOTAL_TIMEOUT: Duration = Duration::from_secs(300);
const SIDE_CHAT_FALLBACK_ORDER: &[&str] = &[
    "claude",
    "codex",
    "traecli",
    "cursor",
    "antigravity",
    "gemini",
    "opencode",
];

#[derive(Debug, Deserialize)]
pub struct SideChatAskRequest {
    #[serde(default)]
    pub request_id: Option<String>,
    pub agent_id: String,
    #[serde(default)]
    pub fallback_agent_id: Option<String>,
    #[serde(default)]
    pub parent_session_id: Option<String>,
    #[serde(default)]
    pub parent_transcript_path: Option<String>,
    #[serde(default)]
    pub cwd: Option<String>,
    #[serde(default)]
    pub model: Option<String>,
    #[serde(default)]
    pub reasoning_effort: Option<String>,
    #[serde(default)]
    pub permission_mode: SideChatPermissionMode,
    #[serde(default)]
    pub parent_is_busy: bool,
    #[serde(default)]
    pub parent_has_settled_turn: bool,
    #[serde(default)]
    pub parent_live_status: Option<String>,
    pub question: String,
    #[serde(default)]
    pub selected_quote: Option<String>,
    #[serde(default)]
    pub side_history: Vec<SideChatHistoryTurn>,
}

#[derive(Debug, Deserialize)]
pub struct SideChatCancelRequest {
    pub request_id: String,
}

#[derive(Debug, Serialize)]
struct SideChatErrorBody {
    ok: bool,
    error: String,
}

/// Process-group drop guard ensuring a cancelled or disconnected SSE request
/// never leaves an orphaned side-chat CLI subprocess running.
struct ProcessGroupDropGuard {
    pid: Option<u32>,
}

impl ProcessGroupDropGuard {
    fn new(pid: Option<u32>) -> Self {
        Self { pid }
    }

    fn disarm(&mut self) {
        self.pid = None;
    }

    fn terminate_now(&mut self) {
        if let Some(pid) = self.pid.take() {
            terminate_process_group(pid);
        }
    }
}

impl Drop for ProcessGroupDropGuard {
    fn drop(&mut self) {
        if let Some(pid) = self.pid.take() {
            terminate_process_group(pid);
        }
    }
}

fn terminate_process_group(pid: u32) {
    #[cfg(unix)]
    {
        if let Ok(pgid) = i32::try_from(pid)
            && pgid > 0
        {
            // SAFETY: `killpg` is invoked with a positive process group ID created by
            // `Command::process_group(0)` for this child process only.
            unsafe {
                libc::killpg(pgid, libc::SIGTERM);
            }
            // Follow up asynchronously with SIGKILL in case the CLI ignores SIGTERM.
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(250)).await;
                // SAFETY: same dedicated child process group ID.
                unsafe {
                    libc::killpg(pgid, libc::SIGKILL);
                }
            });
        }
    }
    #[cfg(not(unix))]
    {
        let _ = pid;
    }
}

fn resolve_executable(candidates: &[String]) -> Option<PathBuf> {
    let mut search_dirs: Vec<PathBuf> = Vec::new();
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_var) {
            if !dir.as_os_str().is_empty() {
                search_dirs.push(dir);
            }
        }
    }
    if let Ok(home) = std::env::var("HOME")
        && !home.trim().is_empty()
    {
        let home_path = PathBuf::from(home);
        for rel in [
            ".local/bin",
            ".cargo/bin",
            ".npm-global/bin",
            ".bun/bin",
            "bin",
        ] {
            let p = home_path.join(rel);
            if !search_dirs.contains(&p) {
                search_dirs.push(p);
            }
        }
    }
    for sys_dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"] {
        let p = PathBuf::from(sys_dir);
        if !search_dirs.contains(&p) {
            search_dirs.push(p);
        }
    }

    for name in candidates {
        let trimmed = name.trim();
        if trimmed.is_empty() {
            continue;
        }
        let direct = PathBuf::from(trimmed);
        if direct.is_absolute() && is_executable_file(&direct) {
            return Some(direct);
        }
        for dir in &search_dirs {
            let full = dir.join(trimmed);
            if is_executable_file(&full) {
                return Some(full);
            }
        }
    }
    None
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = std::fs::metadata(path) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

fn build_augmented_path() -> String {
    let mut dirs: Vec<PathBuf> = Vec::new();
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_var) {
            if !dir.as_os_str().is_empty() && !dirs.contains(&dir) {
                dirs.push(dir);
            }
        }
    }
    if let Ok(home) = std::env::var("HOME")
        && !home.trim().is_empty()
    {
        let home_path = PathBuf::from(home);
        for rel in [".local/bin", ".cargo/bin", ".npm-global/bin", ".bun/bin"] {
            let p = home_path.join(rel);
            if !dirs.contains(&p) {
                dirs.push(p);
            }
        }
    }
    for sys_dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] {
        let p = PathBuf::from(sys_dir);
        if !dirs.contains(&p) {
            dirs.push(p);
        }
    }
    std::env::join_paths(dirs)
        .ok()
        .and_then(|s| s.into_string().ok())
        .unwrap_or_default()
}

fn send_sse_json(
    tx: &mpsc::Sender<Result<SseEvent, Infallible>>,
    event_name: &str,
    payload: Value,
) -> bool {
    let evt = SseEvent::default()
        .event(event_name)
        .data(payload.to_string());
    tx.try_send(Ok(evt)).is_ok()
}

async fn send_sse_json_async(
    tx: &mpsc::Sender<Result<SseEvent, Infallible>>,
    event_name: &str,
    payload: Value,
) -> bool {
    let evt = SseEvent::default()
        .event(event_name)
        .data(payload.to_string());
    tx.send(Ok(evt)).await.is_ok()
}

/// Active cancellation registry shared across side-chat requests.
pub(crate) type SideChatCancelMap = Arc<Mutex<HashMap<String, watch::Sender<bool>>>>;

/// `POST /v1/agent-core/side-chat/cancel`
pub async fn cancel_side_chat(
    State(ctx): State<AppContext>,
    Json(req): Json<SideChatCancelRequest>,
) -> Response {
    let key = req.request_id.trim();
    if key.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(SideChatErrorBody {
                ok: false,
                error: "request_id is required".to_string(),
            }),
        )
            .into_response();
    }
    let cancelled = {
        let cancels = ctx.agent_core.side_chat_cancels();
        let mut map = cancels.lock().await;
        if let Some(tx) = map.remove(key) {
            let _ = tx.send(true);
            true
        } else {
            false
        }
    };
    Json(json!({
        "ok": true,
        "request_id": key,
        "cancelled": cancelled,
    }))
    .into_response()
}

/// `POST /v1/agent-core/side-chat/ask` — streams side-chat tool progress, text
/// deltas, token cache usage, and completion over SSE without touching the
/// parent session's PTY or transcript history.
pub async fn ask_side_chat(
    State(ctx): State<AppContext>,
    Json(req): Json<SideChatAskRequest>,
) -> Response {
    let question = req.question.trim().to_string();
    if question.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(SideChatErrorBody {
                ok: false,
                error: "question must not be empty".to_string(),
            }),
        )
            .into_response();
    }

    let request_id = req
        .request_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
        .unwrap_or_else(|| format!("side-{}", uuid::Uuid::new_v4()));

    let registry = ctx.agent_core.registry();
    let requested_key = canonical_side_chat_agent_key(&req.agent_id);

    // Resolve the target headless agent (falling back cleanly if the parent CLI
    // is interactive-only like Aider/Windsurf or not installed locally).
    let resolved = resolve_side_chat_target(
        &registry,
        &requested_key,
        req.fallback_agent_id.as_deref(),
    );
    let Some((effective_agent_id, binary_path, used_fallback_agent)) = resolved else {
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(SideChatErrorBody {
                ok: false,
                error: format!(
                    "No installed headless CLI found for side chat (requested '{}').",
                    req.agent_id
                ),
            }),
        )
            .into_response();
    };

    // Keep native fork only when running the same CLI as the parent session.
    let parent_sid_for_plan = if used_fallback_agent {
        None
    } else {
        req.parent_session_id.as_deref()
    };

    // Load a bounded parent transcript snapshot inside AdeckDaemon whenever we
    // might fall back to SnapshotFallback or when the parent is busy.
    let parent_snapshot_messages: Vec<TranscriptMessage> = if let Some(tp) = req
        .parent_transcript_path
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        match ctx
            .agent_core
            .snapshot_session_transcript(&requested_key, tp)
            .await
        {
            Ok(snap) => snap.messages,
            Err(_) => Vec::new(),
        }
    } else {
        Vec::new()
    };

    let Some(descriptor) = registry.manifest().get(&effective_agent_id) else {
        return (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(SideChatErrorBody {
                ok: false,
                error: format!("Agent descriptor missing for '{effective_agent_id}'"),
            }),
        )
            .into_response();
    };

    let effective_model = if used_fallback_agent {
        None
    } else {
        req.model.as_deref()
    };
    let effective_effort = if used_fallback_agent {
        None
    } else {
        req.reasoning_effort.as_deref()
    };

    let plan = build_side_chat_plan(&SideChatPlanInput {
        descriptor,
        parent_session_id: parent_sid_for_plan,
        parent_has_settled_turn: req.parent_has_settled_turn,
        parent_is_busy: req.parent_is_busy,
        parent_live_status: req.parent_live_status.as_deref(),
        workspace_path: req.cwd.as_deref(),
        model: effective_model,
        reasoning_effort: effective_effort,
        permission_mode: req.permission_mode,
        question: &question,
        selected_quote: req.selected_quote.as_deref(),
        side_history: &req.side_history,
        parent_snapshot_messages: &parent_snapshot_messages,
    });

    let workspace_dir = req
        .cwd
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty() && Path::new(s).is_dir())
        .map(PathBuf::from)
        .or_else(|| std::env::var("HOME").ok().map(PathBuf::from))
        .unwrap_or_else(|| PathBuf::from("/"));

    let (tx, rx) = mpsc::channel::<Result<SseEvent, Infallible>>(128);
    let (cancel_tx, mut cancel_rx) = watch::channel(false);
    let cancels = ctx.agent_core.side_chat_cancels();
    {
        cancels.lock().await.insert(request_id.clone(), cancel_tx);
    }

    let output_format = descriptor
        .cli
        .as_ref()
        .map(|c| c.coordinator_output_format)
        .unwrap_or(CoordinatorOutputFormat::PlainText);

    tokio::spawn(async move {
        let started_at = Instant::now();
        let cleanup_cancels = Arc::clone(&cancels);
        let cleanup_id = request_id.clone();

        let _ = send_sse_json_async(
            &tx,
            "started",
            json!({
                "type": "started",
                "request_id": request_id,
                "effective_agent_id": plan.canonical_agent_id,
                "route": plan.route,
                "permission_mode": plan.permission_mode,
                "hard_read_only": plan.hard_read_only,
                "cache_reuse_expected": plan.cache_reuse_expected,
                "used_fallback_agent": used_fallback_agent,
                "command_preview": plan.command_preview,
            }),
        )
        .await;

        let mut cmd = Command::new(&binary_path);
        cmd.current_dir(&workspace_dir);
        let augmented_path = build_augmented_path();
        if !augmented_path.is_empty() {
            cmd.env("PATH", augmented_path);
        }
        // Prevent nested Claude/Codex hook pollution from ephemeral side chats.
        cmd.env("ADECK_SIDE_CHAT", "1");
        cmd.env("ADECK_HOOK_SOCKET_PATH", "/dev/null");
        cmd.args(&plan.args);
        cmd.stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        #[cfg(unix)]
        cmd.process_group(0);

        let mut child = match cmd.spawn() {
            Ok(c) => c,
            Err(err) => {
                cleanup_cancels.lock().await.remove(&cleanup_id);
                let _ = send_sse_json_async(
                    &tx,
                    "error",
                    json!({
                        "type": "error",
                        "request_id": request_id,
                        "message": format!("Failed to start '{}': {err}", binary_path.display()),
                        "retryable": true,
                    }),
                )
                .await;
                return;
            }
        };

        let mut pg_guard = ProcessGroupDropGuard::new(child.id());
        let stdout = child.stdout.take();
        let stderr = child.stderr.take();
        let stderr_task = tokio::spawn(async move {
            let mut collected = Vec::new();
            if let Some(mut err_stream) = stderr {
                let _ = err_stream.read_to_end(&mut collected).await;
            }
            String::from_utf8_lossy(&collected).trim().to_string()
        });

        let mut decoder = registry
            .driver(&plan.canonical_agent_id)
            .map(|d| d.create_stream_decoder());
        let mut full_text = String::new();
        let mut last_input_tokens: u64 = 0;
        let mut last_cached_tokens: u64 = 0;
        let mut last_output_tokens: u64 = 0;
        let mut stream_err: Option<String> = None;
        let mut was_cancelled = false;

        let hard_deadline = tokio::time::Instant::now() + SIDE_CHAT_TOTAL_TIMEOUT;
        let mut idle_deadline = tokio::time::Instant::now() + SIDE_CHAT_IDLE_TIMEOUT;

        if let Some(out_stream) = stdout {
            if output_format == CoordinatorOutputFormat::PlainText {
                let mut reader = out_stream;
                let mut buf = [0u8; 2048];
                loop {
                    let read_result = tokio::select! {
                        biased;
                        _ = cancel_rx.changed() => {
                            if *cancel_rx.borrow() {
                                was_cancelled = true;
                                break;
                            }
                            continue;
                        }
                        _ = tx.closed() => {
                            was_cancelled = true;
                            break;
                        }
                        _ = tokio::time::sleep_until(idle_deadline) => {
                            stream_err = Some("Side chat timed out waiting for output.".to_string());
                            break;
                        }
                        _ = tokio::time::sleep_until(hard_deadline) => {
                            stream_err = Some("Side chat exceeded the maximum duration.".to_string());
                            break;
                        }
                        res = reader.read(&mut buf) => res,
                    };
                    match read_result {
                        Ok(0) => break,
                        Ok(n) => {
                            idle_deadline = tokio::time::Instant::now() + SIDE_CHAT_IDLE_TIMEOUT;
                            let chunk = String::from_utf8_lossy(&buf[..n]).into_owned();
                            if !chunk.is_empty() {
                                full_text.push_str(&chunk);
                                let _ = send_sse_json(
                                    &tx,
                                    "text_delta",
                                    json!({
                                        "type": "text_delta",
                                        "request_id": request_id,
                                        "text": chunk,
                                        "full_text": full_text,
                                    }),
                                );
                            }
                        }
                        Err(err) => {
                            stream_err = Some(format!("Failed reading side-chat stream: {err}"));
                            break;
                        }
                    }
                }
            } else {
                let mut lines = BufReader::new(out_stream).lines();
                loop {
                    let line_result = tokio::select! {
                        biased;
                        _ = cancel_rx.changed() => {
                            if *cancel_rx.borrow() {
                                was_cancelled = true;
                                break;
                            }
                            continue;
                        }
                        _ = tx.closed() => {
                            was_cancelled = true;
                            break;
                        }
                        _ = tokio::time::sleep_until(idle_deadline) => {
                            stream_err = Some("Side chat timed out waiting for output.".to_string());
                            break;
                        }
                        _ = tokio::time::sleep_until(hard_deadline) => {
                            stream_err = Some("Side chat exceeded the maximum duration.".to_string());
                            break;
                        }
                        res = lines.next_line() => res,
                    };
                    match line_result {
                        Ok(None) => break,
                        Ok(Some(line)) => {
                            idle_deadline = tokio::time::Instant::now() + SIDE_CHAT_IDLE_TIMEOUT;
                            let events = if let Some(dec) = decoder.as_mut() {
                                dec.push_line(&line)
                            } else {
                                Vec::new()
                            };
                            for ev in events {
                                match ev {
                                    CanonicalEvent::Delta { text } if !text.is_empty() => {
                                        full_text.push_str(&text);
                                        let _ = send_sse_json_async(
                                            &tx,
                                            "text_delta",
                                            json!({
                                                "type": "text_delta",
                                                "request_id": request_id,
                                                "text": text,
                                                "full_text": full_text,
                                            }),
                                        )
                                        .await;
                                    }
                                    CanonicalEvent::Activity { activity }
                                        if !activity.is_thinking() =>
                                    {
                                        let detail = if activity.input.is_empty() {
                                            activity.output.clone().unwrap_or_default()
                                        } else {
                                            activity.input.clone()
                                        };
                                        let _ = send_sse_json_async(
                                            &tx,
                                            "tool_activity",
                                            json!({
                                                "type": "tool_activity",
                                                "request_id": request_id,
                                                "id": activity.id,
                                                "name": activity.name,
                                                "detail": detail,
                                                "status": activity.status,
                                            }),
                                        )
                                        .await;
                                    }
                                    CanonicalEvent::Usage { usage } => {
                                        last_input_tokens =
                                            last_input_tokens.max(usage.input_tokens);
                                        last_cached_tokens =
                                            last_cached_tokens.max(usage.cached_input_tokens);
                                        last_output_tokens =
                                            last_output_tokens.max(usage.output_tokens);
                                        let _ = send_sse_json_async(
                                            &tx,
                                            "usage",
                                            json!({
                                                "type": "usage",
                                                "request_id": request_id,
                                                "input_tokens": last_input_tokens,
                                                "cached_input_tokens": last_cached_tokens,
                                                "output_tokens": last_output_tokens,
                                            }),
                                        )
                                        .await;
                                    }
                                    CanonicalEvent::Error { message } if !message.is_empty() => {
                                        stream_err = Some(message);
                                    }
                                    _ => {}
                                }
                            }
                        }
                        Err(err) => {
                            stream_err = Some(format!("Failed reading side-chat stream: {err}"));
                            break;
                        }
                    }
                }
            }
        }

        if was_cancelled || stream_err.is_some() {
            pg_guard.terminate_now();
            let _ = child.start_kill();
        }
        let exit_status = child.wait().await.ok();
        pg_guard.disarm();
        let stderr_text = stderr_task.await.unwrap_or_default();
        cleanup_cancels.lock().await.remove(&cleanup_id);

        if was_cancelled {
            let _ = send_sse_json_async(
                &tx,
                "cancelled",
                json!({
                    "type": "cancelled",
                    "request_id": request_id,
                }),
            )
            .await;
            return;
        }

        if let Some(dec) = decoder {
            let finished = dec.finish(&stderr_text);
            if full_text.trim().is_empty() && !finished.reply.trim().is_empty() {
                full_text = finished.reply;
            }
            if let Some(usage) = finished.usage {
                last_input_tokens = last_input_tokens.max(usage.input_tokens);
                last_cached_tokens = last_cached_tokens.max(usage.cached_input_tokens);
                last_output_tokens = last_output_tokens.max(usage.output_tokens);
            }
        }

        let succeeded = exit_status.is_some_and(|s| s.success());
        if let Some(err_msg) = stream_err {
            let _ = send_sse_json_async(
                &tx,
                "error",
                json!({
                    "type": "error",
                    "request_id": request_id,
                    "message": err_msg,
                    "retryable": true,
                }),
            )
            .await;
            return;
        }

        if !succeeded && full_text.trim().is_empty() {
            let detail = if !stderr_text.is_empty() {
                stderr_text
            } else {
                format!(
                    "Side chat command exited with status {}.",
                    exit_status
                        .and_then(|s| s.code())
                        .map(|c| c.to_string())
                        .unwrap_or_else(|| "unknown".to_string())
                )
            };
            let _ = send_sse_json_async(
                &tx,
                "error",
                json!({
                    "type": "error",
                    "request_id": request_id,
                    "message": detail,
                    "retryable": true,
                }),
            )
            .await;
            return;
        }

        let duration_ms = u64::try_from(started_at.elapsed().as_millis()).unwrap_or(u64::MAX);
        let _ = send_sse_json_async(
            &tx,
            "completed",
            json!({
                "type": "completed",
                "request_id": request_id,
                "effective_agent_id": plan.canonical_agent_id,
                "route": plan.route,
                "full_text": full_text,
                "duration_ms": duration_ms,
                "input_tokens": last_input_tokens,
                "cached_input_tokens": last_cached_tokens,
                "output_tokens": last_output_tokens,
            }),
        )
        .await;
    });

    Sse::new(ReceiverStream::new(rx))
        .keep_alive(
            KeepAlive::new()
                .interval(Duration::from_secs(15))
                .text("ping"),
        )
        .into_response()
}

fn resolve_side_chat_target(
    registry: &adeck_agent_core::AgentRegistry,
    requested_key: &str,
    explicit_fallback: Option<&str>,
) -> Option<(String, PathBuf, bool)> {
    let manifest = registry.manifest();
    let try_agent = |agent_key: &str| -> Option<(String, PathBuf)> {
        let desc = manifest.get(agent_key)?;
        if !desc.capabilities.headless {
            return None;
        }
        // ACP-only supplemental CLIs are not spawned as one-shot subprocesses here.
        if desc
            .cli
            .as_ref()
            .is_some_and(|c| c.protocol == adeck_agent_core::DriverProtocol::Acp)
        {
            return None;
        }
        let bin = resolve_executable(&desc.binaries)?;
        Some((desc.id.clone(), bin))
    };

    if let Some((id, bin)) = try_agent(requested_key) {
        return Some((id, bin, false));
    }
    if let Some(fb) = explicit_fallback
        .map(canonical_side_chat_agent_key)
        .filter(|s| !s.is_empty())
        && let Some((id, bin)) = try_agent(&fb)
    {
        return Some((id, bin, true));
    }
    for candidate in SIDE_CHAT_FALLBACK_ORDER {
        if *candidate == requested_key {
            continue;
        }
        if let Some((id, bin)) = try_agent(candidate) {
            return Some((id, bin, true));
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn augmented_path_contains_standard_macos_bins() {
        let path = build_augmented_path();
        assert!(path.contains("/usr/bin"));
        assert!(path.contains("/usr/local/bin"));
    }

    #[tokio::test]
    async fn cancel_map_notifies_active_watcher() {
        let cancels: SideChatCancelMap = Arc::new(Mutex::new(HashMap::new()));
        let (tx, rx) = watch::channel(false);
        cancels.lock().await.insert("req-1".to_string(), tx);

        assert!(!*rx.borrow());
        let removed = cancels.lock().await.remove("req-1");
        assert!(removed.is_some());
        if let Some(sender) = removed {
            let _ = sender.send(true);
        }
        assert!(*rx.borrow());
    }
}
