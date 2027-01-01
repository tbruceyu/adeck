//! Internal loopback control-plane endpoints used in upstream mode to query
//! live host presence, forward synchronous REST RPCs to async WebSocket hosts,
//! publish updates, and instantaneously revoke sessions.

use std::time::Duration;

use axum::extract::{Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

use crate::GatewayState;
use crate::hub::HubError;

fn check_secret(headers: &HeaderMap, expected: &str) -> Result<(), Response> {
    if expected.is_empty() {
        return Ok(());
    }
    let provided = headers
        .get("x-adeck-gateway-secret")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    if provided == expected {
        Ok(())
    } else {
        Err((
            StatusCode::UNAUTHORIZED,
            Json(json!({"error": {"code": "unauthorized"}})),
        )
            .into_response())
    }
}

fn hub_err_response(err: HubError) -> Response {
    let status = StatusCode::from_u16(err.status).unwrap_or(StatusCode::BAD_GATEWAY);
    (status, Json(json!({"error": {"code": err.code}}))).into_response()
}

pub async fn health(State(state): State<GatewayState>) -> Json<Value> {
    let stats = state.hub.stats();
    let splice_stats = state.splices.stats();
    let mode = if state.control.is_standalone() {
        "standalone"
    } else {
        "upstream"
    };
    Json(json!({
        "service": "adeck-gateway",
        "mode": mode,
        "status": "ok",
        "stats": stats,
        "splices": splice_stats,
    }))
}

#[derive(Deserialize)]
pub struct BatchStatusBody {
    user_id: String,
    device_ids: Vec<String>,
}

pub async fn status_batch(
    headers: HeaderMap,
    State(state): State<GatewayState>,
    Json(body): Json<BatchStatusBody>,
) -> Response {
    if let Err(resp) = check_secret(&headers, &state.internal_secret) {
        return resp;
    }
    let items = state.hub.batch_device_status(&body.user_id, &body.device_ids);
    Json(json!({"data": items})).into_response()
}

#[derive(Deserialize)]
pub struct UserQuery {
    user_id: String,
}

pub async fn device_terminals(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    Query(q): Query<UserQuery>,
    State(state): State<GatewayState>,
) -> Response {
    if let Err(resp) = check_secret(&headers, &state.internal_secret) {
        return resp;
    }
    match state.hub.device_terminals(&q.user_id, &device_id) {
        Ok(items) => Json(json!({"data": items})).into_response(),
        Err(err) => hub_err_response(err),
    }
}

#[derive(Deserialize)]
pub struct HostRpcBody {
    user_id: String,
    request_id: Option<String>,
    expected_result_type: String,
    packet: Value,
    #[serde(default = "default_timeout_secs")]
    timeout_secs: u64,
}

fn default_timeout_secs() -> u64 {
    15
}

pub async fn host_rpc(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    State(state): State<GatewayState>,
    Json(mut body): Json<HostRpcBody>,
) -> Response {
    if let Err(resp) = check_secret(&headers, &state.internal_secret) {
        return resp;
    }
    let id_key = if matches!(
        body.expected_result_type.as_str(),
        "command_result" | "agent_command_result"
    ) {
        "request_id"
    } else {
        "command_id"
    };
    let req_id = body
        .request_id
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| Uuid::new_v4().to_string());
    if let Some(obj) = body.packet.as_object_mut() {
        obj.insert(id_key.to_string(), Value::String(req_id.clone()));
    }
    let timeout = Duration::from_secs(body.timeout_secs.clamp(1, 30));
    match state
        .hub
        .send_host_rpc(
            &body.user_id,
            &device_id,
            req_id,
            body.expected_result_type,
            body.packet,
            timeout,
        )
        .await
    {
        Ok(reply) => Json(json!({"data": reply})).into_response(),
        Err(err) => hub_err_response(err),
    }
}

#[derive(Deserialize)]
pub struct PublishDeviceUpdatedBody {
    user_id: String,
    device_id: String,
    name: String,
    host_name: String,
    label: Option<String>,
}

pub async fn publish_device_updated(
    headers: HeaderMap,
    State(state): State<GatewayState>,
    Json(body): Json<PublishDeviceUpdatedBody>,
) -> Response {
    if let Err(resp) = check_secret(&headers, &state.internal_secret) {
        return resp;
    }
    state.hub.publish_device_updated(
        &body.user_id,
        &body.device_id,
        &body.name,
        &body.host_name,
        body.label.as_deref(),
    );
    Json(json!({"data": {"ok": true}})).into_response()
}

#[derive(Deserialize)]
pub struct PublishBotEventBody {
    conversation_id: String,
    event: Value,
}

pub async fn publish_bot_event(
    headers: HeaderMap,
    State(state): State<GatewayState>,
    Json(body): Json<PublishBotEventBody>,
) -> Response {
    if let Err(resp) = check_secret(&headers, &state.internal_secret) {
        return resp;
    }
    state
        .hub
        .publish_bot_event(&body.conversation_id, body.event);
    Json(json!({"data": {"ok": true}})).into_response()
}

#[derive(Deserialize)]
pub struct SendBotHostBody {
    user_id: String,
    device_id: String,
    packet: Value,
}

pub async fn send_bot_host(
    headers: HeaderMap,
    State(state): State<GatewayState>,
    Json(body): Json<SendBotHostBody>,
) -> Response {
    if let Err(resp) = check_secret(&headers, &state.internal_secret) {
        return resp;
    }
    let delivered = state
        .hub
        .send_bot_host(&body.user_id, &body.device_id, body.packet);
    Json(json!({"data": {"delivered": delivered}})).into_response()
}

#[derive(Deserialize)]
pub struct RevokeSessionBody {
    login_id: Option<String>,
    user_id: Option<String>,
    #[serde(default = "default_revoke_reason")]
    reason: String,
}

fn default_revoke_reason() -> String {
    "session_revoked".into()
}

pub async fn revoke_session(
    headers: HeaderMap,
    State(state): State<GatewayState>,
    Json(body): Json<RevokeSessionBody>,
) -> Response {
    if let Err(resp) = check_secret(&headers, &state.internal_secret) {
        return resp;
    }
    let revoked_peers = state.hub.revoke_sessions(
        body.login_id.as_deref(),
        body.user_id.as_deref(),
        &body.reason,
    );
    let revoked_splices = state.splices.revoke_sessions(
        body.login_id.as_deref(),
        body.user_id.as_deref(),
        &body.reason,
    );
    Json(json!({"data": {"revoked": revoked_peers, "revoked_splices": revoked_splices}}))
        .into_response()
}
