//! Event-driven in-memory routing hub for authenticated hosts, mobile watchers,
//! WebRTC P2P signaling connections, relay frames, and oneshot-backed RPCs.
//!
//! All locks are synchronous and strictly short-lived (never held across `.await`).

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use adeck_protocol::{
    ConnectionKind, MAX_DEVICE_CONNECTIONS_PER_DEVICE, MAX_EARLY_E2EE_BYTES,
    MAX_FILE_CONNECTIONS_PER_DEVICE, MAX_PENDING_COMMANDS, SPLICE_CLOSE_PEER_DROPPED,
    is_command_result_type,
};
use serde::Serialize;
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};
use uuid::Uuid;

use crate::splice::SpliceRegistry;

pub const PEER_QUEUE_CAPACITY: usize = 64;

#[derive(Debug, Clone)]
pub struct HubError {
    pub status: u16,
    pub code: String,
}

impl HubError {
    pub fn new(code: impl Into<String>, status: u16) -> Self {
        Self {
            status,
            code: code.into(),
        }
    }
}

#[derive(Debug, Clone, Serialize)]
pub struct DeviceStatusSummary {
    pub device_id: String,
    pub online: bool,
    pub terminal_count: usize,
    pub capabilities: Vec<String>,
    pub host_public_key_b64: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct HubStats {
    pub online_hosts: usize,
    pub total_peers: usize,
    pub active_connections: usize,
    pub pending_commands: usize,
}

struct PeerEntry {
    peer_id: String,
    login_id: String,
    user_id: String,
    is_host: bool,
    device_id: Option<String>,
    host_public_key_b64: Option<String>,
    capabilities: Vec<String>,
    terminals: Vec<Value>,
    agents: Vec<Value>,
    agent_prompts: Vec<Value>,
    agent_catalog: Value,
    agent_revision: Option<u64>,
    last_seen: Instant,
    tx: mpsc::Sender<Value>,
    revoke_tx: Option<oneshot::Sender<String>>,
}

struct ConnectionEntry {
    id: String,
    device_id: String,
    user_id: String,
    host_peer_id: String,
    host_login_id: String,
    host_public_key_b64: Option<String>,
    mobile_peer_id: String,
    mobile_login_id: String,
    terminal_id: String,
    mode: String,
    transport: String, // "pending" | "e2ee_splice"
    kind: ConnectionKind,
}

struct PendingCommandEntry {
    host_peer_id: String,
    expected_result_type: String,
    responder: oneshot::Sender<Value>,
}

#[derive(Default)]
struct HubInner {
    peers: HashMap<String, PeerEntry>,
    hosts_by_device: HashMap<String, String>, // device_id -> peer_id
    connections: HashMap<String, ConnectionEntry>,
    pending: HashMap<String, PendingCommandEntry>,
    device_watchers: HashMap<String, HashSet<String>>,   // user_id -> peer_ids
    terminal_watchers: HashMap<String, HashSet<String>>, // device_id -> peer_ids
    agent_watchers: HashMap<String, HashSet<String>>,    // device_id -> peer_ids
    bot_watchers: HashMap<String, HashSet<String>>,   // conversation_id -> peer_ids
}

pub struct RelayHub {
    inner: Mutex<HubInner>,
}

impl RelayHub {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            inner: Mutex::new(HubInner::default()),
        })
    }

    pub fn stats(&self) -> HubStats {
        let g = self.inner.lock().unwrap();
        HubStats {
            online_hosts: g.hosts_by_device.len(),
            total_peers: g.peers.len(),
            active_connections: g.connections.len(),
            pending_commands: g.pending.len(),
        }
    }

    /// Register a newly authenticated WebSocket peer and return its peer_id,
    /// outbound message receiver, and instant-revocation receiver.
    pub fn add_peer(
        &self,
        login_id: String,
        user_id: String,
        is_host: bool,
    ) -> (String, mpsc::Receiver<Value>, oneshot::Receiver<String>) {
        let peer_id = Uuid::new_v4().to_string();
        let (tx, rx) = mpsc::channel(PEER_QUEUE_CAPACITY);
        let (revoke_tx, revoke_rx) = oneshot::channel();
        let entry = PeerEntry {
            peer_id: peer_id.clone(),
            login_id,
            user_id,
            is_host,
            device_id: None,
            host_public_key_b64: None,
            capabilities: Vec::new(),
            terminals: Vec::new(),
            agents: Vec::new(),
            agent_prompts: Vec::new(),
            agent_catalog: json!({"agents": [], "workspaces": []}),
            agent_revision: None,
            last_seen: Instant::now(),
            tx,
            revoke_tx: Some(revoke_tx),
        };
        self.inner.lock().unwrap().peers.insert(peer_id.clone(), entry);
        (peer_id, rx, revoke_rx)
    }

    pub fn touch_peer(&self, peer_id: &str) {
        if let Some(p) = self.inner.lock().unwrap().peers.get_mut(peer_id) {
            p.last_seen = Instant::now();
        }
    }

    pub fn register_host(
        &self,
        peer_id: &str,
        device_id: String,
        mut capabilities: Vec<String>,
        host_public_key_b64: Option<String>,
        splices: &SpliceRegistry,
    ) -> Result<(), HubError> {
        capabilities.sort();
        capabilities.dedup();
        let (user_id, old_peer_id, presence_targets) = {
            let mut g = self.inner.lock().unwrap();
            let Some(peer) = g.peers.get_mut(peer_id) else {
                return Err(HubError::new("unauthorized", 401));
            };
            if !peer.is_host {
                return Err(HubError::new("forbidden", 403));
            }
            peer.device_id = Some(device_id.clone());
            peer.host_public_key_b64 = host_public_key_b64.clone();
            peer.capabilities = capabilities.clone();
            peer.last_seen = Instant::now();
            let user_id = peer.user_id.clone();
            let _ = peer.tx.try_send(json!({
                "type": "welcome",
                "capabilities": capabilities,
                "host_public_key_b64": host_public_key_b64,
            }));

            let old = g.hosts_by_device.insert(device_id.clone(), peer_id.to_string());
            let watchers = collect_peer_senders(&g, g.device_watchers.get(&user_id));
            (user_id, old.filter(|id| id != peer_id), watchers)
        };

        if let Some(old_id) = old_peer_id {
            self.disconnect_peer(&old_id, false, splices);
        }

        let packet = json!({
            "type": "device_presence",
            "device_id": device_id,
            "online": true,
            "capabilities": capabilities,
            "host_public_key_b64": host_public_key_b64,
        });
        let _ = user_id;
        fan_out(&presence_targets, &packet);
        Ok(())
    }

    pub fn update_terminals(&self, peer_id: &str, items: Vec<Value>) {
        let (device_id, targets) = {
            let mut g = self.inner.lock().unwrap();
            let Some(peer) = g.peers.get_mut(peer_id) else {
                return;
            };
            let Some(device_id) = peer.device_id.clone() else {
                return;
            };
            let user_id = peer.user_id.clone();
            peer.terminals = items.clone();
            peer.last_seen = Instant::now();
            let targets =
                collect_user_peer_senders(&g, g.terminal_watchers.get(&device_id), &user_id);
            (device_id, targets)
        };
        let packet = json!({
            "type": "terminal_update",
            "device_id": device_id,
            "items": items,
        });
        fan_out(&targets, &packet);
    }

    pub fn update_agents(
        &self,
        peer_id: &str,
        revision: u64,
        agents: Vec<Value>,
        prompts: Vec<Value>,
        catalog: Value,
    ) {
        let (device_id, targets) = {
            let mut g = self.inner.lock().unwrap();
            let Some(peer) = g.peers.get_mut(peer_id) else {
                return;
            };
            if peer.agent_revision.is_some_and(|prev| revision < prev) {
                return;
            }
            let Some(device_id) = peer.device_id.clone() else {
                return;
            };
            let user_id = peer.user_id.clone();
            peer.agent_revision = Some(revision);
            peer.agents = agents.clone();
            peer.agent_prompts = prompts.clone();
            peer.agent_catalog = catalog.clone();
            peer.last_seen = Instant::now();
            let targets =
                collect_user_peer_senders(&g, g.agent_watchers.get(&device_id), &user_id);
            (device_id, targets)
        };
        let packet = json!({
            "type": "agent_update",
            "device_id": device_id,
            "revision": revision,
            "agents": stamp_device_id(&agents, &device_id),
            "prompts": stamp_device_id(&prompts, &device_id),
            "catalog": catalog,
        });
        fan_out(&targets, &packet);
    }

    pub fn watch_devices(&self, peer_id: &str, user_id: &str, device_ids: &[String]) {
        let mut g = self.inner.lock().unwrap();
        let items: Vec<Value> = device_ids
            .iter()
            .map(|did| {
                let status = device_presence_locked(&g, did, user_id);
                json!({
                    "device_id": status.device_id,
                    "online": status.online,
                    "capabilities": status.capabilities,
                    "host_public_key_b64": status.host_public_key_b64,
                })
            })
            .collect();
        g.device_watchers
            .entry(user_id.to_string())
            .or_default()
            .insert(peer_id.to_string());
        if let Some(peer) = g.peers.get(peer_id) {
            let _ = peer.tx.try_send(json!({
                "type": "device_presence_snapshot",
                "items": items,
            }));
        }
    }

    pub fn watch_terminals(&self, peer_id: &str, user_id: &str, device_id: &str) {
        let mut g = self.inner.lock().unwrap();
        let packet = match online_host_locked(&g, device_id, user_id) {
            Ok(host) => {
                let items = host.terminals.clone();
                g.terminal_watchers
                    .entry(device_id.to_string())
                    .or_default()
                    .insert(peer_id.to_string());
                json!({
                    "type": "terminal_update",
                    "device_id": device_id,
                    "items": items,
                })
            }
            Err(_) => json!({
                "type": "error",
                "code": "device_offline",
            }),
        };
        if let Some(peer) = g.peers.get(peer_id) {
            let _ = peer.tx.try_send(packet);
        }
    }

    pub fn watch_agents(&self, peer_id: &str, user_id: &str, device_id: &str) {
        let mut g = self.inner.lock().unwrap();
        let packet = match online_host_locked(&g, device_id, user_id) {
            Ok(host) => {
                let revision = host.agent_revision.unwrap_or(0);
                let agents = stamp_device_id(&host.agents, device_id);
                let prompts = stamp_device_id(&host.agent_prompts, device_id);
                let catalog = host.agent_catalog.clone();
                g.agent_watchers
                    .entry(device_id.to_string())
                    .or_default()
                    .insert(peer_id.to_string());
                json!({
                    "type": "agent_update",
                    "device_id": device_id,
                    "revision": revision,
                    "agents": agents,
                    "prompts": prompts,
                    "catalog": catalog,
                })
            }
            Err(_) => json!({
                "type": "error",
                "code": "device_offline",
            }),
        };
        if let Some(peer) = g.peers.get(peer_id) {
            let _ = peer.tx.try_send(packet);
        }
    }

    pub fn register_bot_watcher(&self, peer_id: &str, conversation_id: &str) {
        let mut g = self.inner.lock().unwrap();
        for (cid, watchers) in g.bot_watchers.iter_mut() {
            if cid != conversation_id {
                watchers.remove(peer_id);
            }
        }
        g.bot_watchers.retain(|_, v| !v.is_empty());
        g.bot_watchers
            .entry(conversation_id.to_string())
            .or_default()
            .insert(peer_id.to_string());
    }

    pub fn send_to_peer(&self, peer_id: &str, packet: Value) {
        let tx = self
            .inner
            .lock()
            .unwrap()
            .peers
            .get(peer_id)
            .map(|p| p.tx.clone());
        if let Some(tx) = tx {
            let _ = tx.try_send(packet);
        }
    }

    pub fn connect(
        &self,
        mobile_peer_id: &str,
        user_id: &str,
        device_id: &str,
        kind: ConnectionKind,
        terminal_id: String,
        mode: String,
        ice_servers: &[String],
    ) -> Result<String, HubError> {
        let mut g = self.inner.lock().unwrap();
        let host = online_host_locked(&g, device_id, user_id)?;
        let host_peer_id = host.peer_id.clone();
        let host_login_id = host.login_id.clone();
        let host_public_key_b64 = host.host_public_key_b64.clone();
        let host_capabilities = host.capabilities.clone();
        let mobile_login_id = g
            .peers
            .get(mobile_peer_id)
            .map(|p| p.login_id.clone())
            .ok_or_else(|| HubError::new("unauthorized", 401))?;

        if kind == ConnectionKind::Terminal {
            let live = host.terminals.iter().any(|t| {
                t.get("id").and_then(Value::as_str) == Some(terminal_id.as_str())
                    && t.get("ended").and_then(Value::as_bool) != Some(true)
            });
            if !live {
                return Err(HubError::new("terminal_ended", 409));
            }
        }
        if g.connections.values().any(|c| c.mobile_peer_id == mobile_peer_id) {
            return Err(HubError::new("already_connected", 409));
        }
        match kind {
            ConnectionKind::Terminal => {
                if g.connections.values().any(|c| {
                    c.kind == ConnectionKind::Terminal
                        && c.host_peer_id == host_peer_id
                        && c.terminal_id == terminal_id
                }) {
                    return Err(HubError::new("terminal_busy", 409));
                }
            }
            ConnectionKind::Files => {
                let count = g
                    .connections
                    .values()
                    .filter(|c| c.kind == ConnectionKind::Files && c.host_peer_id == host_peer_id)
                    .count();
                if count >= MAX_FILE_CONNECTIONS_PER_DEVICE {
                    return Err(HubError::new("server_busy", 503));
                }
            }
            ConnectionKind::Device => {
                let count = g
                    .connections
                    .values()
                    .filter(|c| c.kind == ConnectionKind::Device && c.host_peer_id == host_peer_id)
                    .count();
                if count >= MAX_DEVICE_CONNECTIONS_PER_DEVICE {
                    return Err(HubError::new("server_busy", 503));
                }
            }
        }

        let cid = Uuid::new_v4().to_string();
        g.connections.insert(
            cid.clone(),
            ConnectionEntry {
                id: cid.clone(),
                device_id: device_id.to_string(),
                user_id: user_id.to_string(),
                host_peer_id: host_peer_id.clone(),
                host_login_id,
                host_public_key_b64: host_public_key_b64.clone(),
                mobile_peer_id: mobile_peer_id.to_string(),
                mobile_login_id,
                terminal_id: terminal_id.clone(),
                mode: mode.clone(),
                transport: "pending".into(),
                kind,
            },
        );

        let (mob_msg, host_msg) = match kind {
            ConnectionKind::Terminal => (
                json!({
                    "type": "connected",
                    "connection_id": cid,
                    "terminal_id": terminal_id,
                    "mode": mode,
                    "ice_servers": ice_servers,
                    "host_public_key_b64": host_public_key_b64,
                    "host_capabilities": host_capabilities,
                    "e2ee_required": true,
                }),
                json!({
                    "type": "attach",
                    "connection_id": cid,
                    "terminal_id": terminal_id,
                    "mode": mode,
                    "ice_servers": ice_servers,
                }),
            ),
            ConnectionKind::Files => (
                json!({
                    "type": "file_connected",
                    "connection_id": cid,
                    "mode": mode,
                    "ice_servers": ice_servers,
                    "host_public_key_b64": host_public_key_b64,
                    "host_capabilities": host_capabilities,
                    "e2ee_required": true,
                }),
                json!({
                    "type": "file_attach",
                    "connection_id": cid,
                    "mode": mode,
                    "ice_servers": ice_servers,
                }),
            ),
            ConnectionKind::Device => (
                json!({
                    "type": "device_connected",
                    "connection_id": cid,
                    "mode": mode,
                    "ice_servers": ice_servers,
                    "host_public_key_b64": host_public_key_b64,
                    "host_capabilities": host_capabilities,
                    "e2ee_required": true,
                }),
                json!({
                    "type": "device_attach",
                    "connection_id": cid,
                    "mode": mode,
                    "ice_servers": ice_servers,
                }),
            ),
        };

        if let Some(mob) = g.peers.get(mobile_peer_id) {
            let _ = mob.tx.try_send(mob_msg);
        }
        if let Some(host_peer) = g.peers.get(&host_peer_id) {
            let _ = host_peer.tx.try_send(host_msg);
        }
        Ok(cid)
    }

    pub fn route_message(
        &self,
        peer_id: &str,
        message: Value,
        splices: &SpliceRegistry,
    ) -> Result<(), HubError> {
        let Some(kind) = message.get("type").and_then(Value::as_str) else {
            return Err(HubError::new("invalid_frame", 400));
        };

        if is_command_result_type(kind) {
            let id_key = if matches!(kind, "command_result" | "agent_command_result") {
                "request_id"
            } else {
                "command_id"
            };
            if let Some(id) = message.get(id_key).and_then(Value::as_str) {
                let mut g = self.inner.lock().unwrap();
                let matches = g
                    .pending
                    .get(id)
                    .is_some_and(|p| p.host_peer_id == peer_id && p.expected_result_type == kind);
                if matches && let Some(pending) = g.pending.remove(id) {
                    let _ = pending.responder.send(message);
                }
            }
            return Ok(());
        }

        let mut g = self.inner.lock().unwrap();
        let is_host = g
            .peers
            .get(peer_id)
            .and_then(|p| p.device_id.as_ref())
            .is_some();
        let cid = message
            .get("connection_id")
            .and_then(Value::as_str)
            .unwrap_or("");
        let Some(conn) = g.connections.get_mut(cid) else {
            if is_host {
                return Ok(());
            }
            return Err(HubError::new("connection_not_found", 404));
        };
        if conn.host_peer_id != peer_id && conn.mobile_peer_id != peer_id {
            return Err(HubError::new("connection_not_found", 404));
        }
        let from_host = conn.host_peer_id == peer_id;
        let other_id = if from_host {
            conn.mobile_peer_id.clone()
        } else {
            conn.host_peer_id.clone()
        };

        match kind {
            "detach" => {
                let cid_owned = conn.id.clone();
                close_connection_locked(&mut g, &cid_owned, "disconnected");
                drop(g);
                splices.abort_connection(&cid_owned, SPLICE_CLOSE_PEER_DROPPED, "detached");
            }
            "signal" if conn.mode == "auto" => {
                if let Some(other) = g.peers.get(&other_id) {
                    let _ = other.tx.try_send(message);
                }
            }
            "relay" => {
                if from_host {
                    return Err(HubError::new("forbidden", 403));
                }
                if conn.transport == "e2ee_splice" {
                    return Err(HubError::new("already_connected", 409));
                }
                let Some(host_pubkey) = conn.host_public_key_b64.clone() else {
                    return Err(HubError::new("e2ee_required", 409));
                };
                let early_e2ee_hello = match message.get("e2ee_hello") {
                    Some(Value::String(s)) if !s.is_empty() && s.len() <= MAX_EARLY_E2EE_BYTES => {
                        Some(s.clone())
                    }
                    Some(Value::Null) | None => None,
                    _ => return Err(HubError::new("invalid_e2ee_hello", 400)),
                };
                let conn_id = conn.id.clone();
                let device_id = conn.device_id.clone();
                let user_id = conn.user_id.clone();
                let client_login_id = conn.mobile_login_id.clone();
                let host_login_id = conn.host_login_id.clone();
                let conn_kind_str = match conn.kind {
                    ConnectionKind::Terminal => "terminal",
                    ConnectionKind::Files => "files",
                    ConnectionKind::Device => "device",
                };
                let terminal_id = conn.terminal_id.clone();
                let host_id = conn.host_peer_id.clone();
                let mob_id = conn.mobile_peer_id.clone();

                let allocated = splices.allocate(
                    conn_id.clone(),
                    device_id,
                    user_id,
                    client_login_id,
                    host_login_id,
                    early_e2ee_hello.is_some(),
                )?;
                conn.transport = "e2ee_splice".into();

                let relay_path = format!("/api/ws/relay/{conn_id}");
                let mob_packet = json!({
                    "type": "relay_ready",
                    "connection_id": conn_id,
                    "relay_path": relay_path,
                    "ticket": allocated.client_ticket,
                    "host_public_key_b64": host_pubkey,
                    "attach_deadline_ms": allocated.attach_deadline_ms,
                    "e2ee_hello_forwarded": early_e2ee_hello.is_some(),
                });
                let mut host_packet = json!({
                    "type": "relay_open",
                    "connection_id": conn_id,
                    "kind": conn_kind_str,
                    "terminal_id": terminal_id,
                    "relay_path": relay_path,
                    "ticket": allocated.host_ticket,
                    "attach_deadline_ms": allocated.attach_deadline_ms,
                });
                if let Some(hello) = early_e2ee_hello {
                    host_packet["e2ee_hello"] = Value::String(hello);
                }
                if let Some(mob) = g.peers.get(&mob_id) {
                    let _ = mob.tx.try_send(mob_packet);
                }
                if let Some(host) = g.peers.get(&host_id) {
                    let _ = host.tx.try_send(host_packet);
                }
            }
            "frame" => {
                // Plaintext control-socket relay frames are strictly disabled;
                // all relayed traffic flows end-to-end encrypted over `/api/ws/relay/{conn_id}`.
                return Err(HubError::new("plaintext_relay_disabled", 400));
            }
            _ => {}
        }
        Ok(())
    }

    pub fn notify_splice_closed(&self, conn_id: &str, reason: &str) {
        let mut g = self.inner.lock().unwrap();
        close_connection_locked(&mut g, conn_id, reason);
    }

    pub fn disconnect_peer(&self, peer_id: &str, notify_presence: bool, splices: &SpliceRegistry) {
        let (closed_cids, presence_notify, offline_watcher_targets) = {
            let mut g = self.inner.lock().unwrap();
            let Some(peer) = g.peers.remove(peer_id) else {
                return;
            };

            let cids: Vec<String> = g
                .connections
                .iter()
                .filter(|(_, c)| c.host_peer_id == peer_id || c.mobile_peer_id == peer_id)
                .map(|(k, _)| k.clone())
                .collect();
            for cid in &cids {
                close_connection_locked(&mut g, cid, "disconnected");
            }

            let pending_ids: Vec<String> = g
                .pending
                .iter()
                .filter(|(_, p)| p.host_peer_id == peer_id)
                .map(|(k, _)| k.clone())
                .collect();
            for pid in pending_ids {
                if let Some(p) = g.pending.remove(&pid) {
                    let _ = p.responder.send(json!({"error": "device_offline"}));
                }
            }

            for watchers in g.device_watchers.values_mut() {
                watchers.remove(peer_id);
            }
            g.device_watchers.retain(|_, v| !v.is_empty());
            for watchers in g.terminal_watchers.values_mut() {
                watchers.remove(peer_id);
            }
            g.terminal_watchers.retain(|_, v| !v.is_empty());
            for watchers in g.agent_watchers.values_mut() {
                watchers.remove(peer_id);
            }
            g.agent_watchers.retain(|_, v| !v.is_empty());
            for watchers in g.bot_watchers.values_mut() {
                watchers.remove(peer_id);
            }
            g.bot_watchers.retain(|_, v| !v.is_empty());

            let (presence, offline_watchers) = if let Some(device_id) = peer.device_id
                && g.hosts_by_device.get(&device_id).map(String::as_str) == Some(peer_id)
            {
                g.hosts_by_device.remove(&device_id);
                if notify_presence {
                    let targets = collect_peer_senders(&g, g.device_watchers.get(&peer.user_id));
                    let mut watch_targets = Vec::new();
                    if let Some(term_watchers) = g.terminal_watchers.remove(&device_id) {
                        watch_targets.extend(collect_user_peer_senders(
                            &g,
                            Some(&term_watchers),
                            &peer.user_id,
                        ));
                    }
                    if let Some(agent_watchers) = g.agent_watchers.remove(&device_id) {
                        watch_targets.extend(collect_user_peer_senders(
                            &g,
                            Some(&agent_watchers),
                            &peer.user_id,
                        ));
                    }
                    (Some((device_id, targets)), watch_targets)
                } else {
                    (None, Vec::new())
                }
            } else {
                (None, Vec::new())
            };
            (cids, presence, offline_watchers)
        };

        for cid in closed_cids {
            splices.abort_connection(&cid, SPLICE_CLOSE_PEER_DROPPED, "disconnected");
        }

        if let Some((device_id, targets)) = presence_notify {
            fan_out(
                &targets,
                &json!({
                    "type": "device_presence",
                    "device_id": device_id,
                    "online": false,
                    "capabilities": [],
                    "host_public_key_b64": Value::Null,
                }),
            );
        }

        if !offline_watcher_targets.is_empty() {
            fan_out(
                &offline_watcher_targets,
                &json!({
                    "type": "error",
                    "code": "device_offline",
                }),
            );
        }
    }

    /// Instantly terminate all live WebSockets matching a revoked login_id or user_id.
    pub fn revoke_sessions(&self, login_id: Option<&str>, user_id: Option<&str>, reason: &str) -> usize {
        let mut g = self.inner.lock().unwrap();
        let mut count = 0;
        for peer in g.peers.values_mut() {
            let hit = login_id.is_some_and(|id| peer.login_id == id)
                || user_id.is_some_and(|uid| peer.user_id == uid);
            if hit && let Some(tx) = peer.revoke_tx.take() {
                let _ = tx.send(reason.to_string());
                count += 1;
            }
        }
        count
    }

    pub fn batch_device_status(
        &self,
        user_id: &str,
        device_ids: &[String],
    ) -> Vec<DeviceStatusSummary> {
        let g = self.inner.lock().unwrap();
        device_ids
            .iter()
            .map(|did| device_presence_locked(&g, did, user_id))
            .collect()
    }

    pub fn device_terminals(&self, user_id: &str, device_id: &str) -> Result<Vec<Value>, HubError> {
        let g = self.inner.lock().unwrap();
        let host = online_host_locked(&g, device_id, user_id)?;
        Ok(host.terminals.clone())
    }

    pub async fn send_host_rpc(
        &self,
        user_id: &str,
        device_id: &str,
        request_id: String,
        expected_result_type: String,
        packet: Value,
        timeout: Duration,
    ) -> Result<Value, HubError> {
        let (tx, rx) = {
            let mut g = self.inner.lock().unwrap();
            let host = online_host_locked(&g, device_id, user_id)?;
            let host_peer_id = host.peer_id.clone();
            let tx = host.tx.clone();
            if g.pending.len() >= MAX_PENDING_COMMANDS {
                return Err(HubError::new("server_busy", 503));
            }
            let (resp_tx, resp_rx) = oneshot::channel();
            g.pending.insert(
                request_id.clone(),
                PendingCommandEntry {
                    host_peer_id,
                    expected_result_type,
                    responder: resp_tx,
                },
            );
            (tx, resp_rx)
        };

        if tx.send(packet).await.is_err() {
            self.inner.lock().unwrap().pending.remove(&request_id);
            return Err(HubError::new("device_offline", 409));
        }

        match tokio::time::timeout(timeout, rx).await {
            Ok(Ok(val)) => Ok(val),
            Ok(Err(_)) => {
                self.inner.lock().unwrap().pending.remove(&request_id);
                Err(HubError::new("device_offline", 409))
            }
            Err(_) => {
                self.inner.lock().unwrap().pending.remove(&request_id);
                Err(HubError::new("command_timeout", 504))
            }
        }
    }

    pub fn publish_device_updated(
        &self,
        user_id: &str,
        device_id: &str,
        name: &str,
        host_name: &str,
        label: Option<&str>,
    ) {
        let packet = json!({
            "type": "device_updated",
            "device_id": device_id,
            "name": name,
            "host_name": host_name,
            "label": label,
        });
        let targets = {
            let g = self.inner.lock().unwrap();
            let mut list = collect_peer_senders(&g, g.device_watchers.get(user_id));
            if let Ok(host) = online_host_locked(&g, device_id, user_id) {
                list.push(host.tx.clone());
            }
            list
        };
        fan_out(&targets, &packet);
    }

    pub fn publish_bot_event(&self, conversation_id: &str, event: Value) {
        let packet = json!({
            "type": "bot_event",
            "conversation_id": conversation_id,
            "event": event,
        });
        let targets = {
            let g = self.inner.lock().unwrap();
            collect_peer_senders(&g, g.bot_watchers.get(conversation_id))
        };
        fan_out(&targets, &packet);
    }

    pub fn send_bot_host(&self, user_id: &str, device_id: &str, packet: Value) -> bool {
        let tx = {
            let g = self.inner.lock().unwrap();
            online_host_locked(&g, device_id, user_id)
                .ok()
                .filter(|h| h.capabilities.iter().any(|c| c == "bots_v1"))
                .map(|h| h.tx.clone())
        };
        if let Some(tx) = tx {
            tx.try_send(packet).is_ok()
        } else {
            false
        }
    }
}

fn online_host_locked<'a>(
    g: &'a HubInner,
    device_id: &str,
    user_id: &str,
) -> Result<&'a PeerEntry, HubError> {
    let Some(pid) = g.hosts_by_device.get(device_id) else {
        return Err(HubError::new("device_offline", 409));
    };
    let Some(peer) = g.peers.get(pid) else {
        return Err(HubError::new("device_offline", 409));
    };
    if peer.user_id != user_id
        || peer.last_seen.elapsed() > Duration::from_secs(adeck_protocol::HOST_HEARTBEAT_TIMEOUT_SECS)
    {
        return Err(HubError::new("device_offline", 409));
    }
    Ok(peer)
}

fn device_presence_locked(g: &HubInner, device_id: &str, user_id: &str) -> DeviceStatusSummary {
    match online_host_locked(g, device_id, user_id) {
        Ok(host) => DeviceStatusSummary {
            device_id: device_id.to_string(),
            online: true,
            terminal_count: host.terminals.len(),
            capabilities: host.capabilities.clone(),
            host_public_key_b64: host.host_public_key_b64.clone(),
        },
        Err(_) => DeviceStatusSummary {
            device_id: device_id.to_string(),
            online: false,
            terminal_count: 0,
            capabilities: Vec::new(),
            host_public_key_b64: None,
        },
    }
}

fn collect_peer_senders(g: &HubInner, ids: Option<&HashSet<String>>) -> Vec<mpsc::Sender<Value>> {
    let Some(ids) = ids else { return Vec::new() };
    ids.iter()
        .filter_map(|id| g.peers.get(id).map(|p| p.tx.clone()))
        .collect()
}

fn collect_user_peer_senders(
    g: &HubInner,
    ids: Option<&HashSet<String>>,
    user_id: &str,
) -> Vec<mpsc::Sender<Value>> {
    let Some(ids) = ids else { return Vec::new() };
    ids.iter()
        .filter_map(|id| {
            g.peers
                .get(id)
                .filter(|p| p.user_id == user_id)
                .map(|p| p.tx.clone())
        })
        .collect()
}

fn stamp_device_id(items: &[Value], device_id: &str) -> Vec<Value> {
    items
        .iter()
        .map(|item| match item {
            Value::Object(map) => {
                let mut cloned = map.clone();
                cloned.insert("device_id".to_string(), Value::String(device_id.to_string()));
                Value::Object(cloned)
            }
            other => other.clone(),
        })
        .collect()
}

fn fan_out(targets: &[mpsc::Sender<Value>], packet: &Value) {
    for tx in targets {
        let _ = tx.try_send(packet.clone());
    }
}

fn close_connection_locked(g: &mut HubInner, cid: &str, reason: &str) {
    if let Some(conn) = g.connections.remove(cid) {
        let packet = json!({
            "type": "detached",
            "connection_id": cid,
            "reason": reason,
        });
        if let Some(host) = g.peers.get(&conn.host_peer_id) {
            let _ = host.tx.try_send(packet.clone());
        }
        if let Some(mob) = g.peers.get(&conn.mobile_peer_id) {
            let _ = mob.tx.try_send(packet);
        }
    }
}
