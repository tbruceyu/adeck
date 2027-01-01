use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use adeck_daemon_core::{Channel, ChannelKind, SessionKey};
use tokio::sync::watch;
use tracing::{debug, info, warn};
use uuid::Uuid;

use crate::channels::{BotCommand, ChannelRuntime, InboundEnvelope};

pub const DEFAULT_ILINK_BASE_URL: &str = "https://ilinkai.weixin.qq.com";
pub const QR_REQUEST_TIMEOUT_SECS: u64 = 15;
pub const QR_POLL_TIMEOUT_SECS: u64 = 40;

/// Normalize WeChat iLink QR status values across upstream spelling quirks
/// (WeChat's API returns `"scaned"` with a single `n`).
pub fn normalize_qr_status(raw: &str) -> String {
    let trimmed = raw.trim().to_ascii_lowercase();
    match trimmed.as_str() {
        "" => "wait".to_string(),
        "scaned" | "scanned" => "scanned".to_string(),
        other => other.to_string(),
    }
}

fn non_empty_str<'a>(val: &'a serde_json::Value, key: &str) -> Option<String> {
    val.get(key)
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string)
}

/// Fresh WeChat Claw (iLink) credential block stored directly in `channels.config_json`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct WeChatClawConfig {
    #[serde(default = "default_base_url")]
    pub base_url: String,
    #[serde(default)]
    pub bot_token: String,
    #[serde(default)]
    pub account_id: String,
    #[serde(default)]
    pub user_id: String,
    #[serde(default)]
    pub get_updates_buf: String,
    /// Per-user active session slot so `/new` creates a fresh isolated session.
    #[serde(default)]
    pub active_session_slots: HashMap<String, String>,
    /// Latest context_token observed per user so proactive approval & completion
    /// notifications can be pushed back asynchronously.
    #[serde(default)]
    pub last_context_tokens: HashMap<String, String>,
}

fn default_base_url() -> String {
    DEFAULT_ILINK_BASE_URL.to_string()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WeChatQrSession {
    pub qrcode: String,
    pub qrcode_img_content: String,
    pub base_url: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WeChatQrPollResult {
    pub status: String,
    pub bot_token: Option<String>,
    pub account_id: Option<String>,
    pub base_url: Option<String>,
    pub user_id: Option<String>,
}

/// Request a fresh WeChat Claw iLink QR login ticket (no legacy credential migration).
pub async fn request_qr_code(base_url: Option<&str>) -> Result<WeChatQrSession> {
    let base = base_url
        .filter(|s| !s.trim().is_empty())
        .unwrap_or(DEFAULT_ILINK_BASE_URL)
        .trim_end_matches('/');
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(QR_REQUEST_TIMEOUT_SECS))
        .build()?;
    let url = format!("{base}/ilink/bot/get_bot_qrcode?bot_type=3");
    let http_resp = client
        .get(&url)
        .send()
        .await
        .context("WeChat QR request failed")?;
    if !http_resp.status().is_success() {
        let status_code = http_resp.status();
        let body_preview = http_resp.text().await.unwrap_or_default();
        bail!(
            "WeChat QR request returned HTTP {}: {}",
            status_code,
            body_preview.chars().take(200).collect::<String>()
        );
    }
    let resp: serde_json::Value = http_resp
        .json()
        .await
        .context("WeChat QR response was not valid JSON")?;
    if let Some(ret) = resp.get("ret").and_then(|v| v.as_i64())
        && ret != 0
    {
        let msg = non_empty_str(&resp, "retmsg")
            .or_else(|| non_empty_str(&resp, "errmsg"))
            .unwrap_or_else(|| format!("ret={ret}"));
        bail!("WeChat QR request rejected: {msg}");
    }
    let qrcode = non_empty_str(&resp, "qrcode")
        .context("WeChat QR response missing 'qrcode'")?;
    let content = non_empty_str(&resp, "qrcode_img_content")
        .unwrap_or_else(|| qrcode.clone());
    Ok(WeChatQrSession {
        qrcode,
        qrcode_img_content: content,
        base_url: base.to_string(),
    })
}

/// Poll QR scan status once until confirmed or expired.
///
/// WeChat's `get_qrcode_status` endpoint is a ~30s server-side long-poll.
/// If the upstream request times out before a response arrives, this returns
/// `status: "wait"` so callers seamlessly continue polling instead of aborting
/// the binding flow.
pub async fn poll_qr_status(base_url: &str, qrcode: &str) -> Result<WeChatQrPollResult> {
    poll_qr_status_with_timeout(base_url, qrcode, Duration::from_secs(QR_POLL_TIMEOUT_SECS)).await
}

pub(crate) async fn poll_qr_status_with_timeout(
    base_url: &str,
    qrcode: &str,
    timeout: Duration,
) -> Result<WeChatQrPollResult> {
    let base = base_url.trim_end_matches('/');
    let client = reqwest::Client::builder().timeout(timeout).build()?;
    let url = format!("{base}/ilink/bot/get_qrcode_status");
    let http_resp = match client
        .get(&url)
        .query(&[("qrcode", qrcode)])
        .header("iLink-App-ClientVersion", "1")
        .send()
        .await
    {
        Ok(r) => r,
        Err(err) if err.is_timeout() => {
            debug!(
                timeout_secs = timeout.as_secs(),
                "WeChat Claw QR status long-poll timed out; treating as wait"
            );
            return Ok(WeChatQrPollResult {
                status: "wait".to_string(),
                bot_token: None,
                account_id: None,
                base_url: None,
                user_id: None,
            });
        }
        Err(err) => {
            return Err(err).context("WeChat QR status request failed");
        }
    };

    if !http_resp.status().is_success() {
        let status_code = http_resp.status();
        let body_preview = http_resp.text().await.unwrap_or_default();
        bail!(
            "WeChat QR status returned HTTP {}: {}",
            status_code,
            body_preview.chars().take(200).collect::<String>()
        );
    }

    let resp: serde_json::Value = match http_resp.json().await {
        Ok(v) => v,
        Err(err) if err.is_timeout() => {
            debug!(
                timeout_secs = timeout.as_secs(),
                "WeChat Claw QR status body read timed out; treating as wait"
            );
            return Ok(WeChatQrPollResult {
                status: "wait".to_string(),
                bot_token: None,
                account_id: None,
                base_url: None,
                user_id: None,
            });
        }
        Err(err) => {
            return Err(err).context("WeChat QR status response was not valid JSON");
        }
    };

    let raw_status = resp.get("status").and_then(|v| v.as_str());
    if raw_status.is_none()
        && let Some(ret) = resp.get("ret").and_then(|v| v.as_i64())
        && ret != 0
    {
        let msg = non_empty_str(&resp, "retmsg")
            .or_else(|| non_empty_str(&resp, "errmsg"))
            .unwrap_or_else(|| format!("ret={ret}"));
        bail!("WeChat QR status rejected: {msg}");
    }

    let status = normalize_qr_status(raw_status.unwrap_or("wait"));
    Ok(WeChatQrPollResult {
        status,
        bot_token: non_empty_str(&resp, "bot_token"),
        account_id: non_empty_str(&resp, "ilink_bot_id"),
        base_url: non_empty_str(&resp, "baseurl"),
        user_id: non_empty_str(&resp, "ilink_user_id"),
    })
}

/// Send a plain text reply back through WeChat Claw iLink API.
pub async fn send_text(
    client: &reqwest::Client,
    cfg: &WeChatClawConfig,
    to_user_id: &str,
    context_token: &str,
    text: &str,
) -> Result<()> {
    if cfg.bot_token.is_empty() {
        bail!("WeChat Claw channel is not bound yet");
    }
    let url = format!("{}/ilink/bot/sendmessage", cfg.base_url.trim_end_matches('/'));
    let body = serde_json::json!({
        "msg": {
            "from_user_id": "",
            "to_user_id": to_user_id,
            "client_id": format!("sa-{}", Uuid::new_v4().simple()),
            "message_type": 2,
            "message_state": 2,
            "context_token": context_token,
            "item_list": [{
                "type": 1,
                "text_item": { "text": text }
            }]
        }
    });
    let resp = client
        .post(&url)
        .header("AuthorizationType", "ilink_bot_token")
        .header("Authorization", format!("Bearer {}", cfg.bot_token))
        .json(&body)
        .send()
        .await?;
    let status = resp.status();
    let resp_text = resp.text().await.unwrap_or_default();
    if !status.is_success() {
        bail!(
            "WeChat Claw sendmessage returned HTTP {}: {}",
            status,
            resp_text.trim()
        );
    }
    if let Ok(val) = serde_json::from_str::<serde_json::Value>(&resp_text) {
        let err_code = val
            .get("ret")
            .and_then(|v| v.as_i64())
            .filter(|&code| code != 0)
            .or_else(|| {
                val.get("errcode")
                    .and_then(|v| v.as_i64())
                    .filter(|&code| code != 0)
            });
        if let Some(code) = err_code {
            let msg = non_empty_str(&val, "errmsg")
                .or_else(|| non_empty_str(&val, "retmsg"))
                .unwrap_or_else(|| format!("code={code}"));
            if code == -2 {
                bail!(
                    "WeChat Claw sendmessage rejected (ret=-2: {msg}; context_token may be missing or expired — user must send a new message in WeChat to refresh the session window)"
                );
            }
            bail!("WeChat Claw sendmessage returned error (code={code}): {msg}");
        }
    }
    Ok(())
}

/// Proactively push an asynchronous notification (approval prompt or completion
/// summary) to a WeChat Claw user using their saved context_token.
pub async fn push_notification(
    channel: &Channel,
    to_user_id: &str,
    fallback_context_token: Option<&str>,
    text: &str,
) -> Result<()> {
    let cfg: WeChatClawConfig = serde_json::from_value(channel.config.clone()).unwrap_or_default();
    let ctx_token = cfg
        .last_context_tokens
        .get(to_user_id)
        .map(String::as_str)
        .or(fallback_context_token)
        .unwrap_or("");
    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(15))
        .build()?;
    send_text(&client, &cfg, to_user_id, ctx_token, text).await
}

/// Long-polling runtime loop for a bound WeChat Claw bot channel.
pub async fn run_loop(
    runtime: Arc<ChannelRuntime>,
    channel: Channel,
    mut stop_rx: watch::Receiver<bool>,
) {
    let mut cfg: WeChatClawConfig =
        serde_json::from_value(channel.config.clone()).unwrap_or_default();
    if cfg.bot_token.is_empty() {
        info!(channel = %channel.name, "WeChat Claw channel unbound; awaiting QR login");
        let _ = runtime.store.update_channel_config_and_status(
            &channel.id,
            &channel.config,
            "unbound",
        );
        return;
    }

    let client = match reqwest::Client::builder()
        .timeout(Duration::from_secs(45))
        .build()
    {
        Ok(c) => c,
        Err(e) => {
            warn!(error = %e, "failed to create reqwest client for WeChat Claw");
            return;
        }
    };

    let mut seen_ids: HashSet<i64> = HashSet::new();
    let _ = runtime.store.update_channel_config_and_status(
        &channel.id,
        &serde_json::to_value(&cfg).unwrap_or_default(),
        "connected",
    );

    loop {
        if *stop_rx.borrow() {
            break;
        }
        let url = format!("{}/ilink/bot/getupdates", cfg.base_url.trim_end_matches('/'));
        let req = client
            .post(&url)
            .header("AuthorizationType", "ilink_bot_token")
            .header("Authorization", format!("Bearer {}", cfg.bot_token))
            .json(&serde_json::json!({
                "get_updates_buf": cfg.get_updates_buf,
            }));

        let poll_res = tokio::select! {
            _ = stop_rx.changed() => {
                if *stop_rx.borrow() { break; }
                continue;
            }
            res = req.send() => res,
        };

        let resp_json: serde_json::Value = match poll_res {
            Ok(r) if r.status().is_success() => match r.json().await {
                Ok(v) => v,
                Err(e) => {
                    warn!(channel = %channel.name, error = %e, "WeChat Claw JSON decode error");
                    tokio::time::sleep(Duration::from_secs(3)).await;
                    continue;
                }
            },
            Ok(r) => {
                warn!(channel = %channel.name, status = %r.status(), "WeChat Claw getupdates error");
                tokio::time::sleep(Duration::from_secs(5)).await;
                continue;
            }
            Err(e) => {
                debug!(channel = %channel.name, error = %e, "WeChat Claw poll transient error");
                tokio::time::sleep(Duration::from_secs(3)).await;
                continue;
            }
        };

        if let Some(buf) = resp_json.get("get_updates_buf").and_then(|v| v.as_str())
            && !buf.is_empty()
            && buf != cfg.get_updates_buf
        {
            cfg.get_updates_buf = buf.to_string();
            let _ = runtime.store.update_channel_config_and_status(
                &channel.id,
                &serde_json::to_value(&cfg).unwrap_or_default(),
                "connected",
            );
        }

        let Some(msgs) = resp_json.get("msgs").and_then(|v| v.as_array()) else {
            continue;
        };

        for msg in msgs {
            if let Some(mid) = msg.get("message_id").and_then(|v| v.as_i64()) {
                if !seen_ids.insert(mid) {
                    continue;
                }
                if seen_ids.len() > 512 {
                    seen_ids.clear();
                    seen_ids.insert(mid);
                }
            }
            // Only handle user-sent messages (message_type == 1).
            if msg.get("message_type").and_then(|v| v.as_i64()) != Some(1) {
                continue;
            }
            let from_user = msg
                .get("from_user_id")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            if from_user.is_empty() {
                continue;
            }
            let context_token = msg
                .get("context_token")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            if !context_token.is_empty()
                && cfg.last_context_tokens.get(&from_user).map(String::as_str)
                    != Some(context_token.as_str())
            {
                cfg.last_context_tokens
                    .insert(from_user.clone(), context_token.clone());
                let _ = runtime.store.update_channel_config_and_status(
                    &channel.id,
                    &serde_json::to_value(&cfg).unwrap_or_default(),
                    "connected",
                );
            }
            let text = extract_text(msg);
            if text.is_empty() {
                continue;
            }

            // If user explicitly sends `/new`, allocate a fresh isolated session slot.
            if matches!(BotCommand::parse(&text), BotCommand::NewSession(_)) {
                let fresh_slot = Uuid::new_v4().simple().to_string()[..10].to_string();
                cfg.active_session_slots
                    .insert(from_user.clone(), fresh_slot);
                let _ = runtime.store.update_channel_config_and_status(
                    &channel.id,
                    &serde_json::to_value(&cfg).unwrap_or_default(),
                    "connected",
                );
            }

            let slot = cfg
                .active_session_slots
                .entry(from_user.clone())
                .or_insert_with(|| "default".to_string())
                .clone();

            let route_key = SessionKey::wechat_claw(&cfg.account_id, &from_user, &slot);
            let env = InboundEnvelope {
                channel_id: channel.id.clone(),
                channel_kind: ChannelKind::WechatClaw,
                agent_id: channel.agent_id.clone(),
                route_key,
                route_aliases: vec![],
                reply_target: serde_json::json!({
                    "to_user_id": from_user,
                    "context_token": context_token,
                }),
                sender_id: from_user.clone(),
                text,
                default_target_id: channel.default_target_id.clone(),
                default_executor: channel.default_executor.clone(),
            };

            let reply = match runtime.handle_inbound(env).await {
                Ok(r) => r,
                Err(e) => format!("Error: {e}"),
            };
            if let Err(e) = send_text(&client, &cfg, &from_user, &context_token, &reply).await {
                warn!(channel = %channel.name, error = %e, "failed to send WeChat Claw reply");
            }
        }
    }
}

fn extract_text(msg: &serde_json::Value) -> String {
    let Some(items) = msg.get("item_list").and_then(|v| v.as_array()) else {
        return String::new();
    };
    let mut parts = Vec::new();
    for item in items {
        if let Some(t) = item
            .get("text_item")
            .and_then(|v| v.get("text"))
            .and_then(|v| v.as_str())
        {
            parts.push(t.trim().to_string());
        } else if let Some(t) = item
            .get("voice_item")
            .and_then(|v| v.get("text"))
            .and_then(|v| v.as_str())
        {
            parts.push(t.trim().to_string());
        }
    }
    parts.join("\n").trim().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    async fn spawn_single_http_server(
        status_line: &'static str,
        body: &'static str,
        delay: Duration,
    ) -> (String, tokio::sync::oneshot::Receiver<String>, tokio::task::JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let (req_tx, req_rx) = tokio::sync::oneshot::channel();
        let handle = tokio::spawn(async move {
            let Ok((mut stream, _)) = listener.accept().await else {
                return;
            };
            let mut buf = vec![0u8; 4096];
            let n = stream.read(&mut buf).await.unwrap_or(0);
            let req = String::from_utf8_lossy(&buf[..n]).to_string();
            let _ = req_tx.send(req);
            if !delay.is_zero() {
                tokio::time::sleep(delay).await;
            }
            let resp = format!(
                "HTTP/1.1 {status_line}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            let _ = stream.write_all(resp.as_bytes()).await;
            let _ = stream.shutdown().await;
        });
        (format!("http://{addr}"), req_rx, handle)
    }

    #[test]
    fn normalize_qr_status_handles_wechat_spelling_variants() {
        assert_eq!(normalize_qr_status(""), "wait");
        assert_eq!(normalize_qr_status("wait"), "wait");
        assert_eq!(normalize_qr_status("scaned"), "scanned");
        assert_eq!(normalize_qr_status("SCANED"), "scanned");
        assert_eq!(normalize_qr_status("scanned"), "scanned");
        assert_eq!(normalize_qr_status("confirmed"), "confirmed");
        assert_eq!(normalize_qr_status("expired"), "expired");
    }

    #[tokio::test]
    async fn poll_qr_status_normalizes_scaned_and_encodes_query() {
        let (base_url, req_rx, handle) = spawn_single_http_server(
            "200 OK",
            r#"{"ret":0,"status":"scaned"}"#,
            Duration::ZERO,
        )
        .await;

        let res = poll_qr_status_with_timeout(&base_url, "qr+1&a=2", Duration::from_secs(5))
            .await
            .unwrap();
        assert_eq!(res.status, "scanned");
        assert_eq!(res.bot_token, None);

        let raw_req = req_rx.await.unwrap();
        let first_line = raw_req.lines().next().unwrap_or("");
        assert!(
            first_line.contains("/ilink/bot/get_qrcode_status?qrcode=qr%2B1%26a%3D2"),
            "unexpected request line: {first_line}"
        );
        assert!(
            raw_req.to_ascii_lowercase().contains("ilink-app-clientversion: 1"),
            "missing iLink client version header: {raw_req}"
        );
        handle.abort();
    }

    #[tokio::test]
    async fn poll_qr_status_returns_wait_on_upstream_timeout() {
        let (base_url, _req_rx, handle) = spawn_single_http_server(
            "200 OK",
            r#"{"ret":0,"status":"wait"}"#,
            Duration::from_millis(600),
        )
        .await;

        let res = poll_qr_status_with_timeout(&base_url, "slow-qr", Duration::from_millis(120))
            .await
            .unwrap();
        assert_eq!(res.status, "wait");
        assert_eq!(res.bot_token, None);
        handle.abort();
    }

    #[tokio::test]
    async fn poll_qr_status_errors_on_non_2xx_and_ignores_empty_optional_fields() {
        let (err_base, _rx1, h1) =
            spawn_single_http_server("502 Bad Gateway", "bad gateway", Duration::ZERO).await;
        let err = poll_qr_status_with_timeout(&err_base, "qr-err", Duration::from_secs(5))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("502"));
        h1.abort();

        let (ok_base, _rx2, h2) = spawn_single_http_server(
            "200 OK",
            r#"{"ret":0,"status":"confirmed","bot_token":"tok-123","ilink_bot_id":"bot@im.bot","ilink_user_id":"u@im.wechat","baseurl":""}"#,
            Duration::ZERO,
        )
        .await;
        let res = poll_qr_status_with_timeout(&ok_base, "qr-ok", Duration::from_secs(5))
            .await
            .unwrap();
        assert_eq!(res.status, "confirmed");
        assert_eq!(res.bot_token.as_deref(), Some("tok-123"));
        assert_eq!(res.account_id.as_deref(), Some("bot@im.bot"));
        assert_eq!(res.user_id.as_deref(), Some("u@im.wechat"));
        assert_eq!(res.base_url, None);
        h2.abort();
    }

    #[tokio::test]
    async fn send_text_surfaces_http_200_ilink_error_codes() {
        let (err_base, _rx1, h1) = spawn_single_http_server(
            "200 OK",
            r#"{"ret":-2,"errmsg":"prepare failed"}"#,
            Duration::ZERO,
        )
        .await;
        let client = reqwest::Client::new();
        let cfg = WeChatClawConfig {
            base_url: err_base,
            bot_token: "tok-123".to_string(),
            ..Default::default()
        };
        let err = send_text(&client, &cfg, "u@im.wechat", "stale-tok", "hello")
            .await
            .unwrap_err();
        let msg = err.to_string();
        assert!(msg.contains("ret=-2"), "unexpected error: {msg}");
        assert!(msg.contains("prepare failed"), "unexpected error: {msg}");
        assert!(msg.contains("context_token"), "unexpected error: {msg}");
        h1.abort();

        let (ok_base, _rx2, h2) =
            spawn_single_http_server("200 OK", r#"{"ret":0}"#, Duration::ZERO).await;
        let ok_cfg = WeChatClawConfig {
            base_url: ok_base,
            bot_token: "tok-123".to_string(),
            ..Default::default()
        };
        send_text(&client, &ok_cfg, "u@im.wechat", "fresh-tok", "hello")
            .await
            .unwrap();
        h2.abort();
    }
}
