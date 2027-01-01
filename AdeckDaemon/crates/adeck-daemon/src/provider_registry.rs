//! External Agent & Terminal Provider Registry ("Mounted Providers").
//!
//! Local hosts such as macOS `Adeck.app` attach to `adeck-daemon` over the
//! authenticated local WebSocket endpoint (`/v1/providers/attach`), register
//! their capabilities (`agents`, `prompts`, `terminals`, `files`), push live
//! snapshots of terminal-launched CLI agents and Ghostty terminals, and handle
//! reverse control commands and terminal VT streams forwarded from remote
//! clients (mobile P2P / cloud relay) or local AdeckDaemon bots.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use axum::extract::ws::{Message, WebSocket};
use chrono::{DateTime, Utc};
use futures_util::{SinkExt, StreamExt};
use serde::Serialize;
use serde_json::{Map, Value, json};
use adeck_daemon_runtime::EventBus;
use tokio::sync::{broadcast, mpsc, oneshot};
use tracing::{debug, info, warn};
use uuid::Uuid;

const PROVIDER_OUTGOING_CAPACITY: usize = 256;
const PROVIDER_BROADCAST_CAPACITY: usize = 128;
const MAX_PENDING_PROVIDER_COMMANDS: usize = 128;
const ACTION_TIMEOUT: Duration = Duration::from_secs(8);
const DETAIL_TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Debug, Clone, Serialize)]
pub struct MountedProviderSummary {
    pub provider_id: String,
    pub provider_name: String,
    pub host_kind: String,
    pub capabilities: Vec<String>,
    pub pid: Option<u32>,
    pub agent_count: usize,
    pub prompt_count: usize,
    pub terminal_count: usize,
    pub connected_at: DateTime<Utc>,
    pub last_heartbeat_at: DateTime<Utc>,
}

#[derive(Debug, Clone)]
pub enum ProviderUpdateEvent {
    ProvidersChanged,
    AgentsChanged,
    TerminalsChanged,
}

#[derive(Debug, Clone, Serialize)]
pub struct AggregatedAgentSnapshot {
    pub revision: u64,
    pub agents: Vec<Value>,
    pub prompts: Vec<Value>,
    pub catalog: Value,
}

struct ProviderEntry {
    connection_nonce: String,
    provider_id: String,
    provider_name: String,
    host_kind: String,
    capabilities: Vec<String>,
    pid: Option<u32>,
    connected_at: DateTime<Utc>,
    last_heartbeat_at: DateTime<Utc>,
    tx: mpsc::Sender<Value>,
    evict_tx: Option<oneshot::Sender<()>>,
    agents: Vec<Value>,
    prompts: Vec<Value>,
    catalog: Value,
    terminals: Vec<Value>,
}

struct PendingProviderRequest {
    provider_id: String,
    responder: oneshot::Sender<Value>,
}

struct ActiveTerminalStream {
    provider_id: String,
    terminal_id: String,
    sink: mpsc::Sender<Value>,
}

struct RegistryInner {
    providers: HashMap<String, ProviderEntry>,
    pending: HashMap<String, PendingProviderRequest>,
    terminal_streams: HashMap<String, ActiveTerminalStream>,
}

/// Manages locally mounted agent/terminal providers and routes reverse commands
/// and terminal streams between remote clients and attached host processes.
pub struct ProviderRegistry {
    inner: Mutex<RegistryInner>,
    events: EventBus,
    updates: broadcast::Sender<ProviderUpdateEvent>,
    agent_revision: AtomicU64,
}

impl ProviderRegistry {
    pub fn new(events: EventBus) -> Arc<Self> {
        let (updates, _) = broadcast::channel(PROVIDER_BROADCAST_CAPACITY);
        Arc::new(Self {
            inner: Mutex::new(RegistryInner {
                providers: HashMap::new(),
                pending: HashMap::new(),
                terminal_streams: HashMap::new(),
            }),
            events,
            updates,
            agent_revision: AtomicU64::new(0),
        })
    }

    pub fn subscribe(&self) -> broadcast::Receiver<ProviderUpdateEvent> {
        self.updates.subscribe()
    }

    pub fn list_providers(&self) -> Vec<MountedProviderSummary> {
        let guard = self.inner.lock().unwrap();
        let mut items: Vec<_> = guard
            .providers
            .values()
            .map(|p| MountedProviderSummary {
                provider_id: p.provider_id.clone(),
                provider_name: p.provider_name.clone(),
                host_kind: p.host_kind.clone(),
                capabilities: p.capabilities.clone(),
                pid: p.pid,
                agent_count: p.agents.len(),
                prompt_count: p.prompts.len(),
                terminal_count: p.terminals.len(),
                connected_at: p.connected_at,
                last_heartbeat_at: p.last_heartbeat_at,
            })
            .collect();
        items.sort_by(|a, b| a.provider_id.cmp(&b.provider_id));
        items
    }

    /// Merge all mounted providers' agent snapshots into the canonical format
    /// accepted by Server `/api/ws/desktop` and mobile clients.
    pub fn aggregated_agent_snapshot(&self) -> AggregatedAgentSnapshot {
        let guard = self.inner.lock().unwrap();
        let mut agents = Vec::new();
        let mut prompts = Vec::new();
        let mut catalog_agents = Vec::new();
        let mut seen_catalog_agent_ids = HashSet::new();
        let mut workspaces = Vec::new();
        let mut seen_workspaces = HashSet::new();
        let mut common_dirs = Vec::new();
        let mut seen_common_dirs = HashSet::new();
        let mut skills = Vec::new();
        let mut seen_skills = HashSet::new();
        let mut quick_commands = Vec::new();
        let mut seen_quick_ids = HashSet::new();

        let mut providers: Vec<_> = guard.providers.values().collect();
        providers.sort_by(|a, b| a.provider_id.cmp(&b.provider_id));

        for provider in providers {
            for item in &provider.agents {
                if agents.len() >= 256 {
                    break;
                }
                agents.push(annotate_mounted_item(
                    item,
                    &provider.provider_id,
                    &provider.provider_name,
                ));
            }
            for prompt in &provider.prompts {
                if prompts.len() >= 256 {
                    break;
                }
                let mut cloned = prompt.clone();
                if let Some(obj) = cloned.as_object_mut() {
                    obj.entry("provider_id".to_string())
                        .or_insert_with(|| Value::String(provider.provider_id.clone()));
                }
                prompts.push(cloned);
            }
            if let Some(cat) = provider.catalog.as_object() {
                if let Some(arr) = cat.get("agents").and_then(Value::as_array) {
                    for a in arr {
                        if catalog_agents.len() >= 64 {
                            break;
                        }
                        if let Some(id) = a.get("id").and_then(Value::as_str)
                            && seen_catalog_agent_ids.insert(id.to_string())
                        {
                            catalog_agents.push(a.clone());
                        }
                    }
                }
                if let Some(arr) = cat.get("workspaces").and_then(Value::as_array) {
                    for w in arr {
                        if workspaces.len() >= 256 {
                            break;
                        }
                        if let Some(s) = w.as_str()
                            && seen_workspaces.insert(s.to_string())
                        {
                            workspaces.push(Value::String(s.to_string()));
                        }
                    }
                }
                if let Some(arr) = cat
                    .get("common_project_directories")
                    .and_then(Value::as_array)
                {
                    for d in arr {
                        if common_dirs.len() >= 5 {
                            break;
                        }
                        if let Some(p) = d.get("path").and_then(Value::as_str)
                            && seen_common_dirs.insert(p.to_string())
                        {
                            common_dirs.push(d.clone());
                        }
                    }
                }
                if let Some(arr) = cat.get("skills").and_then(Value::as_array) {
                    for sk in arr {
                        if skills.len() >= 512 {
                            break;
                        }
                        let key = (
                            sk.get("name")
                                .and_then(Value::as_str)
                                .unwrap_or_default()
                                .to_string(),
                            sk.get("scope")
                                .and_then(Value::as_str)
                                .unwrap_or_default()
                                .to_string(),
                            sk.get("workspace")
                                .and_then(Value::as_str)
                                .unwrap_or_default()
                                .to_string(),
                        );
                        if !key.0.is_empty() && seen_skills.insert(key) {
                            skills.push(sk.clone());
                        }
                    }
                }
                if let Some(arr) = cat.get("quick_commands").and_then(Value::as_array) {
                    for cmd in arr {
                        if quick_commands.len() >= 100 {
                            break;
                        }
                        if let Some(id) = cmd.get("id").and_then(Value::as_str)
                            && seen_quick_ids.insert(id.to_string())
                        {
                            quick_commands.push(cmd.clone());
                        }
                    }
                }
            }
        }

        let catalog = json!({
            "agents": catalog_agents,
            "workspaces": workspaces,
            "common_project_directories": common_dirs,
            "skills": skills,
            "quick_commands": quick_commands,
        });

        AggregatedAgentSnapshot {
            revision: self.agent_revision.load(Ordering::Relaxed),
            agents,
            prompts,
            catalog,
        }
    }

    pub fn aggregated_terminals(&self) -> Vec<Value> {
        let guard = self.inner.lock().unwrap();
        let mut providers: Vec<_> = guard.providers.values().collect();
        providers.sort_by(|a, b| a.provider_id.cmp(&b.provider_id));
        let mut items = Vec::new();
        for provider in providers {
            for terminal in &provider.terminals {
                if items.len() >= 256 {
                    break;
                }
                items.push(annotate_mounted_item(
                    terminal,
                    &provider.provider_id,
                    &provider.provider_name,
                ));
            }
        }
        items
    }

    /// Finds the live mounted agent snapshot matching `session_id` or `terminal_id`,
    /// returning `(agent_json, current_agent_revision)`.
    pub fn find_mounted_agent(
        &self,
        session_id: Option<&str>,
        terminal_id: Option<&str>,
        explicit_provider_id: Option<&str>,
    ) -> Option<(Value, u64)> {
        let guard = self.inner.lock().unwrap();
        let rev = self.agent_revision.load(Ordering::Relaxed);
        let mut providers: Vec<_> = guard.providers.values().collect();
        providers.sort_by(|a, b| a.provider_id.cmp(&b.provider_id));

        let matches_provider = |p: &&ProviderEntry| {
            explicit_provider_id.is_none_or(|pid| p.provider_id == pid)
        };

        if let Some(tid) = terminal_id.filter(|s| !s.is_empty()) {
            for provider in providers.iter().filter(|p| matches_provider(p)) {
                if let Some(agent) = provider.agents.iter().find(|a| {
                    a.get("terminal_id").and_then(Value::as_str) == Some(tid)
                }) {
                    return Some((
                        annotate_mounted_item(agent, &provider.provider_id, &provider.provider_name),
                        rev,
                    ));
                }
            }
        }

        if let Some(sid) = session_id.filter(|s| !s.is_empty()) {
            for provider in providers.iter().filter(|p| matches_provider(p)) {
                if let Some(agent) = provider.agents.iter().find(|a| {
                    a.get("session_id").and_then(Value::as_str) == Some(sid)
                        || a.get("id").and_then(Value::as_str) == Some(sid)
                        || a.get("provider_session_id").and_then(Value::as_str) == Some(sid)
                        || a.get("hook_session_id").and_then(Value::as_str) == Some(sid)
                }) {
                    return Some((
                        annotate_mounted_item(agent, &provider.provider_id, &provider.provider_name),
                        rev,
                    ));
                }
            }
        }

        None
    }

    /// Register or replace a mounted provider programmatically (also used by tests).
    pub fn register_provider(
        &self,
        provider_id: String,
        provider_name: String,
        host_kind: String,
        capabilities: Vec<String>,
        pid: Option<u32>,
        tx: mpsc::Sender<Value>,
    ) -> String {
        let (nonce, _evict_rx) = self.register_provider_with_evict(
            provider_id,
            provider_name,
            host_kind,
            capabilities,
            pid,
            tx,
        );
        nonce
    }

    /// Register or replace a mounted provider and return `(connection_nonce, evict_rx)`.
    ///
    /// If another socket was previously registered under the same `provider_id`,
    /// the superseded entry is notified immediately (`provider_superseded`) and its
    /// eviction channel fires so the old WebSocket closes instead of remaining a
    /// silent black hole.
    pub fn register_provider_with_evict(
        &self,
        provider_id: String,
        provider_name: String,
        host_kind: String,
        capabilities: Vec<String>,
        pid: Option<u32>,
        tx: mpsc::Sender<Value>,
    ) -> (String, oneshot::Receiver<()>) {
        let nonce = Uuid::new_v4().to_string();
        let now = Utc::now();
        let (evict_tx, evict_rx) = oneshot::channel();
        let replaced = {
            let mut guard = self.inner.lock().unwrap();
            let entry = ProviderEntry {
                connection_nonce: nonce.clone(),
                provider_id: provider_id.clone(),
                provider_name: provider_name.clone(),
                host_kind: host_kind.clone(),
                capabilities: capabilities.clone(),
                pid,
                connected_at: now,
                last_heartbeat_at: now,
                tx,
                evict_tx: Some(evict_tx),
                agents: Vec::new(),
                prompts: Vec::new(),
                catalog: json!({"agents": [], "workspaces": []}),
                terminals: Vec::new(),
            };
            guard.providers.insert(provider_id.clone(), entry)
        };
        if let Some(old) = replaced {
            warn!(
                provider_id = %provider_id,
                old_pid = ?old.pid,
                new_pid = ?pid,
                "replacing existing mounted provider connection; closing superseded socket"
            );
            let _ = old.tx.try_send(json!({
                "type": "error",
                "code": "provider_superseded",
            }));
            if let Some(old_evict) = old.evict_tx {
                let _ = old_evict.send(());
            }
        }
        info!(
            provider_id = %provider_id,
            provider_name = %provider_name,
            host_kind = %host_kind,
            pid = ?pid,
            capabilities = ?capabilities,
            "mounted external provider registered"
        );
        self.emit_providers_changed(&provider_id, "connected");
        (nonce, evict_rx)
    }

    pub fn unregister_provider(&self, provider_id: &str, connection_nonce: &str) {
        let (removed_pid, failed_pending, ended_streams) = {
            let mut guard = self.inner.lock().unwrap();
            let matches = guard
                .providers
                .get(provider_id)
                .is_some_and(|p| p.connection_nonce == connection_nonce);
            if !matches {
                return;
            }
            let removed_entry = guard.providers.remove(provider_id);

            let pending_ids: Vec<String> = guard
                .pending
                .iter()
                .filter(|(_, req)| req.provider_id == provider_id)
                .map(|(k, _)| k.clone())
                .collect();
            let mut failed = Vec::new();
            for id in pending_ids {
                if let Some(req) = guard.pending.remove(&id) {
                    failed.push(req.responder);
                }
            }

            let stream_ids: Vec<String> = guard
                .terminal_streams
                .iter()
                .filter(|(_, st)| st.provider_id == provider_id)
                .map(|(k, _)| k.clone())
                .collect();
            let mut streams = Vec::new();
            for cid in stream_ids {
                if let Some(st) = guard.terminal_streams.remove(&cid) {
                    streams.push((cid, st.terminal_id, st.sink));
                }
            }
            (removed_entry.map(|e| e.pid), failed, streams)
        };

        if let Some(pid) = removed_pid {
            for responder in failed_pending {
                let _ = responder.send(json!({"ok": false, "error": "provider_offline"}));
            }
            for (connection_id, terminal_id, sink) in ended_streams {
                let _ = sink.try_send(json!({
                    "type": "ended",
                    "connection_id": connection_id,
                    "terminal_id": terminal_id,
                }));
            }
            self.agent_revision.fetch_add(1, Ordering::Relaxed);
            info!(provider_id = %provider_id, pid = ?pid, "mounted external provider disconnected");
            self.emit_providers_changed(provider_id, "disconnected");
            let _ = self.updates.send(ProviderUpdateEvent::AgentsChanged);
            let _ = self.updates.send(ProviderUpdateEvent::TerminalsChanged);
        }
    }

    /// Processes a provider message for `(provider_id, connection_nonce)`.
    ///
    /// Returns `true` while the `(provider_id, connection_nonce)` remains the
    /// active registered connection, or `false` if this socket has been
    /// superseded or unregistered so the WebSocket loop can close it cleanly.
    pub fn handle_provider_message(
        &self,
        provider_id: &str,
        connection_nonce: &str,
        message: Value,
    ) -> bool {
        let is_active = {
            let guard = self.inner.lock().unwrap();
            guard
                .providers
                .get(provider_id)
                .is_some_and(|p| p.connection_nonce == connection_nonce)
        };
        if !is_active {
            return false;
        }
        let Some(kind) = message.get("type").and_then(Value::as_str) else {
            return true;
        };
        match kind {
            "provider_heartbeat" => {
                let tx = {
                    let mut guard = self.inner.lock().unwrap();
                    guard
                        .providers
                        .get_mut(provider_id)
                        .filter(|p| p.connection_nonce == connection_nonce)
                        .map(|p| {
                            p.last_heartbeat_at = Utc::now();
                            p.tx.clone()
                        })
                };
                if let Some(tx) = tx {
                    let _ = tx.try_send(json!({"type": "provider_pong"}));
                    true
                } else {
                    false
                }
            }
            "agent_snapshot" => {
                let agents = message
                    .get("agents")
                    .and_then(Value::as_array)
                    .cloned()
                    .unwrap_or_default();
                let prompts = message
                    .get("prompts")
                    .and_then(Value::as_array)
                    .cloned()
                    .unwrap_or_default();
                let catalog = message
                    .get("catalog")
                    .cloned()
                    .filter(Value::is_object)
                    .unwrap_or_else(|| json!({"agents": [], "workspaces": []}));
                let updated = {
                    let mut guard = self.inner.lock().unwrap();
                    if let Some(provider) = guard
                        .providers
                        .get_mut(provider_id)
                        .filter(|p| p.connection_nonce == connection_nonce)
                    {
                        provider.agents = agents;
                        provider.prompts = prompts;
                        provider.catalog = catalog;
                        provider.last_heartbeat_at = Utc::now();
                        true
                    } else {
                        false
                    }
                };
                if updated {
                    self.agent_revision.fetch_add(1, Ordering::Relaxed);
                    let _ = self.updates.send(ProviderUpdateEvent::AgentsChanged);
                    let _ = self.events.emit(
                        "provider.agents_updated",
                        None,
                        None,
                        None,
                        json!({"provider_id": provider_id}),
                    );
                }
                updated
            }
            "terminals" => {
                let items = message
                    .get("items")
                    .and_then(Value::as_array)
                    .cloned()
                    .unwrap_or_default();
                let updated = {
                    let mut guard = self.inner.lock().unwrap();
                    if let Some(provider) = guard
                        .providers
                        .get_mut(provider_id)
                        .filter(|p| p.connection_nonce == connection_nonce)
                    {
                        provider.terminals = items;
                        provider.last_heartbeat_at = Utc::now();
                        true
                    } else {
                        false
                    }
                };
                if updated {
                    let _ = self.updates.send(ProviderUpdateEvent::TerminalsChanged);
                    let _ = self.events.emit(
                        "provider.terminals_updated",
                        None,
                        None,
                        None,
                        json!({"provider_id": provider_id}),
                    );
                }
                updated
            }
            "command_result"
            | "agent_command_result"
            | "agent_detail_result"
            | "agent_sessions_result"
            | "directory_result"
            | "file_list_result"
            | "file_stat_result"
            | "file_chunk_result" => {
                let id = message
                    .get("request_id")
                    .or_else(|| message.get("command_id"))
                    .and_then(Value::as_str);
                if let Some(req_id) = id {
                    let pending = {
                        let mut guard = self.inner.lock().unwrap();
                        if guard
                            .pending
                            .get(req_id)
                            .is_some_and(|p| p.provider_id == provider_id)
                        {
                            guard.pending.remove(req_id)
                        } else {
                            None
                        }
                    };
                    if let Some(req) = pending {
                        let _ = req.responder.send(message);
                    }
                }
                true
            }
            "terminal_frame" => {
                let Some(connection_id) = message.get("connection_id").and_then(Value::as_str)
                else {
                    return true;
                };
                let Some(payload) = message.get("payload").cloned() else {
                    return true;
                };
                let sink = {
                    let guard = self.inner.lock().unwrap();
                    guard
                        .terminal_streams
                        .get(connection_id)
                        .filter(|st| st.provider_id == provider_id)
                        .map(|st| st.sink.clone())
                };
                if let Some(sink) = sink {
                    let _ = sink.try_send(payload);
                }
                true
            }
            other => {
                debug!(provider_id = %provider_id, kind = %other, "ignoring unknown provider message");
                true
            }
        }
    }

    pub async fn send_provider_request(
        &self,
        provider_id: &str,
        request_id: String,
        packet: Value,
        timeout: Duration,
    ) -> Result<Value, String> {
        let (tx, rx) = {
            let mut guard = self.inner.lock().unwrap();
            let Some(tx) = guard.providers.get(provider_id).map(|p| p.tx.clone()) else {
                return Err("provider_offline".to_string());
            };
            if guard.pending.len() >= MAX_PENDING_PROVIDER_COMMANDS {
                return Err("server_busy".to_string());
            }
            let (resp_tx, resp_rx) = oneshot::channel();
            guard.pending.insert(
                request_id.clone(),
                PendingProviderRequest {
                    provider_id: provider_id.to_string(),
                    responder: resp_tx,
                },
            );
            (tx, resp_rx)
        };

        if tx.send(packet).await.is_err() {
            self.inner.lock().unwrap().pending.remove(&request_id);
            return Err("provider_offline".to_string());
        }

        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(value)) => Ok(value),
            Ok(Err(_)) => {
                self.inner.lock().unwrap().pending.remove(&request_id);
                Err("provider_offline".to_string())
            }
            Err(_) => {
                self.inner.lock().unwrap().pending.remove(&request_id);
                Err("command_timeout".to_string())
            }
        }
    }

    pub fn resolve_provider_for_agent_action(
        &self,
        action: &str,
        payload: &Value,
        explicit_provider_id: Option<&str>,
    ) -> Option<String> {
        let guard = self.inner.lock().unwrap();
        if let Some(pid) = explicit_provider_id
            && guard.providers.contains_key(pid)
        {
            return Some(pid.to_string());
        }
        if action == "resolve_prompt"
            && let Some(prompt_id) = payload.get("prompt_id").and_then(Value::as_str)
        {
            for p in guard.providers.values() {
                if p.prompts
                    .iter()
                    .any(|pr| pr.get("id").and_then(Value::as_str) == Some(prompt_id))
                {
                    return Some(p.provider_id.clone());
                }
            }
        }
        if let Some(session_id) = payload.get("session_id").and_then(Value::as_str) {
            for p in guard.providers.values() {
                if p.agents.iter().any(|a| {
                    a.get("session_id").and_then(Value::as_str) == Some(session_id)
                        || a.get("id").and_then(Value::as_str) == Some(session_id)
                }) {
                    return Some(p.provider_id.clone());
                }
            }
        }
        first_provider_with_capability(&guard.providers, "agents")
    }

    pub fn resolve_provider_for_terminal(
        &self,
        terminal_id: Option<&str>,
        explicit_provider_id: Option<&str>,
    ) -> Option<String> {
        let guard = self.inner.lock().unwrap();
        if let Some(pid) = explicit_provider_id
            && guard.providers.contains_key(pid)
        {
            return Some(pid.to_string());
        }
        if let Some(tid) = terminal_id {
            for p in guard.providers.values() {
                if p.terminals
                    .iter()
                    .any(|t| t.get("id").and_then(Value::as_str) == Some(tid))
                {
                    return Some(p.provider_id.clone());
                }
            }
        }
        first_provider_with_capability(&guard.providers, "terminals")
    }

    pub fn resolve_provider_for_capability(
        &self,
        capability: &str,
        explicit_provider_id: Option<&str>,
    ) -> Option<String> {
        let guard = self.inner.lock().unwrap();
        if let Some(pid) = explicit_provider_id
            && guard.providers.contains_key(pid)
        {
            return Some(pid.to_string());
        }
        first_provider_with_capability(&guard.providers, capability)
    }

    pub async fn forward_terminal_command(
        &self,
        operation: &str,
        operation_id: &str,
        terminal_id: Option<&str>,
        explicit_provider_id: Option<&str>,
    ) -> Value {
        let request_id = Uuid::new_v4().to_string();
        let Some(provider_id) =
            self.resolve_provider_for_terminal(terminal_id, explicit_provider_id)
        else {
            return json!({"error": "provider_offline"});
        };
        let packet = json!({
            "type": "command",
            "request_id": request_id,
            "operation_id": operation_id,
            "operation": operation,
            "terminal_id": terminal_id,
        });
        match self
            .send_provider_request(&provider_id, request_id, packet, ACTION_TIMEOUT)
            .await
        {
            Ok(val) => val,
            Err(code) => json!({"error": code}),
        }
    }

    pub async fn forward_agent_action(
        &self,
        operation_id: &str,
        action: &str,
        payload: Value,
        explicit_provider_id: Option<&str>,
    ) -> Value {
        let request_id = Uuid::new_v4().to_string();
        let Some(provider_id) =
            self.resolve_provider_for_agent_action(action, &payload, explicit_provider_id)
        else {
            return json!({"error": "provider_offline"});
        };
        let packet = json!({
            "type": "agent_command",
            "request_id": request_id,
            "operation_id": operation_id,
            "action": action,
            "payload": payload,
        });
        match self
            .send_provider_request(&provider_id, request_id, packet, ACTION_TIMEOUT)
            .await
        {
            Ok(val) => val,
            Err(code) => json!({"error": code}),
        }
    }

    pub async fn forward_command_packet(
        &self,
        capability: &str,
        mut packet: Map<String, Value>,
        explicit_provider_id: Option<&str>,
        session_hint: Option<&str>,
        terminal_hint: Option<&str>,
    ) -> Value {
        let provider_id = terminal_hint
            .and_then(|tid| self.resolve_provider_for_terminal(Some(tid), explicit_provider_id))
            .or_else(|| {
                session_hint.and_then(|sid| {
                    self.resolve_provider_for_agent_action(
                        "detail",
                        &json!({"session_id": sid}),
                        explicit_provider_id,
                    )
                })
            })
            .or_else(|| self.resolve_provider_for_capability(capability, explicit_provider_id));
        let Some(provider_id) = provider_id else {
            return json!({"ok": false, "error": "provider_offline"});
        };
        let command_id = packet
            .get("command_id")
            .and_then(Value::as_str)
            .map(ToString::to_string)
            .unwrap_or_else(|| Uuid::new_v4().to_string());
        packet.insert("command_id".to_string(), Value::String(command_id.clone()));
        match self
            .send_provider_request(&provider_id, command_id, Value::Object(packet), DETAIL_TIMEOUT)
            .await
        {
            Ok(val) => val,
            Err(code) => json!({"ok": false, "error": code}),
        }
    }

    pub async fn attach_terminal_stream(
        &self,
        connection_id: String,
        terminal_id: String,
        sink: mpsc::Sender<Value>,
        explicit_provider_id: Option<&str>,
    ) -> Result<String, String> {
        let (provider_id, tx) = {
            let mut guard = self.inner.lock().unwrap();
            let pid = explicit_provider_id
                .filter(|id| guard.providers.contains_key(*id))
                .map(ToString::to_string)
                .or_else(|| {
                    guard
                        .providers
                        .values()
                        .find(|p| {
                            p.terminals
                                .iter()
                                .any(|t| t.get("id").and_then(Value::as_str) == Some(terminal_id.as_str()))
                        })
                        .map(|p| p.provider_id.clone())
                })
                .ok_or_else(|| "terminal_ended".to_string())?;
            let tx = guard
                .providers
                .get(&pid)
                .map(|p| p.tx.clone())
                .ok_or_else(|| "provider_offline".to_string())?;
            guard.terminal_streams.insert(
                connection_id.clone(),
                ActiveTerminalStream {
                    provider_id: pid.clone(),
                    terminal_id: terminal_id.clone(),
                    sink,
                },
            );
            (pid, tx)
        };

        if tx
            .send(json!({
                "type": "terminal_attach",
                "connection_id": connection_id,
                "terminal_id": terminal_id,
            }))
            .await
            .is_err()
        {
            self.inner.lock().unwrap().terminal_streams.remove(&connection_id);
            return Err("provider_offline".to_string());
        }
        Ok(provider_id)
    }

    pub async fn forward_terminal_input(&self, connection_id: &str, payload: Value) -> bool {
        let (tx, terminal_id) = {
            let guard = self.inner.lock().unwrap();
            let Some(stream) = guard.terminal_streams.get(connection_id) else {
                return false;
            };
            let Some(provider) = guard.providers.get(&stream.provider_id) else {
                return false;
            };
            (provider.tx.clone(), stream.terminal_id.clone())
        };
        tx.send(json!({
            "type": "terminal_frame",
            "connection_id": connection_id,
            "terminal_id": terminal_id,
            "payload": payload,
        }))
        .await
        .is_ok()
    }

    pub async fn detach_terminal_stream(&self, connection_id: &str) {
        let provider_tx = {
            let mut guard = self.inner.lock().unwrap();
            let Some(stream) = guard.terminal_streams.remove(connection_id) else {
                return;
            };
            guard
                .providers
                .get(&stream.provider_id)
                .map(|p| p.tx.clone())
        };
        if let Some(tx) = provider_tx {
            let _ = tx
                .send(json!({
                    "type": "terminal_detach",
                    "connection_id": connection_id,
                }))
                .await;
        }
    }

    fn emit_providers_changed(&self, provider_id: &str, status: &str) {
        let _ = self.updates.send(ProviderUpdateEvent::ProvidersChanged);
        let _ = self.events.emit(
            "provider.updated",
            None,
            None,
            None,
            json!({"provider_id": provider_id, "status": status}),
        );
    }
}

fn first_provider_with_capability(
    providers: &HashMap<String, ProviderEntry>,
    capability: &str,
) -> Option<String> {
    let mut ids: Vec<_> = providers
        .values()
        .filter(|p| p.capabilities.is_empty() || p.capabilities.iter().any(|c| c == capability))
        .map(|p| p.provider_id.clone())
        .collect();
    ids.sort();
    ids.into_iter().next()
}

fn annotate_mounted_item(item: &Value, provider_id: &str, provider_name: &str) -> Value {
    let mut cloned = item.clone();
    if let Some(obj) = cloned.as_object_mut() {
        obj.entry("provider_id".to_string())
            .or_insert_with(|| Value::String(provider_id.to_string()));
        obj.entry("provider_name".to_string())
            .or_insert_with(|| Value::String(provider_name.to_string()));
        obj.entry("origin".to_string())
            .or_insert_with(|| Value::String("mounted".to_string()));
    }
    cloned
}

/// Drive a single mounted provider WebSocket session (`/v1/providers/attach`).
pub async fn serve_provider_socket(registry: Arc<ProviderRegistry>, socket: WebSocket) {
    let (mut ws_tx, mut ws_rx) = socket.split();
    let (out_tx, mut out_rx) = mpsc::channel::<Value>(PROVIDER_OUTGOING_CAPACITY);

    let writer = tokio::spawn(async move {
        while let Some(msg) = out_rx.recv().await {
            let Ok(text) = serde_json::to_string(&msg) else {
                continue;
            };
            if ws_tx.send(Message::Text(text.into())).await.is_err() {
                break;
            }
        }
        let _ = ws_tx.send(Message::Close(None)).await;
    });

    let mut registered: Option<(String, String)> = None;
    let mut evict_rx: Option<oneshot::Receiver<()>> = None;

    loop {
        let next_frame = if let Some(rx) = evict_rx.as_mut() {
            tokio::select! {
                _ = rx => {
                    if let Some((ref pid, _)) = registered {
                        info!(provider_id = %pid, "closing superseded mounted provider WebSocket");
                    }
                    break;
                }
                frame = ws_rx.next() => frame,
            }
        } else {
            ws_rx.next().await
        };

        let Some(frame_result) = next_frame else {
            break;
        };

        let frame = match frame_result {
            Ok(frame) => frame,
            Err(err) => {
                warn!(
                    provider_id = ?registered.as_ref().map(|(p, _)| p.as_str()),
                    error = %err,
                    "mounted provider WebSocket read failed"
                );
                break;
            }
        };

        match frame {
            Message::Text(text) => {
                let Ok(value) = serde_json::from_str::<Value>(&text) else {
                    continue;
                };
                if registered.is_none() {
                    if value.get("type").and_then(Value::as_str) != Some("provider_register") {
                        let _ = out_tx
                            .try_send(json!({"type": "error", "code": "provider_not_registered"}));
                        break;
                    }
                    let provider_id = value
                        .get("provider_id")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty() && s.len() <= 128)
                        .map(ToString::to_string)
                        .unwrap_or_else(|| format!("provider-{}", Uuid::new_v4()));
                    let provider_name = value
                        .get("provider_name")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty() && s.len() <= 128)
                        .unwrap_or(&provider_id)
                        .to_string();
                    let host_kind = value
                        .get("host_kind")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty() && s.len() <= 64)
                        .unwrap_or("external")
                        .to_string();
                    let capabilities = value
                        .get("capabilities")
                        .and_then(Value::as_array)
                        .map(|arr| {
                            arr.iter()
                                .filter_map(Value::as_str)
                                .map(|s| s.trim().to_string())
                                .filter(|s| !s.is_empty() && s.len() <= 64)
                                .take(32)
                                .collect::<Vec<_>>()
                        })
                        .unwrap_or_else(|| vec!["agents".to_string(), "terminals".to_string()]);
                    let pid = value
                        .get("pid")
                        .and_then(Value::as_u64)
                        .and_then(|v| u32::try_from(v).ok());

                    let (nonce, rx) = registry.register_provider_with_evict(
                        provider_id.clone(),
                        provider_name,
                        host_kind,
                        capabilities,
                        pid,
                        out_tx.clone(),
                    );
                    let _ = out_tx.try_send(json!({
                        "type": "provider_registered",
                        "provider_id": provider_id,
                    }));
                    registered = Some((provider_id, nonce));
                    evict_rx = Some(rx);
                    continue;
                }

                if let Some((ref pid, ref nonce)) = registered
                    && !registry.handle_provider_message(pid, nonce, value)
                {
                    warn!(
                        provider_id = %pid,
                        "closing stale mounted provider socket after unregistered message"
                    );
                    let _ = out_tx
                        .try_send(json!({"type": "error", "code": "provider_not_registered"}));
                    break;
                }
            }
            Message::Ping(payload) => {
                // Axum handles pong automatically when reading, no manual write needed.
                let _ = payload;
            }
            Message::Close(_) => break,
            _ => {}
        }
    }

    if let Some((pid, nonce)) = registered {
        registry.unregister_provider(&pid, &nonce);
    } else {
        warn!("provider socket closed before provider_register");
    }
    drop(out_tx);
    let _ = tokio::time::timeout(Duration::from_millis(250), writer).await;
}

#[cfg(test)]
mod tests {
    use super::*;
    use adeck_daemon_core::StateStore;

    fn test_registry() -> Arc<ProviderRegistry> {
        let store = Arc::new(StateStore::open_in_memory().unwrap());
        let events = EventBus::new(store);
        ProviderRegistry::new(events)
    }

    #[tokio::test]
    async fn mounted_provider_aggregates_agents_routes_actions_and_cleans_up() {
        let registry = test_registry();
        let (tx, mut rx) = mpsc::channel(32);
        let nonce = registry.register_provider(
            "adeck-mac-1".into(),
            "MacBook Pro".into(),
            "adeck_macos".into(),
            vec!["agents".into(), "prompts".into(), "terminals".into()],
            Some(1234),
            tx,
        );

        registry.handle_provider_message(
            "adeck-mac-1",
            &nonce,
            json!({
                "type": "agent_snapshot",
                "revision": 1,
                "agents": [{
                    "id": "term-1",
                    "session_id": "claude-sess-1",
                    "source": "claude",
                    "display_name": "Claude Code",
                    "title": "Build protocol",
                    "status": "running",
                    "last_activity": "2026-12-25T10:00:00Z",
                    "foreground_pid": 500,
                    "agent_pid": 501
                }],
                "prompts": [{
                    "id": "prompt-1",
                    "kind": "permission",
                    "session_id": "claude-sess-1",
                    "title": "Allow Bash?",
                    "detail": "cargo test",
                    "options": ["allow", "deny"],
                    "is_secret": false
                }],
                "catalog": {
                    "agents": [{"id": "claude", "display_name": "Claude Code", "models": []}],
                    "workspaces": ["/tmp/demo"]
                }
            }),
        );

        let snap = registry.aggregated_agent_snapshot();
        assert_eq!(snap.agents.len(), 1);
        assert_eq!(snap.agents[0]["origin"], "mounted");
        assert_eq!(snap.agents[0]["provider_id"], "adeck-mac-1");
        assert_eq!(snap.prompts.len(), 1);

        // Route an agent action to the mounted provider and receive its reply.
        let reg_clone = Arc::clone(&registry);
        let nonce_clone = nonce.clone();
        let responder = tokio::spawn(async move {
            let cmd = rx.recv().await.unwrap();
            assert_eq!(cmd["type"], "agent_command");
            assert_eq!(cmd["action"], "send_message");
            let req_id = cmd["request_id"].as_str().unwrap().to_string();
            reg_clone.handle_provider_message(
                "adeck-mac-1",
                &nonce_clone,
                json!({
                    "type": "agent_command_result",
                    "request_id": req_id,
                    "data": {"accepted": true, "delivery": "mounted_bridge"}
                }),
            );
        });

        let result = registry
            .forward_agent_action(
                "op-1",
                "send_message",
                json!({
                    "session_id": "claude-sess-1",
                    "expected_foreground_pid": 500,
                    "expected_agent_pid": 501,
                    "text": "hello"
                }),
                None,
            )
            .await;
        responder.await.unwrap();
        assert_eq!(result["data"]["accepted"], true);
        assert_eq!(result["data"]["delivery"], "mounted_bridge");

        // Disconnecting clears mounted agents and terminals.
        registry.unregister_provider("adeck-mac-1", &nonce);
        assert!(registry.list_providers().is_empty());
        assert!(registry.aggregated_agent_snapshot().agents.is_empty());
    }

    #[tokio::test]
    async fn terminal_stream_routes_frames_and_notifies_on_disconnect() {
        let registry = test_registry();
        let (prov_tx, mut prov_rx) = mpsc::channel(32);
        let nonce = registry.register_provider(
            "adeck-mac-2".into(),
            "Mac Studio".into(),
            "adeck_macos".into(),
            vec!["terminals".into()],
            None,
            prov_tx,
        );
        registry.handle_provider_message(
            "adeck-mac-2",
            &nonce,
            json!({
                "type": "terminals",
                "items": [{"id": "t-99", "name": "zsh"}]
            }),
        );

        let (remote_tx, mut remote_rx) = mpsc::channel(32);
        let pid = registry
            .attach_terminal_stream("conn-1".into(), "t-99".into(), remote_tx, None)
            .await
            .unwrap();
        assert_eq!(pid, "adeck-mac-2");

        let attach_msg = prov_rx.recv().await.unwrap();
        assert_eq!(attach_msg["type"], "terminal_attach");
        assert_eq!(attach_msg["terminal_id"], "t-99");

        // Provider -> remote terminal frame.
        registry.handle_provider_message(
            "adeck-mac-2",
            &nonce,
            json!({
                "type": "terminal_frame",
                "connection_id": "conn-1",
                "terminal_id": "t-99",
                "payload": {"type": "snapshot", "data": "aGk=", "cols": 80, "rows": 24}
            }),
        );
        let frame = remote_rx.recv().await.unwrap();
        assert_eq!(frame["type"], "snapshot");

        // Remote -> provider input frame.
        assert!(
            registry
                .forward_terminal_input("conn-1", json!({"type": "input", "data": "bHM="}))
                .await
        );
        let input_msg = prov_rx.recv().await.unwrap();
        assert_eq!(input_msg["type"], "terminal_frame");
        assert_eq!(input_msg["payload"]["type"], "input");

        // Provider disconnect ends remote stream cleanly.
        registry.unregister_provider("adeck-mac-2", &nonce);
        let ended = remote_rx.recv().await.unwrap();
        assert_eq!(ended["type"], "ended");
    }

    #[tokio::test]
    async fn replacing_provider_evicts_old_connection_and_rejects_stale_messages() {
        let registry = test_registry();
        let (old_tx, mut old_rx) = mpsc::channel(16);
        let (old_nonce, old_evict_rx) = registry.register_provider_with_evict(
            "adeck-mac-dup".into(),
            "MacBook Pro".into(),
            "adeck_macos".into(),
            vec!["agents".into(), "terminals".into()],
            Some(100),
            old_tx,
        );

        assert!(registry.handle_provider_message(
            "adeck-mac-dup",
            &old_nonce,
            json!({"type": "provider_heartbeat"}),
        ));
        let pong = old_rx.recv().await.unwrap();
        assert_eq!(pong["type"], "provider_pong");

        // Registering a new connection under the same provider_id immediately
        // notifies and evicts the superseded socket.
        let (new_tx, mut new_rx) = mpsc::channel(16);
        let (new_nonce, _new_evict_rx) = registry.register_provider_with_evict(
            "adeck-mac-dup".into(),
            "MacBook Pro".into(),
            "adeck_macos".into(),
            vec!["agents".into(), "terminals".into()],
            Some(200),
            new_tx,
        );

        let err_frame = old_rx.recv().await.unwrap();
        assert_eq!(err_frame["type"], "error");
        assert_eq!(err_frame["code"], "provider_superseded");
        assert!(old_evict_rx.await.is_ok());

        // Subsequent frames from the superseded nonce return false so its socket
        // loop can exit cleanly instead of acting as a silent black hole.
        assert!(!registry.handle_provider_message(
            "adeck-mac-dup",
            &old_nonce,
            json!({"type": "provider_heartbeat"}),
        ));

        // The active connection continues receiving pongs normally, and once it
        // unregisters, stale frames on its nonce also return false.
        assert!(registry.handle_provider_message(
            "adeck-mac-dup",
            &new_nonce,
            json!({"type": "provider_heartbeat"}),
        ));
        let new_pong = new_rx.recv().await.unwrap();
        assert_eq!(new_pong["type"], "provider_pong");

        registry.unregister_provider("adeck-mac-dup", &new_nonce);
        assert!(!registry.handle_provider_message(
            "adeck-mac-dup",
            &new_nonce,
            json!({"type": "provider_heartbeat"}),
        ));
    }
}
