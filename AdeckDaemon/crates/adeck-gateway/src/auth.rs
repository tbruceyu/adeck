//! Gateway control-plane backend abstraction.
//!
//! Supports two runtime modes behind a single unified interface:
//! - `ControlPlane::Upstream`: delegates auth, device ownership, and Bot
//!   persistence to an upstream HTTP API server (`UPSTREAM_API_URL`).
//! - `ControlPlane::Standalone`: self-hosted single-binary mode backed by an
//!   embedded SQLite store (`StandaloneStore`) with zero external dependencies.

use std::sync::Arc;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::standalone::StandaloneStore;

#[derive(Debug, Clone)]
pub struct AuthError {
    pub status: u16,
    pub code: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AuthIdentity {
    pub login_id: String,
    pub user_id: String,
    pub platform: String,
}

#[derive(Clone)]
pub enum ControlPlane {
    Upstream(UpstreamClient),
    Standalone(Arc<StandaloneStore>),
}

impl ControlPlane {
    pub fn is_standalone(&self) -> bool {
        matches!(self, Self::Standalone(_))
    }

    pub fn standalone_store(&self) -> Option<&StandaloneStore> {
        match self {
            Self::Standalone(store) => Some(store.as_ref()),
            Self::Upstream(_) => None,
        }
    }

    pub async fn authenticate_ws(
        &self,
        bearer: Option<&str>,
        cookie_token: Option<&str>,
        origin: Option<&str>,
        host: Option<&str>,
    ) -> Result<AuthIdentity, AuthError> {
        match self {
            Self::Upstream(client) => {
                client
                    .authenticate_ws(bearer, cookie_token, origin, host)
                    .await
            }
            Self::Standalone(store) => store.authenticate_bearer(bearer),
        }
    }

    pub async fn verify_device_ownership(
        &self,
        user_id: &str,
        device_id: &str,
        touch: bool,
        login_id: Option<&str>,
        e2ee_public_key: Option<&str>,
    ) -> Result<bool, AuthError> {
        match self {
            Self::Upstream(client) => {
                client
                    .verify_device_ownership(user_id, device_id, touch, login_id, e2ee_public_key)
                    .await
            }
            Self::Standalone(store) => {
                store.verify_device_ownership(user_id, device_id, touch, login_id, e2ee_public_key)
            }
        }
    }

    pub async fn list_user_device_ids(&self, user_id: &str) -> Result<Vec<String>, AuthError> {
        match self {
            Self::Upstream(client) => client.list_user_device_ids(user_id).await,
            Self::Standalone(store) => store.list_user_device_ids(user_id),
        }
    }

    pub async fn dispatch_bot_active(&self, user_id: &str, device_id: &str) {
        if let Self::Upstream(client) = self {
            client.dispatch_bot_active(user_id, device_id).await;
        }
    }

    pub async fn forward_bot_frame(
        &self,
        user_id: &str,
        device_id: &str,
        frame: &Value,
    ) -> Result<Value, AuthError> {
        match self {
            Self::Upstream(client) => client.forward_bot_frame(user_id, device_id, frame).await,
            Self::Standalone(_) => Err(AuthError {
                status: 400,
                code: "bot_unsupported".into(),
            }),
        }
    }

    pub async fn fetch_bot_replay(
        &self,
        user_id: &str,
        device_id: &str,
        conversation_id: &str,
        after: i64,
    ) -> Result<Value, AuthError> {
        match self {
            Self::Upstream(client) => {
                client
                    .fetch_bot_replay(user_id, device_id, conversation_id, after)
                    .await
            }
            Self::Standalone(_) => Ok(json!({
                "events": [],
                "resync_required": false,
            })),
        }
    }
}

#[derive(Debug, Clone)]
pub struct UpstreamClient {
    base_url: String,
    secret: String,
    http: reqwest::Client,
}

impl UpstreamClient {
    pub fn new(base_url: String, secret: String) -> Self {
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(10))
            .pool_idle_timeout(Duration::from_secs(60))
            .build()
            .expect("failed to build upstream HTTP client");
        Self {
            base_url: base_url.trim_end_matches('/').to_string(),
            secret,
            http,
        }
    }

    pub async fn authenticate_ws(
        &self,
        bearer: Option<&str>,
        cookie_token: Option<&str>,
        origin: Option<&str>,
        host: Option<&str>,
    ) -> Result<AuthIdentity, AuthError> {
        let payload = json!({
            "bearer": bearer,
            "cookie_token": cookie_token,
            "origin": origin,
            "host": host,
        });
        let data = self.post_json("/api/internal/gateway/auth", &payload).await?;
        serde_json::from_value(data).map_err(|_| AuthError {
            status: 502,
            code: "invalid_auth_response".into(),
        })
    }

    pub async fn verify_device_ownership(
        &self,
        user_id: &str,
        device_id: &str,
        touch: bool,
        login_id: Option<&str>,
        e2ee_public_key: Option<&str>,
    ) -> Result<bool, AuthError> {
        let payload = json!({
            "user_id": user_id,
            "device_id": device_id,
            "touch": touch,
            "login_id": login_id,
            "e2ee_public_key": e2ee_public_key,
        });
        let data = self
            .post_json("/api/internal/gateway/device-ownership", &payload)
            .await?;
        Ok(data.get("owned").and_then(Value::as_bool).unwrap_or(false))
    }

    pub async fn list_user_device_ids(&self, user_id: &str) -> Result<Vec<String>, AuthError> {
        let data = self
            .post_json(
                "/api/internal/gateway/user-devices",
                &json!({"user_id": user_id}),
            )
            .await?;
        Ok(data
            .get("device_ids")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(Value::as_str)
                    .map(ToString::to_string)
                    .collect()
            })
            .unwrap_or_default())
    }

    pub async fn dispatch_bot_active(&self, user_id: &str, device_id: &str) {
        let _ = self
            .post_json(
                "/api/internal/gateway/bot-dispatch",
                &json!({"user_id": user_id, "device_id": device_id}),
            )
            .await;
    }

    pub async fn forward_bot_frame(
        &self,
        user_id: &str,
        device_id: &str,
        frame: &Value,
    ) -> Result<Value, AuthError> {
        self.post_json(
            "/api/internal/gateway/bot-frame",
            &json!({
                "user_id": user_id,
                "device_id": device_id,
                "frame": frame,
            }),
        )
        .await
    }

    pub async fn fetch_bot_replay(
        &self,
        user_id: &str,
        device_id: &str,
        conversation_id: &str,
        after: i64,
    ) -> Result<Value, AuthError> {
        self.post_json(
            "/api/internal/gateway/bot-replay",
            &json!({
                "user_id": user_id,
                "device_id": device_id,
                "conversation_id": conversation_id,
                "after": after,
            }),
        )
        .await
    }

    async fn post_json(&self, path: &str, body: &Value) -> Result<Value, AuthError> {
        let url = format!("{}{}", self.base_url, path);
        let mut req = self.http.post(&url).json(body);
        if !self.secret.is_empty() {
            req = req.header("X-Adeck-Gateway-Secret", &self.secret);
        }
        let resp = req.send().await.map_err(|_| AuthError {
            status: 502,
            code: "upstream_unavailable".into(),
        })?;
        let status = resp.status().as_u16();
        let parsed: Value = resp.json().await.unwrap_or_else(|_| json!({}));
        if (200..300).contains(&status) {
            return Ok(parsed.get("data").cloned().unwrap_or(parsed));
        }
        let code = parsed
            .get("error")
            .and_then(|e| e.get("code"))
            .and_then(Value::as_str)
            .unwrap_or("upstream_error")
            .to_string();
        Err(AuthError { status, code })
    }
}
