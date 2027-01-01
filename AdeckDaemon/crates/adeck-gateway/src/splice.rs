//! Orca-aligned dedicated opaque WebSocket Splice Relay (`/api/ws/relay/{conn_id}`).
//!
//! Security & resource invariants:
//! - One-time 256-bit tickets authenticated via constant-time comparison (never in URL query).
//! - Outer browser cookie upgrades enforce same-origin CSWSH protection.
//! - Zero payload inspection after `splice_ready`: text & binary E2EE ciphertext frames
//!   are spliced byte-for-byte between client and host.
//! - Strict admission & memory limits: `MAX_SPLICES_PER_DEVICE`, `MAX_SPLICE_FRAME_BYTES`,
//!   per-splice `SPLICE_HARD_QUEUED_BYTES`, process-wide `MAX_PROCESS_QUEUED_BYTES`
//!   (RAII guarded), and slow-consumer wedge eviction (`4429`).
//! - Instant session revocation tears down pending and active splices (`4401`).

use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use adeck_protocol::e2ee::{random_ticket_b64url, timing_safe_eq};
use adeck_protocol::{
    MAX_EARLY_E2EE_BYTES, MAX_PROCESS_QUEUED_BYTES, MAX_SPLICE_FRAME_BYTES,
    MAX_SPLICES_PER_DEVICE, SPLICE_ATTACH_DEADLINE_MS, SPLICE_CLOSE_BAD_CREDENTIAL,
    SPLICE_CLOSE_CONFLICT, SPLICE_CLOSE_HOST_OFFLINE, SPLICE_CLOSE_LIMIT_EXCEEDED,
    SPLICE_CLOSE_PEER_DROPPED, SPLICE_FIRST_FRAME_DEADLINE_MS, SPLICE_HARD_QUEUED_BYTES,
    SPLICE_HARD_QUEUED_FRAMES, SPLICE_IDLE_TIMEOUT_SECS, SPLICE_KEEPALIVE_INTERVAL_SECS,
    SPLICE_MIN_DRAIN_BYTES_PER_SEC, SPLICE_QUEUED_FRAME_OVERHEAD_BYTES, SPLICE_WEDGED_TIMEOUT_MS,
};
use axum::extract::ws::{CloseFrame, Message, WebSocket};
use axum::extract::{Path, State, WebSocketUpgrade};
use axum::http::HeaderMap;
use axum::response::IntoResponse;
use futures_util::{SinkExt, StreamExt};
use serde::Serialize;
use serde_json::{Value, json};
use tokio::sync::{mpsc, oneshot};
use tracing::debug;

use crate::GatewayState;
use crate::hub::HubError;

const WEB_SESSION_COOKIE: &str = "adeck_web_session";

#[derive(Debug, Clone, Serialize)]
pub struct SpliceStats {
    pub pending_splices: usize,
    pub active_splices: usize,
    pub queued_splice_bytes: usize,
}

#[derive(Debug, Clone)]
pub struct AllocatedSplice {
    pub conn_id: String,
    pub client_ticket: String,
    pub host_ticket: String,
    pub attach_deadline_ms: u64,
}

/// Process-wide queued byte budget shared by all active splices (Orca `ProcessQueuedByteBudget`).
#[derive(Default)]
pub struct ProcessQueuedByteBudget {
    queued: AtomicUsize,
}

impl ProcessQueuedByteBudget {
    pub fn try_reserve(self: &Arc<Self>, bytes: usize) -> Option<ByteReservation> {
        let mut current = self.queued.load(Ordering::Relaxed);
        loop {
            let next = current.checked_add(bytes)?;
            if next > MAX_PROCESS_QUEUED_BYTES {
                return None;
            }
            match self.queued.compare_exchange_weak(
                current,
                next,
                Ordering::AcqRel,
                Ordering::Relaxed,
            ) {
                Ok(_) => {
                    return Some(ByteReservation {
                        budget: Arc::clone(self),
                        bytes,
                    });
                }
                Err(actual) => current = actual,
            }
        }
    }

    pub fn current(&self) -> usize {
        self.queued.load(Ordering::Relaxed)
    }
}

pub struct ByteReservation {
    budget: Arc<ProcessQueuedByteBudget>,
    bytes: usize,
}

impl Drop for ByteReservation {
    fn drop(&mut self) {
        self.budget.queued.fetch_sub(self.bytes, Ordering::AcqRel);
    }
}

struct PerSpliceByteTracker {
    queued: AtomicUsize,
}

impl PerSpliceByteTracker {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            queued: AtomicUsize::new(0),
        })
    }

    fn try_reserve(self: &Arc<Self>, bytes: usize) -> Option<SpliceByteGuard> {
        let mut current = self.queued.load(Ordering::Relaxed);
        loop {
            let next = current.checked_add(bytes)?;
            if next > SPLICE_HARD_QUEUED_BYTES {
                return None;
            }
            match self.queued.compare_exchange_weak(
                current,
                next,
                Ordering::AcqRel,
                Ordering::Relaxed,
            ) {
                Ok(_) => {
                    return Some(SpliceByteGuard {
                        tracker: Arc::clone(self),
                        bytes,
                    });
                }
                Err(actual) => current = actual,
            }
        }
    }
}

struct SpliceByteGuard {
    tracker: Arc<PerSpliceByteTracker>,
    bytes: usize,
}

impl Drop for SpliceByteGuard {
    fn drop(&mut self) {
        self.tracker.queued.fetch_sub(self.bytes, Ordering::AcqRel);
    }
}

struct QueuedSpliceFrame {
    message: Message,
    bytes: usize,
    _global_guard: ByteReservation,
    _splice_guard: SpliceByteGuard,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SpliceRole {
    Client,
    Host,
}

struct PairedPeer {
    ws: WebSocket,
    early_e2ee_ready: Option<String>,
}

enum PendingSlotState {
    Empty,
    WaitingForHost {
        client_tx: oneshot::Sender<PairedPeer>,
        abort_tx: Option<oneshot::Sender<(u16, String)>>,
    },
    WaitingForClient {
        host_ws: WebSocket,
        early_e2ee_ready: Option<String>,
        abort_tx: Option<oneshot::Sender<(u16, String)>>,
    },
    Active {
        abort_tx: Option<oneshot::Sender<(u16, String)>>,
    },
}

struct SpliceSlot {
    device_id: String,
    user_id: String,
    client_login_id: String,
    host_login_id: String,
    client_ticket: String,
    host_ticket: String,
    client_ticket_used: bool,
    host_ticket_used: bool,
    e2ee_hello_forwarded: bool,
    attach_deadline: Instant,
    state: PendingSlotState,
}

pub struct SpliceRegistry {
    slots: Mutex<HashMap<String, SpliceSlot>>,
    budget: Arc<ProcessQueuedByteBudget>,
}

impl SpliceRegistry {
    pub fn new() -> Arc<Self> {
        Arc::new(Self {
            slots: Mutex::new(HashMap::new()),
            budget: Arc::new(ProcessQueuedByteBudget::default()),
        })
    }

    pub fn stats(&self) -> SpliceStats {
        let g = self.slots.lock().unwrap();
        let mut pending = 0usize;
        let mut active = 0usize;
        for slot in g.values() {
            if matches!(slot.state, PendingSlotState::Active { .. }) {
                active += 1;
            } else {
                pending += 1;
            }
        }
        SpliceStats {
            pending_splices: pending,
            active_splices: active,
            queued_splice_bytes: self.budget.current(),
        }
    }

    /// Allocate a dedicated splice slot with one-time client & host tickets.
    pub fn allocate(
        &self,
        conn_id: String,
        device_id: String,
        user_id: String,
        client_login_id: String,
        host_login_id: String,
        e2ee_hello_forwarded: bool,
    ) -> Result<AllocatedSplice, HubError> {
        let mut g = self.slots.lock().unwrap();
        // Sweep expired unattached slots lazily so stale tickets never consume quota.
        let now = Instant::now();
        g.retain(|_, s| {
            matches!(s.state, PendingSlotState::Active { .. }) || now <= s.attach_deadline
        });

        let device_count = g.values().filter(|s| s.device_id == device_id).count();
        if device_count >= MAX_SPLICES_PER_DEVICE {
            return Err(HubError::new("server_busy", 503));
        }
        if g.contains_key(&conn_id) {
            return Err(HubError::new("already_connected", 409));
        }

        let client_ticket = random_ticket_b64url();
        let host_ticket = random_ticket_b64url();
        let attach_deadline = now + Duration::from_millis(SPLICE_ATTACH_DEADLINE_MS);

        g.insert(
            conn_id.clone(),
            SpliceSlot {
                device_id,
                user_id,
                client_login_id,
                host_login_id,
                client_ticket: client_ticket.clone(),
                host_ticket: host_ticket.clone(),
                client_ticket_used: false,
                host_ticket_used: false,
                e2ee_hello_forwarded,
                attach_deadline,
                state: PendingSlotState::Empty,
            },
        );

        Ok(AllocatedSplice {
            conn_id,
            client_ticket,
            host_ticket,
            attach_deadline_ms: SPLICE_ATTACH_DEADLINE_MS,
        })
    }

    /// Abort and remove a splice slot when the control connection detaches or disconnects.
    pub fn abort_connection(&self, conn_id: &str, code: u16, reason: &str) {
        let slot = self.slots.lock().unwrap().remove(conn_id);
        if let Some(mut s) = slot {
            trigger_slot_abort(&mut s.state, code, reason);
        }
    }

    /// Immediately terminate all pending & active splices belonging to a revoked login/user.
    pub fn revoke_sessions(
        &self,
        login_id: Option<&str>,
        user_id: Option<&str>,
        reason: &str,
    ) -> usize {
        let mut g = self.slots.lock().unwrap();
        let matched: Vec<String> = g
            .iter()
            .filter(|(_, s)| {
                login_id.is_some_and(|lid| s.client_login_id == lid || s.host_login_id == lid)
                    || user_id.is_some_and(|uid| s.user_id == uid)
            })
            .map(|(k, _)| k.clone())
            .collect();
        let count = matched.len();
        for cid in matched {
            if let Some(mut slot) = g.remove(&cid) {
                trigger_slot_abort(&mut slot.state, SPLICE_CLOSE_BAD_CREDENTIAL, reason);
            }
        }
        count
    }

    fn remove_slot(&self, conn_id: &str) {
        self.slots.lock().unwrap().remove(conn_id);
    }
}

fn trigger_slot_abort(state: &mut PendingSlotState, code: u16, reason: &str) {
    match state {
        PendingSlotState::WaitingForHost { abort_tx, .. }
        | PendingSlotState::WaitingForClient { abort_tx, .. }
        | PendingSlotState::Active { abort_tx } => {
            if let Some(tx) = abort_tx.take() {
                let _ = tx.send((code, reason.to_string()));
            }
        }
        PendingSlotState::Empty => {}
    }
}

pub async fn splice_ws_upgrade_handler(
    ws: WebSocketUpgrade,
    Path(conn_id): Path<String>,
    headers: HeaderMap,
    State(state): State<GatewayState>,
) -> impl IntoResponse {
    // Enforce same-origin CSWSH protection when browser cookies are used.
    let origin = headers
        .get("origin")
        .and_then(|v| v.to_str().ok())
        .map(ToString::to_string);
    let host = headers
        .get("host")
        .and_then(|v| v.to_str().ok())
        .map(ToString::to_string);
    let has_cookie = extract_cookie(&headers, WEB_SESSION_COOKIE).is_some();
    let header_ticket = headers
        .get("x-adeck-relay-ticket")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);
    let header_role = headers
        .get("x-adeck-relay-role")
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);

    ws.max_message_size(MAX_SPLICE_FRAME_BYTES)
        .on_upgrade(move |socket| async move {
            drive_splice_socket(
                state,
                socket,
                conn_id,
                has_cookie,
                origin,
                host,
                header_role,
                header_ticket,
            )
            .await;
        })
}

#[allow(clippy::too_many_arguments)]
async fn drive_splice_socket(
    state: GatewayState,
    mut socket: WebSocket,
    conn_id: String,
    has_cookie: bool,
    origin: Option<String>,
    host: Option<String>,
    header_role: Option<String>,
    header_ticket: Option<String>,
) {
    if has_cookie
        && let (Some(orig), Some(h)) = (origin.as_deref(), host.as_deref())
        && !origin_matches_host(orig, h)
    {
        close_with_code(&mut socket, SPLICE_CLOSE_BAD_CREDENTIAL, "csrf_rejected").await;
        return;
    }

    // Authenticate via upgrade headers or first `splice_auth` text frame within deadline.
    let (role, ticket, early_e2ee_ready) = if let (Some(r), Some(t)) = (header_role, header_ticket)
    {
        let Some(parsed_role) = parse_role(&r) else {
            close_with_code(&mut socket, SPLICE_CLOSE_BAD_CREDENTIAL, "invalid_role").await;
            return;
        };
        (parsed_role, t, None)
    } else {
        let first_frame = tokio::time::timeout(
            Duration::from_millis(SPLICE_FIRST_FRAME_DEADLINE_MS),
            socket.next(),
        )
        .await;
        let text = match first_frame {
            Ok(Some(Ok(Message::Text(t)))) => t,
            _ => {
                close_with_code(&mut socket, SPLICE_CLOSE_BAD_CREDENTIAL, "auth_timeout").await;
                return;
            }
        };
        let Ok(val) = serde_json::from_str::<Value>(&text) else {
            close_with_code(&mut socket, SPLICE_CLOSE_BAD_CREDENTIAL, "invalid_auth").await;
            return;
        };
        if val.get("type").and_then(Value::as_str) != Some("splice_auth")
            || val.get("v").and_then(Value::as_u64) != Some(1)
        {
            close_with_code(&mut socket, SPLICE_CLOSE_BAD_CREDENTIAL, "invalid_auth").await;
            return;
        }
        let Some(role) = val.get("role").and_then(Value::as_str).and_then(parse_role) else {
            close_with_code(&mut socket, SPLICE_CLOSE_BAD_CREDENTIAL, "invalid_role").await;
            return;
        };
        let Some(ticket) = val
            .get("ticket")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty() && s.len() <= 128)
            .map(ToString::to_string)
        else {
            close_with_code(&mut socket, SPLICE_CLOSE_BAD_CREDENTIAL, "missing_ticket").await;
            return;
        };
        let early_e2ee_ready = match val.get("e2ee_ready") {
            Some(Value::String(s))
                if role == SpliceRole::Host && !s.is_empty() && s.len() <= MAX_EARLY_E2EE_BYTES =>
            {
                Some(s.clone())
            }
            Some(Value::Null) | None => None,
            _ => {
                close_with_code(&mut socket, SPLICE_CLOSE_BAD_CREDENTIAL, "invalid_e2ee_ready")
                    .await;
                return;
            }
        };
        (role, ticket, early_e2ee_ready)
    };

    // Match ticket & pair inside the SpliceRegistry lock (never held across `.await`).
    enum AttachOutcome {
        Reject(WebSocket, u16, &'static str),
        WaitForHost {
            client_ws: WebSocket,
            peer_rx: oneshot::Receiver<PairedPeer>,
            abort_rx: oneshot::Receiver<(u16, String)>,
            deadline: Instant,
            e2ee_hello_forwarded: bool,
        },
        WaitForClient {
            abort_rx: oneshot::Receiver<(u16, String)>,
            deadline: Instant,
        },
        PairNow {
            client_ws: WebSocket,
            host_ws: WebSocket,
            early_e2ee_ready: Option<String>,
            e2ee_hello_forwarded: bool,
            abort_rx: oneshot::Receiver<(u16, String)>,
        },
        HandedOffToClient,
    }

    let outcome = {
        let mut g = state.splices.slots.lock().unwrap();
        if let Some(slot) = g.get_mut(&conn_id) {
            let now = Instant::now();
            if now > slot.attach_deadline
                && !matches!(slot.state, PendingSlotState::Active { .. })
            {
                g.remove(&conn_id);
                AttachOutcome::Reject(socket, SPLICE_CLOSE_PEER_DROPPED, "attach-timeout")
            } else {
                let ticket_ok = match role {
                    SpliceRole::Client => {
                        !slot.client_ticket_used
                            && timing_safe_eq(ticket.as_bytes(), slot.client_ticket.as_bytes())
                    }
                    SpliceRole::Host => {
                        !slot.host_ticket_used
                            && timing_safe_eq(ticket.as_bytes(), slot.host_ticket.as_bytes())
                    }
                };
                if !ticket_ok {
                    let already_used = match role {
                        SpliceRole::Client => slot.client_ticket_used,
                        SpliceRole::Host => slot.host_ticket_used,
                    };
                    if already_used {
                        AttachOutcome::Reject(socket, SPLICE_CLOSE_CONFLICT, "already_attached")
                    } else {
                        AttachOutcome::Reject(socket, SPLICE_CLOSE_BAD_CREDENTIAL, "bad_ticket")
                    }
                } else {
                    match role {
                        SpliceRole::Client => slot.client_ticket_used = true,
                        SpliceRole::Host => slot.host_ticket_used = true,
                    }
                    let deadline = slot.attach_deadline;
                    let e2ee_hello_forwarded = slot.e2ee_hello_forwarded;
                    let prev_state =
                        std::mem::replace(&mut slot.state, PendingSlotState::Empty);
                    match (role, prev_state) {
                        (SpliceRole::Client, PendingSlotState::Empty) => {
                            let (peer_tx, peer_rx) = oneshot::channel();
                            let (abort_tx, abort_rx) = oneshot::channel();
                            slot.state = PendingSlotState::WaitingForHost {
                                client_tx: peer_tx,
                                abort_tx: Some(abort_tx),
                            };
                            AttachOutcome::WaitForHost {
                                client_ws: socket,
                                peer_rx,
                                abort_rx,
                                deadline,
                                e2ee_hello_forwarded,
                            }
                        }
                        (SpliceRole::Host, PendingSlotState::Empty) => {
                            let (abort_tx, abort_rx) = oneshot::channel();
                            slot.state = PendingSlotState::WaitingForClient {
                                host_ws: socket,
                                early_e2ee_ready,
                                abort_tx: Some(abort_tx),
                            };
                            AttachOutcome::WaitForClient { abort_rx, deadline }
                        }
                        (
                            SpliceRole::Host,
                            PendingSlotState::WaitingForHost {
                                client_tx,
                                abort_tx,
                            },
                        ) => {
                            // Keep client's abort_tx active while transitioning to Active.
                            slot.state = PendingSlotState::Active { abort_tx };
                            let _ = client_tx.send(PairedPeer {
                                ws: socket,
                                early_e2ee_ready,
                            });
                            AttachOutcome::HandedOffToClient
                        }
                        (
                            SpliceRole::Client,
                            PendingSlotState::WaitingForClient {
                                host_ws,
                                early_e2ee_ready: host_early_ready,
                                abort_tx: prev_abort_tx,
                            },
                        ) => {
                            // Cancel the host-waiter deadline monitor without closing host_ws.
                            drop(prev_abort_tx);
                            let (abort_tx, abort_rx) = oneshot::channel();
                            slot.state = PendingSlotState::Active {
                                abort_tx: Some(abort_tx),
                            };
                            AttachOutcome::PairNow {
                                client_ws: socket,
                                host_ws,
                                early_e2ee_ready: host_early_ready,
                                e2ee_hello_forwarded,
                                abort_rx,
                            }
                        }
                        (_, other) => {
                            slot.state = other;
                            AttachOutcome::Reject(socket, SPLICE_CLOSE_CONFLICT, "already_attached")
                        }
                    }
                }
            }
        } else {
            AttachOutcome::Reject(socket, SPLICE_CLOSE_HOST_OFFLINE, "conn_not_found")
        }
    };

    match outcome {
        AttachOutcome::Reject(mut ws, code, reason) => {
            close_with_code(&mut ws, code, reason).await;
        }
        AttachOutcome::HandedOffToClient => {}
        AttachOutcome::WaitForClient { abort_rx, deadline } => {
            wait_host_only_placeholder(state, conn_id, abort_rx, deadline).await;
        }
        AttachOutcome::WaitForHost {
            mut client_ws,
            mut peer_rx,
            mut abort_rx,
            deadline,
            e2ee_hello_forwarded,
        } => {
            let sleep = tokio::time::sleep_until(tokio::time::Instant::from_std(deadline));
            tokio::pin!(sleep);
            tokio::select! {
                biased;
                aborted = &mut abort_rx => {
                    let (code, reason) = aborted.unwrap_or((SPLICE_CLOSE_PEER_DROPPED, "aborted".into()));
                    state.splices.remove_slot(&conn_id);
                    close_with_code(&mut client_ws, code, &reason).await;
                }
                paired = &mut peer_rx => {
                    match paired {
                        Ok(peer) => {
                            run_opaque_splice(
                                state,
                                conn_id,
                                client_ws,
                                peer.ws,
                                peer.early_e2ee_ready,
                                e2ee_hello_forwarded,
                                abort_rx,
                            ).await;
                        }
                        Err(_) => {
                            state.splices.remove_slot(&conn_id);
                            close_with_code(&mut client_ws, SPLICE_CLOSE_PEER_DROPPED, "peer-dropped").await;
                        }
                    }
                }
                _ = &mut sleep => {
                    state.splices.remove_slot(&conn_id);
                    state.hub.notify_splice_closed(&conn_id, "attach-timeout");
                    close_with_code(&mut client_ws, SPLICE_CLOSE_PEER_DROPPED, "attach-timeout").await;
                }
                incoming = client_ws.next() => {
                    // Client closed before host attached (or sent premature frame before splice_ready).
                    let _ = incoming;
                    state.splices.remove_slot(&conn_id);
                    state.hub.notify_splice_closed(&conn_id, "disconnected");
                    close_with_code(&mut client_ws, SPLICE_CLOSE_PEER_DROPPED, "client-dropped").await;
                }
            }
        }
        AttachOutcome::PairNow {
            client_ws,
            host_ws,
            early_e2ee_ready,
            e2ee_hello_forwarded,
            abort_rx,
        } => {
            run_opaque_splice(
                state,
                conn_id,
                client_ws,
                host_ws,
                early_e2ee_ready,
                e2ee_hello_forwarded,
                abort_rx,
            )
            .await;
        }
    }
}

/// Monitor the attach deadline / revocation when the host connects BEFORE the client.
/// If the client attaches in time, the slot transitions to `Active` and `abort_rx` is dropped.
async fn wait_host_only_placeholder(
    state: GatewayState,
    conn_id: String,
    mut abort_rx: oneshot::Receiver<(u16, String)>,
    deadline: Instant,
) {
    let sleep = tokio::time::sleep_until(tokio::time::Instant::from_std(deadline));
    tokio::pin!(sleep);
    let reason_to_close: Option<(u16, String)> = tokio::select! {
        biased;
        aborted = &mut abort_rx => {
            // Err(_) means the client arrived and took ownership of `host_ws`.
            aborted.ok()
        }
        _ = &mut sleep => {
            Some((SPLICE_CLOSE_PEER_DROPPED, "attach-timeout".into()))
        }
    };
    if let Some((code, reason)) = reason_to_close {
        let taken = {
            let mut g = state.splices.slots.lock().unwrap();
            match g.get(&conn_id).map(|s| &s.state) {
                Some(PendingSlotState::WaitingForClient { .. }) => g.remove(&conn_id),
                _ => None,
            }
        };
        if let Some(slot) = taken
            && let PendingSlotState::WaitingForClient { mut host_ws, .. } = slot.state
        {
            state.hub.notify_splice_closed(&conn_id, &reason);
            close_with_code(&mut host_ws, code, &reason).await;
        }
    }
}

/// Pure opaque bidirectional WebSocket splice pump modeled on Orca `splice-forwarder.ts`.
async fn run_opaque_splice(
    state: GatewayState,
    conn_id: String,
    mut client_ws: WebSocket,
    mut host_ws: WebSocket,
    early_e2ee_ready: Option<String>,
    e2ee_hello_forwarded: bool,
    mut abort_rx: oneshot::Receiver<(u16, String)>,
) {
    let e2ee_ready_forwarded = early_e2ee_ready.is_some();

    let client_ready = json!({
        "type": "splice_ready",
        "v": 1,
        "conn_id": conn_id,
        "e2ee_ready_forwarded": e2ee_ready_forwarded,
    })
    .to_string();
    let host_ready = json!({
        "type": "splice_ready",
        "v": 1,
        "conn_id": conn_id,
        "e2ee_hello_forwarded": e2ee_hello_forwarded,
    })
    .to_string();

    if client_ws.send(Message::Text(client_ready.into())).await.is_err()
        || host_ws.send(Message::Text(host_ready.into())).await.is_err()
    {
        state.splices.remove_slot(&conn_id);
        state.hub.notify_splice_closed(&conn_id, "disconnected");
        let _ = client_ws.close().await;
        let _ = host_ws.close().await;
        return;
    }

    if let Some(ready_json) = early_e2ee_ready
        && client_ws
            .send(Message::Text(ready_json.into()))
            .await
            .is_err()
    {
        state.splices.remove_slot(&conn_id);
        state.hub.notify_splice_closed(&conn_id, "disconnected");
        let _ = client_ws.close().await;
        let _ = host_ws.close().await;
        return;
    }

    let (client_tx_sink, mut client_rx_stream) = client_ws.split();
    let (host_tx_sink, mut host_rx_stream) = host_ws.split();

    let (c2h_tx, c2h_rx) = mpsc::channel::<QueuedSpliceFrame>(SPLICE_HARD_QUEUED_FRAMES);
    let (h2c_tx, h2c_rx) = mpsc::channel::<QueuedSpliceFrame>(SPLICE_HARD_QUEUED_FRAMES);
    let (host_pong_tx, mut host_pong_rx) = mpsc::channel::<Vec<u8>>(4);
    let (client_pong_tx, mut client_pong_rx) = mpsc::channel::<Vec<u8>>(4);

    let c2h_bytes = PerSpliceByteTracker::new();
    let h2c_bytes = PerSpliceByteTracker::new();
    let global_budget = Arc::clone(&state.splices.budget);

    let (close_tx, mut close_rx) = mpsc::channel::<(u16, String)>(4);

    // Writer task: Client -> Host
    let c2h_writer_close = close_tx.clone();
    let mut host_sink = host_tx_sink;
    let c2h_writer = tokio::spawn(async move {
        let mut rx = c2h_rx;
        let mut ping_interval =
            tokio::time::interval(Duration::from_secs(SPLICE_KEEPALIVE_INTERVAL_SECS));
        ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        ping_interval.tick().await;
        loop {
            tokio::select! {
                biased;
                Some(pong_payload) = host_pong_rx.recv() => {
                    if host_sink.send(Message::Pong(pong_payload.into())).await.is_err() {
                        let _ = c2h_writer_close.try_send((SPLICE_CLOSE_PEER_DROPPED, "host-dropped".into()));
                        break;
                    }
                }
                maybe_frame = rx.recv() => {
                    let Some(frame) = maybe_frame else { break };
                    let deadline = wedge_deadline_for_bytes(frame.bytes);
                    match tokio::time::timeout(deadline, host_sink.send(frame.message)).await {
                        Ok(Ok(())) => {}
                        Ok(Err(_)) => {
                            let _ = c2h_writer_close.try_send((SPLICE_CLOSE_PEER_DROPPED, "host-dropped".into()));
                            break;
                        }
                        Err(_) => {
                            let _ = c2h_writer_close.try_send((SPLICE_CLOSE_LIMIT_EXCEEDED, "slow-consumer".into()));
                            break;
                        }
                    }
                }
                _ = ping_interval.tick() => {
                    if host_sink.send(Message::Ping(Default::default())).await.is_err() {
                        let _ = c2h_writer_close.try_send((SPLICE_CLOSE_PEER_DROPPED, "host-dropped".into()));
                        break;
                    }
                }
            }
        }
        host_sink
    });

    // Writer task: Host -> Client
    let h2c_writer_close = close_tx.clone();
    let mut client_sink = client_tx_sink;
    let h2c_writer = tokio::spawn(async move {
        let mut rx = h2c_rx;
        let mut ping_interval =
            tokio::time::interval(Duration::from_secs(SPLICE_KEEPALIVE_INTERVAL_SECS));
        ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        ping_interval.tick().await;
        loop {
            tokio::select! {
                biased;
                Some(pong_payload) = client_pong_rx.recv() => {
                    if client_sink.send(Message::Pong(pong_payload.into())).await.is_err() {
                        let _ = h2c_writer_close.try_send((SPLICE_CLOSE_PEER_DROPPED, "client-dropped".into()));
                        break;
                    }
                }
                maybe_frame = rx.recv() => {
                    let Some(frame) = maybe_frame else { break };
                    let deadline = wedge_deadline_for_bytes(frame.bytes);
                    match tokio::time::timeout(deadline, client_sink.send(frame.message)).await {
                        Ok(Ok(())) => {}
                        Ok(Err(_)) => {
                            let _ = h2c_writer_close.try_send((SPLICE_CLOSE_PEER_DROPPED, "client-dropped".into()));
                            break;
                        }
                        Err(_) => {
                            let _ = h2c_writer_close.try_send((SPLICE_CLOSE_LIMIT_EXCEEDED, "slow-consumer".into()));
                            break;
                        }
                    }
                }
                _ = ping_interval.tick() => {
                    if client_sink.send(Message::Ping(Default::default())).await.is_err() {
                        let _ = h2c_writer_close.try_send((SPLICE_CLOSE_PEER_DROPPED, "client-dropped".into()));
                        break;
                    }
                }
            }
        }
        client_sink
    });

    // Reader loop pumping opaque frames in both directions with idle watchdog & abort signal.
    let mut last_activity = Instant::now();
    let (close_code, close_reason) = loop {
        let idle_deadline = tokio::time::Instant::from_std(
            last_activity + Duration::from_secs(SPLICE_IDLE_TIMEOUT_SECS),
        );
        tokio::select! {
            biased;
            aborted = &mut abort_rx => {
                break aborted.unwrap_or((SPLICE_CLOSE_PEER_DROPPED, "detached".into()));
            }
            writer_closed = close_rx.recv() => {
                break writer_closed.unwrap_or((SPLICE_CLOSE_PEER_DROPPED, "peer-dropped".into()));
            }
            _ = tokio::time::sleep_until(idle_deadline) => {
                break (SPLICE_CLOSE_PEER_DROPPED, "idle-timeout".into());
            }
            incoming = client_rx_stream.next() => {
                last_activity = Instant::now();
                match forward_raw_frame(incoming, &c2h_tx, &client_pong_tx, &c2h_bytes, &global_budget) {
                    ForwardStep::Continue => {}
                    ForwardStep::Close(code, reason) => break (code, reason),
                }
            }
            incoming = host_rx_stream.next() => {
                last_activity = Instant::now();
                match forward_raw_frame(incoming, &h2c_tx, &host_pong_tx, &h2c_bytes, &global_budget) {
                    ForwardStep::Continue => {}
                    ForwardStep::Close(code, reason) => break (code, reason),
                }
            }
        }
    };

    debug!(conn_id = %conn_id, code = close_code, reason = %close_reason, "closing opaque splice");
    state.splices.remove_slot(&conn_id);
    state.hub.notify_splice_closed(&conn_id, &close_reason);

    // Drop senders so both writer tasks exit cleanly and return sinks for typed close frames.
    drop(c2h_tx);
    drop(h2c_tx);
    drop(host_pong_tx);
    drop(client_pong_tx);

    let close_frame = Message::Close(Some(CloseFrame {
        code: close_code,
        reason: close_reason.into(),
    }));
    if let Ok(Ok(mut host_sink)) =
        tokio::time::timeout(Duration::from_millis(200), c2h_writer).await
    {
        let _ = host_sink.send(close_frame.clone()).await;
        let _ = host_sink.close().await;
    }
    if let Ok(Ok(mut client_sink)) =
        tokio::time::timeout(Duration::from_millis(200), h2c_writer).await
    {
        let _ = client_sink.send(close_frame).await;
        let _ = client_sink.close().await;
    }
}

enum ForwardStep {
    Continue,
    Close(u16, String),
}

fn forward_raw_frame(
    incoming: Option<Result<Message, axum::Error>>,
    target_tx: &mpsc::Sender<QueuedSpliceFrame>,
    self_pong_tx: &mpsc::Sender<Vec<u8>>,
    per_splice_bytes: &Arc<PerSpliceByteTracker>,
    global_budget: &Arc<ProcessQueuedByteBudget>,
) -> ForwardStep {
    let Some(frame) = incoming else {
        return ForwardStep::Close(SPLICE_CLOSE_PEER_DROPPED, "peer-dropped".into());
    };
    let msg = match frame {
        Ok(m) => m,
        Err(_) => return ForwardStep::Close(SPLICE_CLOSE_PEER_DROPPED, "peer-error".into()),
    };
    let raw_bytes = match &msg {
        Message::Text(t) => t.len(),
        Message::Binary(b) => b.len(),
        Message::Ping(payload) => {
            // Because the WebSocket is split across reader and writer tasks, tungstenite's
            // auto-pong buffer would sit unflushed while the writer is idle. Explicitly
            // push a Pong onto the sender's own sink so client Ping probes receive an
            // immediate Pong even on idle splices.
            let _ = self_pong_tx.try_send(payload.to_vec());
            return ForwardStep::Continue;
        }
        Message::Pong(_) => return ForwardStep::Continue,
        Message::Close(_) => {
            return ForwardStep::Close(SPLICE_CLOSE_PEER_DROPPED, "peer-closed".into());
        }
    };
    if raw_bytes > MAX_SPLICE_FRAME_BYTES {
        return ForwardStep::Close(SPLICE_CLOSE_LIMIT_EXCEEDED, "frame-too-large".into());
    }
    let charged = raw_bytes + SPLICE_QUEUED_FRAME_OVERHEAD_BYTES;
    let Some(splice_guard) = per_splice_bytes.try_reserve(charged) else {
        return ForwardStep::Close(SPLICE_CLOSE_LIMIT_EXCEEDED, "backpressure-limit".into());
    };
    let Some(global_guard) = global_budget.try_reserve(charged) else {
        return ForwardStep::Close(SPLICE_CLOSE_LIMIT_EXCEEDED, "process-budget-limit".into());
    };
    let queued = QueuedSpliceFrame {
        message: msg,
        bytes: raw_bytes,
        _global_guard: global_guard,
        _splice_guard: splice_guard,
    };
    match target_tx.try_send(queued) {
        Ok(()) => ForwardStep::Continue,
        Err(mpsc::error::TrySendError::Full(_)) => {
            ForwardStep::Close(SPLICE_CLOSE_LIMIT_EXCEEDED, "queue-overflow".into())
        }
        Err(mpsc::error::TrySendError::Closed(_)) => {
            ForwardStep::Close(SPLICE_CLOSE_PEER_DROPPED, "peer-dropped".into())
        }
    }
}

fn wedge_deadline_for_bytes(bytes: usize) -> Duration {
    let rate_ms = ((bytes as u64).saturating_mul(1000))
        .div_ceil(SPLICE_MIN_DRAIN_BYTES_PER_SEC as u64);
    Duration::from_millis(SPLICE_WEDGED_TIMEOUT_MS.max(rate_ms))
}

fn parse_role(value: &str) -> Option<SpliceRole> {
    match value {
        "client" | "mobile" => Some(SpliceRole::Client),
        "host" | "desktop" => Some(SpliceRole::Host),
        _ => None,
    }
}

fn extract_cookie(headers: &HeaderMap, name: &str) -> Option<String> {
    let raw = headers.get("cookie")?.to_str().ok()?;
    for part in raw.split(';') {
        let trimmed = part.trim();
        if let Some((k, v)) = trimmed.split_once('=')
            && k.trim() == name
            && !v.trim().is_empty()
        {
            return Some(v.trim().to_string());
        }
    }
    None
}

fn origin_matches_host(origin: &str, host: &str) -> bool {
    let rest = origin
        .strip_prefix("https://")
        .or_else(|| origin.strip_prefix("http://"))
        .unwrap_or("");
    let origin_host = rest.split('/').next().unwrap_or("");
    !origin_host.is_empty() && origin_host.eq_ignore_ascii_case(host)
}

async fn close_with_code(socket: &mut WebSocket, code: u16, reason: &str) {
    let _ = socket
        .send(Message::Close(Some(CloseFrame {
            code,
            reason: reason.to_string().into(),
        })))
        .await;
    let _ = socket.close().await;
}
