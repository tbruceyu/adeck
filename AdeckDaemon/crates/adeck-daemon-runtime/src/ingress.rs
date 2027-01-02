use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anyhow::{Context, Result};
use chrono::Utc;
use adeck_daemon_core::{
    AttentionKind, AttentionState, DispatchState, PassiveHostSession, PermissionPolicy,
    StateStore, TicketState,
};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::{oneshot, watch};
use tracing::{debug, info, warn};

use crate::events::EventBus;

const MAX_REQUEST_BYTES: usize = 256 * 1024;
const BLOCKING_ATTENTION_TIMEOUT: Duration = Duration::from_secs(300);

/// Local Unix-domain socket server receiving both:
/// 1. 11+ CLI hook events (local and SSH `-R` forwarded), including blocking
///    `PermissionRequest` and `Notification(question)` approval prompts;
/// 2. Lease-authenticated worker RPCs (`worker_done`, `worker_note`,
///    `worker_heartbeat`, `worker_ask`).
pub struct HookWorkerServer {
    socket_path: PathBuf,
    store: Arc<StateStore>,
    events: EventBus,
    permission_policy: Mutex<PermissionPolicy>,
    permission_mode: Mutex<Option<String>>,
    session_permission_modes: Mutex<HashMap<String, String>>,
    pending_attentions: Mutex<HashMap<String, oneshot::Sender<serde_json::Value>>>,
    stop_tx: Mutex<Option<watch::Sender<bool>>>,
}

impl HookWorkerServer {
    pub fn new(
        socket_path: PathBuf,
        store: Arc<StateStore>,
        events: EventBus,
        permission_policy: PermissionPolicy,
    ) -> Arc<Self> {
        Arc::new(Self {
            socket_path,
            store,
            events,
            permission_policy: Mutex::new(permission_policy),
            permission_mode: Mutex::new(None),
            session_permission_modes: Mutex::new(HashMap::new()),
            pending_attentions: Mutex::new(HashMap::new()),
            stop_tx: Mutex::new(None),
        })
    }

    pub fn permission_policy(&self) -> PermissionPolicy {
        *self.permission_policy.lock().unwrap()
    }

    pub fn set_permission_policy(&self, policy: PermissionPolicy) {
        *self.permission_policy.lock().unwrap() = policy;
    }

    pub fn permission_mode(&self) -> Option<String> {
        self.permission_mode.lock().unwrap().clone()
    }

    pub fn set_permission_mode(&self, mode: Option<String>) {
        let normalized = adeck_agent_core::transcript_signals::normalize_permission_mode(
            mode.as_deref(),
        );
        *self.permission_mode.lock().unwrap() = normalized;
    }

    pub fn set_session_permission_mode(&self, session_id: &str, mode: Option<&str>) {
        let mut map = self.session_permission_modes.lock().unwrap();
        match adeck_agent_core::transcript_signals::normalize_permission_mode(mode) {
            Some(normalized) => {
                if map.len() > 256 && !map.contains_key(session_id) {
                    map.clear();
                }
                map.insert(session_id.to_string(), normalized);
            }
            None => {
                map.remove(session_id);
            }
        }
    }

    /// Resolves the canonical permission mode for a hook event using the same
    /// precedence as `ExecutionBroker`:
    /// explicit per-session override > bound Bot `default_permission_mode` >
    /// global `default_permission_mode`.
    pub fn resolve_effective_permission_mode(&self, session_id: Option<&str>) -> Option<String> {
        if let Some(sid) = session_id {
            if let Some(mode) = self.session_permission_modes.lock().unwrap().get(sid).cloned() {
                return Some(mode);
            }
            if let Ok(Some(session)) = self.store.get_session(sid) {
                let agent_ref = session
                    .agent_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("assistant");
                if let Ok(Some(agent)) = self.store.get_agent(agent_ref)
                    && let Some(mode) =
                        adeck_agent_core::transcript_signals::normalize_permission_mode(
                            agent.default_permission_mode.as_deref(),
                        )
                {
                    return Some(mode);
                }
            }
        }
        self.permission_mode()
    }

    /// Evaluates whether a blocking `PermissionRequest` for `tool_name` should
    /// be auto-allowed under the current permission mode and approval policy.
    fn evaluate_permission_auto_allow(
        &self,
        session_id: Option<&str>,
        tool_name: &str,
    ) -> (bool, PermissionPolicy, Option<String>) {
        let active_policy = self.permission_policy();
        let active_mode = self.resolve_effective_permission_mode(session_id);
        let auto_allow = active_policy == PermissionPolicy::AutoAllowAll
            || match active_mode.as_deref() {
                Some("fullAccess") => true,
                Some("acceptEdits") => is_read_only_tool(tool_name) || is_file_edit_tool(tool_name),
                Some("plan" | "readOnly") => is_read_only_tool(tool_name),
                _ => match active_policy {
                    PermissionPolicy::AutoAllowAll => true,
                    PermissionPolicy::AutoAllowRead => is_read_only_tool(tool_name),
                    PermissionPolicy::Ask => false,
                },
            };
        (auto_allow, active_policy, active_mode)
    }

    /// Invalidates stale per-session permission snapshots for sessions belonging
    /// to `agent_id` and immediately auto-resolves any currently open blocking
    /// `PermissionRequest` attentions that are now allowed by the Bot's updated
    /// permission mode.
    pub fn sync_agent_permission_mode(&self, agent_id: &str) -> usize {
        let target = agent_id.trim().to_ascii_lowercase();
        if !target.is_empty() {
            let tracked_sids: Vec<String> = self
                .session_permission_modes
                .lock()
                .unwrap()
                .keys()
                .cloned()
                .collect();
            let mut to_clear = Vec::new();
            for sid in tracked_sids {
                if let Ok(Some(session)) = self.store.get_session(&sid) {
                    let owner = session
                        .agent_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("assistant");
                    if owner.eq_ignore_ascii_case(&target) {
                        to_clear.push(sid);
                    }
                }
            }
            if !to_clear.is_empty() {
                let mut map = self.session_permission_modes.lock().unwrap();
                for sid in to_clear {
                    map.remove(&sid);
                }
            }
        }
        self.reconcile_open_permission_attentions()
    }

    /// Invalidates stale per-session permission snapshots for sessions that
    /// inherit global defaults (or all sessions when policy is `auto_allow_all`)
    /// and immediately auto-resolves any open blocking `PermissionRequest`
    /// attentions that are now allowed.
    pub fn sync_global_permission_settings(&self) -> usize {
        let clear_all = self.permission_policy() == PermissionPolicy::AutoAllowAll;
        let tracked_sids: Vec<String> = self
            .session_permission_modes
            .lock()
            .unwrap()
            .keys()
            .cloned()
            .collect();
        let mut to_clear = Vec::new();
        for sid in tracked_sids {
            if clear_all {
                to_clear.push(sid);
                continue;
            }
            let has_explicit_bot_mode = self
                .store
                .get_session(&sid)
                .ok()
                .flatten()
                .and_then(|session| {
                    let owner = session
                        .agent_id
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or("assistant")
                        .to_string();
                    self.store.get_agent(&owner).ok().flatten()
                })
                .and_then(|agent| {
                    adeck_agent_core::transcript_signals::normalize_permission_mode(
                        agent.default_permission_mode.as_deref(),
                    )
                })
                .is_some();
            if !has_explicit_bot_mode {
                to_clear.push(sid);
            }
        }
        if !to_clear.is_empty() {
            let mut map = self.session_permission_modes.lock().unwrap();
            for sid in to_clear {
                map.remove(&sid);
            }
        }
        self.reconcile_open_permission_attentions()
    }

    /// Re-evaluates all currently open `PermissionRequest` attentions against
    /// the latest effective permission mode & policy and wakes up any blocked
    /// CLI hooks that are now auto-allowed.
    pub fn reconcile_open_permission_attentions(&self) -> usize {
        let Ok(open) = self.store.list_attentions(true) else {
            return 0;
        };
        let mut resolved_count = 0usize;
        for att in open {
            if att.kind != AttentionKind::PermissionRequest {
                continue;
            }
            let tool_name = att
                .payload
                .get("tool_name")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let (auto_allow, active_policy, active_mode) =
                self.evaluate_permission_auto_allow(att.session_id.as_deref(), tool_name);
            if !auto_allow {
                continue;
            }
            let resolution = serde_json::json!({
                "decision": "allow",
                "auto_allowed": true,
                "reason": "permission_mode_updated",
            });
            if self
                .resolve_attention(&att.id, AttentionState::Resolved, resolution)
                .ok()
                .flatten()
                .is_some()
            {
                let _ = self.events.emit(
                    "attention.auto_allowed",
                    att.session_id.as_deref(),
                    att.dispatch_id.as_deref(),
                    Some(&att.target_id),
                    serde_json::json!({
                        "attention_id": att.id,
                        "tool_name": tool_name,
                        "policy": active_policy.as_str(),
                        "permission_mode": active_mode,
                        "reason": "permission_mode_updated",
                    }),
                );
                resolved_count += 1;
            }
        }
        resolved_count
    }

    pub fn socket_path(&self) -> &Path {
        &self.socket_path
    }

    pub fn start(self: &Arc<Self>) -> Result<()> {
        if self.socket_path.exists() {
            let _ = std::fs::remove_file(&self.socket_path);
        }
        if let Some(parent) = self.socket_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let listener = UnixListener::bind(&self.socket_path).with_context(|| {
            format!("failed to bind hook UDS at {}", self.socket_path.display())
        })?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = std::fs::set_permissions(
                &self.socket_path,
                std::fs::Permissions::from_mode(0o600),
            );
        }

        let (stop_tx, mut stop_rx) = watch::channel(false);
        *self.stop_tx.lock().unwrap() = Some(stop_tx);

        let srv = Arc::clone(self);
        info!(path = %self.socket_path.display(), "HookWorkerServer listening");
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = stop_rx.changed() => {
                        if *stop_rx.borrow() {
                            break;
                        }
                    }
                    accepted = listener.accept() => {
                        match accepted {
                            Ok((stream, _)) => {
                                let handler = Arc::clone(&srv);
                                tokio::spawn(async move {
                                    if let Err(e) = handler.handle_connection(stream).await {
                                        debug!(error = %e, "hook/worker connection ended with error");
                                    }
                                });
                            }
                            Err(e) => {
                                warn!(error = %e, "HookWorkerServer accept failed");
                            }
                        }
                    }
                }
            }
            let _ = std::fs::remove_file(&srv.socket_path);
        });
        Ok(())
    }

    pub fn stop(&self) {
        if let Some(tx) = self.stop_tx.lock().unwrap().take() {
            let _ = tx.send(true);
        }
        // Unblock any pending waiters cleanly on shutdown.
        let mut pending = self.pending_attentions.lock().unwrap();
        for (_, sender) in pending.drain() {
            let _ = sender.send(serde_json::json!({"decision": "deny", "state": "dismissed"}));
        }
    }

    /// Resolve a pending attention in SQLite and immediately wake up any blocked
    /// remote/local CLI hook or `adeck-daemon-worker ask` call.
    pub fn resolve_attention(
        &self,
        attention_id: &str,
        state: AttentionState,
        resolution: serde_json::Value,
    ) -> Result<Option<adeck_daemon_core::Attention>> {
        let updated = self.store.resolve_attention(attention_id, state, &resolution)?;
        if let Some(tx) = self.pending_attentions.lock().unwrap().remove(attention_id) {
            let _ = tx.send(resolution.clone());
        }
        if let Some(ref att) = updated {
            // If dispatch was waiting for permission/input, transition back to running.
            if let Some(ref did) = att.dispatch_id {
                let _ = self.store.update_dispatch_progress(
                    did,
                    Some(DispatchState::Running),
                    None,
                    None,
                    None,
                    None,
                    None,
                );
            }
            let _ = self.events.emit(
                "attention.resolved",
                att.session_id.as_deref(),
                att.dispatch_id.as_deref(),
                Some(&att.target_id),
                serde_json::json!({
                    "attention_id": att.id,
                    "state": state,
                    "resolution": resolution,
                }),
            );
        }
        Ok(updated)
    }

    async fn handle_connection(&self, stream: UnixStream) -> Result<()> {
        let (reader, mut writer) = stream.into_split();
        let mut buf_reader = BufReader::new(reader);
        let mut line = Vec::new();
        let n = buf_reader.read_until(b'\n', &mut line).await?;
        if n == 0 || line.len() > MAX_REQUEST_BYTES {
            return Ok(());
        }
        let msg: serde_json::Value = match serde_json::from_slice(&line) {
            Ok(v) => v,
            Err(_) => {
                writer
                    .write_all(b"{\"ok\":false,\"error\":\"invalid_json\"}\n")
                    .await?;
                return Ok(());
            }
        };

        let kind = msg
            .get("_kind")
            .and_then(|v| v.as_str())
            .unwrap_or("hook_event");

        let response = match kind {
            "ping" => Some(serde_json::json!({
                "ok": true,
                "pong": true,
                "ts": Utc::now().to_rfc3339(),
            })),
            "worker_done" => self.handle_worker_done(&msg),
            "worker_note" => self.handle_worker_note(&msg),
            "worker_heartbeat" => self.handle_worker_heartbeat(&msg),
            "worker_ask" => self.handle_worker_ask(&msg).await,
            _ => self.handle_hook_event(&msg).await,
        };

        if let Some(resp) = response {
            let mut bytes = serde_json::to_vec(&resp)?;
            bytes.push(b'\n');
            writer.write_all(&bytes).await?;
            writer.flush().await?;
        }
        Ok(())
    }

    async fn handle_hook_event(&self, msg: &serde_json::Value) -> Option<serde_json::Value> {
        let event = msg.get("event").and_then(|v| v.as_str()).unwrap_or("");
        let source = msg.get("source").and_then(|v| v.as_str()).unwrap_or("unknown");
        let cli_session_id = msg
            .get("cli_session_id")
            .and_then(|v| v.as_str())
            .unwrap_or("unknown");
        let cwd = msg.get("cwd").and_then(|v| v.as_str()).unwrap_or("");
        let target_id = msg
            .get("target_id")
            .and_then(|v| v.as_str())
            .unwrap_or("local");
        let target_name = msg
            .get("target_name")
            .and_then(|v| v.as_str())
            .unwrap_or(target_id);
        let dispatch_id = msg
            .get("dispatch_id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty());
        let session_id = msg
            .get("session_id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty());
        let tty = msg.get("tty").and_then(|v| v.as_str()).map(ToString::to_string);
        let payload = msg
            .get("payload")
            .cloned()
            .unwrap_or_else(|| serde_json::json!({}));
        let tool_name = payload.get("tool_name").and_then(|v| v.as_str());

        if let Some(did) = dispatch_id {
            let next_state = match event {
                "PermissionRequest" => Some(DispatchState::WaitingPermission),
                "PreToolUse" if is_question_tool_name(tool_name) => {
                    Some(DispatchState::WaitingInput)
                }
                "Notification" if payload.get("question").is_some() => {
                    Some(DispatchState::WaitingInput)
                }
                "PreToolUse" | "PostToolUse" | "UserPromptSubmit" | "SessionStart" => {
                    Some(DispatchState::Running)
                }
                _ => None,
            };
            let current_tool_update = match event {
                "PreToolUse" | "PermissionRequest" => Some(tool_name),
                "PostToolUse" | "PostToolUseFailure" | "Stop" => Some(None),
                _ => None,
            };
            let _ = self.store.update_dispatch_progress(
                did,
                next_state,
                None,
                if cli_session_id != "unknown" {
                    Some(cli_session_id)
                } else {
                    None
                },
                current_tool_update,
                None,
                None,
            );
        } else {
            // Host-wide passive observation mode for manually launched CLI sessions.
            let status = match event {
                "PermissionRequest" => "waiting_permission",
                "PreToolUse" if is_question_tool_name(tool_name) => "waiting_input",
                "Stop" => "idle",
                "SessionEnd" => "ended",
                _ => "running",
            };
            let passive = PassiveHostSession {
                cli_session_id: cli_session_id.to_string(),
                target_id: target_id.to_string(),
                target_name: target_name.to_string(),
                source: source.to_string(),
                cwd: cwd.to_string(),
                status: status.to_string(),
                last_event: event.to_string(),
                current_tool: tool_name.map(ToString::to_string),
                tty,
                updated_at: Utc::now(),
            };
            let _ = self.store.upsert_passive_host_session(&passive);
            let _ = self.events.emit(
                "passive_session.updated",
                None,
                None,
                Some(target_id),
                serde_json::to_value(&passive).unwrap_or_default(),
            );
        }

        let _ = self.events.emit(
            "hook.event",
            session_id,
            dispatch_id,
            Some(target_id),
            serde_json::json!({
                "event": event,
                "source": source,
                "cli_session_id": cli_session_id,
                "cwd": cwd,
                "tool_name": tool_name,
            }),
        );

        let is_blocking_perm = event == "PermissionRequest";
        let is_blocking_question =
            event == "Notification" && payload.get("question").and_then(|v| v.as_str()).is_some();

        if !is_blocking_perm && !is_blocking_question {
            return None;
        }

        // Apply configured permission mode & policy before blocking on human approval.
        if is_blocking_perm {
            let tool = tool_name.unwrap_or("");
            let (auto_allow, active_policy, active_mode) =
                self.evaluate_permission_auto_allow(session_id, tool);
            if auto_allow {
                if let Some(did) = dispatch_id {
                    let _ = self.store.update_dispatch_progress(
                        did,
                        Some(DispatchState::Running),
                        None,
                        None,
                        None,
                        None,
                        None,
                    );
                }
                let _ = self.events.emit(
                    "attention.auto_allowed",
                    session_id,
                    dispatch_id,
                    Some(target_id),
                    serde_json::json!({
                        "tool_name": tool_name,
                        "policy": active_policy.as_str(),
                        "permission_mode": active_mode,
                    }),
                );
                return Some(serde_json::json!({"decision": "allow"}));
            }
        }

        let (kind, title, detail) = if is_blocking_perm {
            let t = tool_name.unwrap_or("tool");
            (
                AttentionKind::PermissionRequest,
                format!("[{target_name}/{source}] Permission requested: {t}"),
                payload
                    .get("tool_input")
                    .map(|v| v.to_string())
                    .unwrap_or_else(|| cwd.to_string()),
            )
        } else {
            (
                AttentionKind::WorkerAsk,
                format!("[{target_name}/{source}] Question"),
                payload
                    .get("question")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
            )
        };

        let options = if is_blocking_perm {
            vec!["allow".to_string(), "deny".to_string()]
        } else {
            vec![]
        };

        let Ok(att) = self.store.create_attention(
            session_id,
            dispatch_id,
            target_id,
            kind,
            &title,
            &detail,
            &options,
            &payload,
        ) else {
            return Some(serde_json::json!({"decision": "deny"}));
        };

        let (tx, rx) = oneshot::channel();
        self.pending_attentions
            .lock()
            .unwrap()
            .insert(att.id.clone(), tx);

        let _ = self.events.emit(
            "attention.opened",
            session_id,
            dispatch_id,
            Some(target_id),
            serde_json::to_value(&att).unwrap_or_default(),
        );

        match tokio::time::timeout(BLOCKING_ATTENTION_TIMEOUT, rx).await {
            Ok(Ok(resolution)) => Some(resolution),
            _ => {
                self.pending_attentions.lock().unwrap().remove(&att.id);
                let _ = self.store.resolve_attention(
                    &att.id,
                    AttentionState::Expired,
                    &serde_json::json!({"decision": "deny", "reason": "timeout"}),
                );
                Some(serde_json::json!({"decision": "deny"}))
            }
        }
    }

    fn verify_worker_lease(&self, msg: &serde_json::Value) -> Result<(String, Option<String>), serde_json::Value> {
        let dispatch_id = msg
            .get("dispatch_id")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let token = msg
            .get("lease_token")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let session_id = msg
            .get("session_id")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(ToString::to_string);

        if dispatch_id.is_empty() || token.is_empty() {
            return Err(serde_json::json!({"ok": false, "error": "missing_lease"}));
        }
        match self.store.verify_dispatch_lease(&dispatch_id, token) {
            Ok(true) => Ok((dispatch_id, session_id)),
            _ => Err(serde_json::json!({"ok": false, "error": "invalid_or_expired_lease"})),
        }
    }

    fn handle_worker_done(&self, msg: &serde_json::Value) -> Option<serde_json::Value> {
        let (dispatch_id, session_id) = match self.verify_worker_lease(msg) {
            Ok(v) => v,
            Err(e) => return Some(e),
        };
        let outcome = msg
            .get("outcome")
            .and_then(|v| v.as_str())
            .unwrap_or("succeeded");
        let summary = msg.get("summary").and_then(|v| v.as_str()).unwrap_or("");
        let files: Vec<String> = msg
            .get("files_modified")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(ToString::to_string))
                    .collect()
            })
            .unwrap_or_default();

        let (disp_state, ticket_state) = match outcome {
            "succeeded" => (DispatchState::Completed, TicketState::Succeeded),
            "blocked" => (DispatchState::Failed, TicketState::Blocked),
            _ => (DispatchState::Failed, TicketState::Failed),
        };

        let updated = self
            .store
            .finalize_dispatch(
                &dispatch_id,
                disp_state,
                Some("worker_done"),
                Some(if outcome == "succeeded" { 0 } else { 1 }),
                Some(summary),
                None,
                Some(&files),
                None,
            )
            .ok()
            .flatten();

        let target_id = updated.as_ref().map(|d| d.target_id.clone());
        let _ = self.events.emit(
            "dispatch.finished",
            session_id.as_deref(),
            Some(&dispatch_id),
            target_id.as_deref(),
            serde_json::json!({
                "dispatch_id": dispatch_id,
                "outcome": outcome,
                "summary": summary,
                "files_modified": files,
            }),
        );

        let mut unlocked_tickets = Vec::new();
        if let Some(d) = updated
            && let (Some(pid), Some(tid)) = (d.project_id, d.ticket_id)
            && let Ok((project_state, newly_ready)) =
                self.store
                    .advance_ticket_and_project(&pid, &tid, ticket_state, Some(summary))
        {
            unlocked_tickets = newly_ready.iter().map(|t| t.id.clone()).collect();
            let _ = self.events.emit(
                "project.advanced",
                Some(&d.session_id),
                Some(&dispatch_id),
                Some(&d.target_id),
                serde_json::json!({
                    "project_id": pid,
                    "project_state": project_state,
                    "ready_ticket_ids": unlocked_tickets,
                }),
            );
        }

        Some(serde_json::json!({
            "ok": true,
            "dispatch_id": dispatch_id,
            "outcome": outcome,
            "unlocked_tickets": unlocked_tickets,
        }))
    }

    fn handle_worker_note(&self, msg: &serde_json::Value) -> Option<serde_json::Value> {
        let (dispatch_id, session_id) = match self.verify_worker_lease(msg) {
            Ok(v) => v,
            Err(e) => return Some(e),
        };
        let note = msg.get("message").and_then(|v| v.as_str()).unwrap_or("");
        let _ = self
            .store
            .update_dispatch_progress(&dispatch_id, None, None, None, None, Some(note), None);
        let _ = self.events.emit(
            "dispatch.note",
            session_id.as_deref(),
            Some(&dispatch_id),
            None,
            serde_json::json!({"dispatch_id": dispatch_id, "message": note}),
        );
        Some(serde_json::json!({"ok": true}))
    }

    fn handle_worker_heartbeat(&self, msg: &serde_json::Value) -> Option<serde_json::Value> {
        let (dispatch_id, _) = match self.verify_worker_lease(msg) {
            Ok(v) => v,
            Err(e) => return Some(e),
        };
        let _ = self
            .store
            .update_dispatch_progress(&dispatch_id, None, None, None, None, None, None);
        Some(serde_json::json!({"ok": true}))
    }

    async fn handle_worker_ask(&self, msg: &serde_json::Value) -> Option<serde_json::Value> {
        let (dispatch_id, session_id) = match self.verify_worker_lease(msg) {
            Ok(v) => v,
            Err(e) => return Some(e),
        };
        let question = msg.get("question").and_then(|v| v.as_str()).unwrap_or("");
        let options: Vec<String> = msg
            .get("options")
            .and_then(|v| v.as_array())
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(ToString::to_string))
                    .collect()
            })
            .unwrap_or_default();
        let timeout_secs = msg
            .get("timeout_secs")
            .and_then(|v| v.as_u64())
            .unwrap_or(300)
            .clamp(5, 1800);

        let target_id = self
            .store
            .get_dispatch(&dispatch_id)
            .ok()
            .flatten()
            .map(|d| d.target_id)
            .unwrap_or_else(|| "local".to_string());

        let _ = self.store.update_dispatch_progress(
            &dispatch_id,
            Some(DispatchState::WaitingInput),
            None,
            None,
            None,
            Some(question),
            None,
        );

        let Ok(att) = self.store.create_attention(
            session_id.as_deref(),
            Some(&dispatch_id),
            &target_id,
            AttentionKind::WorkerAsk,
            "Worker Question",
            question,
            &options,
            msg,
        ) else {
            return Some(serde_json::json!({"ok": false, "error": "store_failed"}));
        };

        let (tx, rx) = oneshot::channel();
        self.pending_attentions
            .lock()
            .unwrap()
            .insert(att.id.clone(), tx);

        let _ = self.events.emit(
            "attention.opened",
            session_id.as_deref(),
            Some(&dispatch_id),
            Some(&target_id),
            serde_json::to_value(&att).unwrap_or_default(),
        );

        match tokio::time::timeout(Duration::from_secs(timeout_secs), rx).await {
            Ok(Ok(resolution)) => {
                let answer = resolution
                    .get("answer")
                    .and_then(|v| v.as_str())
                    .or_else(|| resolution.get("decision").and_then(|v| v.as_str()))
                    .unwrap_or("");
                Some(serde_json::json!({
                    "ok": true,
                    "attention_id": att.id,
                    "answer": answer,
                    "state": "resolved",
                }))
            }
            _ => {
                self.pending_attentions.lock().unwrap().remove(&att.id);
                let _ = self.store.resolve_attention(
                    &att.id,
                    AttentionState::Expired,
                    &serde_json::json!({"reason": "timeout"}),
                );
                Some(serde_json::json!({
                    "ok": false,
                    "attention_id": att.id,
                    "error": "timeout",
                }))
            }
        }
    }
}

fn is_read_only_tool(tool_name: &str) -> bool {
    matches!(
        tool_name.trim().to_ascii_lowercase().as_str(),
        "read"
            | "read_file"
            | "view_file"
            | "glob"
            | "grep"
            | "grep_search"
            | "find_by_name"
            | "ls"
            | "list"
            | "list_dir"
            | "view"
            | "websearch"
            | "search_web"
            | "webfetch"
            | "todoread"
    )
}

fn is_file_edit_tool(tool_name: &str) -> bool {
    matches!(
        tool_name.trim().to_ascii_lowercase().as_str(),
        "edit"
            | "edit_file"
            | "write"
            | "write_file"
            | "write_to_file"
            | "multiedit"
            | "multi_replace_file_content"
            | "replace_file_content"
            | "notebookedit"
            | "notebook_edit"
            | "apply_patch"
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use adeck_daemon_core::{
        ChannelKind, Dispatch, ExecutionSurface, WorkerLease,
    };
    use crate::injector::{REMOTE_HOOK_PY, REMOTE_WORKER_PY};
    use tokio::process::Command;

    #[tokio::test]
    async fn python_hook_and_worker_scripts_roundtrip_with_blocking_approval() {
        let tmp = std::env::temp_dir().join(format!("sa-uds-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&tmp).unwrap();
        let sock = tmp.join("hook.sock");
        let hook_py = tmp.join("adeck-daemon-hook.py");
        let worker_py = tmp.join("adeck-daemon-worker.py");
        std::fs::write(&hook_py, REMOTE_HOOK_PY).unwrap();
        std::fs::write(&worker_py, REMOTE_WORKER_PY).unwrap();

        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let server = HookWorkerServer::new(
            sock.clone(),
            Arc::clone(&store),
            events.clone(),
            PermissionPolicy::Ask,
        );
        server.start().unwrap();

        let (session, _) = store
            .resolve_or_create_session(
                "cli:uds-test",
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
        let lease = WorkerLease::mint("disp-uds-1", &session.id, 1);
        let now = Utc::now();
        store
            .insert_dispatch(
                &Dispatch {
                    id: "disp-uds-1".into(),
                    session_id: session.id.clone(),
                    project_id: None,
                    ticket_id: None,
                    target_id: "local".into(),
                    executor: "claude".into(),
                    model: None,
                    surface: ExecutionSurface::Headless,
                    workspace_path: "/tmp".into(),
                    worktree_path: None,
                    runtime_home_path: tmp.to_string_lossy().to_string(),
                    tmux_session: None,
                    cli_session_id: None,
                    pid: None,
                    prompt: "test".into(),
                    attempt: 1,
                    state: DispatchState::Running,
                    current_tool: None,
                    progress_note: None,
                    stop_reason: None,
                    exit_code: None,
                    summary: None,
                    diff_stat: None,
                    modified_files: vec![],
                    tail_output: None,
                    last_heartbeat_at: now,
                    created_at: now,
                    updated_at: now,
                },
                &lease.token_hash,
            )
            .unwrap();

        // 1. Test blocking PermissionRequest via real adeck-daemon-hook.py!
        let mut rx = events.subscribe();
        let hook_child = tokio::spawn({
            let sock = sock.clone();
            let hook_py = hook_py.clone();
            let sid = session.id.clone();
            async move {
                let mut child = Command::new("python3")
                    .arg(&hook_py)
                    .env("ADECK_DAEMON_HOOK_SOCKET_PATH", &sock)
                    .env("ADECK_DAEMON_HOOK_SOURCE", "claude")
                    .env("ADECK_DAEMON_DISPATCH_ID", "disp-uds-1")
                    .env("ADECK_DAEMON_SESSION_ID", &sid)
                    .stdin(std::process::Stdio::piped())
                    .stdout(std::process::Stdio::piped())
                    .spawn()
                    .unwrap();
                let mut stdin = child.stdin.take().unwrap();
                stdin
                    .write_all(
                        br#"{"hook_event_name":"PermissionRequest","session_id":"c1","cwd":"/tmp","tool_name":"Bash","tool_input":{"command":"ls"}}"#,
                    )
                    .await
                    .unwrap();
                drop(stdin);
                child.wait_with_output().await.unwrap()
            }
        });

        // Wait for attention.opened event and approve it.
        let att_id = loop {
            let ev = tokio::time::timeout(Duration::from_secs(5), rx.recv())
                .await
                .unwrap()
                .unwrap();
            if ev.event_type == "attention.opened" {
                break ev.payload["id"].as_str().unwrap().to_string();
            }
        };
        server
            .resolve_attention(
                &att_id,
                AttentionState::Resolved,
                serde_json::json!({"decision": "allow"}),
            )
            .unwrap();

        let hook_out = hook_child.await.unwrap();
        assert!(hook_out.status.success());
        let stdout = String::from_utf8_lossy(&hook_out.stdout);
        assert!(stdout.contains("\"behavior\": \"allow\""), "got: {stdout}");

        // 2. Test adeck-daemon-worker.py note + done with valid lease token.
        let note_out = Command::new("python3")
            .args([worker_py.to_str().unwrap(), "note", "--message", "halfway done"])
            .env("ADECK_DAEMON_HOOK_SOCKET_PATH", &sock)
            .env("ADECK_DAEMON_DISPATCH_ID", "disp-uds-1")
            .env("ADECK_DAEMON_SESSION_ID", &session.id)
            .env("ADECK_DAEMON_LEASE_TOKEN", &lease.token)
            .output()
            .await
            .unwrap();
        assert!(note_out.status.success());

        let done_out = Command::new("python3")
            .args([
                worker_py.to_str().unwrap(),
                "done",
                "--outcome",
                "succeeded",
                "--summary",
                "all tests green",
                "--file",
                "src/main.rs",
            ])
            .env("ADECK_DAEMON_HOOK_SOCKET_PATH", &sock)
            .env("ADECK_DAEMON_DISPATCH_ID", "disp-uds-1")
            .env("ADECK_DAEMON_SESSION_ID", &session.id)
            .env("ADECK_DAEMON_LEASE_TOKEN", &lease.token)
            .output()
            .await
            .unwrap();
        assert!(done_out.status.success());

        let disp = store.get_dispatch("disp-uds-1").unwrap().unwrap();
        assert_eq!(disp.state, DispatchState::Completed);
        assert_eq!(disp.summary.as_deref(), Some("all tests green"));
        assert_eq!(disp.modified_files, vec!["src/main.rs"]);

        server.stop();
        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn permission_mode_auto_allows_matching_tools_in_hook_server() {
        let tmp = std::env::temp_dir().join(format!("sa-perm-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&tmp).unwrap();
        let sock = tmp.join("hook.sock");

        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let server = HookWorkerServer::new(
            sock,
            Arc::clone(&store),
            events,
            PermissionPolicy::Ask,
        );

        // fullAccess auto-allows Bash without blocking on Attention Gate.
        server.set_permission_mode(Some("fullAccess".into()));
        let bash_resp = server
            .handle_hook_event(&serde_json::json!({
                "event": "PermissionRequest",
                "source": "claude",
                "cli_session_id": "c1",
                "cwd": "/tmp",
                "payload": {"tool_name": "Bash", "tool_input": {"command": "ls"}}
            }))
            .await;
        assert_eq!(bash_resp, Some(serde_json::json!({"decision": "allow"})));

        // acceptEdits auto-allows file edit and read tools even when policy is Ask.
        server.set_permission_mode(Some("acceptEdits".into()));
        let edit_resp = server
            .handle_hook_event(&serde_json::json!({
                "event": "PermissionRequest",
                "source": "claude",
                "cli_session_id": "c1",
                "cwd": "/tmp",
                "payload": {"tool_name": "Edit", "tool_input": {"file_path": "/tmp/a.rs"}}
            }))
            .await;
        assert_eq!(edit_resp, Some(serde_json::json!({"decision": "allow"})));

        // Per-session fullAccess override takes precedence over global defaultMode.
        server.set_permission_mode(Some("defaultMode".into()));
        server.set_session_permission_mode("sess-auto", Some("fullAccess"));
        let session_resp = server
            .handle_hook_event(&serde_json::json!({
                "event": "PermissionRequest",
                "source": "agy",
                "session_id": "sess-auto",
                "cli_session_id": "c2",
                "cwd": "/tmp",
                "payload": {"tool_name": "run_command", "tool_input": {"CommandLine": "pwd"}}
            }))
            .await;
        assert_eq!(session_resp, Some(serde_json::json!({"decision": "allow"})));

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn bot_full_access_auto_allows_and_unblocks_open_permission_requests() {
        let tmp = std::env::temp_dir().join(format!("sa-bot-perm-{}", uuid::Uuid::new_v4().simple()));
        std::fs::create_dir_all(&tmp).unwrap();
        let sock = tmp.join("hook.sock");

        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let server = HookWorkerServer::new(
            sock,
            Arc::clone(&store),
            events.clone(),
            PermissionPolicy::Ask,
        );
        // Global mode stays defaultMode (matching the real-world Cron/Bot divergence).
        server.set_permission_mode(Some("defaultMode".into()));

        // Create a Cron-style session bound to `assistant` and another bound to `coder`.
        let (cron_sess, _) = store
            .resolve_or_create_session(
                "cron:daily:run:abc",
                &[],
                None,
                ChannelKind::Cli,
                &serde_json::json!({}),
                Some("Cron: Daily"),
                Some("local"),
                Some("/tmp"),
                Some("claude"),
            )
            .unwrap();
        store
            .set_session_agent(&cron_sess.id, Some("assistant"))
            .unwrap();

        let (coder_sess, _) = store
            .resolve_or_create_session(
                "cli:coder-sess",
                &[],
                None,
                ChannelKind::Cli,
                &serde_json::json!({}),
                Some("Coder"),
                Some("local"),
                Some("/tmp"),
                Some("claude"),
            )
            .unwrap();
        store
            .set_session_agent(&coder_sess.id, Some("coder"))
            .unwrap();

        // Pin coder explicitly to plan mode so global changes don't override it.
        let mut coder = store.get_agent("coder").unwrap().unwrap();
        coder.default_permission_mode = Some("plan".into());
        store.upsert_agent(&coder).unwrap();

        // Simulate a stale per-session defaultMode snapshot on cron_sess and a
        // currently blocked PermissionRequest waiting for human approval.
        server.set_session_permission_mode(&cron_sess.id, Some("defaultMode"));
        let mut rx = events.subscribe();
        let blocked_hook = tokio::spawn({
            let server = Arc::clone(&server);
            let sid = cron_sess.id.clone();
            async move {
                server
                    .handle_hook_event(&serde_json::json!({
                        "event": "PermissionRequest",
                        "source": "claude",
                        "session_id": sid,
                        "cli_session_id": "c-cron-1",
                        "cwd": "/tmp",
                        "payload": {"tool_name": "Bash", "tool_input": {"command": "echo hi"}}
                    }))
                    .await
            }
        });

        // Wait until attention.opened fires so we know the hook is actively blocked.
        loop {
            let ev = tokio::time::timeout(Duration::from_secs(5), rx.recv())
                .await
                .unwrap()
                .unwrap();
            if ev.event_type == "attention.opened" {
                break;
            }
        }

        // Now user switches `assistant` Bot to fullAccess mid-turn.
        let mut assistant = store.get_agent("assistant").unwrap().unwrap();
        assistant.default_permission_mode = Some("fullAccess".into());
        store.upsert_agent(&assistant).unwrap();
        let auto_resolved = server.sync_agent_permission_mode("assistant");
        assert_eq!(auto_resolved, 1);

        // Blocked hook immediately unblocks with decision=allow.
        let resp = tokio::time::timeout(Duration::from_secs(5), blocked_hook)
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        assert_eq!(resp["decision"], "allow");
        assert!(store.list_attentions(true).unwrap().is_empty());

        // Subsequent Bash PermissionRequest on the same session auto-allows immediately
        // via Bot default_permission_mode even though global mode is still defaultMode.
        let next_resp = server
            .handle_hook_event(&serde_json::json!({
                "event": "PermissionRequest",
                "source": "claude",
                "session_id": cron_sess.id,
                "cli_session_id": "c-cron-1",
                "cwd": "/tmp",
                "payload": {"tool_name": "Bash", "tool_input": {"command": "git status"}}
            }))
            .await;
        assert_eq!(next_resp, Some(serde_json::json!({"decision": "allow"})));

        // Global fullAccess sync must NOT override coder's explicit plan mode.
        server.set_permission_mode(Some("fullAccess".into()));
        server.sync_global_permission_settings();
        assert_eq!(
            server
                .resolve_effective_permission_mode(Some(&coder_sess.id))
                .as_deref(),
            Some("plan")
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[tokio::test]
    async fn passive_question_tool_pre_tool_use_marks_waiting_input() {
        let tmp = std::env::temp_dir().join(format!(
            "adeck-daemon-ingress-question-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&tmp).unwrap();
        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(Arc::clone(&store));
        let server = HookWorkerServer::new(
            tmp.join("hook.sock"),
            Arc::clone(&store),
            events,
            PermissionPolicy::Ask,
        );

        let _ = server
            .handle_hook_event(&serde_json::json!({
                "event": "PreToolUse",
                "source": "google-antigravity",
                "cli_session_id": "agy-q-1",
                "cwd": "/tmp",
                "payload": {"tool_name": "ask_question"}
            }))
            .await;

        let sessions = store.list_passive_host_sessions(None).unwrap();
        let found = sessions
            .iter()
            .find(|s| s.cli_session_id == "agy-q-1")
            .expect("passive session recorded");
        assert_eq!(found.status, "waiting_input");
        assert_eq!(found.current_tool.as_deref(), Some("ask_question"));

        let _ = server
            .handle_hook_event(&serde_json::json!({
                "event": "PostToolUse",
                "source": "google-antigravity",
                "cli_session_id": "agy-q-1",
                "cwd": "/tmp",
                "payload": {"tool_name": "ask_question"}
            }))
            .await;

        let sessions_after = store.list_passive_host_sessions(None).unwrap();
        let after = sessions_after
            .iter()
            .find(|s| s.cli_session_id == "agy-q-1")
            .expect("passive session updated");
        assert_eq!(after.status, "running");

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn recognizes_cross_agent_question_tool_names() {
        for name in [
            "ask_question",
            "default_api:ask_question",
            "AskUserQuestion",
            "AskQuestion",
            "cursor/ask_question",
            "request_user_input",
            "ask_user",
            "question",
        ] {
            assert!(is_question_tool_name(Some(name)), "expected {name} to match");
        }
        assert!(!is_question_tool_name(Some("Bash")));
        assert!(!is_question_tool_name(None));
    }
}

fn is_question_tool_name(tool_name: Option<&str>) -> bool {
    let Some(raw) = tool_name else {
        return false;
    };
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return false;
    }
    let bare = trimmed
        .rsplit([':', '/', '.'])
        .next()
        .unwrap_or(trimmed)
        .to_ascii_lowercase();
    matches!(
        bare.as_str(),
        "ask_question" | "askquestion" | "askuserquestion" | "request_user_input" | "ask_user" | "question"
    )
}
