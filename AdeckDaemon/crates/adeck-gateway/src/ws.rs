//! Full-duplex event-driven Axum WebSocket handler for `/api/ws/{role}`.
//!
//! Zero OS-thread-per-connection and zero 50ms polling: each WebSocket splits
//! into a non-blocking write task and an event-driven `tokio::select!` read
//! loop woken immediately by network frames, session revocation, or heartbeat
//! timeout.

use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use adeck_protocol::e2ee::{
    HOST_CHALLENGE_TTL_MS, IssuedHostChallenge, decode_public_key_b64, issue_host_challenge,
    verify_host_challenge_ack,
};
use adeck_protocol::{
    ConnectionKind, HOST_HEARTBEAT_TIMEOUT_SECS, MAX_WS_MESSAGE_BYTES, is_host_platform,
    is_bot_host_frame,
};
use axum::extract::ws::{Message, WebSocket};
use axum::extract::{Path, State, WebSocketUpgrade};
use axum::http::HeaderMap;
use axum::response::IntoResponse;
use futures_util::{SinkExt, StreamExt};
use serde_json::{Value, json};
use tracing::debug;
use uuid::Uuid;

use crate::GatewayState;
use crate::hub::HubError;

struct PendingHostProof {
    device_id: String,
    capabilities: Vec<String>,
    host_public_key_b64: String,
    issued: IssuedHostChallenge,
}

fn epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

const WEB_SESSION_COOKIE: &str = "adeck_web_session";

pub async fn ws_upgrade_handler(
    ws: WebSocketUpgrade,
    Path(role): Path<String>,
    headers: HeaderMap,
    State(state): State<GatewayState>,
) -> impl IntoResponse {
    let bearer = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(ToString::to_string);
    let cookie_token = extract_cookie(&headers, WEB_SESSION_COOKIE);
    let origin = headers
        .get("origin")
        .and_then(|v| v.to_str().ok())
        .map(ToString::to_string);
    let host = headers
        .get("host")
        .and_then(|v| v.to_str().ok())
        .map(ToString::to_string);

    ws.max_message_size(MAX_WS_MESSAGE_BYTES)
        .on_upgrade(move |socket| async move {
            drive_socket(state, socket, role, bearer, cookie_token, origin, host).await;
        })
}

async fn drive_socket(
    state: GatewayState,
    socket: WebSocket,
    role: String,
    bearer: Option<String>,
    cookie_token: Option<String>,
    origin: Option<String>,
    host: Option<String>,
) {
    let (mut ws_tx, mut ws_rx) = socket.split();

    let is_host = matches!(role.as_str(), "desktop" | "host");
    if !is_host && role != "mobile" {
        let _ = send_error_and_close(&mut ws_tx, "forbidden").await;
        return;
    }

    let identity = match state
        .control
        .authenticate_ws(
            bearer.as_deref(),
            cookie_token.as_deref(),
            origin.as_deref(),
            host.as_deref(),
        )
        .await
    {
        Ok(id) => id,
        Err(err) => {
            let _ = send_error_and_close(&mut ws_tx, &err.code).await;
            return;
        }
    };

    if is_host && !is_host_platform(&identity.platform) {
        let _ = send_error_and_close(&mut ws_tx, "forbidden").await;
        return;
    }

    let (peer_id, mut out_rx, mut revoke_rx) = state.hub.add_peer(
        identity.login_id.clone(),
        identity.user_id.clone(),
        is_host,
    );

    let (pong_tx, mut pong_rx) = tokio::sync::mpsc::channel::<Vec<u8>>(4);

    // Independent async writer task draining outbound events and Ping->Pong replies with zero polling delay.
    let writer = tokio::spawn(async move {
        loop {
            tokio::select! {
                biased;
                Some(payload) = pong_rx.recv() => {
                    if ws_tx.send(Message::Pong(payload.into())).await.is_err() {
                        break;
                    }
                }
                maybe_msg = out_rx.recv() => {
                    let Some(msg) = maybe_msg else { break };
                    let Ok(text) = serde_json::to_string(&msg) else {
                        continue;
                    };
                    if ws_tx.send(Message::Text(text.into())).await.is_err() {
                        break;
                    }
                }
            }
        }
        let _ = ws_tx.close().await;
    });

    let mut device_id: Option<String> = None;
    let mut pending_proof: Option<PendingHostProof> = None;
    let mut last_seen = Instant::now();
    let mut last_persisted = Instant::now();

    loop {
        let idle_deadline = tokio::time::Instant::from_std(
            last_seen + Duration::from_secs(HOST_HEARTBEAT_TIMEOUT_SECS),
        );
        tokio::select! {
            biased;
            revoked = &mut revoke_rx => {
                let code = revoked.unwrap_or_else(|_| "session_revoked".into());
                state.hub.send_to_peer(&peer_id, json!({"type": "error", "code": code}));
                break;
            }
            _ = tokio::time::sleep_until(idle_deadline) => {
                debug!(peer_id = %peer_id, "closing idle websocket after heartbeat timeout");
                break;
            }
            incoming = ws_rx.next() => {
                let Some(frame) = incoming else {
                    break;
                };
                let text = match frame {
                    Ok(Message::Text(t)) => t,
                    Ok(Message::Close(_)) => break,
                    Ok(Message::Ping(payload)) => {
                        last_seen = Instant::now();
                        let _ = pong_tx.try_send(payload.to_vec());
                        continue;
                    }
                    Ok(Message::Pong(_)) => {
                        last_seen = Instant::now();
                        continue;
                    }
                    Ok(_) => continue,
                    Err(_) => break,
                };
                if text.len() > MAX_WS_MESSAGE_BYTES {
                    state.hub.send_to_peer(&peer_id, json!({"type": "error", "code": "invalid_frame"}));
                    break;
                }
                let Ok(message) = serde_json::from_str::<Value>(&text) else {
                    state.hub.send_to_peer(&peer_id, json!({"type": "error", "code": "invalid_frame"}));
                    break;
                };
                let Some(kind) = message
                    .get("type")
                    .and_then(Value::as_str)
                    .map(ToString::to_string)
                else {
                    state.hub.send_to_peer(&peer_id, json!({"type": "error", "code": "invalid_frame"}));
                    break;
                };

                let res = handle_frame(
                    &state,
                    &peer_id,
                    &identity.login_id,
                    &identity.user_id,
                    is_host,
                    &mut device_id,
                    &mut pending_proof,
                    &mut last_seen,
                    &mut last_persisted,
                    bearer.as_deref(),
                    cookie_token.as_deref(),
                    origin.as_deref(),
                    host.as_deref(),
                    &kind,
                    message,
                )
                .await;

                if let Err(err) = res {
                    state.hub.send_to_peer(&peer_id, json!({"type": "error", "code": err.code}));
                    if err.status == 401 || err.status == 403 {
                        break;
                    }
                }
            }
        }
    }

    state.hub.disconnect_peer(&peer_id, true, &state.splices);
    // Allow writer task to flush any final error frame before aborting.
    let _ = tokio::time::timeout(Duration::from_millis(100), writer).await;
}

#[allow(clippy::too_many_arguments)]
async fn handle_frame(
    state: &GatewayState,
    peer_id: &str,
    login_id: &str,
    user_id: &str,
    is_host: bool,
    device_id: &mut Option<String>,
    pending_proof: &mut Option<PendingHostProof>,
    last_seen: &mut Instant,
    last_persisted: &mut Instant,
    bearer: Option<&str>,
    cookie_token: Option<&str>,
    origin: Option<&str>,
    host: Option<&str>,
    kind: &str,
    message: Value,
) -> Result<(), HubError> {
    match kind {
        "hello" if is_host && device_id.is_none() && pending_proof.is_none() => {
            let Some(did) = message
                .get("device_id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty() && s.len() <= 36)
            else {
                return Err(HubError::new("forbidden", 403));
            };
            let Some(pubkey_b64) = message
                .get("host_public_key_b64")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty() && s.len() <= 64)
            else {
                return Err(HubError::new("e2ee_public_key_required", 401));
            };
            let pubkey_raw = decode_public_key_b64(pubkey_b64)
                .map_err(|_| HubError::new("invalid_e2ee_public_key", 400))?;

            let owned = state
                .control
                .verify_device_ownership(user_id, did, true, Some(login_id), Some(pubkey_b64))
                .await
                .map_err(|e| HubError::new(e.code, e.status))?;
            if !owned {
                return Err(HubError::new("forbidden", 403));
            }
            let capabilities = message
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
                .unwrap_or_default();

            let challenge_id = Uuid::new_v4().to_string();
            let issued = issue_host_challenge(
                challenge_id,
                did.to_string(),
                user_id.to_string(),
                &pubkey_raw,
                epoch_ms(),
                HOST_CHALLENGE_TTL_MS,
            )
            .map_err(|_| HubError::new("host_challenge_failed", 500))?;
            let challenge_json = serde_json::to_value(&issued.message)
                .map_err(|_| HubError::new("host_challenge_failed", 500))?;
            *pending_proof = Some(PendingHostProof {
                device_id: did.to_string(),
                capabilities,
                host_public_key_b64: pubkey_b64.to_string(),
                issued,
            });
            *last_seen = Instant::now();
            state.hub.send_to_peer(peer_id, challenge_json);
        }
        "host_challenge_ack" if is_host && device_id.is_none() => {
            let Some(pending) = pending_proof.take() else {
                return Err(HubError::new("unexpected_host_proof", 401));
            };
            let challenge_id = message
                .get("challenge_id")
                .and_then(Value::as_str)
                .unwrap_or("");
            let proof_b64 = message
                .get("proof_b64")
                .and_then(Value::as_str)
                .unwrap_or("");
            if !verify_host_challenge_ack(&pending.issued, challenge_id, proof_b64, epoch_ms()) {
                return Err(HubError::new("host_proof_failed", 401));
            }
            let has_bots = pending.capabilities.iter().any(|c| c == "bots_v1");
            let did = pending.device_id;
            state.hub.register_host(
                peer_id,
                did.clone(),
                pending.capabilities,
                Some(pending.host_public_key_b64),
                &state.splices,
            )?;
            *device_id = Some(did.clone());
            *last_seen = Instant::now();
            if has_bots && !state.control.is_standalone() {
                let control = state.control.clone();
                let uid = user_id.to_string();
                tokio::spawn(async move {
                    control.dispatch_bot_active(&uid, &did).await;
                });
            }
        }
        "ping" => {
            *last_seen = Instant::now();
            state.hub.touch_peer(peer_id);
            state.hub.send_to_peer(peer_id, json!({"type": "pong"}));
            if last_persisted.elapsed() >= Duration::from_secs(10) {
                *last_persisted = Instant::now();
                // Verify session is still active and persist last_seen asynchronously.
                let auth_check = state
                    .control
                    .authenticate_ws(bearer, cookie_token, origin, host)
                    .await;
                if let Err(err) = auth_check {
                    return Err(HubError::new(err.code, err.status));
                }
                if let Some(ref did) = *device_id {
                    let _ = state
                        .control
                        .verify_device_ownership(user_id, did, true, Some(login_id), None)
                        .await;
                }
            }
        }
        "terminals" if is_host && device_id.is_some() => {
            let Some(items) = message.get("items").and_then(Value::as_array) else {
                return Err(HubError::new("invalid_frame", 400));
            };
            if items.len() > 256 {
                return Err(HubError::new("invalid_frame", 400));
            }
            state.hub.update_terminals(peer_id, items.clone());
        }
        "agent_snapshot" if is_host && device_id.is_some() => {
            let Some(revision) = message.get("revision").and_then(Value::as_u64) else {
                return Err(HubError::new("invalid_agent_snapshot", 400));
            };
            let Some(agents) = message.get("agents").and_then(Value::as_array) else {
                return Err(HubError::new("invalid_agent_snapshot", 400));
            };
            let Some(prompts) = message.get("prompts").and_then(Value::as_array) else {
                return Err(HubError::new("invalid_agent_snapshot", 400));
            };
            let catalog = message
                .get("catalog")
                .cloned()
                .filter(Value::is_object)
                .ok_or_else(|| HubError::new("invalid_agent_snapshot", 400))?;
            if agents.len() > 256 || prompts.len() > 256 {
                return Err(HubError::new("invalid_agent_snapshot", 400));
            }
            state
                .hub
                .update_agents(peer_id, revision, agents.clone(), prompts.clone(), catalog);
        }
        "watch_devices" if !is_host => {
            let device_ids = state
                .control
                .list_user_device_ids(user_id)
                .await
                .unwrap_or_default();
            state.hub.watch_devices(peer_id, user_id, &device_ids);
        }
        "watch_terminals" if !is_host => {
            let did = required_str(&message, "device_id", 36)?;
            state.hub.watch_terminals(peer_id, user_id, did);
        }
        "watch_agents" if !is_host => {
            let did = required_str(&message, "device_id", 36)?;
            state.hub.watch_agents(peer_id, user_id, did);
        }
        "watch_bot" if !is_host => {
            let conv_id = required_str(&message, "conversation_id", 36)?;
            let did = required_str(&message, "device_id", 36)?;
            let after = message.get("after").and_then(Value::as_i64).unwrap_or(0);
            state.hub.register_bot_watcher(peer_id, conv_id);
            let replay = state
                .control
                .fetch_bot_replay(user_id, did, conv_id, after)
                .await
                .map_err(|e| HubError::new(e.code, e.status))?;
            if replay.get("resync_required").and_then(Value::as_bool) == Some(true) {
                state.hub.send_to_peer(
                    peer_id,
                    json!({
                        "type": "bot_resync_required",
                        "conversation_id": conv_id,
                        "latest_event_sequence": replay.get("latest_event_sequence").cloned().unwrap_or(json!(0)),
                    }),
                );
            } else if let Some(events) = replay.get("events").and_then(Value::as_array) {
                for ev in events {
                    state.hub.send_to_peer(
                        peer_id,
                        json!({
                            "type": "bot_event",
                            "conversation_id": conv_id,
                            "event": ev,
                        }),
                    );
                }
            }
        }
        k if is_bot_host_frame(k) && is_host && device_id.is_some() => {
            let did = device_id.as_deref().unwrap();
            if let Err(err) = state
                .control
                .forward_bot_frame(user_id, did, &message)
                .await
            {
                state
                    .hub
                    .send_to_peer(peer_id, json!({"type": "error", "code": err.code}));
            }
        }
        "connect" if !is_host => {
            let did = required_str(&message, "device_id", 36)?;
            let tid = required_str(&message, "terminal_id", 64)?;
            let mode = required_mode(&message)?;
            state.hub.connect(
                peer_id,
                user_id,
                did,
                ConnectionKind::Terminal,
                tid.to_string(),
                mode,
                &state.ice_servers,
            )?;
        }
        "connect_files" if !is_host => {
            let did = required_str(&message, "device_id", 36)?;
            let mode = required_mode(&message)?;
            state.hub.connect(
                peer_id,
                user_id,
                did,
                ConnectionKind::Files,
                String::new(),
                mode,
                &state.ice_servers,
            )?;
        }
        "connect_device" if !is_host => {
            let did = required_str(&message, "device_id", 36)?;
            let mode = optional_mode(&message)?;
            state.hub.connect(
                peer_id,
                user_id,
                did,
                ConnectionKind::Device,
                String::new(),
                mode,
                &state.ice_servers,
            )?;
        }
        _ => {
            if is_host && device_id.is_none() {
                return Err(HubError::new("host_proof_required", 401));
            }
            state.hub.route_message(peer_id, message, &state.splices)?;
        }
    }
    Ok(())
}

fn required_str<'a>(msg: &'a Value, key: &str, max_len: usize) -> Result<&'a str, HubError> {
    msg.get(key)
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty() && s.len() <= max_len)
        .ok_or_else(|| HubError::new(format!("invalid_{key}"), 400))
}

fn required_mode(msg: &Value) -> Result<String, HubError> {
    match msg.get("mode").and_then(Value::as_str) {
        Some("auto") => Ok("auto".into()),
        Some("relay") => Ok("relay".into()),
        _ => Err(HubError::new("invalid_mode", 400)),
    }
}

fn optional_mode(msg: &Value) -> Result<String, HubError> {
    match msg.get("mode") {
        None | Some(Value::Null) => Ok("auto".into()),
        Some(Value::String(mode)) if mode == "auto" || mode == "relay" => Ok(mode.clone()),
        _ => Err(HubError::new("invalid_mode", 400)),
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

async fn send_error_and_close(
    ws_tx: &mut futures_util::stream::SplitSink<WebSocket, Message>,
    code: &str,
) -> Result<(), axum::Error> {
    let text = json!({"type": "error", "code": code}).to_string();
    let _ = ws_tx.send(Message::Text(text.into())).await;
    ws_tx.close().await
}
