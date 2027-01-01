//! Self-hosted HTTP control-plane endpoints mounted only in `--standalone` mode.
//!
//! Mirrors the canonical Adeck client REST contract (`/api/auth/*`, `/api/devices/*`)
//! using the embedded SQLite `StandaloneStore` and forwards all live host RPCs
//! directly through the in-process `RelayHub`.

use std::time::Duration;

use adeck_protocol::is_host_platform;
use axum::Json;
use axum::extract::{Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use serde::Deserialize;
use axum::response::{IntoResponse, Response};
use serde_json::{Value, json};
use uuid::Uuid;

use crate::GatewayState;
use crate::auth::{AuthError, AuthIdentity};
use crate::hub::HubError;
use crate::standalone::StandaloneStore;

const COMMAND_TIMEOUT: Duration = Duration::from_secs(15);
const FILE_COMMAND_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_FILE_BYTES: u64 = 1024 * 1024 * 1024;
const MAX_FILE_CHUNK_BYTES: u64 = 512 * 1024;
const MAX_FILE_LIST_ENTRIES: u64 = 1000;

fn err_response(status: u16, code: &str) -> Response {
    let sc = StatusCode::from_u16(status).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
    (sc, Json(json!({"error": {"code": code}}))).into_response()
}

fn auth_err_response(err: AuthError) -> Response {
    err_response(err.status, &err.code)
}

fn hub_err_response(err: HubError) -> Response {
    err_response(err.status, &err.code)
}

fn require_store(state: &GatewayState) -> Result<&StandaloneStore, Response> {
    state
        .control
        .standalone_store()
        .ok_or_else(|| err_response(404, "not_found"))
}

fn extract_bearer(headers: &HeaderMap) -> Option<String> {
    headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(ToString::to_string)
}

fn require_auth(state: &GatewayState, headers: &HeaderMap) -> Result<AuthIdentity, Response> {
    let store = require_store(state)?;
    let bearer = extract_bearer(headers);
    store
        .authenticate_bearer(bearer.as_deref())
        .map_err(auth_err_response)
}

fn required_string<'a>(body: &'a Value, key: &str, min_len: usize, max_len: usize) -> Result<&'a str, Response> {
    body.get(key)
        .and_then(Value::as_str)
        .filter(|s| {
            let len = s.chars().count();
            len >= min_len && len <= max_len
        })
        .ok_or_else(|| err_response(400, &format!("invalid_{key}")))
}

fn required_uuid(body: &Value, key: &str) -> Result<String, Response> {
    let raw = required_string(body, key, 1, 36)?;
    Uuid::parse_str(raw)
        .map(|u| u.to_string())
        .map_err(|_| err_response(400, &format!("invalid_{key}")))
}

fn client_rate_key(headers: &HeaderMap, action: &str) -> String {
    let ip = headers
        .get("x-forwarded-for")
        .or_else(|| headers.get("x-real-ip"))
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.split(',').next())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("local");
    format!("{action}:{ip}")
}

pub async fn api_health() -> Json<Value> {
    Json(json!({
        "data": {
            "service": "adeck-gateway",
            "mode": "standalone",
            "status": "ok",
        }
    }))
}

pub async fn auth_providers(State(state): State<GatewayState>) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    Json(json!({
        "data": {
            "mode": "standalone",
            "providers": [],
            "password_auth": true,
            "registration_enabled": store.allow_registration(),
        }
    }))
    .into_response()
}

pub async fn auth_register(
    headers: HeaderMap,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    if let Err(err) = store.check_rate_limit(&client_rate_key(&headers, "register"), 15) {
        return auth_err_response(err);
    }
    let username = match required_string(&body, "username", 1, 64) {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    let password = match required_string(&body, "password", 8, 256) {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    match store.register_user(username, password) {
        Ok(user) => (StatusCode::CREATED, Json(json!({"data": user}))).into_response(),
        Err(err) => auth_err_response(err),
    }
}

pub async fn auth_login(
    headers: HeaderMap,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    if let Err(err) = store.check_rate_limit(&client_rate_key(&headers, "login"), 25) {
        return auth_err_response(err);
    }
    let username = match required_string(&body, "username", 1, 64) {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    let password = match required_string(&body, "password", 1, 256) {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    let platform = match required_string(&body, "platform", 1, 16) {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    let device_name = match required_string(&body, "device_name", 1, 128) {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    match store.login_user(username, password, platform, device_name) {
        Ok(res) => Json(json!({"data": res})).into_response(),
        Err(err) => auth_err_response(err),
    }
}

pub async fn auth_me(headers: HeaderMap, State(state): State<GatewayState>) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    match store.get_user(&auth.user_id) {
        Ok(user) => Json(json!({
            "data": {
                "user": user,
                "auth_session_id": auth.login_id,
            }
        }))
        .into_response(),
        Err(err) => auth_err_response(err),
    }
}

pub async fn auth_identities(headers: HeaderMap, State(state): State<GatewayState>) -> Response {
    if let Err(resp) = require_auth(&state, &headers) {
        return resp;
    }
    Json(json!({
        "data": {
            "has_password": true,
            "identities": [],
        }
    }))
    .into_response()
}

#[derive(Debug, Deserialize)]
pub struct UsernameAvailabilityQuery {
    pub username: Option<String>,
}

pub async fn auth_username_availability(
    headers: HeaderMap,
    Query(query): Query<UsernameAvailabilityQuery>,
    State(state): State<GatewayState>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    let candidate = query.username.as_deref().unwrap_or("");
    match store.check_username_availability(&auth.user_id, candidate) {
        Ok(res) => Json(json!({ "data": res })).into_response(),
        Err(err) => auth_err_response(err),
    }
}

pub async fn auth_update_credentials(
    headers: HeaderMap,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if let Err(err) = store.check_rate_limit(&client_rate_key(&headers, "credentials"), 15) {
        return auth_err_response(err);
    }
    let username = match body.get("username") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.as_str()),
        Some(_) => return err_response(400, "invalid_username"),
    };
    let current_password = match body.get("current_password") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.as_str()),
        Some(_) => return err_response(401, "invalid_current_password"),
    };
    let new_password = match body.get("new_password").or_else(|| body.get("password")) {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.as_str()),
        Some(_) => return err_response(400, "invalid_password"),
    };
    match store.update_credentials(&auth.user_id, username, current_password, new_password) {
        Ok(user) => Json(json!({
            "data": {
                "user": user,
                "has_password": true,
                "identities": [],
            }
        }))
        .into_response(),
        Err(err) => auth_err_response(err),
    }
}

pub async fn auth_sessions(headers: HeaderMap, State(state): State<GatewayState>) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    match store.list_sessions(&auth.user_id, &auth.login_id) {
        Ok(items) => Json(json!({"data": items})).into_response(),
        Err(err) => auth_err_response(err),
    }
}

pub async fn auth_update_current_session(
    headers: HeaderMap,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    let raw_name = match body.get("device_name").and_then(Value::as_str) {
        Some(v) => v,
        None => return err_response(400, "invalid_device_name"),
    };
    match store.update_session_device_name(&auth.user_id, &auth.login_id, raw_name) {
        Ok(updated) => Json(json!({"data": updated})).into_response(),
        Err(err) => auth_err_response(err),
    }
}

pub async fn auth_revoke_session(
    headers: HeaderMap,
    Path(session_id): Path<String>,
    State(state): State<GatewayState>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    match store.revoke_session(&auth.user_id, &session_id) {
        Ok(true) => {
            state
                .hub
                .revoke_sessions(Some(&session_id), None, "session_revoked");
            state
                .splices
                .revoke_sessions(Some(&session_id), None, "session_revoked");
            Json(json!({"data": {"revoked": true}})).into_response()
        }
        Ok(false) => err_response(404, "not_found"),
        Err(err) => auth_err_response(err),
    }
}

pub async fn auth_logout(headers: HeaderMap, State(state): State<GatewayState>) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if let Err(err) = store.revoke_session(&auth.user_id, &auth.login_id) {
        return auth_err_response(err);
    }
    state
        .hub
        .revoke_sessions(Some(&auth.login_id), None, "session_revoked");
    state
        .splices
        .revoke_sessions(Some(&auth.login_id), None, "session_revoked");
    Json(json!({"data": {"revoked": true}})).into_response()
}

pub async fn auth_delete_account(headers: HeaderMap, State(state): State<GatewayState>) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    let revoked_sessions = match store.delete_user_account(&auth.user_id) {
        Ok(ids) => ids,
        Err(err) => return auth_err_response(err),
    };
    for session_id in &revoked_sessions {
        state
            .hub
            .revoke_sessions(Some(session_id), None, "account_disabled");
        state
            .splices
            .revoke_sessions(Some(session_id), None, "account_disabled");
    }
    Json(json!({"data": {"deleted": true}})).into_response()
}

pub async fn register_device(
    headers: HeaderMap,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if !is_host_platform(&auth.platform) {
        return err_response(403, "forbidden");
    }
    let installation_id = match required_uuid(&body, "installation_id") {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    let name = match required_string(&body, "name", 1, 128) {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    let pubkey = match body.get("e2ee_public_key") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.as_str()),
        Some(_) => return err_response(400, "invalid_e2ee_public_key"),
    };
    let supersedes_installation_id = match body.get("supersedes_installation_id") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) => match uuid::Uuid::parse_str(s.trim()) {
            Ok(parsed) => {
                let canonical = parsed.to_string();
                if canonical == installation_id {
                    None
                } else {
                    Some(canonical)
                }
            }
            Err(_) => return err_response(400, "invalid_supersedes_installation_id"),
        },
        Some(_) => return err_response(400, "invalid_supersedes_installation_id"),
    };
    match store.register_device(&auth.user_id, &installation_id, name, pubkey) {
        Ok(dev) => {
            if let Some(old_install) = supersedes_installation_id
                && let Ok(Some(old_dev)) =
                    store.get_device_by_installation_id(&auth.user_id, &old_install)
                && old_dev.id != dev.id
            {
                let statuses = state
                    .hub
                    .batch_device_status(&auth.user_id, std::slice::from_ref(&old_dev.id));
                let is_online = statuses.first().is_some_and(|s| s.online);
                if !is_online {
                    let _ = store.delete_device(&auth.user_id, &old_dev.id);
                }
            }
            Json(json!({"data": dev.serialize_json(None)})).into_response()
        }
        Err(err) => auth_err_response(err),
    }
}

pub async fn delete_device(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    State(state): State<GatewayState>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    let device = match store.get_device_for_user(&auth.user_id, &device_id) {
        Ok(d) => d,
        Err(err) => return auth_err_response(err),
    };
    let statuses = state
        .hub
        .batch_device_status(&auth.user_id, std::slice::from_ref(&device.id));
    if statuses.first().is_some_and(|s| s.online) {
        return err_response(409, "device_online");
    }
    match store.delete_device(&auth.user_id, &device.id) {
        Ok(()) => Json(json!({"data": {"deleted": true, "id": device.id}})).into_response(),
        Err(err) => auth_err_response(err),
    }
}

pub async fn update_device(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    let label = match body.get("label") {
        None => return err_response(400, "invalid_label"),
        Some(Value::Null) => None,
        Some(Value::String(s)) => Some(s.as_str()),
        Some(_) => return err_response(400, "invalid_label"),
    };
    match store.update_device_label(&auth.user_id, &device_id, label) {
        Ok(dev) => {
            state.hub.publish_device_updated(
                &auth.user_id,
                &dev.id,
                dev.display_name(),
                &dev.name,
                dev.label.as_deref(),
            );
            Json(json!({"data": dev.serialize_json(None)})).into_response()
        }
        Err(err) => auth_err_response(err),
    }
}

pub async fn list_devices(headers: HeaderMap, State(state): State<GatewayState>) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    let devices = match store.list_devices(&auth.user_id) {
        Ok(d) => d,
        Err(err) => return auth_err_response(err),
    };
    let ids: Vec<String> = devices.iter().map(|d| d.id.clone()).collect();
    let statuses = state.hub.batch_device_status(&auth.user_id, &ids);
    let status_map: std::collections::HashMap<String, (bool, usize)> = statuses
        .into_iter()
        .map(|s| (s.device_id, (s.online, s.terminal_count)))
        .collect();
    let serialized: Vec<Value> = devices
        .iter()
        .map(|d| {
            let live = status_map.get(&d.id).copied().unwrap_or((false, 0));
            d.serialize_json(Some(live))
        })
        .collect();
    Json(json!({"data": serialized})).into_response()
}

pub async fn device_terminals(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    State(state): State<GatewayState>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if let Err(err) = store.get_device_for_user(&auth.user_id, &device_id) {
        return auth_err_response(err);
    }
    match state.hub.device_terminals(&auth.user_id, &device_id) {
        Ok(items) => Json(json!({"data": items})).into_response(),
        Err(err) => hub_err_response(err),
    }
}

pub async fn create_terminal(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if let Err(err) = store.get_device_for_user(&auth.user_id, &device_id) {
        return auth_err_response(err);
    }
    let operation_id = match required_uuid(&body, "operation_id") {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    run_terminal_command(&state, &auth.user_id, &device_id, "create", &operation_id, None).await
}

pub async fn close_terminal(
    headers: HeaderMap,
    Path((device_id, terminal_id)): Path<(String, String)>,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if let Err(err) = store.get_device_for_user(&auth.user_id, &device_id) {
        return auth_err_response(err);
    }
    let operation_id = match required_uuid(&body, "operation_id") {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    run_terminal_command(
        &state,
        &auth.user_id,
        &device_id,
        "close",
        &operation_id,
        Some(&terminal_id),
    )
    .await
}

async fn run_terminal_command(
    state: &GatewayState,
    user_id: &str,
    device_id: &str,
    operation: &str,
    operation_id: &str,
    terminal_id: Option<&str>,
) -> Response {
    let req_id = Uuid::new_v4().to_string();
    let packet = json!({
        "type": "command",
        "request_id": req_id,
        "operation_id": operation_id,
        "operation": operation,
        "terminal_id": terminal_id,
    });
    match state
        .hub
        .send_host_rpc(
            user_id,
            device_id,
            req_id,
            "command_result".into(),
            packet,
            COMMAND_TIMEOUT,
        )
        .await
    {
        Ok(result) => {
            if let Some(code) = result.get("error").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                let status = if matches!(
                    code,
                    "device_offline" | "terminal_ended" | "terminal_unavailable" | "remote_access_disabled"
                ) {
                    409
                } else {
                    502
                };
                return err_response(status, code);
            }
            Json(json!({"data": result.get("data").cloned().unwrap_or_else(|| json!({}))}))
                .into_response()
        }
        Err(err) => hub_err_response(err),
    }
}

pub async fn directories(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if let Err(err) = store.get_device_for_user(&auth.user_id, &device_id) {
        return auth_err_response(err);
    }
    let path = match body.get("path") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if !s.is_empty() && s.len() <= 4096 && !s.contains('\0') => {
            Some(s.as_str())
        }
        Some(_) => return err_response(400, "invalid_directory_path"),
    };
    let include_hidden = match body.get("include_hidden") {
        None => false,
        Some(Value::Bool(b)) => *b,
        Some(_) => return err_response(400, "invalid_include_hidden"),
    };
    let req_id = Uuid::new_v4().to_string();
    let packet = json!({
        "type": "directory_command",
        "command_id": req_id,
        "path": path,
        "include_hidden": include_hidden,
    });
    match state
        .hub
        .send_host_rpc(
            &auth.user_id,
            &device_id,
            req_id,
            "directory_result".into(),
            packet,
            COMMAND_TIMEOUT,
        )
        .await
    {
        Ok(result) => {
            if result.get("ok").and_then(Value::as_bool) != Some(true) {
                let code = result
                    .get("error")
                    .and_then(Value::as_str)
                    .unwrap_or("directory_failed");
                let status = match code {
                    "invalid_directory_path" => 400,
                    "directory_unreadable" => 403,
                    "directory_not_found" => 404,
                    "device_offline" | "remote_access_disabled" => 409,
                    _ => 502,
                };
                return err_response(status, code);
            }
            Json(json!({"data": result.get("listing").cloned().unwrap_or_else(|| json!({}))}))
                .into_response()
        }
        Err(err) => hub_err_response(err),
    }
}

fn file_error_status(code: &str) -> u16 {
    match code {
        "invalid_file_path" | "invalid_file_range" => 400,
        "file_unreadable" => 403,
        "file_not_found" => 404,
        "device_offline" | "remote_access_disabled" | "is_directory" => 409,
        "file_too_large" => 413,
        _ => 502,
    }
}

pub async fn list_files(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if let Err(err) = store.get_device_for_user(&auth.user_id, &device_id) {
        return auth_err_response(err);
    }
    let path = match body.get("path") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if !s.is_empty() && s.len() <= 4096 && !s.contains('\0') => {
            Some(s.as_str())
        }
        Some(_) => return err_response(400, "invalid_file_path"),
    };
    let include_hidden = match body.get("include_hidden") {
        None => false,
        Some(Value::Bool(b)) => *b,
        Some(_) => return err_response(400, "invalid_include_hidden"),
    };
    let offset = match body.get("offset") {
        None => 0u64,
        Some(v) if v.is_u64() => v.as_u64().unwrap(),
        Some(_) => return err_response(400, "invalid_file_range"),
    };
    let limit = match body.get("limit") {
        None => 200u64,
        Some(v) if v.as_u64().is_some_and(|n| (1..=MAX_FILE_LIST_ENTRIES).contains(&n)) => {
            v.as_u64().unwrap()
        }
        Some(_) => return err_response(400, "invalid_file_range"),
    };
    let req_id = Uuid::new_v4().to_string();
    let packet = json!({
        "type": "file_list_command",
        "command_id": req_id,
        "path": path,
        "include_hidden": include_hidden,
        "offset": offset,
        "limit": limit,
    });
    match state
        .hub
        .send_host_rpc(
            &auth.user_id,
            &device_id,
            req_id,
            "file_list_result".into(),
            packet,
            FILE_COMMAND_TIMEOUT,
        )
        .await
    {
        Ok(result) => {
            if result.get("ok").and_then(Value::as_bool) != Some(true) {
                let code = result
                    .get("error")
                    .and_then(Value::as_str)
                    .unwrap_or("file_list_failed");
                return err_response(file_error_status(code), code);
            }
            Json(json!({"data": result.get("listing").cloned().unwrap_or_else(|| json!({}))}))
                .into_response()
        }
        Err(err) => hub_err_response(err),
    }
}

pub async fn stat_file(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if let Err(err) = store.get_device_for_user(&auth.user_id, &device_id) {
        return auth_err_response(err);
    }
    let Some(path) = body
        .get("path")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty() && s.len() <= 4096 && s.starts_with('/') && !s.contains('\0'))
    else {
        return err_response(400, "invalid_file_path");
    };
    let req_id = Uuid::new_v4().to_string();
    let packet = json!({
        "type": "file_stat_command",
        "command_id": req_id,
        "path": path,
    });
    match state
        .hub
        .send_host_rpc(
            &auth.user_id,
            &device_id,
            req_id,
            "file_stat_result".into(),
            packet,
            FILE_COMMAND_TIMEOUT,
        )
        .await
    {
        Ok(result) => {
            if result.get("ok").and_then(Value::as_bool) != Some(true) {
                let code = result
                    .get("error")
                    .and_then(Value::as_str)
                    .unwrap_or("file_stat_failed");
                return err_response(file_error_status(code), code);
            }
            Json(json!({"data": result.get("stat").cloned().unwrap_or_else(|| json!({}))}))
                .into_response()
        }
        Err(err) => hub_err_response(err),
    }
}

pub async fn read_file_chunk(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if let Err(err) = store.get_device_for_user(&auth.user_id, &device_id) {
        return auth_err_response(err);
    }
    let Some(path) = body
        .get("path")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty() && s.len() <= 4096 && s.starts_with('/') && !s.contains('\0'))
    else {
        return err_response(400, "invalid_file_path");
    };
    let offset = match body.get("offset") {
        None => 0u64,
        Some(v) if v.as_u64().is_some_and(|n| n <= MAX_FILE_BYTES) => v.as_u64().unwrap(),
        Some(_) => return err_response(400, "invalid_file_range"),
    };
    let length = match body.get("length") {
        None => MAX_FILE_CHUNK_BYTES,
        Some(v) if v.as_u64().is_some_and(|n| (1..=MAX_FILE_CHUNK_BYTES).contains(&n)) => {
            v.as_u64().unwrap()
        }
        Some(_) => return err_response(400, "invalid_file_range"),
    };
    let compress = match body.get("compress") {
        None => true,
        Some(Value::Bool(b)) => *b,
        Some(_) => return err_response(400, "invalid_request"),
    };
    let req_id = Uuid::new_v4().to_string();
    let packet = json!({
        "type": "file_chunk_command",
        "command_id": req_id,
        "path": path,
        "offset": offset,
        "length": length,
        "compress": compress,
    });
    match state
        .hub
        .send_host_rpc(
            &auth.user_id,
            &device_id,
            req_id,
            "file_chunk_result".into(),
            packet,
            FILE_COMMAND_TIMEOUT,
        )
        .await
    {
        Ok(result) => {
            if result.get("ok").and_then(Value::as_bool) != Some(true) {
                let code = result
                    .get("error")
                    .and_then(Value::as_str)
                    .unwrap_or("file_chunk_failed");
                return err_response(file_error_status(code), code);
            }
            Json(json!({"data": result.get("chunk").cloned().unwrap_or_else(|| json!({}))}))
                .into_response()
        }
        Err(err) => hub_err_response(err),
    }
}

pub async fn agent_sessions(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if let Err(err) = store.get_device_for_user(&auth.user_id, &device_id) {
        return auth_err_response(err);
    }
    let agent_id = match required_string(&body, "agent_id", 1, 256) {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    let cwd = match required_string(&body, "cwd", 1, 4096) {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    let limit = match body.get("limit") {
        None => 30u64,
        Some(v) if v.as_u64().is_some_and(|n| (1..=50).contains(&n)) => v.as_u64().unwrap(),
        Some(_) => return err_response(400, "invalid_session_limit"),
    };
    let req_id = Uuid::new_v4().to_string();
    let packet = json!({
        "type": "agent_sessions_command",
        "command_id": req_id,
        "agent_id": agent_id,
        "cwd": cwd,
        "limit": limit,
    });
    match state
        .hub
        .send_host_rpc(
            &auth.user_id,
            &device_id,
            req_id,
            "agent_sessions_result".into(),
            packet,
            COMMAND_TIMEOUT,
        )
        .await
    {
        Ok(result) => {
            if result.get("ok").and_then(Value::as_bool) != Some(true) {
                let code = result
                    .get("error")
                    .and_then(Value::as_str)
                    .unwrap_or("agent_sessions_failed");
                let status = match code {
                    "invalid_agent" | "invalid_directory_path" => 400,
                    "device_offline" | "remote_access_disabled" => 409,
                    _ => 502,
                };
                return err_response(status, code);
            }
            Json(json!({"data": result.get("sessions").cloned().unwrap_or_else(|| json!([]))}))
                .into_response()
        }
        Err(err) => hub_err_response(err),
    }
}

pub async fn agent_detail(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if let Err(err) = store.get_device_for_user(&auth.user_id, &device_id) {
        return auth_err_response(err);
    }
    let session_id = match required_string(&body, "session_id", 1, 512) {
        Ok(v) if !v.contains('\0') => v,
        _ => return err_response(400, "invalid_request"),
    };
    let terminal_id = match body.get("terminal_id") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if s.len() <= 128 && !s.contains('\0') => Some(s.as_str()),
        Some(_) => return err_response(400, "invalid_request"),
    };
    let source = match body.get("source") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if s.len() <= 64 && !s.contains('\0') => Some(s.as_str()),
        Some(_) => return err_response(400, "invalid_request"),
    };
    let cwd = match body.get("cwd") {
        None | Some(Value::Null) => None,
        Some(Value::String(s)) if !s.is_empty() && s.len() <= 4096 && !s.contains('\0') => {
            Some(s.as_str())
        }
        Some(_) => return err_response(400, "invalid_directory_path"),
    };
    let max_turns = match body.get("max_turns") {
        None => 20u64,
        Some(v) if v.as_u64().is_some_and(|n| (1..=50).contains(&n)) => v.as_u64().unwrap(),
        Some(_) => return err_response(400, "invalid_request"),
    };
    let before_turn_index = match body.get("before_turn_index") {
        None | Some(Value::Null) => None,
        Some(v) if v.as_u64().is_some() => v.as_u64(),
        Some(_) => return err_response(400, "invalid_request"),
    };
    let req_id = Uuid::new_v4().to_string();
    let mut packet = json!({
        "type": "agent_detail_command",
        "command_id": req_id,
        "session_id": session_id,
        "terminal_id": terminal_id,
        "source": source,
        "cwd": cwd,
        "max_turns": max_turns,
    });
    if let Some(before) = before_turn_index {
        packet["before_turn_index"] = json!(before);
    }
    match state
        .hub
        .send_host_rpc(
            &auth.user_id,
            &device_id,
            req_id,
            "agent_detail_result".into(),
            packet,
            FILE_COMMAND_TIMEOUT,
        )
        .await
    {
        Ok(result) => {
            if result.get("ok").and_then(Value::as_bool) != Some(true) {
                let code = result
                    .get("error")
                    .and_then(Value::as_str)
                    .unwrap_or("agent_detail_failed");
                let status = match code {
                    "invalid_request" => 400,
                    "not_found" => 404,
                    "device_offline" | "remote_access_disabled" => 409,
                    _ => 502,
                };
                return err_response(status, code);
            }
            Json(json!({"data": result.get("detail").cloned().unwrap_or_else(|| json!({}))}))
                .into_response()
        }
        Err(err) => hub_err_response(err),
    }
}

pub async fn agent_actions(
    headers: HeaderMap,
    Path(device_id): Path<String>,
    State(state): State<GatewayState>,
    Json(body): Json<Value>,
) -> Response {
    let store = match require_store(&state) {
        Ok(s) => s,
        Err(resp) => return resp,
    };
    let auth = match require_auth(&state, &headers) {
        Ok(a) => a,
        Err(resp) => return resp,
    };
    if let Err(err) = store.get_device_for_user(&auth.user_id, &device_id) {
        return auth_err_response(err);
    }
    let operation_id = match required_uuid(&body, "operation_id") {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    let action = match required_string(&body, "action", 1, 32) {
        Ok(v) => v,
        Err(resp) => return resp,
    };
    if !matches!(
        action,
        "send_message"
            | "interrupt"
            | "close_session"
            | "switch_permission_mode"
            | "resolve_prompt"
            | "launch"
            | "upsert_quick_command"
            | "delete_quick_command"
    ) {
        return err_response(400, "invalid_agent_action");
    }

    let mut payload = body.as_object().cloned().unwrap_or_default();
    payload.remove("operation_id");
    payload.remove("action");

    let req_id = Uuid::new_v4().to_string();
    let packet = json!({
        "type": "agent_command",
        "request_id": req_id,
        "operation_id": operation_id,
        "action": action,
        "payload": Value::Object(payload),
    });
    match state
        .hub
        .send_host_rpc(
            &auth.user_id,
            &device_id,
            req_id,
            "agent_command_result".into(),
            packet,
            COMMAND_TIMEOUT,
        )
        .await
    {
        Ok(result) => {
            if let Some(code) = result.get("error").and_then(Value::as_str).filter(|s| !s.is_empty()) {
                let status = if matches!(
                    code,
                    "device_offline"
                        | "remote_access_disabled"
                        | "agent_target_changed"
                        | "agent_input_rejected"
                ) {
                    409
                } else {
                    400
                };
                return err_response(status, code);
            }
            let data = result.get("data").and_then(Value::as_object);
            if data.and_then(|d| d.get("accepted")).and_then(Value::as_bool) != Some(true) {
                return err_response(502, "invalid_agent_result");
            }
            let delivery = data
                .and_then(|d| d.get("delivery"))
                .and_then(Value::as_str)
                .unwrap_or("accepted");
            Json(json!({"data": {"accepted": true, "delivery": delivery}})).into_response()
        }
        Err(err) => hub_err_response(err),
    }
}
